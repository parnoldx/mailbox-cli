// Package imapdrv implements mailsync.Driver over emersion/go-imap v2.
//
// go-imap v2 has CONDSTORE but no QRESYNC and no NOTIFY, and cannot be extended
// to add them, its command types are unexported. The reconciler is built
// around that (ADR-0006); this package's job is only to speak the protocol.
package imapdrv

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"mime/quotedprintable"
	"net"
	"net/mail"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/emersion/go-message/charset"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapclient"

	"mailbox/internal/sync/mailsync"
)

// Config is what it takes to reach one account.
type Config struct {
	Host     string
	Port     int
	Username string
	Password string
	// TLS overrides the client side of the connection when set. nil means
	// verify against the host's own name, which is what a real account wants;
	// a test sets it to reach a fake server with a self-signed certificate.
	TLS *tls.Config
}

// Driver holds the connections to one account.
//
// There are two, and the split is not an optimisation. RFC 3501 says STATUS
// "SHOULD NOT be used on the currently selected mailbox", because a server may
// answer from the connection's own view rather than the mailbox's current
// state, and Dovecot does exactly that: a change made elsewhere stays
// invisible to LIST-STATUS on a connection that has the folder selected. So
// detection gets a connection that never selects anything, and fetching gets
// its own.
type Driver struct {
	cfg Config

	ctlMu   sync.Mutex
	ctl     *imapclient.Client // never selects a mailbox
	ctlConn net.Conn

	workMu   sync.Mutex
	work     *imapclient.Client
	workConn net.Conn

	condStore bool
}

// cmdCap bounds one batch of commands on a pooled connection. go-imap leaves
// the socket untimed between responses and can park a Wait on a server that
// went silent mid-command, forever, and the parked command holds the
// connection and everything queued behind it: on 2026-09-15 one silent APPEND
// froze a whole account's mail sync for six hours. A socket deadline cannot
// fix this: the reader goroutine lifts it again after every response. What
// does fix it is closing the connection, which is the one thing that unblocks
// a parked Wait; the caller then redials. The IDLE watchers dial their own
// connections and never come through here, so nothing bounds them.
//
// ponytail: one wall-clock cap per batch, not per command, a cold start
// fetching a huge folder in one FETCH must fit inside it; chunk the fetches
// if a real account ever outgrows half an hour.
var cmdCap = 30 * time.Minute

// logoutCap bounds polite LOGOUT on teardown so a dead or silent server never
// stalls shutdown or Watch reconnects for cmdCap (30 minutes).
var logoutCap = 5 * time.Second

// runCapped runs fn against the connection and gives up after cmdCap by
// closing it, which is what unblocks the parked command and lets the goroutine
// drain. The caller is expected to redial on the error.
func runCapped(conn net.Conn, fn func() error) error {
	done := make(chan error, 1)
	go func() { done <- fn() }()
	select {
	case err := <-done:
		return err
	case <-time.After(cmdCap):
		_ = conn.Close()
		// Close is what unblocks fn, but only if fn is parked on this socket.
		// Anything else it might be parked on gets one more cap to come back;
		// past that the caller leaks the goroutine rather than its mutex, and
		// the error says so.
		select {
		case err := <-done:
			return err
		case <-time.After(cmdCap):
			return errors.New("imap: no reply within the cap and no unblock after close")
		}
	}
}

// Dial connects and authenticates both connections.
func Dial(cfg Config) (*Driver, error) {
	d := &Driver{cfg: cfg}
	ctl, ctlConn, err := d.connect(nil)
	if err != nil {
		return nil, err
	}
	work, workConn, err := d.connect(nil)
	if err != nil {
		ctl.Close()
		ctlConn.Close()
		return nil, err
	}
	d.ctl, d.ctlConn, d.work, d.workConn = ctl, ctlConn, work, workConn
	// CONDSTORE is not turned on with ENABLE: RFC 7162 says a server enables it
	// implicitly the first time the client uses a CONDSTORE parameter, and
	// go-imap refuses `ENABLE CONDSTORE` outright ("not supported"). Advertising
	// the capability is the whole precondition, mailbox.org returns
	// HIGHESTMODSEQ from STATUS, LIST-STATUS and SELECT with no ENABLE at all.
	d.condStore = ctl.Caps().Has(imap.CapCondStore)
	return d, nil
}

func (d *Driver) connect(opts *imapclient.Options) (*imapclient.Client, net.Conn, error) {
	// Dialed by hand rather than through imapclient.DialTLS so the net.Conn
	// only with it can runCapped unstick the pooled connections.
	tlsCfg := d.cfg.TLS
	if tlsCfg == nil {
		// What DialTLS would build from an empty Options: default verification
		// against the hostname in the address, ALPN "imap".
		tlsCfg = &tls.Config{NextProtos: []string{"imap"}}
	}
	addr := fmt.Sprintf("%s:%d", d.cfg.Host, d.cfg.Port)
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 30 * time.Second}, "tcp", addr, tlsCfg)
	if err != nil {
		return nil, nil, fmt.Errorf("dial %s: %w", d.cfg.Host, err)
	}
	c := imapclient.New(conn, opts)
	if err := runCapped(conn, func() error { return c.Login(d.cfg.Username, d.cfg.Password).Wait() }); err != nil {
		conn.Close()
		return nil, nil, fmt.Errorf("login: %w", err)
	}
	return c, conn, nil
}

