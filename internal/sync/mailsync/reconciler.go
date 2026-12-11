package mailsync

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"sync"

	"mailbox/internal/htmlmd"
	"mailbox/internal/mirror"
)

// Reconciler brings one account's folders in the Mirror up to date. It is the
// only writer of mirrored mail state.
type Reconciler struct {
	mu      sync.Mutex
	Account string
	Mirror  *mirror.Mirror
	Driver  Driver
	// OnFolder, if set, is called as each folder finishes. A cold start takes
	// minutes and touches every Box; reporting only at the end makes it look
	// hung.
	OnFolder func(folder string, out Outcome, err error)
}

// Outcome reports what a cycle did, for logging and for tests to assert on.
type Outcome struct {
	Action        Action
	NewMessages   int
	FlagsChanged  int
	Expunged      int
	BodiesFetched int
	// Remapped counts messages a resync recognised from a previous incarnation
	// of the folder and therefore did not refetch the body of.
	Remapped int
	// NewThreads is the Thread id of every conversation this cycle added a
	// Message to. It is only filled on an incremental cycle, a resync places
	// the whole folder and every Thread would look new, and it is what lets
	// the Daemon pull a set-aside conversation back to the Inbox when a reply
	// lands in it.
	NewThreads []int64
	// Added and Gone are the placements this incremental cycle wrote and
	// deleted, at the Message level. A move made in another client is an expunge
	// in one folder and an append in another, two folders apart and possibly
	// two cycles apart; matching a Gone in one folder's outcome to an Added in
	// another's is how the Daemon reads a drag out of the Screener as a routing
	// decision (ADR-0024, which supersedes ADR-0019 for the Screener).
	Added []PlacementDelta
	Gone  []PlacementDelta
	// Flagged is the placements whose flags this cycle changed, a mail read,
	// starred or labelled in another client. It is Added and Gone's third: a
	// watcher reports it as an update, and nothing else here needs it.
	Flagged []PlacementDelta
}

// PlacementDelta is one placement that appeared or vanished in a cycle, named
// by the Message it points at so a cross-folder move can be reconstructed after
// the fact.
type PlacementDelta struct {
	MessageID int64
	Folder    string
}

// Resume redoes any folder whose intent was written but never cleared, which
// means the process died mid-sync. Planning is idempotent, so redoing is always
// safe (ADR-0015).
func (r *Reconciler) Resume(ctx context.Context) error {
	intents, err := r.Mirror.Intents(r.Account)
	if err != nil {
		return err
	}
	for _, in := range intents {
		if _, err := r.Sync(ctx, in.Folder); err != nil {
			return fmt.Errorf("resume %s: %w", in.Folder, err)
		}
	}
	return nil
}

// Sync runs one cycle for one folder.
func (r *Reconciler) Sync(ctx context.Context, folder string) (Outcome, error) {
	r.mu.Lock()
	defer r.mu.Unlock()

	statuses, err := r.Driver.Status(ctx, []string{folder})
	if err != nil {
		return Outcome{}, fmt.Errorf("status: %w", err)
	}
	if len(statuses) == 0 {
		return Outcome{}, fmt.Errorf("folder %q not found on server", folder)
	}
	return r.apply(ctx, folder, statuses[0])
}

// SyncAll runs one cycle over many folders from a single detection pass.
//
// This is the whole point of LIST-STATUS: one round trip reports every folder,
// so the cost of a cycle is one command however many folders there are. Calling
// Sync in a loop would issue one LIST per folder and turn an O(folders) design
// into an O(folders) *round trips* one.
//
// A folder that fails does not stop the others. The Mirror is allowed to be
// Behind on one folder and current on the rest; the alternative is one bad
// folder freezing the whole Account.
func (r *Reconciler) SyncAll(ctx context.Context, folders []string) (map[string]Outcome, error) {
	r.mu.Lock()
	defer r.mu.Unlock()

	statuses, err := r.Driver.Status(ctx, folders)
	if err != nil {
		return nil, fmt.Errorf("status: %w", err)
	}
	// The order is the caller's, not the server's. A cold start is minutes and
	// the Inbox is what makes the Mirror useful first, so `folders` arrives
	// ordered (Inbox, the Boxes the Routing files beside it, then the rest with
	// Archive last) and a LIST-STATUS reply in whatever order the server likes
	// does not get to undo that.
	statuses = inOrder(folders, statuses)
	out := make(map[string]Outcome, len(statuses))
	var firstErr error
	for _, st := range statuses {
		o, err := r.apply(ctx, st.Name, st)
		if r.OnFolder != nil {
			r.OnFolder(st.Name, o, err)
		}
		if err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("%s: %w", st.Name, err)
			}
			continue
		}
		out[st.Name] = o
	}
	return out, firstErr
}

