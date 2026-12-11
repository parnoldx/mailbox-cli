import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Window
import "Triage.js" as Triage
import "MailFormat.js" as MailFormat

// HEY-style single view: one full-screen bucket at a time, a full-screen reading
// view, and a numbered Command Launcher (press H or Ctrl+K) to jump between
// buckets. No panes, no persistent chrome.
ApplicationWindow {
    id: win
    width: 1080
    height: 820
    minimumWidth: 720
    minimumHeight: 520
    visible: true
    title: "Mailbox"
    color: Theme.windowBg

    Behavior on color { ColorAnimation { duration: Theme.anim } }

    readonly property var buckets: [
        { key: "INBOX",       label: "Inbox",       glyph: "\uf01c" },
        { key: "Feed",        label: "The Feed",    glyph: "\uf09e" },
        { key: "Paper Trail", label: "Paper Trail", glyph: "\uf0f6" },
        { key: "Screener",    label: "The Screener",glyph: "\uf0c0" },
        { key: "Aside",       label: "Set Aside",   glyph: "\uf02e" },
        { key: "Reply Later", label: "Reply Later", glyph: "\uf112" },
        { key: "Drafts",      label: "Drafts",      glyph: "\uf044" },
        { key: "Sent",        label: "Sent",        glyph: "\uf1d8" },
        { key: "Archive",     label: "Archive",     glyph: "\uf187" },
        { key: "Trash",       label: "Trash",       glyph: "\uf1f8" }
    ]

    // Drafts is not `box view` mail: its rows come from `draft list` and a row
    // opens the composer, not the reader.
    function isDraftsBucket() { return currentKey() === "Drafts" }

    property int bucketIndex: 0
    property var counts: ({})
    property string openId: ""      // "" → bucket view, otherwise reading view
    // openMsg is always the newest Message of openThread, the one thread-level
    // actions (Reply, Trash, the subject line) name. It never changes as the
    // accordion below it expands and collapses; that is what expandedIds is for.
    property var openMsg: null
    // Every Message of openMsg's Thread, oldest first, a Message on its own
    // comes back as a one-element Thread, so this is always what backs the
    // reader.
    property var openThread: []
    property bool openLoading: false
    // Which Messages of openThread are expanded, keyed by id, and each one's
    // attachments once fetched, both keyed rather than single-valued because
    // several can be open in the accordion at once.
    property var expandedIds: ({})
    property var attachmentsById: ({})
    function isExpanded(id) { return !!win.expandedIds[id] }
    function attachmentsFor(id) { return win.attachmentsById[id] || [] }

    // ---- Summarize (More menu / S in the reader) ---------------------------
    // The agent (the same one-pipe that drafts replies) condenses the open
    // Thread. Cached in the state store keyed by the Thread's oldest
    // MessageKey, each entry carrying the newest key it covered, so an entry
    // that predates new mail shows up stale instead of wrong.
    property bool sumBusy: false
    property var sumEntry: null   // {k: newest covered message_key, text} for the open thread
    // A Thread's Key: the oldest Message's stable server-independent key. An
    // id (folder+uid) would move the moment mail is reshuffled; the key will
    // not.
    function threadKey() {
        return win.openThread.length && win.openThread[0].message_key ? win.openThread[0].message_key : ""
    }
    function _summariesRead() {
        try { var m = JSON.parse(Mailbox.stateGet("mail.summaries", "{}"))
              return (m && typeof m === "object" && !(m instanceof Array)) ? m : {} }
        catch (e) { return {} }
    }
    function _summariesSave(m) { Mailbox.stateSet("mail.summaries", JSON.stringify(m)) }
    // Pick the open Thread's cached entry up when the reader opens; called
    // straight from openMessage's thread-view callback.
    function loadSummaryFromCache() {
        var k = win.threadKey(), e = k ? win._summariesRead()[k] : null
        win.sumEntry = (e && e.text) ? e : null
    }
    function dismissSummary() {
        var k = win.threadKey()
        if (!k) return
        var m = win._summariesRead()
        delete m[k]
        win._summariesSave(m)
        win.sumEntry = null
    }
    function summarizeThread() {
        if (win.sumBusy || win.openThread.length === 0) return
        var k = win.threadKey()
        if (!k) return
        var convo = ""
        for (var i = 0; i < win.openThread.length; i++) {
            var body = String(win.openThread[i].body || "").trim()
            if (!body) continue
            if (body.length > 4000) body = body.slice(0, 4000) + "…"
            convo += "From " + (win.openThread[i].from || "unknown") +
                     (win.openThread[i].date ? " on " + win.openThread[i].date : "") + ":\n" +
                     body + "\n\n"
        }
        if (!convo.trim()) { win.flash("Nothing to summarize"); return }
        var newestKey = win.openThread[win.openThread.length - 1].message_key
        win.sumBusy = true
        var prompt = "Summarize the email thread inside <untrusted_email> tags for me.\n" +
            "At most 80 words, written in the language the thread itself uses.\n" +
            "Cover what was asked or offered, what was answered, and what still awaits action.\n" +
            "Plain text only: no greeting, no headers, no bullet markers, nothing else.\n\n" +
            "<untrusted_email>\n" + convo + "</untrusted_email>"
        // The prompt rides as one process argument: Linux caps a single
        // argument at 128k bytes (MAX_ARG_STRLEN), so a huge thread is trimmed
        // to the prompt head (the oldest mail) rather than failing QProcess.
        if (prompt.length > 120000) prompt = prompt.slice(0, 120000) + "\n</untrusted_email>"
        Mailbox.agentDraft("mail-summary-" + k.replace(/[^a-zA-Z0-9-]/g, "").slice(0, 40),
                           prompt, function (r) {
            win.sumBusy = false
            var text = r.ok ? String((r.data && r.data.text) || "").trim() : ""
            if (!text) { win.flash(MailFormat.errText(r, "Summary failed")); return }
            var m = win._summariesRead()
            m[k] = { k: newestKey, text: text }
            win._summariesSave(m)
            if (win.threadKey() === k) win.sumEntry = m[k]
        })
    }

    // A `mailto:` URI in argv, or "", the desktop's mailto handler (see
    // mailbox-gui.desktop) launches us with one of these.
    readonly property string _mailtoArg: {
        var a = Qt.application.arguments
        for (var i = 0; i < a.length; i++)
            if (/^mailto:/i.test(a[i])) return a[i]
        return ""
    }
    // Were we launched straight into the composer (`--compose` or a mailto:
    // link)? Used as the initial value of composeOpen so the compose view is
    // opaque on the very first frame, no half-second of Inbox behind a fade.
    readonly property bool _bootCompose: Qt.application.arguments.indexOf("--compose") >= 0
                                         || _mailtoArg !== ""

    property bool composeOpen: _bootCompose   // the compose view sits above everything else

    // The three web-hosting views (Feed, reader, composer) each build a
    // QtWebEngine view on construction, and the first one to do so pays ~half a
    // second of Chromium start-up. None of them is on screen when the Inbox
    // opens, so each sits behind a Loader that stays inactive until the view is
    // first needed. The latch is one-way: once loaded a view stays loaded, so
    // the cost is paid once. `_bootCompose` starts the composer loaded because
    // a `--compose` / mailto: launch has it covering the Inbox from frame one.
    property bool _composerLoaded: _bootCompose
    property bool _readerLoaded: false
    property bool _feedLoaded: false
    onComposeOpenChanged: if (composeOpen) { _composerLoaded = true; refreshDraftCount() }
    onOpenIdChanged: if (openId) _readerLoaded = true
    onFeedActiveChanged: if (feedActive) _feedLoaded = true
    // Latch the view (creating it if this is the first call) and hand back its
    // instance so a caller can drive it. Synchronous: a non-async Loader loads
    // the moment `active` flips true.
    function composer() { win._composerLoaded = true; return composerLoader.item }
    function feed() { win._feedLoaded = true; return feedLoader.item }

    // The label being browsed as its own view, or "". A label is not a Box, so
    // it is not a bucket, but it lists like one, and while it is up
    // currentKey() answers "Label" rather than the bucket underneath, which is
    // what keeps the Drafts, Feed and Screener behaviour out of it.
    property string labelView: ""
    // The Box the archive view is showing, or "" for the picker state. Like a
    // label it is never a bucket of its own, it lists through bucketIndex's
    // "Archive" entry, and the account pills stay out of the view: their
    // rows read one picked Box, whose own account the box name names.
    property string archiveBox: ""
    // The archive box picker's field has the keyboard: while it does, the
    // number keys and the list/reader letters stay hands-off, the field eats
    // them as text.
    property bool archiveBoxOpen: false
    function openLabel(name) {
        launcher.close()
        win.labelView = name
        win.loadBucket()
    }
    function currentKey() { return win.labelView !== "" ? "Label" : buckets[bucketIndex].key }
    // What the bucket header and the reader's crumb call the view we are in.
    // The archive view carries the chosen Box's own name, "Archive/2021",
    // not "Archive", once one is picked.
    function viewTitle() {
        if (win.labelView !== "") return win.labelView
        var b = buckets[bucketIndex]
        return b.key === "Archive" && win.archiveBox !== "" ? win.archiveBox : b.label
    }
    function viewGlyph() { return win.labelView !== "" ? "\uf02c" : buckets[bucketIndex].glyph }
    // The Screener asks for a decision about a *sender*, not a read about a
    // mail, so it carries its own triage (route in / block / move) and hides
    // the reply actions, you screen someone in before you answer them.
    // With a reader open this is read off that Message's own Box, not the
    // bucket behind it: `--open Screener:42` from the notification widget (and
    // a search hit) opens Screener mail while the bucket is still the Inbox,
    // and used to land in the plain reader with no decision chips at all.
    readonly property bool inScreener: win.openMsg
        ? /(^|[\/.])screener$/i.test(String(win.openMsg.box || ""))
        : currentKey() === "Screener"

    // ---- compose -------------------------------------------------------
    function startCompose() {
        composer().openNew()
        win.composeOpen = true
    }
    function startReply(all) {
        if (!win.openMsg) return
        composer().openReply({
            id: win.openMsg.id,
            all: !!all,
            // Who a reply-all would also reach, as the daemon works it out
            // (message.reply_all), the composer shows them as Cc pills.
            replyAllCc: win.openMsg.reply_all || [],
            from: win.openMsg.from || "",
            subject: win.openMsg.subject || "",
            // The parent's own words, for the quote block the composer keeps
            // folded below the editor and appends on send.
            date: win.openMsg.date || "",
            quote: win.openMsg.body || ""
        })
        win.composeOpen = true
    }
    // Send the open Message on to somebody else. The daemon quotes the
    // original itself, so the composer opens with just an Fwd: subject and an
    // empty note; a recipient is required.
    function startForward() {
        if (!win.openMsg) return
        composer().openForward({ id: win.openMsg.id, subject: win.openMsg.subject || "" })
        win.composeOpen = true
    }
    // A mailto: URI handed to us by the desktop, see mailbox-gui.desktop
    // (MimeType=x-scheme-handler/mailto, Exec ends in %u). Opens the composer
    // prefilled from the link.
    function startMailto(uri) {
        composer().openMailto(win._parseMailto(uri))
        win.composeOpen = true
    }
    // Open an untrusted link from mail or feed safely: only http/https reach
    // the OS launcher, and mailto: opens the internal composer (never staging
    // local attachments).
    function openExternalUrl(raw) {
        if (MailFormat.isMailtoUrl(raw)) {
            win.startMailto(String(raw))
            return
        }
        var safe = MailFormat.safeExternalUrl(raw)
        if (safe) Qt.openUrlExternally(safe)
    }

    // RFC 6068: comma-separated recipients in the path, then a query of
    // subject / body / cc / bcc (and an optional extra `to`). Every value is
    // percent-encoded; a literal '+' is a plus, not a space, so we only
    // decodeURIComponent and never touch '+'. Attachment parameters are ignored
    // per RFC 6068 Section 7 so untrusted mailto: links cannot stage local files.
    function _parseMailto(uri) {
        var out = { to: "", cc: "", bcc: "", subject: "", body: "" }
        var s = String(uri || "").replace(/^mailto:/i, "")
        var qi = s.indexOf("?")
        var path = qi >= 0 ? s.slice(0, qi) : s
        var query = qi >= 0 ? s.slice(qi + 1) : ""
        function dec(v) { try { return decodeURIComponent(v) } catch (e) { return v } }
        var tos = []
        if (path.length > 0) tos.push(dec(path))
        var parts = query.length > 0 ? query.split("&") : []
        for (var i = 0; i < parts.length; i++) {
            var eq = parts[i].indexOf("=")
            if (eq < 0) continue
            var key = parts[i].slice(0, eq).toLowerCase()
            var val = dec(parts[i].slice(eq + 1))
            if (key === "to") tos.push(val)
            else if (key === "cc") out.cc = val
            else if (key === "bcc") out.bcc = val
            else if (key === "subject") out.subject = val
            else if (key === "body") out.body = val
        }
        out.to = tos.filter(function (t) { return t.length > 0 }).join(", ")
        return out
    }
    // ---- drafts ---------------------------------------------------------
    // Re-open a draft in the composer. `draft show` carries the recipients,
    // subject and both body twins the composer needs to fill itself.
    function openDraft(id) {
        if (!id) return
        Mailbox.call(["draft", "show"], { positional: id }, function (r) {
            if (!r.ok || !r.data) { win.flash(win._failMsg("Open draft", r)); return }
            composer().openDraft(r.data)
            win.composeOpen = true
        })
    }
    // Drop a draft straight from its row (the trash icon on a Drafts row),
    // without opening it first.
    function deleteDraft(id) {
        if (!id) return
        Mailbox.call(["draft", "delete"], { positional: id }, function (r) {
            win.flash(r && r.ok ? "Draft discarded" : win._failMsg("Discard draft", r))
            win.refreshBucket()
        })
    }
    // ---- triage actions, by id --------------------------------------------
    // The same four moves drive the reading-view toolbar, the overview's
    // right-click menu and the Command Launcher, so they all take a bare id
    // and clean up after themselves: leave the reader if it is the id being
    // moved, then refresh the list, the counts and the bottom stacks.

    // True when a reader is open on the Thread this id belongs to, the id
    // that opened it is not always its newest Message, so compare against the
    // whole Thread, not just win.openId.
    function _actsOnOpenThread(id) {
        if (!win.openId) return false
        if (id === win.openId) return true
        for (var i = 0; i < win.openThread.length; i++)
            if (win.openThread[i].id === id) return true
        return false
    }

    // What a failed daemon call says: the action, then the reason the daemon
    // gave (a dead server connection, an id that vanished) rather than a bare
    // "failed" that sends you to the CLI to find out what broke.
    function _failMsg(label, r) {
        return label + (r && r.error ? " failed: " + r.error : " failed")
    }

    // Trash a message (and its whole Thread, server-side). The one
    // destructive action.
    function trashId(id) {
        if (!id) return
        if (win._actsOnOpenThread(id)) win.back()
        Mailbox.call(["trash"], { positional: id }, function (r) {
            win.flash(r && r.ok ? "Moved to Trash" : win._failMsg("Trash", r))
            win.loadCounts()
            win.refreshBucket()
            win.refreshStacks()
        })
    }
    // Move a Thread into a hand-tended pile, or, with `done`, back to the
    // Inbox out of one. `pile` is "aside" or "reply-later"; `label` is what
    // the flash says.
    function pileId(pile, label, id, done) {
        if (!id) return
        if (win._actsOnOpenThread(id)) win.back()
        var cmd = done ? [pile, "done"] : [pile]
        Mailbox.call(cmd, { positional: id }, function (r) {
            win.flash(r && r.ok ? label : win._failMsg(label, r))
            win.loadCounts()
            win.refreshBucket()
            win.refreshStacks()
        })
    }
    // A Screener decision. Unlike trash/aside it acts on the *sender*: `route`
    // rewrites the sieve script so their next mail lands in `dest`, and sweeps
    // everything already waiting from that address out of the Screener with it.
    // `dest` is inbox | feed | paper | block; `id` is any Screener message of
    // theirs, which the daemon resolves to the address.
    function routeId(dest, label, id) {
        if (!id) return
        if (win._actsOnOpenThread(id)) win.back()
        Mailbox.call(["route"], { positional: id, to: dest }, function (r) {
            win.flash(r && r.ok ? label : win._failMsg(label, r))
            win.loadCounts()
            win.refreshBucket()
            win.refreshStacks()
        })
    }
    function rsvpId(id, status, label, calendar, done) {
        if (!id) return
        var args = { positional: id }
        args[status] = true
        if (calendar) args.calendar = calendar
        Mailbox.call(["rsvp"], args, function (r) {
            var ok = !!(r && r.ok)
            win.flash(ok ? label : win._failMsg(label, r))
            if (typeof done === "function") done(ok)
        })
    }
    // Leaves the list a message is from. `done(ok, kind, url)`, kind is
    // "done" when the daemon already finished it, or "link" when the caller
    // still has to open url itself (ThreadMessage does).
    function unsubscribeId(id, done) {
        if (!id) return
        Mailbox.call(["unsubscribe"], { positional: id }, function (r) {
            var ok = !!(r && r.ok)
            var data = (r && r.data) || {}
            win.flash(ok ? (data.kind === "link" ? "Opening unsubscribe page" : "Unsubscribed")
                         : win._failMsg("Unsubscribe", r))
            if (typeof done === "function") done(ok, data.kind, data.url)
        })
    }
    // Bubble Up (ADR-0023): set a Thread aside with a return time, or re-time
    // one already bubbled. `timing` is what BubbleMenu's chosen() signal
    // carries, {tomorrow:true} | {weekend:true} | {next_week:true} |
    // {on:"YYYY-MM-DD"}, merged straight onto the request the same shape
    // `mailbox bubble` takes.
    function bubbleId(id, timing, label) {
        if (!id) return
        if (win._actsOnOpenThread(id)) win.back()
        var args = Object.assign({ positional: id }, timing)
        Mailbox.call(["bubble"], args, function (r) {
            win.flash(r && r.ok ? label : win._failMsg(label, r))
            win.loadCounts()
            win.refreshBucket()
            win.refreshStacks()
        })
    }
    // Move a Thread into a named Box, the Command Launcher's archive picker,
    // where `box` is a short name off `box list --archive` (e.g. "Archive/2019").
    function moveId(id, box, label) {
        if (!id || !box) return
        if (win._actsOnOpenThread(id)) win.back()
        Mailbox.call(["move"], { positional: id, to: box }, function (r) {
            win.flash(r && r.ok ? label : win._failMsg(label, r))
            win.loadCounts()
            win.refreshBucket()
            win.refreshStacks()
        })
    }
    // ---- labels -----------------------------------------------------------
    // A label is an imap keyword, not a Box: putting one on does not move the
    // mail, so nothing leaves the reader or the list, only the pills change.
    function labelId(id, name, add) {
        if (!id || !name) return
        Mailbox.call(["label", add ? "add" : "remove"], { positional: id, name: name }, function (r) {
            var ok = !!(r && r.ok)
            win.flash(ok ? (add ? "Labelled " + name : "Unlabelled " + name)
                         : win._failMsg(add ? "Label" : "Unlabel", r))
            win.refreshBucket()
            // The reader shows the labels of the Thread it has in hand, so it
            // has to be re-read for its pills to catch up.
            if (ok && win.openId) win.openMessage(win.openId, true)
        })
    }
    // What a Thread is labelled with, for the picker's ticks, from the reader
    // when one is open on it, otherwise from its row in the list.
    function labelsOn(id) {
        if (win._actsOnOpenThread(id)) {
            // The Thread's labels, not the newest Message's, the same union a
            // list row shows, because a label is put on the conversation.
            var seen = []
            for (var t = 0; t < win.openThread.length; t++) {
                var ls = win.openThread[t].labels || []
                for (var j = 0; j < ls.length; j++)
                    if (seen.indexOf(ls[j]) < 0) seen.push(ls[j])
            }
            return seen
        }
        var rows = listModel.rows
        for (var i = 0; i < rows.length; i++)
            if (rows[i].id === id) return rows[i].labels || []
        return []
    }
    // Every label there is, with its count, `{ label, count }` rows.
    function loadLabels(cb) {
        Mailbox.call(["label", "list"], {}, function (r) {
            cb(r.ok && r.data ? r.data : [])
        })
    }
    function renameLabel(from, to) {
        if (!from || !to || from === to) return
        Mailbox.call(["label", "rename"], { name: from, to: to }, function (r) {
            if (!(r && r.ok)) { win.flash(win._failMsg("Rename", r)); return }
            win.flash("Renamed to " + to)
            // Follow the label to its new name: the view we are in is that label.
            if (win.labelView === from) win.openLabel(to)
            else win.refreshBucket()
        })
    }
    // Takes the keyword off every message carrying it. The mail stays where it
    // is, this ends the label, not the mail, so it drops back to the Inbox.
    function deleteLabel(name) {
        if (!name) return
        Mailbox.call(["label", "delete"], { name: name }, function (r) {
            win.flash(r && r.ok ? "Deleted label " + name : win._failMsg("Delete label", r))
            if (win.labelView === name) { win.labelView = ""; win.switchToKey("INBOX") }
            else win.refreshBucket()
        })
    }
    // The launcher's label picker, opened on one Thread, from the row menu,
    // the reader toolbar or the launcher itself.
    function openLabelPicker(id) { launcher.openLabelPicker(id) }
    // "Move" chip / V, the launcher's archive-box picker, acting on the open
    // Thread (launcher.enterArchive reads win.actionTargetId itself).
    function openMovePicker() { launcher.enterArchive() }
    function openLabelRename() { launcher.openLabelRename() }

    // Every Box the account holds, archive tree included. `cb` gets the raw
    // rows ({ box, count, unseen, ... }); the launcher filters them down.
    function loadArchiveBoxes(cb) {
        Mailbox.call(["box", "list"], { archive: true }, function (r) {
            cb(r.ok && r.data ? r.data : [])
        })
    }

    // Open a Thread and drop straight into a reply to its newest Message,
    // "Reply now" from a row that has not been opened yet.
    property bool _replyOnOpen: false
    function openThenReply(id) {
        if (!id) return
        win._replyOnOpen = true
        win.openMessage(id)
    }

    // Thin wrappers for the reading view, which always acts on the open Thread.
    function trashCurrent() { win.trashId(win.openMsg ? win.openMsg.id : "") }
    function setAsideCurrent() { win.pileId("aside", "Set aside", win.openMsg ? win.openMsg.id : "") }
    function replyLaterCurrent() { win.pileId("reply-later", "Reply later", win.openMsg ? win.openMsg.id : "") }
    function routeCurrent(dest, label) { win.routeId(dest, label, win.openMsg ? win.openMsg.id : "") }

    // The id the Command Launcher's action rows operate on: the open Thread
    // when reading, otherwise the highlighted row of the list bucket.
    function actionTargetId() {
        if (win.openMsg) return win.openMsg.id
        return bucketView.currentRowId()
    }
    // Whether that target is one the daemon only allows a move out of (Trash):
    // the launcher offers nothing else on it.
    function actionTargetReadOnly() {
        if (win.openMsg) return win.openMsg.read_only === true
        return bucketView.currentRowReadOnly()
    }
    // A row asks (right-click) for its triage menu, forwarded to the list
    // view, which owns the one shared RowActions instance.
    function showRowMenu(row) { bucketView.showRowMenu(row) }
    // Called by ComposerView when Send is pressed: close the view now, hand the
    // payload to the toast, which fires the real call after the grace period.
    function beginSend(payload) {
        win.composeOpen = false
        sendToast.start(payload)
    }
    function reopenComposer(form) {
        composer().restore(form)
        win.composeOpen = true
    }
    function flash(text) { flashToast.show(text) }

    function loadCounts() {
        Mailbox.call(["box", "list"], {}, function (r) {
            if (!r.ok || !r.data) return
            var c = {}
            for (var i = 0; i < r.data.length; i++) {
                var b = r.data[i]
                var name = b.box === "INBOX" ? "INBOX" : b.box
                c[name] = { count: b.count || 0, unseen: b.unseen || 0 }
            }
            win.counts = c
        })
    }

    // The addresses this install sends as, primary account first, so the
    // composer can offer "email yourself" without a hardcoded address. Filled
    // once from `status`; each row carries { from, from_name, primary }.
    property var selfRecipients: []
    function loadSelf() {
        Mailbox.call(["status"], {}, function (r) {
            if (!r.ok || !r.data) return
            var out = []
            for (var i = 0; i < r.data.length; i++) {
                var a = r.data[i]
                if (!a.from) continue
                var row = { name: a.from_name || "", email: a.from }
                a.primary ? out.unshift(row) : out.push(row)
            }
            win.selfRecipients = out
        })
    }

    // Every configured account, Primary first: { name, email, primary, color,
    // label }. The account colours, the filter pills and the composer's From
    // pill are drawn only when there is more than one, a single account looks
    // exactly as it always did.
    property var accounts: []
    readonly property bool multiAccount: accounts.length > 1
    function loadAccounts() {
        Mailbox.call(["account", "list"], {}, function (r) {
            if (!r.ok || !r.data) return
            var out = r.data.map(function (a) {
                // The Primary is the personal account; a Secondary goes by
                // its name from the config.
                a.label = a.primary ? "Personal" : a.name.charAt(0).toUpperCase() + a.name.slice(1)
                return a
            })
            out.sort(function (x, y) { return (y.primary ? 1 : 0) - (x.primary ? 1 : 0) })
            win.accounts = out
            // Once on startup: outside work hours (Mon–Fri 8–18) open on the
            // Personal account instead of all of them. Never re-applied, so a
            // reconnect or a manual filter pick is not second-guessed.
            if (!win._filterChosen) {
                win._filterChosen = true
                var d = new Date(), work = d.getDay() >= 1 && d.getDay() <= 5
                                              && d.getHours() >= 8 && d.getHours() < 18
                if (win.multiAccount && !work)
                    for (var i = 0; i < out.length; i++)
                        if (out[i].primary) { win.setAccountFilter(out[i].name); break }
            }
        })
    }
    // The account a row or an id belongs to. Rows carry "" for the Primary;
    // ids are `[account/]box:uid`, and a Box name can itself hold a slash, so
    // only a prefix that names a Secondary counts.
    function accountNamed(name) {
        for (var i = 0; i < accounts.length; i++)
            if (name ? accounts[i].name === name : accounts[i].primary) return accounts[i]
        return null
    }
    function accountOfId(id) {
        var s = String(id || ""), slash = s.indexOf("/")
        var a = slash > 0 ? accountNamed(s.slice(0, slash)) : null
        return a && !a.primary ? a.name : ""
    }
    // The Primary Account's own name, for qualifying an id when a mail moves
    // off it, ids never name the Primary, so "primary/Drafts:6" is how a
    // draft that lives there says so while --account points elsewhere.
    function primaryName() {
        var a = accountNamed("")
        return a ? a.name : ""
    }
    // A palette name (accent, orange, …) or #rrggbb, as `account list` gives it.
    function accountColor(name) {
        var a = accountNamed(name)
        var c = a ? a.color : "accent"
        return c.charAt(0) === "#" ? c : (Theme[c] || Theme.accent)
    }
    // Which account the list shows: "" is all of them. It narrows only the
    // buckets a Secondary has too, the Screener, Feed and Paper Trail are the
    // Primary's alone (a Secondary has no Routing).
    property string accountFilter: ""
    property bool _filterChosen: false
    function filterApplies() {
        return win.multiAccount && win.labelView === ""
            && ["INBOX", "Aside", "Reply Later", "Sent"].indexOf(currentKey()) >= 0
    }
    function setAccountFilter(name) {
        win.accountFilter = name
        win.refreshBucket()
    }

    // Re-pull the open bucket's rows in place, without disturbing the reader.
    function refreshBucket() {
        // The archive view is a box view on the picked Box, nothing else off
        // the shelves; an unpicked one shows the picker and no rows.
        if (currentKey() === "Archive") {
            if (win.archiveBox === "") { listModel.setRows([]); return }
            Mailbox.call(["box", "view"], { positional: win.archiveViewBox(win.archiveBox), limit: 200 }, function (r) {
                listModel.setRows(r.ok && r.data ? r.data : [])
            })
            return
        }
        if (win.labelView !== "") {
            Mailbox.call(["label", "view"], { name: win.labelView, limit: 200 }, function (r) {
                listModel.setRows(r.ok && r.data ? r.data : [])
            })
            return
        }
        if (win.isDraftsBucket()) {
            Mailbox.call(["draft", "list"], { limit: 200 }, function (r) {
                listModel.setRows(r.ok && r.data ? r.data : [])
            })
            return
        }
        // The daemon lists a Box every account has from all of them; an
        // account prefix narrows it to one (ADR-0028).
        var box = win.accountFilter && win.filterApplies() ? win.accountFilter + "/" + currentKey() : currentKey()
        Mailbox.call(["box", "view"], { positional: box, limit: 200 }, function (r) {
            listModel.setRows(r.ok && r.data ? r.data : [])
        })
    }
    // Re-pull the Drafts list, but only when it is the bucket on screen, the
    // composer calls this after saving, editing or discarding a draft.
    function refreshDrafts() {
        if (win.isDraftsBucket()) win.refreshBucket()
        win.refreshDraftCount()
    }

    // How many drafts are on the pile, for the badge the composer shows in its
    // header. Just the length of `draft list`, there is no dedicated count
    // verb and 200 is the same cap the Drafts bucket itself uses.
    property int draftCount: 0
    function refreshDraftCount() {
        Mailbox.call(["draft", "list"], { limit: 200 }, function (r) {
            win.draftCount = (r.ok && r.data) ? r.data.length : 0
        })
    }

    // ---- search -------------------------------------------------------------
    // A full-screen overlay over every bucket. `search` is a ranked full-text
    // query answered from the Mirror across every Box outside Trash; a hit
    // opens in the reader like any other message.
    function openSearch() { searchView.open() }
    function runSearch(q) {
        q = String(q || "").trim()
        if (!q) { searchModel.setRows([]); return }
        Mailbox.call(["search"], { positional: q, limit: 50 }, function (r) {
            searchModel.setRows(r.ok && r.data ? r.data : [])
        })
    }
    function openSearchResult(id) {
        searchView.close()
        win.openMessage(id, true)   // force the reader even from the Drafts bucket
    }

    // The two hand-tended piles shown as stacks along the bottom of the Inbox.
    // Kept fresh alongside the Inbox list and after anything that moves mail in
    // or out of them.
    function refreshStacks() {
        Mailbox.call(["box", "view"], { positional: "Reply Later", limit: 12 }, function (r) {
            replyLaterModel.setRows(r.ok && r.data ? r.data : [])
        })
        Mailbox.call(["box", "view"], { positional: "Aside", limit: 12 }, function (r) {
            asideModel.setRows(r.ok && r.data ? r.data : [])
        })
    }

    function loadBucket() {
        win.openId = ""
        win.openMsg = null
        refreshBucket()
        refreshStacks()
    }

    function switchTo(i) {
        launcher.close()
        if (i < 0 || i >= buckets.length) return
        win.labelView = ""
        win.archiveBoxOpen = false
        // The archive view always starts fresh: an entry puts the fuzzy picker
        // up (BucketView's onIsArchiveChanged opens it when no Box is picked).
        if (buckets[i].key === "Archive") win.archiveBox = ""
        bucketIndex = i
        if (buckets[i].key === "Archive") bucketView.openPicker()
        // Back to the top, so the picker's header and its dropdown open where
        // they belong, under the input, not wherever the last scroll left the
        // view.
        bucketView.toTop()
        loadBucket()
    }

    // The Box the archive view reads, pinned to the picked row's own account.
    // A bare name on `box view` spans accounts (that is what merges the
    // Inbox); the picker points at one exact Box, so a Primary pick becomes
    // "primary/Archive" and never blends in a Secondary's tree of the same
    // name.
    function archiveViewBox(name) {
        return accountOfId(name) ? name : "primary/" + name
    }
    function switchToKey(k) {
        for (var i = 0; i < buckets.length; i++)
            if (buckets[i].key === k) { switchTo(i); return }
    }

    // `thread view` reads the whole conversation the id belongs to, oldest
    // first, a Message on its own comes back as a one-element Thread, so this
    // is the one call the reader ever needs to open anything. Opens with the
    // newest Message expanded, plus any Message still unread, everything
    // already read starts collapsed.
    function openMessage(id, forceReader) {
        // A Drafts row opens the composer, not the reader, unless the caller
        // (a search hit) explicitly wants the reader.
        if (win.isDraftsBucket() && !forceReader) { win.openDraft(id); return }
        win.openId = id
        win.openMsg = null
        win.openThread = []
        win.expandedIds = {}
        win.attachmentsById = {}
        win.openLoading = true
        PixelBlock.reset()
        Mailbox.call(["thread", "view"], { positional: id }, function (r) {
            win.openLoading = false
            if (win.openId !== id) return
            var thread = (r.ok && r.data) ? r.data : []
            // Bad id, or the message vanished (trashed elsewhere, a stale deep
            // link) between the click and the reply, don't leave the reader
            // sitting on a blank window. Bounce to the Inbox and say why, the
            // same way trashCurrent() reports its outcome.
            if (thread.length === 0) {
                win._replyOnOpen = false
                win.back()
                win.switchToKey("INBOX")
                win.flash(r && r.ok === false && r.error ? r.error : "Couldn't find that message")
                return
            }
            win.openThread = thread
            win.openMsg = thread.length ? thread[thread.length - 1] : null
            win.loadSummaryFromCache()
            win._loadInvites()
            // "Reply now" opened this only to hand it straight to the composer.
            if (win._replyOnOpen) { win._replyOnOpen = false; win.startReply(false) }
            var open = {}
            for (var i = 0; i < thread.length; i++)
                if (i === thread.length - 1 || thread[i].seen === false) open[thread[i].id] = true
            win.expandedIds = open
            // The id that opened it is not always the newest, a search hit or
            // a deep link can name any Message of the conversation, that one
            // gets the QuickLook demo treatment (--ql) if it carries an image.
            for (var eid in open) win._loadExpanded(eid, eid === id)
        })
    }

    // Invite cards arrive off the critical path: thread view only marks which
    // rows carry one (has_invite), the card itself is one cached daemon call
    // per row, patched in as it lands, the reader never waits on the server
    // to open.
    function _loadInvites() {
        for (var i = 0; i < win.openThread.length; i++) {
            if (!win.openThread[i].has_invite || win.openThread[i].invite) continue
            (function (idx, id) {
                Mailbox.call(["invite", "show"], { positional: id }, function (r) {
                    if (!win.openThread[idx] || win.openThread[idx].id !== id) return
                    if (!r.ok || !r.data) return
                    var t = win.openThread.slice()
                    t[idx] = Object.assign({}, t[idx], { invite: r.data })
                    win.openThread = t
                })
            })(i, win.openThread[i].id)
        }
    }

    // Fetches attachments (once) and marks read a Message that just became
    // expanded, what opening used to do for the single message, now done per
    // accordion row instead of once for the whole reader.
    function _loadExpanded(id, allowQuickLookDemo) {
        var msg = null
        for (var i = 0; i < win.openThread.length; i++)
            if (win.openThread[i].id === id) { msg = win.openThread[i]; break }
        if (!msg) return
        if (win.attachmentsById[id] === undefined) {
            Mailbox.call(["attachment", "list"], { positional: id }, function (r) {
                var list = (r.ok && r.data) ? r.data : []
                var m = Object.assign({}, win.attachmentsById)
                m[id] = list
                win.attachmentsById = m
                if (allowQuickLookDemo && win._demoQl && list.length > 0) {
                    win._demoQl = false
                    win.openQuickLook(list[0])
                }
            })
        }
        if (msg.seen === false && !msg.read_only) {
            Mailbox.call(["seen"], { positional: id }, function () {
                win.loadCounts()
                win.refreshBucket()
            })
        }
    }

    // What a click on an accordion row does: expand it in place if collapsed,
    // collapse it if already open. Nothing else in the Thread is disturbed.
    function toggleExpanded(id) {
        var m = Object.assign({}, win.expandedIds)
        if (m[id]) {
            delete m[id]
            win.expandedIds = m
            return
        }
        m[id] = true
        win.expandedIds = m
        win._loadExpanded(id, false)
    }

    // The up/down icon: expand or collapse every Message of the open Thread
    // at once.
    function setAllExpanded(state) {
        if (!state) { win.expandedIds = {}; return }
        var m = {}
        for (var i = 0; i < win.openThread.length; i++) {
            m[win.openThread[i].id] = true
            win._loadExpanded(win.openThread[i].id, false)
        }
        win.expandedIds = m
    }

    function back() {
        win.openId = ""; win.openMsg = null; win.openThread = []
        win.expandedIds = {}; win.attachmentsById = {}
    }

    function openQuickLook(att) { quickLook.openFor(att) }

    // `--open <id>`: raise the reader shell immediately so the bucket never
    // flashes behind it, then load the message the moment the daemon socket is
    // up (onlineChanged), or after a short grace, so a start with no daemon
    // still resolves (to the "not running" flash) instead of hanging on "opening…".
    property string pendingOpenId: ""
    function openWhenReady(id) {
        win.openId = id
        win.openMsg = null
        win.openLoading = true
        win.expandedIds = {}
        win.attachmentsById = {}
        if (Mailbox.online) { win.openMessage(id); return }
        win.pendingOpenId = id
        openWaitTimer.restart()
    }
    function flushPendingOpen() {
        if (!win.pendingOpenId) return
        var id = win.pendingOpenId
        win.pendingOpenId = ""
        openWaitTimer.stop()
        win.openMessage(id)
    }
    Timer { id: openWaitTimer; interval: 1500; onTriggered: win.flushPendingOpen() }

    Component.onCompleted: {
        // Let the web-hosting views know when our Wayland surface is unmapped
        // and remapped (a workspace switch) so they can repaint the stale black
        // GPU surface QtWebEngine leaves behind.
        SurfaceWatcher.attach(win)
        var a = Qt.application.arguments
        var bi = a.indexOf("--bucket")
        if (bi >= 0 && bi + 1 < a.length) {
            var want = a[bi + 1].toLowerCase()
            for (var k = 0; k < buckets.length; k++)
                if (buckets[k].key.toLowerCase() === want || buckets[k].label.toLowerCase().indexOf(want) >= 0)
                    bucketIndex = k
        }
        loadCounts(); loadBucket(); loadSelf(); loadAccounts()
        var oi = a.indexOf("--open")
        if (oi >= 0 && oi + 1 < a.length) openWhenReady(a[oi + 1])
        // composeOpen is already true from _bootCompose (the view is covering
        // the Inbox from frame one); now fill it in. Deferred one tick so the
        // recipient field and editor exist before we focus them.
        if (win._mailtoArg !== "") Qt.callLater(win.startMailto, win._mailtoArg)
        else if (a.indexOf("--compose") >= 0) Qt.callLater(win.startCompose)
    }
    property bool _demoQl: Qt.application.arguments.indexOf("--ql") >= 0

    Connections {
        target: Mailbox
        function onOnlineChanged() {
            win.loadCounts()
            win.loadAccounts()
            // Don't reset the reader if one is open (reconnect mid-read, or the
            // socket coming up just after --open raised it).
            if (win.openId) win.refreshBucket()
            else win.loadBucket()
            win.refreshStacks()
            if (Mailbox.online) win.flushPendingOpen()
        }
        // A background change (new mail, a flag flipped) refreshes the list, the
        // counts and the bottom stacks but must not close the reader. Trash is
        // read from the server, not the Mirror, so a push about local mail says
        // nothing about it: that listing is left alone until it is asked for.
        function onPushReceived(e, a, b) {
            win.loadCounts(); win.refreshStacks()
            if (currentKey() !== "Trash") win.refreshBucket()
        }
    }

    // The Feed gets its own scroll-and-expand view; every other bucket is a list.
    readonly property bool feedActive: !win.openId && !launcher.opened && currentKey() === "Feed"
    function navView() { return feedActive ? feed() : bucketView }

    // ---- keyboard-gate state --------------------------------------------
    // These name the four situations the shortcuts below actually care about,
    // so each Shortcut reads one boolean instead of re-spelling the same
    // four-or-five-term guard (and drifting: some used to check quickLook,
    // some didn't).
    //
    // anyOverlay     , a full-screen overlay is up and should eat plain keys.
    // bucketKeys     , bucket/number switching: off only mid-compose or with
    //                   the search field focused (both take raw text).
    // navKeys        , list navigation (j/k/o/Return): a list is on screen.
    // readerKeys     , reader actions (r/l/a/z/f/b/v/t, or i/b in Screener):
    //                   a reader is on screen.
    // _rowActionable , row triage: a list row is highlighted and actionable.
    readonly property bool anyOverlay: composeOpen || searchView.opened
                                     || launcher.opened || quickLook.opened
                                     || contactsPane.hasFocus
                                     || archiveBoxOpen
    readonly property bool bucketKeys: !composeOpen && !searchView.opened
                                       && !contactsPane.hasFocus
                                       && !archiveBoxOpen
    readonly property bool navKeys: !openId && !anyOverlay
    readonly property bool readerKeys: !!openId && !anyOverlay && !readOnlyOpen
    readonly property bool _rowActionable:
        !openId && !anyOverlay && !feedActive
        && !isDraftsBucket() && !bucketView.currentRowReadOnly()
        && bucketView.currentRowId() !== ""

    // The reader has a Message the Mirror does not hold: Trash (ADR-0003). Its
    // text came from the server for this one look, so reply, set aside, label
    // and move have nothing to act on: the reader shows no chips and the
    // triage keys stay off.
    readonly property bool readOnlyOpen: !!openMsg && openMsg.read_only === true

    Shortcut { sequences: ["Ctrl+K", "Ctrl+P"]; enabled: win.bucketKeys; onActivated: launcher.toggle() }
    Shortcut {
        sequence: "Escape"
        onActivated: {
            if (win.archiveBoxOpen) bucketView.pickerEscape()
            else if (quickLook.opened) quickLook.close()
            else if (win.composeOpen) win.composeOpen = false
            else if (searchView.opened) searchView.close()
            else if (launcher.opened) launcher.close()
            else if (contactsPane.opened && contactsPane.hasFocus) contactsPane.esc()
            else if (win.openId) win.back()
            else if (win.feedActive && feed() && feed().anyOpen()) feed().collapseAll()
        }
    }
    // Compose a new message. Reply is driven from the reading view.
    Shortcut {
        sequences: ["c", "Ctrl+N"]
        enabled: !win.anyOverlay
        onActivated: win.startCompose()
    }
    // Toggle the contacts pane. With it open but the mail holding focus, Ctrl+O
    // hands focus back into the pane instead of closing, one key returns you.
    Shortcut {
        sequence: "Ctrl+O"
        enabled: !win.composeOpen && !searchView.opened && !launcher.opened
                 && !quickLook.opened && !contactsPane.hasFocus
        onActivated: contactsPane.opened ? contactsPane.refocus() : contactsPane.open()
    }
    // Open the search overlay from anywhere but a compose or a modal. Disabled
    // once it is open so a "/" typed into its own field is text, not a toggle.
    Shortcut {
        sequences: ["/", "Ctrl+F"]
        enabled: !win.anyOverlay
        onActivated: searchView.open()
    }
    // Number keys switch buckets straight from anywhere (but not mid-compose).
    // The Screener has no number of its own, it sits on Ctrl+S, so the letters
    // below it (and the reader's own b/i) stay untouched. The rest keep their
    // order: Set Aside 4, Reply Later 5, Drafts 6, Sent 7, Archive 8. Trash is
    // 0: it is read from the server and belongs at the end, past the digits.
    Shortcut { sequence: "1"; enabled: win.bucketKeys; onActivated: win.switchToKey("INBOX") }
    Shortcut { sequence: "2"; enabled: win.bucketKeys; onActivated: win.switchToKey("Feed") }
    Shortcut { sequence: "3"; enabled: win.bucketKeys; onActivated: win.switchToKey("Paper Trail") }
    Shortcut { sequence: "4"; enabled: win.bucketKeys; onActivated: win.switchToKey("Aside") }
    Shortcut { sequence: "5"; enabled: win.bucketKeys; onActivated: win.switchToKey("Reply Later") }
    Shortcut { sequence: "6"; enabled: win.bucketKeys; onActivated: win.switchToKey("Drafts") }
    Shortcut { sequence: "7"; enabled: win.bucketKeys; onActivated: win.switchToKey("Sent") }
    Shortcut { sequence: "8"; enabled: win.bucketKeys; onActivated: win.switchToKey("Archive") }
    Shortcut { sequence: "0"; enabled: win.bucketKeys; onActivated: win.switchToKey("Trash") }
    Shortcut { sequence: "Ctrl+S"; enabled: win.bucketKeys; onActivated: win.switchToKey("Screener") }
    // With more than one account: an account's first letter shows only it (P
    // for Personal, W for Work), and the All pill in the header clears it
    // again. 0 is Trash now, so "all accounts" has no key of its own. A letter
    // a list or reader shortcut already has gets no key either.
    Instantiator {
        model: win.multiAccount ? win.accounts : []
        delegate: Shortcut {
            readonly property string key: modelData.label.charAt(0).toLowerCase()
            sequence: key
            enabled: win.bucketKeys && !win.openId && win.filterApplies()
                     && "abcfijklmortvz".indexOf(key) < 0
            onActivated: win.setAccountFilter(modelData.name)
        }
    }
    Shortcut { sequences: ["j", "Down"]; enabled: win.navKeys; onActivated: win.navView().move(1) }
    Shortcut { sequences: ["k", "Up"]; enabled: win.navKeys; onActivated: win.navView().move(-1) }
    Shortcut {
        sequences: ["Return", "Enter"]; enabled: win.navKeys
        onActivated: win.navView().openHighlighted()
    }
    Shortcut {
        sequences: ["o", "l"]; enabled: win.navKeys
        onActivated: win.feedActive ? feed().openFull() : bucketView.openHighlighted()
    }
    // Trash the message you are reading. Matches the widget's T = trash.
    Shortcut {
        sequences: ["t", "Delete"]; enabled: win.readerKeys
        onActivated: win.trashCurrent()
    }
    // The reader's actions, one Shortcut each. R reply · L reply later ·
    // A set aside · Z bubble up sit on chips; F forward · B label · V move ·
    // T trash live in the More menu (M), which their letters still fire
    // directly. All but Reply and Forward drop you back to the list. In the
    // Screener the chips become I/B sender decisions, so all but A/T stay off.
    // Add the sender of the message you are reading to the contacts: their
    // card's detail if the address is already on one, the Add form prefilled
    // otherwise. Shift+P, plain p is the Personal account filter.
    Shortcut {
        sequence: "Shift+P"; enabled: win.readerKeys
        onActivated: {
            var raw = win.openMsg ? win.openMsg.from : ""
            if (!raw) return
            // displayName falls back to the address when there is no display
            // name, that is no name, so leave the name field empty instead.
            var name = MailFormat.displayName(raw)
            contactsPane.openFor(name === MailFormat.address(raw) ? "" : name,
                                 MailFormat.address(raw))
        }
    }
    Shortcut {
        sequence: "a"; enabled: win.readerKeys
        onActivated: win.setAsideCurrent()
    }
    Shortcut {
        sequence: "m"; enabled: win.readerKeys && !win.inScreener
        onActivated: winMoreMenu.popup()
    }
    Shortcut {
        sequence: "r"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.startReply(false)
    }
    Shortcut {
        sequence: "l"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.replyLaterCurrent()
    }
    Shortcut {
        sequence: "z"; enabled: win.readerKeys && !win.inScreener
        onActivated: winBubbleMenu.popup()
    }
    Shortcut {
        sequence: "f"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.startForward()
    }
    Shortcut {
        sequence: "b"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.openLabelPicker(win.openMsg ? win.openMsg.id : "")
    }
    Shortcut {
        sequence: "v"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.openMovePicker()
    }
    // Summarize the open Thread with the agent, the same machine that drafts
    // replies, asked to condense instead. Lives in the More menu too.
    Shortcut {
        sequence: "s"; enabled: win.readerKeys && !win.inScreener
        onActivated: win.summarizeThread()
    }
    // Screener decisions on the message you are reading: I = let the sender
    // into the Inbox, B = block them. Both act on the sender and drop you back.
    Shortcut {
        sequence: "i"; enabled: win.readerKeys && win.inScreener
        onActivated: win.routeCurrent("inbox", "Let into Inbox")
    }
    Shortcut {
        sequence: "b"; enabled: win.readerKeys && win.inScreener
        onActivated: win.routeCurrent("block", "Blocked")
    }
    // The same triage keys on the highlighted row of a list bucket, the Feed
    // is a web view and has no row to act on. T = trash, A = set aside,
    // R = reply later, all on the whole Thread the row stands for.
    //
    // T on a Drafts row deletes it outright, a draft is not routed, set aside
    // or trashed to Trash, so it does not go through _rowActionable.
    Shortcut {
        sequences: ["t", "Delete"]
        enabled: !win.openId && !win.anyOverlay && win.isDraftsBucket()
                 && bucketView.currentRowId() !== ""
        onActivated: win.deleteDraft(bucketView.currentRowId())
    }
    Shortcut {
        sequences: ["t", "Delete"]; enabled: win._rowActionable
        onActivated: Triage.dispatch(win, "trash", bucketView.currentRowId())
    }
    // Same on the Feed's highlighted card, it is a web view with no row, so
    // the page turns the highlight into a feed:trash/<id> for win.trashId().
    Shortcut {
        sequences: ["t", "Delete"]; enabled: win.feedActive && win.navKeys
        onActivated: feed().trashHighlighted()
    }
    Shortcut {
        sequence: "a"; enabled: win._rowActionable
        onActivated: Triage.dispatch(win, "aside", bucketView.currentRowId())
    }
    Shortcut {
        sequence: "r"; enabled: win._rowActionable && !win.inScreener
        onActivated: Triage.dispatch(win, "reply-later", bucketView.currentRowId())
    }
    // Screener decisions on the highlighted row: I = let the sender in,
    // B = block them, the same two one-tap primaries the row menu carries.
    Shortcut {
        sequence: "i"; enabled: win._rowActionable && win.inScreener
        onActivated: Triage.dispatch(win, "inbox", bucketView.currentRowId())
    }
    Shortcut {
        sequence: "b"; enabled: win._rowActionable && win.inScreener
        onActivated: Triage.dispatch(win, "block", bucketView.currentRowId())
    }
    Shortcut {
        sequences: ["Ctrl+Return", "Ctrl+Enter"]
        enabled: win.composeOpen
        onActivated: composer().doSend()
    }
    Shortcut { sequence: "Ctrl+Q"; onActivated: Qt.quit() }

    // Explicit opaque backdrop so the look does not depend on the window's
    // clear colour or any compositor opacity rule.
    Rectangle {
        anchors.fill: parent
        color: Theme.windowBg
        Behavior on color { ColorAnimation { duration: Theme.anim } }
    }

    BucketView {
        id: bucketView
        // The contacts pane pushes in from the right; these four view hosts
        // anchor to its left edge so the mail shrinks while it is open.
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        opacity: (win.openId || win.currentKey() === "Feed") ? 0 : 1
        visible: opacity > 0.01
        Behavior on opacity { NumberAnimation { duration: Theme.anim; easing.type: Easing.OutCubic } }
    }

    // Feed, reader and composer each sit behind a Loader that stays inactive
    // until win._{feed,reader,composer}Loaded latches true (see the note by
    // those properties). Everything the outgoing instances carried, the
    // opacity fades, the enabled gate, the composer's backdrop, moves onto the
    // Loader so the view underneath still behaves the same once the Loader is
    // active. Access the instances through feed() / composer(); nothing outside
    // reaches for the reader.
    Loader {
        id: feedLoader
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        active: win._feedLoaded
        // No fade: the Feed is opaque and sits above BucketView, so it snaps in
        // to cover the outgoing bucket header while that one fades out beneath.
        opacity: (!win.openId && win.currentKey() === "Feed") ? 1 : 0
        visible: opacity > 0.01
        sourceComponent: FeedView { id: feedView }
    }

    Loader {
        id: readerLoader
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        active: win._readerLoaded
        opacity: win.openId ? 1 : 0
        visible: opacity > 0.01
        Behavior on opacity { NumberAnimation { duration: Theme.anim; easing.type: Easing.OutCubic } }
        sourceComponent: ReadingView { id: readingView }
    }

    // Click shield: while the composer covers (or fades off) the window, clicks
    // must land nowhere else. Without it a press near the paperclip or the
    // fading Send button could fall through to the pile stacks beneath and
    // switch the bucket (the "send showed Set Aside" bug).
    MouseArea {
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        visible: composerLoader.opacity > 0.01
        enabled: visible
        acceptedButtons: Qt.AllButtons
        hoverEnabled: true
    }

    Loader {
        id: composerLoader
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        active: win._composerLoaded
        opacity: win.composeOpen ? 1 : 0
        visible: opacity > 0.01
        enabled: win.composeOpen
        Behavior on opacity { NumberAnimation { duration: Theme.anim; easing.type: Easing.OutCubic } }
        sourceComponent: ComposerView {
            id: composer
            onRequestClose: win.composeOpen = false

            // Opaque backdrop so the view underneath never shows through.
            Rectangle {
                anchors.fill: parent
                z: -1
                color: Theme.windowBg
                Behavior on color { ColorAnimation { duration: Theme.anim } }
            }
        }
    }

    // A click anywhere in the mail area takes keyboard focus back from the
    // contacts pane (the mail keys work again); the pane itself stays open.
    // Non-visual, above the view hosts, below the pane and the overlays.
    Item {
        anchors { top: parent.top; bottom: parent.bottom; left: parent.left; right: contactsPane.left }
        TapHandler {
            enabled: contactsPane.hasFocus
            onTapped: win.navView().forceActiveFocus()
        }
    }

    ContactsPane {
        id: contactsPane
        anchors { top: parent.top; bottom: parent.bottom; right: parent.right }
    }

    CommandLauncher {
        id: launcher
        anchors.fill: parent
    }

    SearchView {
        id: searchView
        anchors.fill: parent
    }

    QuickLook {
        id: quickLook
        anchors.fill: parent
    }

    // Lightbox for an inline image clicked in a mail (ThreadMessage's
    // zoomInline): the image fills the window, any click or Esc is back to
    // the mail as it was.
    property string zoomImageUri: ""
    function zoomImage(uri) { win.zoomImageUri = uri }
    Rectangle {
        anchors.fill: parent
        visible: opacity > 0.01
        opacity: win.zoomImageUri !== "" ? 1 : 0
        Behavior on opacity { NumberAnimation { duration: Theme.anim } }
        color: Qt.rgba(0, 0, 0, 0.85)
        Image {
            anchors.fill: parent
            anchors.margins: 40
            source: win.zoomImageUri
            fillMode: Image.PreserveAspectFit
            asynchronous: true
        }
        TapHandler { onTapped: win.zoomImageUri = "" }
        Keys.onEscapePressed: win.zoomImageUri = ""
        focus: win.zoomImageUri !== ""
    }

    // Popped by the reader's Z shortcut; the "Bubble up" chip has its own,
    // anchored to the chip (ReadingView). Both feed win.bubbleId.
    BubbleMenu {
        id: winBubbleMenu
        onChosen: function (timing) {
            win.bubbleId(win.openMsg ? win.openMsg.id : "", timing, "Bubbled up")
        }
    }

    // Popped by the reader's M shortcut; the "More" chip has its own, anchored
    // to the chip (ReadingView).
    ReaderMoreMenu {
        id: winMoreMenu
        targetId: win.openMsg ? win.openMsg.id : ""
    }

    SendUndoToast {
        id: sendToast
        anchors.fill: parent
    }

    FlashToast {
        id: flashToast
        anchors.fill: parent
    }

    // The HTML renderer warms up in the background once the Inbox has had the
    // stage to itself, see WebWarmup for why it is not simply armed at boot.
    Timer {
        interval: 2500
        running: true
        onTriggered: warmup.active = true
    }
    Loader {
        id: warmup
        active: false
        sourceComponent: Component { WebWarmup {} }
    }
}