// onWork runs fn with folder selected, redialling once if the connection has
// died. A server drops a connection whose selected folder is deleted or renamed
// by somebody else, so this is normal operation rather than a fault, and a
// daemon that cannot survive it is not one.
// onWork runs fn with folder selected, redialling once if the connection has
// died, and capped so a silent server cannot park the batch forever.
func (d *Driver) onWork(folder string, fn func(*imapclient.Client) error) error {
	d.workMu.Lock()
	defer d.workMu.Unlock()

	if d.work == nil || d.workConn == nil {
		c, conn, err := d.connect(nil)
		if err != nil {
			return err
		}
		d.work, d.workConn = c, conn
	}

	err := runCapped(d.workConn, func() error { return d.tryWork(folder, fn) })
	if err == nil {
		return nil
	}
	// Reconnect and retry once on any failure rather than trying to classify
	// errors. A server drops a connection whose selected folder was deleted,
	// and Dovecot poisons one permanently once that folder is gone; both read
	// as ordinary command errors. Every operation here is a read, so retrying
	// is free of consequence. The retry goes under runCapped like the first
	// attempt: a freshly dialled server that then goes silent would otherwise
	// park here forever, still holding workMu.
	c, conn, rerr := d.connect(nil)
	if rerr != nil {
		return fmt.Errorf("reconnect after %v: %w", err, rerr)
	}
	if d.work != nil {
		_ = d.work.Close()
	}
	d.work, d.workConn = c, conn
	return runCapped(d.workConn, func() error { return d.tryWork(folder, fn) })
}

// tryWork selects the folder and runs fn against the work connection. Runs
// under runCapped (onWork and onWorkOnce), so no deadline of its own.
func (d *Driver) tryWork(folder string, fn func(*imapclient.Client) error) error {
	if err := d.selectFolder(folder); err != nil {
		return err
	}
	return fn(d.work)
}

// onWorkOnce is onWork without repeating the operation itself (ADR-0017): a
// MOVE whose ack was lost has still happened. A failure before the operation
// runs is not that case, nothing has happened, and a pooled connection the
// server quietly dropped is exactly that, so the select gets the same
// redial-once the reads have and the operation runs on a fresh connection.
func (d *Driver) onWorkOnce(folder string, fn func(*imapclient.Client) error) error {
	d.workMu.Lock()
	defer d.workMu.Unlock()

	if d.work == nil || d.workConn == nil {
		c, conn, err := d.connect(nil)
		if err != nil {
			return err
		}
		d.work, d.workConn = c, conn
	}

	var ran bool
	err := runCapped(d.workConn, func() error {
		if err := d.selectFolder(folder); err != nil {
			return err
		}
		ran = true
		return fn(d.work)
	})
	if err == nil || ran {
		return err
	}
	c, conn, rerr := d.connect(nil)
	if rerr != nil {
		return fmt.Errorf("reconnect after %v: %w", err, rerr)
	}
	if d.work != nil {
		_ = d.work.Close()
	}
	d.work, d.workConn = c, conn
	return runCapped(d.workConn, func() error { return d.tryWork(folder, fn) })
}

// onCtl runs fn against the detection connection, redialling once if it died.
func (d *Driver) onCtl(fn func(*imapclient.Client) error) error {
	d.ctlMu.Lock()
	defer d.ctlMu.Unlock()

	err := runCapped(d.ctlConn, func() error { return fn(d.ctl) })
	if err == nil {
		return nil
	}
	c, conn, rerr := d.connect(nil)
	if rerr != nil {
		return fmt.Errorf("reconnect after %v: %w", err, rerr)
	}
	_ = d.ctl.Close()
	d.ctl, d.ctlConn = c, conn
	return runCapped(d.ctlConn, func() error { return fn(d.ctl) })
}

// logoutCapped logs c out, bounded to a short timeout: a server that has gone
// silent must not park a shutdown or a Watch teardown for cmdCap.
func logoutCapped(c *imapclient.Client) {
	done := make(chan error, 1)
	go func() { done <- c.Logout().Wait() }()
	select {
	case <-done:
	case <-time.After(logoutCap):
	}
	_ = c.Close()
}

// Close logs both connections out.
func (d *Driver) Close() error {
	// Snapshot under the same mutexes onCtl/onWork swap the fields with: an
	// unsynchronized read would race the redial paths.
	d.ctlMu.Lock()
	ctl := d.ctl
	d.ctlMu.Unlock()
	d.workMu.Lock()
	work := d.work
	d.workMu.Unlock()
	for _, c := range []*imapclient.Client{ctl, work} {
		if c != nil {
			// A Logout on a connection a runCapped already closed would park on
			// its Wait forever: the answer is never coming. Bound it like any
			// other command, the conn it would use is about to be closed here
			// anyway, so the watchdog cap is just a formality on healthy conns.
			logoutCapped(c)
		}
	}
	return nil
}

// Folders implements mailsync.Driver. \Noselect entries are dropped: they are
// tree nodes rather than folders, and selecting one is an error.
func (d *Driver) Folders(ctx context.Context) ([]string, error) {
	var out []string
	err := d.onCtl(func(c *imapclient.Client) error {
		entries, err := c.List("", "*", nil).Collect()
		if err != nil {
			return err
		}
		out = nil
		for _, e := range entries {
			selectable := true
			for _, a := range e.Attrs {
				if a == imap.MailboxAttrNonExistent || a == imap.MailboxAttrNoSelect {
					selectable = false
				}
			}
			if selectable {
				out = append(out, e.Mailbox)
			}
		}
		return nil
	})
	return out, err
}

// Box is a folder as the setup wizard shows it: what it is called, what the
// server says it is for, and how much is in it. The special-use flag is what
// makes "which of these is Sent" answerable without asking a human to guess
// from names in a language the server chose.
type Box struct {
	Name       string
	SpecialUse string // "sent", "drafts", "archive", "junk", "trash", or ""
	Messages   uint32
	Unseen     uint32
}