// inOrder puts the statuses back in the order the folders were asked for. A
// status for a folder nobody asked about is kept, at the end: the server saying
// something unexpected is not a reason to skip it.
func inOrder(folders []string, statuses []FolderStatus) []FolderStatus {
	byName := make(map[string]FolderStatus, len(statuses))
	for _, st := range statuses {
		byName[st.Name] = st
	}
	out := make([]FolderStatus, 0, len(statuses))
	seen := make(map[string]bool, len(statuses))
	for _, name := range folders {
		if st, ok := byName[name]; ok && !seen[name] {
			seen[name] = true
			out = append(out, st)
		}
	}
	for _, st := range statuses {
		if !seen[st.Name] {
			seen[st.Name] = true
			out = append(out, st)
		}
	}
	return out
}

// apply plans and performs one folder's work against an already-fetched status.
func (r *Reconciler) apply(ctx context.Context, folder string, remote FolderStatus) (Outcome, error) {
	local, err := r.Mirror.Folder(r.Account, folder)
	if err != nil {
		return Outcome{}, err
	}

	plan := MakePlan(local, remote)
	if plan.Action == ActionNone {
		return Outcome{Action: ActionNone}, nil
	}

	// Written before anything else, so a crash anywhere below is recoverable.
	if err := r.Mirror.WriteIntent(r.Account, folder, plan.Action.String()); err != nil {
		return Outcome{}, err
	}

	switch plan.Action {
	case ActionResync:
		return r.resync(ctx, folder, remote)
	default:
		return r.incremental(ctx, folder, local, remote, plan)
	}
}

// resync rebuilds a folder whose uids no longer mean what they did. It drops
// Placements and keeps Messages: a UIDVALIDITY change does not imply the mail
// is gone, and a server-side migration can renumber a folder whose contents are
// intact. Bodies are refetched only for messages we do not already recognise.
func (r *Reconciler) resync(ctx context.Context, folder string, remote FolderStatus) (Outcome, error) {
	out := Outcome{Action: ActionResync}

	uids, err := r.Driver.AllUIDs(ctx, folder)
	if err != nil {
		return out, fmt.Errorf("all uids: %w", err)
	}
	envs, err := r.Driver.FetchEnvelopes(ctx, folder, uids)
	if err != nil {
		return out, fmt.Errorf("fetch envelopes: %w", err)
	}

	// Compute missing bodies and pull them over the network BEFORE opening the
	// SQLite write transaction so concurrent readers/writers never stall on I/O.
	wantBodies, err := r.bodiesNeeded(folder, envs, true)
	if err != nil {
		return out, err
	}
	bodies, err := r.downloadBodies(ctx, folder, wantBodies)
	if err != nil {
		return out, err
	}

	tx, err := r.Mirror.Begin(r.Account)
	if err != nil {
		return out, err
	}
	defer tx.Rollback()

	if err := tx.DropPlacements(folder); err != nil {
		return out, err
	}

	placedMissing, ids, err := r.place(tx, folder, envs, &out)
	if err != nil {
		return out, err
	}
	out.NewMessages = len(placedMissing)

	if err := r.applyBodies(tx, bodies, ids, &out); err != nil {
		return out, err
	}
	if err := r.finish(tx, folder, remote); err != nil {
		return out, err
	}
	return out, nil
}

// incremental applies what changed since our modseq: flags, then new messages,
// then, only if the count disagrees, the uid diff that finds expunges.
func (r *Reconciler) incremental(ctx context.Context, folder string, local mirror.FolderState, remote FolderStatus, plan Plan) (Outcome, error) {
	out := Outcome{Action: ActionIncremental}

	var changed []FlagUpdate
	if plan.FlagsSince > 0 {
		var err error
		changed, err = r.Driver.ChangedFlags(ctx, folder, plan.FlagsSince)
		if err != nil {
			return out, fmt.Errorf("changed flags: %w", err)
		}
	}

	// Anything at or above the uidnext we last saw is new to us. Flag updates
	// for those uids are redundant: the envelope fetch carries current flags.
	//
	// A server without CONDSTORE reports no modseq, so there are no flag
	// updates to read the new uids out of: the uid list is the only thing
	// that says what arrived, and the same list answers the expunge diff
	// below (MakePlan always checks the count there).
	var newUIDs, remoteUIDs []uint32
	if plan.NewFrom > 0 {
		if plan.FlagsSince > 0 {
			for _, u := range changed {
				if u.UID >= plan.NewFrom {
					newUIDs = append(newUIDs, u.UID)
				}
			}
		} else {
			var err error
			remoteUIDs, err = r.Driver.AllUIDs(ctx, folder)
			if err != nil {
				return out, fmt.Errorf("all uids: %w", err)
			}
			for _, u := range remoteUIDs {
				if u >= plan.NewFrom {
					newUIDs = append(newUIDs, u)
				}
			}
		}
		sort.Slice(newUIDs, func(i, j int) bool { return newUIDs[i] < newUIDs[j] })
	}

	// An expunge and an arrival in one cycle leave the count where it was,
	// which hides the expunge from MakePlan. The arrivals are known now, so the
	// count is checked against them; a uid counted as new that the Mirror
	// already holds only costs one more uid list.
	if !plan.ExpungeDiff && local.Count+len(newUIDs) != int(remote.NumMessages) {
		plan.ExpungeDiff = true
	}

	var envs []Envelope
	if len(newUIDs) > 0 {
		var err error
		envs, err = r.Driver.FetchEnvelopes(ctx, folder, newUIDs)
		if err != nil {
			return out, fmt.Errorf("fetch envelopes: %w", err)
		}
	}

	if plan.ExpungeDiff && remoteUIDs == nil {
		var err error
		remoteUIDs, err = r.Driver.AllUIDs(ctx, folder)
		if err != nil {
			return out, fmt.Errorf("all uids: %w", err)
		}
	}

	// Read pre-cycle UIDs and fetch any missing bodies BEFORE opening the
	// SQLite write transaction so network I/O never holds the write lock.
	had, err := r.Mirror.UIDs(r.Account, folder)
	if err != nil {
		return out, err
	}
	wantBodies, err := r.bodiesNeeded(folder, envs, false)
	if err != nil {
		return out, err
	}
	bodies, err := r.downloadBodies(ctx, folder, wantBodies)
	if err != nil {
		return out, err
	}

	tx, err := r.Mirror.Begin(r.Account)
	if err != nil {
		return out, err
	}
	defer tx.Rollback()

	isNew := map[uint32]bool{}
	for _, u := range newUIDs {
		isNew[u] = true
	}
	for _, u := range changed {
		if isNew[u.UID] {
			continue
		}
		// Which Message this uid is, before the flags are written: the answer is
		// the same either way, and a uid the Mirror does not hold is a placement
		// that went away between the fetch and here, which is not an update.
		if p, err := tx.Placement(folder, u.UID); err == nil {
			out.Flagged = append(out.Flagged, PlacementDelta{MessageID: p.MessageID, Folder: folder})
		}
		if err := tx.SetFlags(folder, u.UID, u.Flags); err != nil {
			return out, err
		}
		out.FlagsChanged++
	}

	_, ids, err := r.place(tx, folder, envs, &out)
	if err != nil {
		return out, err
	}
	out.NewMessages = len(envs)

	// Which conversations just grew. A uid the server counts as new but the
	// Mirror already holds a Placement for is the write-through path's own move
	// landing back through sync: Writer.Move commits the new Placement before
	// this cycle ever runs, so re-observing it is not fresh activity and must
	// not pull a set-aside conversation back to the Inbox.
	known := make(map[uint32]bool, len(had))
	for _, u := range had {
		known[u] = true
	}
	seenThread := map[int64]bool{}
	for uid, id := range ids {
		if known[uid] {
			continue
		}
		out.Added = append(out.Added, PlacementDelta{MessageID: id, Folder: folder})
		tid, err := tx.ThreadOf(id)
		if err != nil {
			return out, err
		}
		if tid != 0 && !seenThread[tid] {
			seenThread[tid] = true
			out.NewThreads = append(out.NewThreads, tid)
		}
	}
	sort.Slice(out.NewThreads, func(i, j int) bool { return out.NewThreads[i] < out.NewThreads[j] })

	if err := r.applyBodies(tx, bodies, ids, &out); err != nil {
		return out, err
	}

	if plan.ExpungeDiff {
		localUIDs := append([]uint32(nil), had...)
		localUIDs = append(localUIDs, newUIDs...)
		sort.Slice(localUIDs, func(i, j int) bool { return localUIDs[i] < localUIDs[j] })
		gone := diffUIDs(localUIDs, remoteUIDs)
		for _, uid := range gone {
			if p, perr := tx.Placement(folder, uid); perr == nil {
				out.Gone = append(out.Gone, PlacementDelta{MessageID: p.MessageID, Folder: folder})
			}
		}
		if err := tx.DeletePlacements(folder, gone); err != nil {
			return out, err
		}
		out.Expunged = len(gone)
	}

	if err := r.finish(tx, folder, remote); err != nil {
		return out, err
	}
	return out, nil
}