// Boxes lists the selectable folders with their special-use flags and counts,
// in one LIST-STATUS round trip.
func (d *Driver) Boxes(ctx context.Context) ([]Box, error) {
	opts := &imap.ListOptions{
		SelectSpecialUse: false,
		ReturnStatus: &imap.StatusOptions{
			NumMessages: true, NumUnseen: true,
		},
	}
	var out []Box
	err := d.onCtl(func(c *imapclient.Client) error {
		entries, err := c.List("", "*", opts).Collect()
		if err != nil {
			return err
		}
		out = nil
		for _, e := range entries {
			box := Box{Name: e.Mailbox}
			selectable := true
			for _, a := range e.Attrs {
				switch a {
				case imap.MailboxAttrNonExistent, imap.MailboxAttrNoSelect:
					selectable = false
				case imap.MailboxAttrSent:
					box.SpecialUse = "sent"
				case imap.MailboxAttrDrafts:
					box.SpecialUse = "drafts"
				case imap.MailboxAttrArchive:
					box.SpecialUse = "archive"
				case imap.MailboxAttrJunk:
					box.SpecialUse = "junk"
				case imap.MailboxAttrTrash:
					box.SpecialUse = "trash"
				}
			}
			if !selectable {
				continue
			}
			if e.Status != nil {
				if e.Status.NumMessages != nil {
					box.Messages = *e.Status.NumMessages
				}
				if e.Status.NumUnseen != nil {
					box.Unseen = uint32(*e.Status.NumUnseen)
				}
			}
			out = append(out, box)
		}
		return nil
	})
	return out, err
}

// Status implements mailsync.Driver with one LIST-STATUS round trip. The cost
// is one row per folder and nothing per message, which is what lets this scale
// past this account (ADR-0006).
// CreateFolder makes a Box, and says nothing if it is already there. Only
// `mailbox setup` calls this: the Routing refuses a destination the account
// does not have rather than creating one (ADR-0019), because a Box appearing
// under somebody's mail is a thing to be asked about, and setup is where there
// is somebody to ask.
func (d *Driver) CreateFolder(ctx context.Context, name string) error {
	return d.onCtl(func(c *imapclient.Client) error {
		err := c.Create(name, nil).Wait()
		if err == nil {
			return nil
		}
		// ALREADYEXISTS is the answer we wanted: two clients creating the same
		// Box is not a conflict, and a server that says so has done the job.
		var status *imap.Error
		if errors.As(err, &status) && status.Code == imap.ResponseCodeAlreadyExists {
			return nil
		}
		return fmt.Errorf("create %s: %w", name, err)
	})
}

func (d *Driver) Status(ctx context.Context, folders []string) ([]mailsync.FolderStatus, error) {
	opts := &imap.ListOptions{ReturnStatus: &imap.StatusOptions{
		NumMessages: true, UIDNext: true, UIDValidity: true, NumUnseen: true,
		HighestModSeq: d.condStore,
	}}
	want := map[string]bool{}
	for _, f := range folders {
		want[f] = true
	}
	var out []mailsync.FolderStatus
	err := d.onCtl(func(c *imapclient.Client) error {
		out = nil
		if !c.Caps().Has(imap.CapListStatus) {
			var err error
			out, err = statusOneByOne(c, folders, d.condStore)
			return err
		}
		entries, err := c.List("", "*", opts).Collect()
		if err != nil {
			return err
		}
		for _, e := range entries {
			if !want[e.Mailbox] || e.Status == nil {
				continue
			}
			out = append(out, statusOf(e.Mailbox, e.Status))
		}
		return nil
	})
	return out, err
}

// statusOneByOne is the fallback for a server without LIST-STATUS.
func statusOneByOne(c *imapclient.Client, folders []string, condStore bool) ([]mailsync.FolderStatus, error) {
	opts := &imap.StatusOptions{
		NumMessages: true, UIDNext: true, UIDValidity: true, NumUnseen: true,
		HighestModSeq: condStore,
	}
	var out []mailsync.FolderStatus
	for _, f := range folders {
		sd, err := c.Status(f, opts).Wait()
		if err != nil {
			return nil, err
		}
		out = append(out, statusOf(f, sd))
	}
	return out, nil
}

func statusOf(name string, sd *imap.StatusData) mailsync.FolderStatus {
	st := mailsync.FolderStatus{
		Name:          name,
		UIDValidity:   sd.UIDValidity,
		UIDNext:       uint32(sd.UIDNext),
		HighestModSeq: sd.HighestModSeq,
	}
	if sd.NumMessages != nil {
		st.NumMessages = *sd.NumMessages
	}
	return st
}

// selectFolder selects a folder, every single time, with no caching.
//
// Reusing a selection is a trap. A connection's view of its selected mailbox
// only advances when the server is allowed to send untagged updates, so `1:*`
// in a UID FETCH silently excludes mail delivered since the last command. Worse,
// once the mailbox has been deleted and recreated elsewhere, Dovecot answers
// "Mailbox was deleted under us", and a UID SEARCH in that state returns an
// empty set with no error at all, which reads exactly like an empty folder.
//
// A fresh SELECT costs one round trip on a warm connection and makes both
// problems structurally impossible.
func (d *Driver) selectFolder(name string) error {
	if _, err := d.work.Select(name, &imap.SelectOptions{CondStore: d.condStore}).Wait(); err != nil {
		return fmt.Errorf("select %s: %w", name, err)
	}
	return nil
}