// place writes each envelope as a Message plus a Placement, and reports which
// uids still need their text fetched. A Message whose body the Mirror already
// holds is counted as remapped and not refetched, that is what makes a
// UIDVALIDITY change cost an envelope pass rather than a body pass.
func (r *Reconciler) place(tx *mirror.Tx, folder string, envs []Envelope, out *Outcome) ([]uint32, map[uint32]int64, error) {
	var wantBodies []uint32
	ids := map[uint32]int64{}
	for _, e := range envs {
		msg := messageOf(e, folder)
		id, hasBody, err := tx.UpsertMessage(msg)
		if err != nil {
			return nil, nil, err
		}
		// A real Message-ID that already sits in this folder under another uid
		// belongs to a different message, whatever the header says (ADR-0007).
		if e.MessageID != "" {
			taken, err := tx.HasOtherPlacement(id, folder, e.UID)
			if err != nil {
				return nil, nil, err
			}
			if taken {
				msg.Key = syntheticKey(folder, e.UID)
				if id, hasBody, err = tx.UpsertMessage(msg); err != nil {
					return nil, nil, err
				}
			}
		}
		ids[e.UID] = id
		if err := tx.PutPlacement(placementOf(e, folder, id)); err != nil {
			return nil, nil, err
		}
		if hasBody {
			out.Remapped++
		} else {
			wantBodies = append(wantBodies, e.UID)
		}
	}
	return wantBodies, ids, nil
}

type preparedBody struct {
	Body   Body
	Search string
}

// bodiesNeeded decides which envelopes do not yet have a mirrored body in the
// Mirror. When droppingFolder is true (resync), pre-existing placements in
// folder are about to be dropped, so only duplicates within envs collide.
func (r *Reconciler) bodiesNeeded(folder string, envs []Envelope, droppingFolder bool) ([]uint32, error) {
	var want []uint32
	seenMsgID := map[string]bool{}
	for _, e := range envs {
		key := messageOf(e, folder).Key
		hasBody, other, err := r.Mirror.BodyStatus(r.Account, key, folder, e.UID)
		if err != nil {
			return nil, err
		}
		if e.MessageID != "" {
			taken := seenMsgID[e.MessageID] || (!droppingFolder && other)
			seenMsgID[e.MessageID] = true
			if taken {
				hasBody, _, err = r.Mirror.BodyStatus(r.Account, syntheticKey(folder, e.UID), folder, e.UID)
				if err != nil {
					return nil, err
				}
			}
		}
		if !hasBody {
			want = append(want, e.UID)
		}
	}
	return want, nil
}