// ChangedFlags implements mailsync.Driver using CONDSTORE's CHANGEDSINCE, so
// the cost is proportional to what changed rather than to the folder.
func (d *Driver) ChangedFlags(ctx context.Context, folder string, since uint64) ([]mailsync.FlagUpdate, error) {
	var out []mailsync.FlagUpdate
	err := d.onWork(folder, func(c *imapclient.Client) error {
		all := imap.UIDSet{{Start: 1, Stop: 0}} // 1:*
		msgs, err := c.Fetch(all, &imap.FetchOptions{
			UID: true, Flags: true, ChangedSince: since,
		}).Collect()
		if err != nil {
			return err
		}
		out = make([]mailsync.FlagUpdate, 0, len(msgs))
		for _, m := range msgs {
			out = append(out, mailsync.FlagUpdate{UID: uint32(m.UID), Flags: flagStrings(m.Flags)})
		}
		return nil
	})
	return out, err
}

// FetchEnvelopes implements mailsync.Driver. Headers only: a resync pays this
// for the whole folder, so it must not drag bodies along with it.
func (d *Driver) FetchEnvelopes(ctx context.Context, folder string, uids []uint32) ([]mailsync.Envelope, error) {
	if len(uids) == 0 {
		return nil, nil
	}
	var out []mailsync.Envelope
	err := d.onWork(folder, func(c *imapclient.Client) error {
		// ENVELOPE carries In-Reply-To but not References, so the chain costs
		// one extra header section on the same FETCH (ADR-0008). Unsubscribe is
		// a second section rather than more names on this one: messageIDs below
		// treats every <...> in the bytes as a Message-ID, and a mailto: URI in
		// List-Unsubscribe would otherwise be read as one.
		refs := &imap.FetchItemBodySection{
			Specifier:    imap.PartSpecifierHeader,
			HeaderFields: []string{"References"},
			Peek:         true,
		}
		unsub := &imap.FetchItemBodySection{
			Specifier:    imap.PartSpecifierHeader,
			HeaderFields: []string{"List-Unsubscribe", "List-Unsubscribe-Post"},
			Peek:         true,
		}
		msgs, err := c.Fetch(uidSet(uids), &imap.FetchOptions{
			UID: true, Envelope: true, Flags: true, InternalDate: true, RFC822Size: true,
			BodySection: []*imap.FetchItemBodySection{refs, unsub},
		}).Collect()
		if err != nil {
			return err
		}
		out = make([]mailsync.Envelope, 0, len(msgs))
		for _, m := range msgs {
			e := mailsync.Envelope{
				UID:          uint32(m.UID),
				Flags:        flagStrings(m.Flags),
				InternalDate: m.InternalDate,
				Size:         m.RFC822Size,
			}
			if m.Envelope != nil {
				e.MessageID = strings.Trim(m.Envelope.MessageID, "<>")
				e.Date = m.Envelope.Date
				e.Subject = m.Envelope.Subject
				e.From = addrList(m.Envelope.From)
				e.To = addrList(m.Envelope.To)
				e.Cc = addrList(m.Envelope.Cc)
				e.InReplyTo = messageIDs(strings.Join(m.Envelope.InReplyTo, " "))
			}
			e.References = messageIDs(string(m.FindBodySection(refs)))
			e.ListUnsubscribe = headerField(m.FindBodySection(unsub), "List-Unsubscribe")
			e.ListUnsubscribePost = headerField(m.FindBodySection(unsub), "List-Unsubscribe-Post")
			out = append(out, e)
		}
		return nil
	})
	return out, err
}

// FetchBodies implements mailsync.Driver. It reads BODYSTRUCTURE first and then
// asks only for the text/* parts by path: attachments are never fetched, which
// is what keeps the Mirror at ~18 MB rather than ~610 MB (ADR-0003).
func (d *Driver) FetchBodies(ctx context.Context, folder string, uids []uint32) ([]mailsync.Body, error) {
	if len(uids) == 0 {
		return nil, nil
	}
	var out []mailsync.Body
	err := d.onWork(folder, func(c *imapclient.Client) error {
		out = nil
		structs, err := c.Fetch(uidSet(uids), &imap.FetchOptions{
			// Extended, which is BODYSTRUCTURE rather than BODY: the plain form
			// carries no Content-Disposition at all, so every disposition test
			// downstream, is this part an attachment or is it the body?,
			// silently sees nothing.
			UID: true, BodyStructure: &imap.FetchItemBodyStructure{Extended: true},
		}).Collect()
		if err != nil {
			return err
		}

		// Group messages by the shape of their text parts before asking for
		// them. A FETCH lists sections once and applies them to every message
		// in the set, so pooling every message's parts into one request asks
		// the server for parts×messages sections, for a folder of 260 mails
		// that is a hundred thousand of them, and it does not come back.
		// Messages share very few distinct shapes, so this is a handful of
		// round trips whatever the folder size.
		byShape := map[string][]uint32{}
		partsOf := map[string][]part{}
		byUID := map[uint32]map[string]part{}
		oversize := map[uint32]bool{}
		for _, m := range structs {
			if m.BodyStructure == nil {
				continue
			}
			ps, big := textParts(m.BodyStructure)
			if big && len(ps) == 0 {
				// Nothing of this message is worth the memory it would take:
				// its parts are still recorded below, its text stays on the
				// server, and the Mirror says so instead of showing an empty
				// body as if it were mirrored.
				oversize[uint32(m.UID)] = true
			}
			if len(ps) == 0 {
				continue
			}
			key := shapeOf(ps)
			byShape[key] = append(byShape[key], uint32(m.UID))
			partsOf[key] = ps
			byUID[uint32(m.UID)] = map[string]part{}
			for _, p := range ps {
				byUID[uint32(m.UID)][pathKey(p.path)] = p
			}
		}

		// The metadata of everything that is not mirrored text, recorded while
		// the BODYSTRUCTURE is in hand: it is what `attachment list` answers
		// from the Mirror, and the path is how the bytes are fetched later.
		attachments := map[uint32][]mailsync.PartInfo{}
		for _, m := range structs {
			if m.BodyStructure != nil {
				attachments[uint32(m.UID)] = attachmentParts(m.BodyStructure)
			}
		}

		bodies := map[uint32]*mailsync.Body{}
		for key, shapeUIDs := range byShape {
			ps := partsOf[key]
			sections := make([]*imap.FetchItemBodySection, 0, len(ps))
			for _, p := range ps {
				sections = append(sections, p.section())
			}
			msgs, err := c.Fetch(uidSet(shapeUIDs), &imap.FetchOptions{
				UID: true, BodySection: sections,
			}).Collect()
			if err != nil {
				return err
			}
			for _, m := range msgs {
				b := bodies[uint32(m.UID)]
				if b == nil {
					b = &mailsync.Body{UID: uint32(m.UID)}
					bodies[uint32(m.UID)] = b
				}
				for _, sec := range m.BodySection {
					p, ok := byUID[uint32(m.UID)][pathKey(sec.Section.Part)]
					if !ok {
						continue
					}
					switch p.kind {
					case "plain":
						b.Plain += p.decode(sec.Bytes)
					case "html":
						b.HTML += p.decode(sec.Bytes)
					}
				}
			}
		}
		// A message with attachments and no text part at all still has parts
		// worth recording, so the Body exists either way.
		for uid, parts := range attachments {
			if bodies[uid] == nil {
				bodies[uid] = &mailsync.Body{UID: uid}
			}
			bodies[uid].Parts = parts
		}
		for uid := range oversize {
			if bodies[uid] == nil {
				bodies[uid] = &mailsync.Body{UID: uid}
			}
			bodies[uid].Oversize = true
		}
		for _, b := range bodies {
			out = append(out, *b)
		}
		return nil
	})
	return out, err
}

// FetchPart implements mailsync.Driver. It reads the BODYSTRUCTURE again to
// learn the part's transfer encoding, the Mirror does not keep it, and
// decoding is not optional: a base64 PDF written to disk undecoded is not a
// PDF. That is one extra round trip on a command that was always going to the
// server anyway (ADR-0003).
func (d *Driver) FetchPart(ctx context.Context, folder string, uid uint32, path string) ([]byte, error) {
	var out []byte
	err := d.onWork(folder, func(c *imapclient.Client) error {
		structs, err := c.Fetch(uidSet([]uint32{uid}), &imap.FetchOptions{
			// Extended, which is BODYSTRUCTURE rather than BODY: the plain form
			// carries no Content-Disposition at all, so every disposition test
			// downstream, is this part an attachment or is it the body?,
			// silently sees nothing.
			UID: true, BodyStructure: &imap.FetchItemBodyStructure{Extended: true},
		}).Collect()
		if err != nil {
			return err
		}
		if len(structs) == 0 || structs[0].BodyStructure == nil {
			return fmt.Errorf("no message %d in %s", uid, folder)
		}
		want, ok := findPart(structs[0].BodyStructure, path)
		if !ok {
			return fmt.Errorf("no part %s in message %d", path, uid)
		}
		msgs, err := c.Fetch(uidSet([]uint32{uid}), &imap.FetchOptions{
			UID: true, BodySection: []*imap.FetchItemBodySection{want.section()},
		}).Collect()
		if err != nil {
			return err
		}
		for _, m := range msgs {
			for _, sec := range m.BodySection {
				out = want.decodeBytes(sec.Bytes)
			}
		}
		if out == nil {
			return fmt.Errorf("part %s of message %d came back empty", path, uid)
		}
		return nil
	})
	return out, err
}

// Append implements mailsync.Driver. It files a message we composed, the copy
// of a sent mail, and reports the uid UIDPLUS gave it, so the caller can name
// the copy without waiting for a cycle (ADR-0004).
//
// APPEND needs no selected mailbox, and it is deliberately not retried on a
// dropped connection: an APPEND whose ack was lost has still filed the message,
// and a second one leaves two copies of the same mail in Sent (ADR-0017).
func (d *Driver) Append(ctx context.Context, folder string, flags []string, raw []byte) (uint32, error) {
	d.workMu.Lock()
	defer d.workMu.Unlock()

	if d.work == nil || d.workConn == nil {
		c, conn, err := d.connect(nil)
		if err != nil {
			return 0, err
		}
		d.work, d.workConn = c, conn
	}

	var uid uint32
	c := d.work
	err := runCapped(d.workConn, func() error {
		var err error
		uid, err = d.append(c, folder, flags, raw)
		return err
	})
	if err != nil {
		// Any APPEND failure leaves the work connection in an uncertain or
		// closed state; drop it so the next call dials fresh instead of reusing
		// a dead socket or wedged command encoder.
		_ = c.Close()
		d.work, d.workConn = nil, nil
	}
	return uid, err
}

func (d *Driver) append(c *imapclient.Client, folder string, flags []string, raw []byte) (uint32, error) {
	cmd := c.Append(folder, int64(len(raw)), &imap.AppendOptions{
		Flags: imapFlags(flags), Time: time.Now(),
	})
	if _, err := cmd.Write(raw); err != nil {
		// Always close the AppendCommand so go-imap/v2 releases encMutex.
		_ = cmd.Close()
		return 0, fmt.Errorf("append to %s: %w", folder, err)
	}
	if err := cmd.Close(); err != nil {
		return 0, fmt.Errorf("append to %s: %w", folder, err)
	}
	data, err := cmd.Wait()
	if err != nil {
		return 0, fmt.Errorf("append to %s: %w", folder, err)
	}
	if data == nil {
		return 0, nil // no UIDPLUS: the next cycle finds the copy
	}
	return uint32(data.UID), nil
}