func (r *Reconciler) downloadBodies(ctx context.Context, folder string, uids []uint32) ([]preparedBody, error) {
	if len(uids) == 0 {
		return nil, nil
	}
	bodies, err := r.Driver.FetchBodies(ctx, folder, uids)
	if err != nil {
		return nil, fmt.Errorf("fetch bodies: %w", err)
	}
	out := make([]preparedBody, 0, len(bodies))
	for _, b := range bodies {
		var search string
		if !b.Oversize {
			b.Plain = StripForwarderHeader(b.Plain)
			b.HTML = StripForwarderHeader(b.HTML)
			search = searchText(b)
		}
		out = append(out, preparedBody{Body: b, Search: search})
	}
	return out, nil
}

func (r *Reconciler) applyBodies(tx *mirror.Tx, bodies []preparedBody, ids map[uint32]int64, out *Outcome) error {
	for _, pb := range bodies {
		b := pb.Body
		id, ok := ids[b.UID]
		if !ok {
			continue
		}
		// A body too large to mirror stays unmirrored on purpose: its parts
		// are recorded, its text is not, and the reader says what happened
		// rather than showing an empty body that reads as the whole message.
		if b.Oversize {
			if err := tx.PutParts(id, partsOf(b)); err != nil {
				return err
			}
			continue
		}
		if err := tx.SetBody(id, b.Plain, b.HTML, pb.Search); err != nil {
			return err
		}
		if err := tx.PutParts(id, partsOf(b)); err != nil {
			return err
		}
		out.BodiesFetched++
	}
	return nil
}

// partsOf turns what the driver saw in the MIME tree into rows the Mirror can
// answer an attachment listing from.
func partsOf(b Body) []mirror.Part {
	out := make([]mirror.Part, 0, len(b.Parts))
	for _, p := range b.Parts {
		out = append(out, mirror.Part{
			Path: p.Path, MIMEType: p.MIMEType, Filename: p.Filename,
			Disposition: p.Disposition, Size: p.Size, ContentID: p.ContentID,
		})
	}
	return out
}

// searchText is what Search matches a Message's body on: the plain part when
// there is one, and otherwise the HTML rendered down to text. Indexing the
// markup instead would match every message with a <table> in it on "table",
// and the reader already sees this rendering (ADR-0009).
func searchText(b Body) string {
	if strings.TrimSpace(b.Plain) != "" {
		return b.Plain
	}
	if strings.TrimSpace(b.HTML) == "" {
		return ""
	}
	return htmlmd.HTMLToMarkdown(b.HTML)
}

// finish commits the rows and the modseq that describes them together, and
// clears the journal in the same breath.
func (r *Reconciler) finish(tx *mirror.Tx, folder string, remote FolderStatus) error {
	if err := tx.SaveFolder(mirror.FolderState{
		Name:          folder,
		UIDValidity:   remote.UIDValidity,
		UIDNext:       remote.UIDNext,
		HighestModSeq: remote.HighestModSeq,
	}); err != nil {
		return err
	}
	if err := tx.ClearIntent(folder); err != nil {
		return err
	}
	return tx.Commit()
}

// messageOf builds the Message a Placement points at. A missing Message-ID gets
// a synthetic key from folder and uid, degrading that one message to
// folder-scoped identity rather than complicating every row (ADR-0007).
func messageOf(e Envelope, folder string) mirror.Message {
	key := e.MessageID
	if key == "" {
		key = syntheticKey(folder, e.UID)
	}
	return mirror.Message{
		Key:                 key,
		Date:                e.Date,
		Subject:             e.Subject,
		From:                e.From,
		To:                  e.To,
		Cc:                  e.Cc,
		InReplyTo:           e.InReplyTo,
		References:          e.References,
		ListUnsubscribe:     e.ListUnsubscribe,
		ListUnsubscribePost: e.ListUnsubscribePost,
	}
}

// syntheticKey identifies a message that cannot be identified by its header,
// degrading that one message to folder-scoped identity.
func syntheticKey(folder string, uid uint32) string {
	return fmt.Sprintf("%s:%d", folder, uid)
}

func placementOf(e Envelope, folder string, messageID int64) mirror.Placement {
	return mirror.Placement{
		Folder:       folder,
		UID:          e.UID,
		MessageID:    messageID,
		Flags:        e.Flags,
		InternalDate: e.InternalDate,
		Size:         e.Size,
	}
}