// SentFolder asks the server which Box sent mail belongs in, by its special-use
// flag rather than by its name. A name is a guess that is wrong in every
// language but one, and this account answers \Sent for it.
func (d *Driver) SentFolder(ctx context.Context) (string, error) {
	var out string
	err := d.onCtl(func(c *imapclient.Client) error {
		entries, err := c.List("", "*", &imap.ListOptions{SelectSpecialUse: true}).Collect()
		if err != nil {
			return err
		}
		out = ""
		for _, e := range entries {
			for _, a := range e.Attrs {
				if a == imap.MailboxAttrSent {
					out = e.Mailbox
				}
			}
		}
		return nil
	})
	return out, err
}

// attachmentParts lists everything in a message that is not the text we mirror:
// the files, and the images an HTML mail refers to. A container is not a part
// anybody can save, so only single parts are listed.
func attachmentParts(bs imap.BodyStructure) []mailsync.PartInfo {
	var out []mailsync.PartInfo
	bs.Walk(func(path []int, p imap.BodyStructure) bool {
		sp, ok := p.(*imap.BodyStructureSinglePart)
		if !ok {
			return true
		}
		disp := ""
		filename := ""
		if d := sp.Disposition(); d != nil {
			disp = strings.ToLower(d.Value)
			filename = d.Params["filename"]
		}
		if filename == "" {
			filename = sp.Params["name"]
		}
		// A text/plain or text/html part with no disposition is the body, and
		// the Mirror already holds it. One that is attached is a file.
		if strings.EqualFold(sp.Type, "text") && disp != "attachment" {
			kind := strings.ToLower(sp.Subtype)
			if kind == "plain" || kind == "html" {
				return true
			}
		}
		out = append(out, mailsync.PartInfo{
			Path:        pathString(path),
			MIMEType:    strings.ToLower(sp.Type + "/" + sp.Subtype),
			Filename:    filename,
			Disposition: disp,
			Size:        int64(sp.Size),
			ContentID:   strings.Trim(sp.ID, "<>"),
		})
		return true
	})
	return out
}

// findPart locates a part by the path string the Mirror recorded.
func findPart(bs imap.BodyStructure, path string) (part, bool) {
	var found part
	ok := false
	bs.Walk(func(p []int, node imap.BodyStructure) bool {
		sp, isSingle := node.(*imap.BodyStructureSinglePart)
		if !isSingle || pathString(p) != path {
			return true
		}
		found = part{path: append([]int(nil), p...), encoding: sp.Encoding}
		ok = true
		return false
	})
	return found, ok
}

// pathString renders an IMAP part path the way the protocol writes it.
func pathString(path []int) string {
	parts := make([]string, 0, len(path))
	for _, n := range path {
		parts = append(parts, strconv.Itoa(n))
	}
	return strings.Join(parts, ".")
}

type part struct {
	path     []int
	kind     string
	encoding string
	charset  string
	size     int64 // the encoded size the BODYSTRUCTURE reported
}

// maxBodyBytes caps one text part's fetch. A part past it is almost always an
// image or a log somebody pasted into a text/* part, and mirroring everything
// a sender chooses to call text would hand him a lever on the daemon's memory:
// the html tree, the tracker scan and the markdown render are all proportional
// to what arrives. Five mebibytes is twenty times a real newsletter.
const maxBodyBytes = 5 << 20

// decode turns a raw body section into text. A text part arrives in its
// transfer encoding and its own charset, so storing the bytes as they came off
// the wire puts "w=C3=A4r" in the Mirror where "wär" belongs, and every reader
// of the Mirror would then have to undo it.
func (p part) decode(raw []byte) string {
	var r io.Reader = bytes.NewReader(raw)
	switch strings.ToLower(p.encoding) {
	case "quoted-printable":
		r = quotedprintable.NewReader(r)
	case "base64":
		r = base64.NewDecoder(base64.StdEncoding, r)
	}
	if p.charset != "" {
		if cr, err := charset.Reader(p.charset, r); err == nil {
			r = cr
		}
	}
	b, err := io.ReadAll(r)
	if err != nil && len(b) == 0 {
		// A part we cannot decode is better kept than dropped.
		return string(raw)
	}
	return string(b)
}

// decodeBytes undoes the transfer encoding and nothing else. An attachment is
// bytes, not text: running it through a charset reader would corrupt it.
func (p part) decodeBytes(raw []byte) []byte {
	var r io.Reader = bytes.NewReader(raw)
	switch strings.ToLower(p.encoding) {
	case "quoted-printable":
		r = quotedprintable.NewReader(r)
	case "base64":
		r = base64.NewDecoder(base64.StdEncoding, r)
	default:
		return raw
	}
	b, err := io.ReadAll(r)
	if err != nil && len(b) == 0 {
		return raw
	}
	return b
}

// section is the FETCH item for this part. A message that is not multipart has
// no part path, and BODY[TEXT] is how you ask for its body without its headers.
func (p part) section() *imap.FetchItemBodySection {
	if len(p.path) == 0 {
		return &imap.FetchItemBodySection{Specifier: imap.PartSpecifierText, Peek: true}
	}
	return &imap.FetchItemBodySection{Part: append([]int(nil), p.path...), Peek: true}
}

// shapeOf identifies a message's MIME layout, so messages laid out the same way
// can be fetched together.
func shapeOf(ps []part) string {
	var b strings.Builder
	for _, p := range ps {
		b.WriteString(p.kind)
		b.WriteString(pathKey(p.path))
		b.WriteByte(';')
	}
	return b.String()
}

func pathKey(path []int) string {
	var b strings.Builder
	for _, n := range path {
		fmt.Fprintf(&b, "%d.", n)
	}
	return b.String()
}

// textParts returns the paths of every text/plain and text/html part worth
// mirroring, skipping anything marked as an attachment or too large for
// maxBodyBytes. oversized says a text part was left out for size alone, so a
// message with nothing left to mirror is reported as too big rather than
// shown as an empty body that reads as mirrored.
func textParts(bs imap.BodyStructure) (out []part, oversized bool) {
	bs.Walk(func(path []int, p imap.BodyStructure) bool {
		sp, ok := p.(*imap.BodyStructureSinglePart)
		if !ok {
			return true
		}
		if disp := sp.Disposition(); disp != nil && strings.EqualFold(disp.Value, "attachment") {
			return true
		}
		if !strings.EqualFold(sp.Type, "text") {
			return true
		}
		kind := strings.ToLower(sp.Subtype)
		if kind != "plain" && kind != "html" {
			return true
		}
		if int64(sp.Size) > maxBodyBytes {
			oversized = true
			return true
		}
		out = append(out, part{
			path:     append([]int(nil), path...),
			kind:     kind,
			encoding: sp.Encoding,
			charset:  sp.Params["charset"],
			size:     int64(sp.Size),
		})
		return true
	})
	return out, oversized
}

// AllUIDs implements mailsync.Driver. ESEARCH returns compressed ranges, so
// even a large folder is a small reply, this is the expunge diff's cost.
func (d *Driver) AllUIDs(ctx context.Context, folder string) ([]uint32, error) {
	var out []uint32
	err := d.onWork(folder, func(c *imapclient.Client) error {
		data, err := c.UIDSearch(&imap.SearchCriteria{}, &imap.SearchOptions{ReturnAll: true}).Wait()
		if err != nil {
			return err
		}
		uids := data.AllUIDs()
		out = make([]uint32, 0, len(uids))
		for _, u := range uids {
			out = append(out, uint32(u))
		}
		return nil
	})
	return out, err
}

// StoreFlags implements mailsync.Driver. Adding and removing are two STOREs,
// IMAP has no combined form, and the flags are then read back, because a
// server is not obliged to put the UID in the untagged FETCH a STORE provokes
// and a flag written into the Mirror against the wrong uid is worse than a
// round trip. Flags are idempotent, so this may take the retrying path.
func (d *Driver) StoreFlags(ctx context.Context, folder string, uids []uint32, add, remove []string) ([]mailsync.FlagUpdate, error) {
	if len(uids) == 0 || (len(add) == 0 && len(remove) == 0) {
		return nil, nil
	}
	var out []mailsync.FlagUpdate
	err := d.onWork(folder, func(c *imapclient.Client) error {
		set := uidSet(uids)
		for _, step := range []struct {
			op    imap.StoreFlagsOp
			flags []string
		}{{imap.StoreFlagsAdd, add}, {imap.StoreFlagsDel, remove}} {
			if len(step.flags) == 0 {
				continue
			}
			store := &imap.StoreFlags{Op: step.op, Silent: true, Flags: imapFlags(step.flags)}
			if err := c.Store(set, store, nil).Close(); err != nil {
				return err
			}
		}
		msgs, err := c.Fetch(set, &imap.FetchOptions{UID: true, Flags: true}).Collect()
		if err != nil {
			return err
		}
		out = make([]mailsync.FlagUpdate, 0, len(msgs))
		for _, m := range msgs {
			out = append(out, mailsync.FlagUpdate{UID: uint32(m.UID), Flags: flagStrings(m.Flags)})
		}
		return nil
	})
	return out, err
}

// Move implements mailsync.Driver. UIDPLUS makes the ack say where each message
// landed, so the Mirror never has to guess (ADR-0004); a server that does not
// answer with COPYUID leaves the destination to the next cycle.
//
// This is the one operation that is not retried on a dropped connection. A MOVE
// whose ack was lost has still happened, and doing it again would move whatever
// now holds that uid (ADR-0017).
func (d *Driver) Move(ctx context.Context, folder string, uids []uint32, dest string) (map[uint32]uint32, error) {
	if len(uids) == 0 {
		return nil, nil
	}
	out := map[uint32]uint32{}
	err := d.onWorkOnce(folder, func(c *imapclient.Client) error {
		data, err := c.Move(uidSet(uids), dest).Wait()
		if err != nil {
			return err
		}
		if data == nil {
			return nil
		}
		src, srcOK := numsOf(data.SourceUIDs)
		dst, dstOK := numsOf(data.DestUIDs)
		if !srcOK || !dstOK || len(src) != len(dst) {
			return nil // no UIDPLUS: the destination is the next cycle's problem
		}
		for i := range src {
			out[src[i]] = dst[i]
		}
		return nil
	})
	return out, err
}

// numsOf flattens a UID set the server sent back. A dynamic set (one with a `*`
// in it) has no enumerable members and comes back not-ok.
func numsOf(set imap.NumSet) ([]uint32, bool) {
	us, ok := set.(imap.UIDSet)
	if !ok {
		return nil, false
	}
	nums, ok := us.Nums()
	if !ok {
		return nil, false
	}
	out := make([]uint32, 0, len(nums))
	for _, n := range nums {
		out = append(out, uint32(n))
	}
	return out, true
}

func imapFlags(flags []string) []imap.Flag {
	out := make([]imap.Flag, 0, len(flags))
	for _, f := range flags {
		out = append(out, imap.Flag(f))
	}
	return out
}

// Watch holds IDLE on a folder and reports that something happened. IDLE costs
// one connection per selected folder and NOTIFY is unavailable, so it is spent
// only on the folders where sub-second latency is worth it (ADR-0006).
func (d *Driver) Watch(ctx context.Context, folder string, events chan<- mailsync.Event) error {
	notify := make(chan struct{}, 1)
	nudge := func() {
		select {
		case notify <- struct{}{}:
		default:
		}
	}
	// The watcher's socket is deliberately not capped (capConn): IDLE sits
	// idle for hours by design, and its dead-connection detection is the
	// "ended" channel below.
	c, conn, err := d.connect(&imapclient.Options{
		UnilateralDataHandler: &imapclient.UnilateralDataHandler{
			// Any unsolicited word from the server means "run a cycle". The
			// sequence numbers go-imap reports here would need a seq->uid map
			// to be actionable; a cycle finds the same facts from uids.
			Mailbox: func(*imapclient.UnilateralDataMailbox) { nudge() },
			Expunge: func(uint32) { nudge() },
			Fetch:   func(*imapclient.FetchMessageData) { nudge() },
		},
	})
	if err != nil {
		return err
	}
	// Close the underlying socket on ctx cancellation so Select, Idle, and
	// deferred idle.Close() never deadlock against a silent or half-open server.
	stopWatch := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-stopWatch:
		}
	}()
	defer close(stopWatch)
	defer func() { logoutCapped(c) }()

	if _, err := c.Select(folder, &imap.SelectOptions{CondStore: d.condStore}).Wait(); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("select %s: %w", folder, err)
	}
	idle, err := c.Idle()
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("idle: %w", err)
	}
	defer func() { _ = idle.Close() }()

	// IDLE ends on its own when the connection underneath it dies: a suspend,
	// a NAT timeout, a server restart. Nothing else here would notice. The
	// fetch connections redial when a command fails, but a watcher sends no
	// commands, so without this the goroutine parks on a dead socket forever
	// and the Box silently drops back to the poll. Waiting is the goroutine's
	// alone, a second Wait from the deferred close would race it.
	ended := make(chan error, 1)
	go func() { ended <- idle.Wait() }()

	return watchLoop(ctx, notify, ended, events)
}

// watchLoop turns nudges into Events until ctx is done or IDLE ends. It is
// separate from Watch because everything above it needs a server and this does
// not.
func watchLoop(ctx context.Context, notify <-chan struct{}, ended <-chan error, events chan<- mailsync.Event) error {
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-ended:
			// A clean end is still an end: the caller must redial either way,
			// so there is no case here that returns nil.
			if err == nil {
				err = errors.New("connection closed")
			}
			return fmt.Errorf("idle ended: %w", err)
		case <-notify:
			select {
			case events <- mailsync.Event{Kind: mailsync.EventChanged}:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

func uidSet(uids []uint32) imap.UIDSet {
	var s imap.UIDSet
	for _, u := range uids {
		s.AddNum(imap.UID(u))
	}
	return s
}

// headerField reads one header out of a raw HEADER.FIELDS section, net/mail
// unfolds the continuation lines so a long List-Unsubscribe is read whole. The
// section is cloned first: mail.ReadMessage needs the blank line that ends a
// header block, and appending it to the library's own buffer would write past
// the end of a slice that is not ours.
func headerField(section []byte, name string) string {
	if len(section) == 0 {
		return ""
	}
	raw := append(slices.Clone(section), "\r\n\r\n"...)
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		return ""
	}
	return msg.Header.Get(name)
}

// MessageIDs is messageIDs for the Graph driver, which reads the same headers
// out of JSON rather than a FETCH.
func MessageIDs(value string) []string { return messageIDs(value) }

// messageIDs pulls Message-IDs out of a header value. Real mail puts all sorts
// of things in References, commas, folded lines, bare ids without brackets,
// so this takes what is inside angle brackets and, failing that, whitespace
// separated words that look like an addr-spec.
func messageIDs(value string) []string {
	var out []string
	seen := map[string]bool{}
	add := func(id string) {
		id = strings.TrimSpace(id)
		if id == "" || seen[id] {
			return
		}
		seen[id] = true
		out = append(out, id)
	}
	rest := value
	for {
		open := strings.Index(rest, "<")
		if open < 0 {
			break
		}
		close := strings.Index(rest[open:], ">")
		if close < 0 {
			break
		}
		add(rest[open+1 : open+close])
		rest = rest[open+close+1:]
	}
	if len(out) > 0 {
		return out
	}
	// No brackets at all: fall back to anything that looks like an id.
	for _, f := range strings.Fields(value) {
		f = strings.Trim(f, ",;")
		if strings.Contains(f, "@") && !strings.EqualFold(f, "References:") {
			add(f)
		}
	}
	return out
}

func flagStrings(flags []imap.Flag) []string {
	out := make([]string, 0, len(flags))
	for _, f := range flags {
		out = append(out, string(f))
	}
	return out
}

func addrList(addrs []imap.Address) string {
	parts := make([]string, 0, len(addrs))
	for _, a := range addrs {
		if a.Name != "" {
			parts = append(parts, fmt.Sprintf("%s <%s>", a.Name, a.Addr()))
		} else {
			parts = append(parts, a.Addr())
		}
	}
	return strings.Join(parts, ", ")
}

var _ io.Closer = (*Driver)(nil)
var _ mailsync.Driver = (*Driver)(nil)
