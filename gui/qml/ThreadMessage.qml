import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Window
import QtQml
import QtWebEngine
import "MailFormat.js" as Fmt

// One Message in an open Thread's accordion: a collapsed one-line row by
// default (avatar, name, date, a snippet), expanding in place to the same
// rendering a single message used to get, real HTML via WebEngine with Dark
// Reader and inline images, or plain/markdown text otherwise. Every property
// that used to read the window's one open message now reads this instance's
// own msg, so several of these can be expanded at once without fighting over
// shared state (ADR: HEY's own thread view is exactly this, an accordion of
// equals, not one enlarged message plus summaries of the rest).
Item {
    id: root
    property var msg: ({})
    property var attachments: []
    property bool expanded: false
    readonly property bool unseen: root.msg.seen === false
    readonly property var invite: root.msg.invite || null
    readonly property string msgId: (root.msg && root.msg.id) ? root.msg.id : ""
    property string rsvpState: ""
    // The answer already on the calendar, as the card carries it; a click in
    // this session overrides it until the next read catches up.
    readonly property string answered: {
        var r = root.invite ? (root.invite.response || "") : ""
        return r === "ACCEPTED" ? "accept" : r === "TENTATIVE" ? "tentative" : r === "DECLINED" ? "decline" : ""
    }
    readonly property string shownAnswer: (root.rsvpState !== "" && root.rsvpState !== "busy") ? root.rsvpState : root.answered
    property string pickedCalendar: ""
    readonly property var unsubscribe: root.msg.unsubscribe || null
    property string unsubState: ""
    onMsgIdChanged: { root.rsvpState = ""; root.pickedCalendar = ""; root.unsubState = "" }
    readonly property string targetCalendar: root.pickedCalendar
        || ((root.invite && root.invite.calendar) ? root.invite.calendar : "")
    readonly property bool needCalendarPick: !!(root.invite && !root.invite.calendar
        && root.invite.calendars && root.invite.calendars.length > 1)
    readonly property var shownAttachments: {
        var atts = root.attachments || []
        if (!root.invite) return atts
        var out = []
        for (var i = 0; i < atts.length; i++) {
            var a = atts[i]
            var mime = String(a.mime_type || "").toLowerCase()
            var name = String(a.filename || "").toLowerCase()
            if (mime.indexOf("calendar") >= 0 || mime.indexOf("/ics") >= 0 || name.endsWith(".ics"))
                continue
            out.push(a)
        }
        return out
    }

    // Set by ReadingView when this is the only Message in the Thread: the
    // HTML sheet then stretches to fill `viewportHeight` (the reader's
    // Flickable height) minus the sender row and attachments, rather than
    // sitting at the fixed accordion size. The WebEngineView scrolls its
    // own content inside that.
    property bool sole: false
    property real viewportHeight: 0
    // The reader's Flickable, so a wheel over a fully-visible mail can still
    // scroll the accordion (QtWebEngine otherwise swallows the event).
    property var scroller: null
    readonly property real fillHeight: Math.max(320,
        root.viewportHeight
            - senderRow.height
            - rule.height
            - body.spacing * 2
            - (inviteBlock.visible ? inviteBlock.height + body.spacing : 0)
            - (attachBlock.visible ? attachBlock.height + body.spacing : 0))

    // One of several expanded Messages sharing the accordion: the HTML sheet
    // is sized to its own rendered content (measured out of the page after it
    // loads) instead of a fixed 520, so a two-line reply is two lines tall and
    // "Expand all" doesn't bury the rest under screens of blank sheet. A long
    // mail is still capped just under the viewport and scrolls inside itself.
    property real htmlContentHeight: 0
    readonly property real maxSheet: Math.max(280, root.viewportHeight - 140)
    readonly property real sheetHeight: {
        if (!root.htmlMode) return 0
        if (root.sole) return root.fillHeight
        var h = root.htmlContentHeight > 0 ? root.htmlContentHeight + 4 : 260
        return Math.min(root.maxSheet, Math.max(96, h))
    }

    function measureHtml() {
        if (!root.htmlMode || !webLoader.item) return
        // Measure the wrapper div, not document.scrollHeight: the latter is
        // never smaller than the WebEngineView's own height, so once the sheet
        // shrinks it reports the sheet height back and the box can't get any
        // smaller. The in-flow div reports its true content extent. +44 for
        // the body's 22px padding either side.
        webLoader.item.runJavaScript(
            "(function(){var e=document.getElementById('__mb');" +
            "return e?Math.ceil(e.getBoundingClientRect().height)+44:0;})()",
            function (h) {
                if (!h || h <= 0) return
                root.htmlContentHeight = h
                // A positive measurement means the document has laid out and
                // DarkReader (a synchronous <script> in the body) has already
                // re-tinted it, so the mail is safe to show. Waiting for
                // LoadSucceededStatus instead means waiting for every remote
                // image in a newsletter, seconds after the text is readable.
                if (root.webCovered && !root.reviving) root.restoreScroll()
            })
    }
    onWidthChanged: if (root.htmlMode) root.measureHtml()

    width: parent ? parent.width : 0
    height: col.implicitHeight

    // The WebEngineView is the expensive part, so it only exists at all while
    // this Message is both expanded and HTML, collapse it and the Loader
    // tears the whole render down.
    readonly property bool htmlMode: root.expanded
        && !!(root.msg.body_html && root.msg.body_html.length > 0)

    // Dark mail. -1 = follow the Omarchy theme, 0 = the mail's own colours,
    // 1 = forced dark. Reset whenever a different Message expands into here.
    property int darkOverride: -1
    readonly property bool applyDark: root.htmlMode
        && (darkOverride === -1 ? Theme.dark : darkOverride === 1)
    function drJs() { return (typeof DarkReaderJs === "string") ? DarkReaderJs : "" }

    // Inline images: an HTML body refers to them as <img src="cid:ID">; we
    // fetch each with `attachment bytes` and patch the live DOM with a data:
    // URI once the page is up (see internal/daemon for why not all at once).
    property var cidMap: ({})
    property bool webLoaded: false

    function fromName(s) { return Fmt.displayName(s) }
    function fromAddr(s) { return Fmt.address(s) }

    // One header line of recipients: "To: <a>Anna</a>, <a>Bob</a>", display
    // names as links whose href is the address, so a click copies it.
    function esc(s) {
        return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
            .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
    }
    function rcptHtml(label, raw) {
        var parts = String(raw || "").split(/,\s*/).filter(function (p) { return p !== "" })
        if (parts.length === 0) return ""
        var links = []
        for (var i = 0; i < parts.length; i++) {
            var a = Fmt.parseAddress(parts[i])
            links.push(root.addrLink(a.addr, Fmt.displayName(parts[i]) || a.addr))
        }
        return label + ": " + links.join(", ")
    }
    // A click-to-copy address: white text, underlined, href = the address.
    function addrLink(addr, name) {
        return '<a href="' + root.esc(addr) + '" style="color:' + Theme.textPrimary.toString() +
               '; text-decoration: underline;">' + root.esc(name) + '</a>'
    }
    // The header's stamp, in two halves: the day, and the clock under it. Both
    // on one line ("11 Sep 2026 · 19:38") is wider than the column the header
    // keeps for it, which silently clipped the time off and left the day
    // reading alone.
    function niceDay(s) {
        var d = new Date(s)
        return isNaN(d.getTime()) ? (s || "") : Qt.formatDateTime(d, "d MMM yyyy")
    }
    function niceTime(s) {
        var d = new Date(s)
        return isNaN(d.getTime()) ? "" : Qt.formatDateTime(d, "HH:mm")
    }
    // One line of taste for the collapsed row, not a rendering of the body,
    // just enough to remember what this Message said without opening it.
    function snippet() {
        if (root.invite && root.invite.summary)
            return "Invite · " + root.invite.summary
        var t = String(root.msg.body || "").replace(/\s+/g, " ").trim()
        return t.length > 140 ? t.slice(0, 140) + "…" : t
    }
    function inviteWhen(inv) {
        if (!inv || !inv.start) return ""
        var s = new Date(inv.start)
        if (isNaN(s.getTime())) return ""
        if (inv.all_day)
            return Qt.formatDateTime(s, "ddd d MMM yyyy")
        var line = Qt.formatDateTime(s, "ddd d MMM yyyy · HH:mm")
        if (!inv.end) return line
        var e = new Date(inv.end)
        if (isNaN(e.getTime())) return line
        if (s.toDateString() === e.toDateString())
            return line + "–" + Qt.formatDateTime(e, "HH:mm")
        return line + " – " + Qt.formatDateTime(e, "ddd d MMM yyyy · HH:mm")
    }
    function rsvp(status, label) {
        if (!root.msg.id || root.rsvpState === "busy") return
        if (status !== "decline" && root.needCalendarPick && !root.targetCalendar) {
            win.flash("Pick a calendar")
            return
        }
        root.rsvpState = "busy"
        win.rsvpId(root.msg.id, status, label, root.targetCalendar, function (ok) {
            root.rsvpState = ok ? status : ""
        })
    }
    // Leaves the list: a one-click POST or a plain email happen on the
    // daemon and come back done; a body-guessed or non-one-click link comes
    // back as "link" and is opened here, since only a browser can be sure a
    // page like that actually went through.
    function doUnsubscribe() {
        if (!root.msg.id || root.unsubState === "busy") return
        root.unsubState = "busy"
        win.unsubscribeId(root.msg.id, function (ok, kind, url) {
            if (ok && kind === "link" && url) win.openExternalUrl(url)
            root.unsubState = ok ? "done" : ""
        })
    }
    function bodyText() {
        var b = root.msg.body || ""
        if (root.msg.body_format === "markdown")
            b = b.replace(/!\[[^\]]*\]\([^)]*\)/g, "")
        return b.trim() || "(this message has no text part yet)"
    }

    function inlineNeeds() {
        var out = []
        if (!root.htmlMode) return out
        var html = root.msg.body_html
        var atts = root.attachments || []
        for (var i = 0; i < atts.length; i++) {
            var a = atts[i]
            var cid = String(a.content_id || "")
            if (!cid || a.disposition !== "inline") continue
            if (String(a.mime_type || "").indexOf("image") !== 0) continue
            if (root.cidMap[cid] !== undefined) continue
            if (html.indexOf("cid:" + cid) < 0) continue
            out.push({ id: a.id, cid: cid })
        }
        return out
    }

    function patchCid(cid, uri) {
        if (!root.webLoaded || !webLoader.item) return
        var js =
          "(function(){var c=" + JSON.stringify("cid:" + cid) + ",u=" + JSON.stringify(uri) + ";" +
          "var n=document.getElementsByTagName('img');" +
          "for(var i=0;i<n.length;i++){if(n[i].getAttribute('src')===c){" +
          "n[i].src=u;n[i].setAttribute('data-cid'," + JSON.stringify(cid) + ");}}})();"
        webLoader.item.runJavaScript(js)
    }
    // An inline image was clicked in the page: open it in the lightbox. The
    // page hands us the cid we stamped onto the img (native data: URIs come
    // through as the URI itself). The zoom overlay lives on the window,
    // win.zoomImage(), so it sits above the reader wherever this Message
    // sits in the accordion.
    function zoomInline(tok) {
        var uri = root.cidMap[tok] || (tok.indexOf("data:") === 0 ? tok : "")
        if (uri !== "") win.zoomImage(uri)
    }
    function flushCids() {
        for (var cid in root.cidMap) root.patchCid(cid, root.cidMap[cid])
    }

    function themedHtml() {
        if (!root.htmlMode) return ""
        var dark = root.applyDark
        var pageBg = dark ? String(Theme.background) : "#ffffff"
        var pageFg = dark ? String(Theme.foreground) : "#1b1b1b"
        var sbThumb = dark ? String(Theme.selection) : "#c9c9c9"
        var css =
          "html{overflow-x:hidden !important;max-width:100% !important;}" +
          "*{max-width:100% !important;box-sizing:border-box !important;}" +
          "body{margin:0;padding:22px;background:" + pageBg + ";color:" + pageFg + ";" +
          "font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;" +
          "font-size:14px;line-height:1.6;overflow-x:hidden !important;" +
          "word-wrap:break-word;overflow-wrap:break-word;}" +
          "table{table-layout:fixed !important;width:100% !important;max-width:100% !important;}" +
          "table[data-callout]{border-collapse:collapse !important;margin:1em 0 !important;}" +
          "table[data-callout] td{border-radius:6px;}" +
          "td,th{overflow-wrap:break-word;word-break:break-word;}" +
          "pre{white-space:pre-wrap !important;word-break:break-word;}" +
          "img{max-width:100% !important;height:auto !important;}" +
          "img[src^='data:']{cursor:zoom-in;}" +
          "a{word-break:break-word;}" +
          "::-webkit-scrollbar{width:9px;}" +
          "::-webkit-scrollbar:horizontal{height:0 !important;display:none !important;}" +
          "::-webkit-scrollbar-thumb{background:" + sbThumb + ";border-radius:5px;}"

        // The mail's HTML is the raw part off the wire, the daemon does not
        // sanitise it, by design, so a <script> it carried would otherwise run
        // in this page. script-src with a per-render nonce stops that, plus
        // inline on*= handlers and javascript: URLs; only the two DarkReader
        // scripts below carry the nonce. 'strict-dynamic' then lets a script
        // that is already trusted inject further ones, DarkReader appends its
        // own CSSStyleSheet proxy unconditionally, and would log a refusal on
        // every mail without it, while parser-inserted script, which is all a
        // mail can carry, stays blocked. Mail CSS and images are left alone,
        // and runJavaScript() from QML is browser-initiated, so measuring and
        // cid-patching are unaffected. Nothing here reaches other mail (this is
        // a whole WebEngineView per Message, not a same-origin frame like the
        // Feed's cards), but a script could still phone home on its own.
        var nonce = Mailbox.randomHex(16)
        var head =
          "<!DOCTYPE html><html><head><meta charset='utf-8'>" +
          "<meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; script-src 'nonce-" + nonce + "' 'strict-dynamic'; style-src 'unsafe-inline' https: http:; img-src data: https: http:; font-src data: https: http:; media-src data: https: http:; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; connect-src 'none'; worker-src 'none'\">" +
          "<meta name='viewport' content='width=device-width, initial-scale=1'>" +
          "<meta name='color-scheme' content='" + (dark ? "dark" : "light") + "'>" +
          "<style>" + css + "</style></head>"

        var tail = ""
        if (dark) {
            var lib = root.drJs()
            if (lib.length > 0) {
                var opts = JSON.stringify({
                    mode: 1, brightness: 100, contrast: 90, sepia: 0,
                    darkSchemeBackgroundColor: String(Theme.background),
                    darkSchemeTextColor: String(Theme.foreground),
                    selectionColor: String(Theme.selection)
                })
                tail =
                  "<scr" + "ipt nonce='" + nonce + "'>" + lib + "</scr" + "ipt>" +
                  "<scr" + "ipt nonce='" + nonce + "'>try{DarkReader.enable(" + opts + ");}" +
                  "catch(e){console.warn('DarkReader:',e);}</scr" + "ipt>"
            }
        }
        // Strip any <meta> the mail carried in its own <head>: this wrapper
        // sets charset / viewport / color-scheme already, and newsletter HTML
        // often ships `content="width=device-width; initial-scale=1"` whose
        // ';' makes Chromium log a parse warning. Also drops http-equiv
        // refresh redirects and stray CSP from the body.
        var mail = String(root.msg.body_html).replace(/<meta\b[^>]*>/gi, "")
        // DarkReader overrides colours through a stylesheet rule, which the
        // cascade ranks below an inline `style="…!important"` on the element,
        // so a mail that hard-codes a light `background:#fff !important` inline
        // (e.g. the unbox.at catch-all banner) stays light. Drop !important
        // from inline background/colour decls only so the invert can land.
        if (dark)
            mail = mail.replace(/\sstyle=(["'])([\s\S]*?)\1/gi, function (m, q, decls) {
                return " style=" + q + decls.replace(
                    /((?:^|;)\s*(?:background-color|background|color)\s*:[^;]*?)\s*!\s*important/gi,
                    "$1") + q
            })
        return head + "<body><div id='__mb'>" + mail + "</div>" + tail + "</body></html>"
    }

    function renderHtml() {
        if (!root.htmlMode || !webLoader.item) return
        root.webLoaded = false
        // A dark mail's own stylesheet paints white for a frame before the
        // DarkReader invert lands. Drop the opaque (already-dark) cover over
        // the sheet now; the load handler lifts it once the page is up and
        // re-tinted, so the mail only ever appears dark.
        if (root.applyDark) root.webCovered = true
        webLoader.item.loadHtml(root.themedHtml(), "about:blank")
    }
    // Fetch every inline image the page still refers to by cid and patch it
    // into the live DOM. inlineNeeds() skips what cidMap already holds, so this
    // is safe to call again every time the attachment list moves.
    function fetchCids() {
        root.inlineNeeds().forEach(function (need) {
            Mailbox.call(["attachment", "bytes"], { positional: need.id }, function (r) {
                if (r && r.ok && r.data && r.data.base64) {
                    var uri = "data:" + (r.data.mime_type || "image/png") + ";base64," + r.data.base64
                    root.cidMap[need.cid] = uri
                    root.patchCid(need.cid, uri)
                }
            })
        })
    }
    function reloadHtml() {
        if (!root.htmlMode) return
        root.cidMap = ({})
        root.renderHtml()
        root.fetchCids()
    }
    onHtmlModeChanged: reloadHtml()
    onApplyDarkChanged: renderHtml()
    // The attachment list arriving does not change the page: inline images are
    // patched into the DOM, and themedHtml() never reads `attachments`. It used
    // to re-render here, which threw the in-flight load away ~50ms in and
    // doubled time-to-first-paint, and fired once per row per response,
    // because attachmentsFor() hands back a fresh [] on every map change.
    onAttachmentsChanged: root.fetchCids()
    Connections { target: Theme; function onChanged() { root.renderHtml() } }

    // --- QtWebEngine leaves a black GPU surface behind once its Wayland surface
    // has been unmapped and remapped (a Hyprland workspace switch away and
    // back). Nudging geometry / flipping visibility does not reliably bring it
    // back; tearing the WebEngineView down and building a fresh one does. So on
    // the way back from anything that may have unmapped us, save the reading
    // position, recreate the view, and restore the scroll under an opaque cover.
    property bool webCovered: false
    property bool reviving: false
    property real savedScroll: 0

    function repaintCycle() {
        if (!root.htmlMode) return
        webCovered = true
        if (webLoader.item) {
            webLoader.item.runJavaScript("window.scrollY || 0", function (y) {
                root.savedScroll = y || 0
                root._recreate()
            })
        } else {
            root._recreate()
        }
    }
    function _recreate() { root.reviving = true; reviveTimer.restart() }
    Timer {
        id: reviveTimer
        interval: 60
        onTriggered: {
            root.reviving = false
            if (!root.htmlMode) root.webCovered = false
        }
    }

    function restoreScroll() {
        var y = root.savedScroll
        root.savedScroll = 0
        // Nothing to put back, an ordinary open, where the cover is only the
        // dark-mail anti-flash. Uncover now: waiting out the timer below was a
        // fifth of a second of blank sheet on every single mail.
        if (y <= 1 || !webLoader.item) { root.webCovered = false; return }
        webLoader.item.runJavaScript(
            "(function(){var n=0,iv=setInterval(function(){window.scrollTo(0," + y +
            ");if(++n>16)clearInterval(iv);},60);})()")
        uncoverTimer.restart()
    }
    Timer { id: uncoverTimer; interval: 220; onTriggered: root.webCovered = false }

    // Window hidden/minimised, or a bare workspace switch (SurfaceWatcher),
    // cover up, and rebuild the view on the way back.
    WebRevive {
        window: Window.window
        active: root.htmlMode
        onObscured: root.webCovered = true
        onNeedsRepaint: root.repaintCycle()
    }

    Column {
        id: col
        width: parent.width
        spacing: 10

        // ---- Collapsed / header row, always visible, click toggles. -----
        Rectangle {
            width: parent.width
            height: 52
            radius: Theme.radiusSmall
            visible: !root.expanded
            color: rowHover.hovered ? Theme.cardHover : "transparent"
            Behavior on color { ColorAnimation { duration: Theme.anim } }

            Row {
                anchors.fill: parent
                anchors.margins: 8
                spacing: 12
                Avatar {
                    width: 28; height: 28; radius: 14
                    anchors.verticalCenter: parent.verticalCenter
                    name: root.fromName(root.msg.from)
                    seed: root.fromAddr(root.msg.from)
                }
                Column {
                    width: parent.width - 28 - 12 - stampSmall.width - parent.spacing
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 2
                    Text {
                        width: parent.width
                        text: root.fromName(root.msg.from)
                        elide: Text.ElideRight
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        font.weight: root.unseen ? Font.DemiBold : Font.Normal
                        color: root.unseen ? Theme.textPrimary : Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        width: parent.width
                        text: root.snippet()
                        elide: Text.ElideRight
                        font.family: Theme.fontFamily
                        font.pixelSize: 11
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                }
                Column {
                    id: stampSmall
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 2
                    Text {
                        anchors.right: parent.right
                        text: root.niceDay(root.msg.date)
                        font.family: Theme.fontFamily
                        font.pixelSize: 10
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        anchors.right: parent.right
                        visible: text !== ""
                        text: root.niceTime(root.msg.date)
                        font.family: Theme.fontFamily
                        font.pixelSize: 10
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                }
            }
            HoverHandler { id: rowHover; cursorShape: Qt.PointingHandCursor }
            TapHandler { onTapped: win.toggleExpanded(root.msg.id) }
        }

        // ---- Expanded, the full message. ---------------------------------
        Column {
            id: body
            width: parent.width
            spacing: 14
            visible: root.expanded

            Item {
                id: senderRow
                width: parent.width
                height: Math.max(36, senderCol.height, rcpts.height, stamp.height)
                Avatar {
                    id: avatar
                    width: 36; height: 36; radius: 18
                    anchors.verticalCenter: parent.verticalCenter
                    name: root.fromName(root.msg.from)
                    seed: root.fromAddr(root.msg.from)
                }
                Column {
                    id: senderCol
                    // Content-sized, so the recipients sit right beside the
                    // sender instead of at the window's edge.
                    anchors.left: avatar.right
                    anchors.leftMargin: 13
                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.min(320, Math.max(nLine.implicitWidth, aLine.implicitWidth))
                    spacing: 3
                    Text {
                        id: nLine
                        text: root.fromName(root.msg.from)
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        font.weight: Font.DemiBold
                        color: Theme.textPrimary
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        id: aLine
                        text: root.addrLink(root.fromAddr(root.msg.from), root.fromAddr(root.msg.from))
                        textFormat: Text.RichText
                        onLinkActivated: (link) => {
                            Mailbox.copyText(link)
                            win.flash("Copied " + link)
                        }
                        font.family: Theme.fontFamily
                        font.pixelSize: 11
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                }
                // Recipients, right of the sender and left of the date stamp:
                // display names only, wrapping. Each name is a link that copies
                // the address. Bcc never reaches a received message, the
                // sender's server strips it.
                Column {
                    id: rcpts
                    anchors.left: senderCol.right
                    anchors.leftMargin: 13
                    anchors.verticalCenter: parent.verticalCenter
                    // As wide as the text wants, up to the space left over
                    // before the pills, so a short Cc stays on one line.
                    width: Math.min(
                        Math.max(toLine.implicitWidth, ccLine.implicitWidth),
                        Math.max(0, parent.width - 36 - 3 * 13 - senderCol.width - stamp.width))
                    spacing: 2
                    visible: toLine.text !== "" || ccLine.text !== ""
                    Text {
                        id: toLine
                        width: parent.width
                        visible: text !== ""
                        text: root.rcptHtml("To", root.msg.to)
                        textFormat: Text.RichText
                        // Hovering a name raises a small pill with the address
                        // behind it, so a shared name still shows who is meant
                        // without copying first. Text hovers links by itself.
                        onLinkHovered: (link) => { ToolTip.text = link; ToolTip.visible = link !== "" }
                        ToolTip.delay: 350
                        ToolTip.timeout: 4000
                        onLinkActivated: (link) => {
                            Mailbox.copyText(link)
                            win.flash("Copied " + link)
                        }
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 10
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        id: ccLine
                        width: parent.width
                        visible: text !== ""
                        text: root.rcptHtml("Cc", root.msg.cc)
                        textFormat: Text.RichText
                        onLinkHovered: (link) => { ToolTip.text = link; ToolTip.visible = link !== "" }
                        ToolTip.delay: 350
                        ToolTip.timeout: 4000
                        onLinkActivated: (link) => {
                            Mailbox.copyText(link)
                            win.flash("Copied " + link)
                        }
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 10
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                }
                Row {
                    id: stamp
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 8
                    // Pills beside the date rather than under it, so a Message with
                    // both a dark toggle and an unsubscribe offer still keeps the
                    // header to the two lines the date/time column is anyway.
                    Column {
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 4
                        Rectangle {
                            anchors.right: parent.right
                            visible: !!root.unsubscribe
                            width: unsubRow.implicitWidth + 16
                            height: 18
                            radius: 9
                            color: unsubHover.hovered ? Theme.cardHover : Theme.selection
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                            Row {
                                id: unsubRow
                                anchors.centerIn: parent
                                spacing: 4
                                Text {
                                    text: root.unsubState === "done" ? "unsubscribed"
                                        : root.unsubState === "busy" ? "…" : "unsubscribe"
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 9
                                    color: Theme.textDim
                                    Behavior on color { ColorAnimation { duration: Theme.anim } }
                                }
                            }
                            HoverHandler { id: unsubHover; cursorShape: Qt.PointingHandCursor }
                            TapHandler { onTapped: root.doUnsubscribe() }
                        }
                        // Dark-mail toggle, this Message's own, HTML mail only.
                        Rectangle {
                            anchors.right: parent.right
                            visible: root.htmlMode
                            width: dmRow.implicitWidth + 16
                            height: 18
                            radius: 9
                            color: dmHover.hovered ? Theme.cardHover : Theme.selection
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                            Row {
                                id: dmRow
                                anchors.centerIn: parent
                                spacing: 4
                                Text {
                                    text: root.applyDark ? "dark" : "original"
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 9
                                    color: Theme.textDim
                                    Behavior on color { ColorAnimation { duration: Theme.anim } }
                                }
                            }
                            HoverHandler { id: dmHover; cursorShape: Qt.PointingHandCursor }
                            TapHandler { onTapped: root.darkOverride = root.applyDark ? 0 : 1 }
                        }
                    }
                    Column {
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 6
                        Text {
                            anchors.right: parent.right
                            text: root.niceDay(root.msg.date)
                            font.family: Theme.fontFamily
                            font.pixelSize: 11
                            color: Theme.textDim
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                        }
                        Text {
                            anchors.right: parent.right
                            visible: text !== ""
                            text: root.niceTime(root.msg.date)
                            font.family: Theme.fontFamily
                            font.pixelSize: 11
                            color: Theme.textDim
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                        }
                    }
                }
            }

            Rectangle {
                id: inviteBlock
                visible: !!root.invite
                width: parent.width
                implicitHeight: inviteInner.implicitHeight + 28
                height: implicitHeight
                radius: Theme.radiusSmall
                color: Theme.cardBg
                border.width: 1
                border.color: Theme.hairline
                Behavior on color { ColorAnimation { duration: Theme.anim } }
                Behavior on border.color { ColorAnimation { duration: Theme.anim } }

                Column {
                    id: inviteInner
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: 14
                    spacing: 8

                    Row {
                        spacing: 10
                        width: parent.width
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "\uf073"
                            font.family: Theme.fontFamily
                            font.pixelSize: 16
                            color: Theme.accent
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                        }
                        Text {
                            width: parent.width - 26
                            text: (root.invite && root.invite.summary) ? root.invite.summary : "Meeting"
                            wrapMode: Text.Wrap
                            font.family: Theme.fontFamily
                            font.pixelSize: 14
                            font.weight: Font.DemiBold
                            color: Theme.textPrimary
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                        }
                    }
                    Text {
                        visible: text.length > 0
                        width: parent.width
                        text: root.inviteWhen(root.invite)
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        visible: !!(root.invite && root.invite.location)
                        width: parent.width
                        text: root.invite ? (root.invite.location || "") : ""
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Text {
                        visible: !!(root.invite && root.invite.organizer)
                        width: parent.width
                        text: root.invite ? ("from " + root.invite.organizer) : ""
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        color: Theme.textDim
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    InviteDay {
                        width: parent.width
                        visible: !!(root.invite && root.invite.day && root.invite.day.length)
                        blocks: (root.invite && root.invite.day) ? root.invite.day : []
                    }
                    Row {
                        spacing: 8
                        visible: root.needCalendarPick || root.targetCalendar.length > 0
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "on"
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                            color: Theme.textDim
                        }
                        Text {
                            visible: !root.needCalendarPick
                            anchors.verticalCenter: parent.verticalCenter
                            text: root.targetCalendar
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                            font.weight: Font.DemiBold
                            color: Theme.textPrimary
                        }
                        Rectangle {
                            visible: root.needCalendarPick
                            width: calLabel.implicitWidth + 28
                            height: 24
                            radius: 12
                            color: calHover.hovered ? Theme.cardHover : Theme.selection
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                            Text {
                                id: calLabel
                                anchors.centerIn: parent
                                text: (root.pickedCalendar || "Calendar") + "  \uf0d7"
                                font.family: Theme.fontFamily
                                font.pixelSize: 11
                                color: Theme.textPrimary
                            }
                            HoverHandler { id: calHover; cursorShape: Qt.PointingHandCursor }
                            TapHandler { onTapped: calMenu.popup() }
                            Menu {
                                id: calMenu
                                Instantiator {
                                    model: (root.invite && root.invite.calendars) ? root.invite.calendars : []
                                    onObjectAdded: function (i, obj) { calMenu.insertItem(i, obj) }
                                    onObjectRemoved: function (i, obj) { calMenu.removeItem(obj) }
                                    delegate: MenuItem {
                                        text: modelData
                                        onTriggered: root.pickedCalendar = modelData
                                    }
                                }
                            }
                        }
                    }
                    Text {
                        visible: root.shownAnswer !== ""
                        text: root.shownAnswer === "accept" ? "Accepted"
                            : root.shownAnswer === "tentative" ? "Maybe"
                            : "Declined"
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        font.weight: Font.DemiBold
                        color: root.shownAnswer === "decline" ? Theme.red : Theme.green
                        Behavior on color { ColorAnimation { duration: Theme.anim } }
                    }
                    Row {
                        spacing: 8
                        visible: root.rsvpState === "" || root.rsvpState === "busy"
                        opacity: root.rsvpState === "busy" ? 0.45 : 1
                        Behavior on opacity { NumberAnimation { duration: Theme.anim } }
                        AppButton {
                            kind: "primary"; text: "Accept"
                            active: root.rsvpState !== "busy" && (!root.needCalendarPick || root.targetCalendar !== "")
                            onClicked: root.rsvp("accept", "Accepted")
                        }
                        AppButton {
                            kind: "soft"; text: "Maybe"
                            active: root.rsvpState !== "busy" && (!root.needCalendarPick || root.targetCalendar !== "")
                            onClicked: root.rsvp("tentative", "Tentative")
                        }
                        AppButton {
                            kind: "danger"; text: "Decline"
                            active: root.rsvpState !== "busy"
                            onClicked: root.rsvp("decline", "Declined")
                        }
                    }
                }
            }

            // Attachments, collapsed behind a toggle when every part is an
            // inline image the body already shows, same as before.
            Column {
                id: attachBlock
                width: parent.width
                spacing: 10
                visible: root.shownAttachments.length > 0

                readonly property bool allInline: {
                    if (root.shownAttachments.length === 0) return false
                    for (var i = 0; i < root.shownAttachments.length; i++) {
                        var a = root.shownAttachments[i]
                        if (a.disposition !== "inline") return false
                        if (String(a.mime_type || "").indexOf("image") !== 0) return false
                    }
                    return true
                }
                property bool showInline: false
                onAllInlineChanged: showInline = false

                Rectangle {
                    visible: attachBlock.allInline
                    width: exRow.implicitWidth + 20
                    height: 24
                    radius: 12
                    color: exHover.hovered ? Theme.cardHover : Theme.selection
                    Behavior on color { ColorAnimation { duration: Theme.anim } }
                    Row {
                        id: exRow
                        anchors.centerIn: parent
                        spacing: 6
                        Text {
                            text: root.shownAttachments.length
                                  + (root.shownAttachments.length === 1 ? " inline image" : " inline images")
                            font.family: Theme.fontFamily
                            font.pixelSize: 10
                            color: Theme.textDim
                            Behavior on color { ColorAnimation { duration: Theme.anim } }
                        }
                    }
                    HoverHandler { id: exHover; cursorShape: Qt.PointingHandCursor }
                    TapHandler { onTapped: attachBlock.showInline = !attachBlock.showInline }
                }

                Flow {
                    width: parent.width
                    spacing: 10
                    visible: !attachBlock.allInline || attachBlock.showInline
                    Repeater {
                        model: root.shownAttachments
                        AttachmentChip { att: modelData }
                    }
                }
            }

            // HTML mail: real WebEngine render, only instantiated while this
            // Message is both expanded and HTML, that's the whole point of
            // the Loader, versus a WebEngineView permanently alive per row.
            Rectangle {
                id: sheet
                width: parent.width
                height: root.sheetHeight
                visible: root.htmlMode
                Behavior on height { NumberAnimation { duration: Theme.anim; easing.type: Easing.OutCubic } }
                radius: Theme.radiusSmall
                color: root.applyDark ? Theme.background : "#ffffff"
                border.width: 1
                border.color: Theme.hairline
                clip: true
                Behavior on color { ColorAnimation { duration: Theme.anim } }
                Behavior on border.color { ColorAnimation { duration: Theme.anim } }

                Loader {
                    id: webLoader
                    anchors.fill: parent
                    anchors.margins: 1
                    // `reviving` blips false to tear the view down and rebuild a
                    // fresh one after a Wayland remap.
                    active: root.htmlMode && !root.reviving
                    onLoaded: root.renderHtml()
                    sourceComponent: WebEngineView {
                        profile: PixelBlock.mailProfile()
                        backgroundColor: root.applyDark ? Theme.background : "#ffffff"
                        // Arm the tracking-pixel blocker before this mail's HTML
                        // fetches anything remote, main.cpp leaves it unarmed
                        // to keep Chromium off the Inbox's start-up path.
                        Component.onCompleted: PixelBlock.arm()
                        // The page's rendered height moves after first paint,
                        // inline images decode, DarkReader re-tints, a width
                        // change reflows. This fires on each of those, so the
                        // sheet resizes to real content without a guessed delay.
                        onContentsSizeChanged: if (root.htmlMode) root.measureHtml()
                        onNavigationRequested: function (req) {
                            var u = "" + req.url
                            if (req.navigationType === WebEngineNavigationRequest.LinkClickedNavigation) {
                                win.openExternalUrl(req.url)
                                req.reject()
                                return
                            }
                            if (u !== "about:blank" && u.indexOf("data:") !== 0)
                                req.reject()
                        }
                        onNewWindowRequested: function (req) { win.openExternalUrl(req.requestedUrl) }
                        onJavaScriptConsoleMessage: function (lvl, msg) {
                            if (msg.indexOf("__mbzoom ") === 0) root.zoomInline(msg.slice(9))
                        }
                        onLoadingChanged: function (req) {
                            if (req.status === WebEngineView.LoadSucceededStatus) {
                                root.webLoaded = true
                                root.flushCids()
                                root.measureHtml()
                                // Click-to-zoom for inline images: a capture-phase
                                // listener (so it wins over the mail's own <a> wraps)
                                // intercepts clicks on data: images and reports the
                                // cid back over the console. CSP only gates script
                                // the mail carried, runJavaScript is trusted.
                                webLoader.item.runJavaScript(
                                  "(function(){if(document.__mbZoom)return;document.__mbZoom=1;" +
                                  "document.addEventListener('click',function(e){" +
                                  "var n=e.target;if(!n||n.tagName!=='IMG')return;" +
                                  "var s=n.getAttribute('src')||'';" +
                                  "if(s.indexOf('data:')!==0)return;" +
                                  "e.preventDefault();e.stopImmediatePropagation();" +
                                  "console.log('__mbzoom '+(n.getAttribute('data-cid')||s));" +
                                  "},true);})();")
                                // Also lifts the dark-mail anti-flash cover set
                                // in renderHtml() (savedScroll 0 → just uncovers).
                                if (root.webCovered) root.restoreScroll()
                            } else if (req.status === WebEngineView.LoadFailedStatus) {
                                // Never leave the mail stuck behind the cover.
                                if (root.webCovered && !root.reviving)
                                    root.webCovered = false
                            }
                        }
                    }
                }
                Rectangle {
                    anchors.fill: parent
                    anchors.margins: 1
                    z: 1
                    visible: root.webCovered
                    color: sheet.color
                }

                // When the mail fits its sheet there is nothing to scroll
                // inside the web view, yet QtWebEngine still eats the wheel.
                // A transparent lid on top catches the wheel and drives the
                // reader instead, so the accordion keeps scrolling under the
                // pointer. `acceptedButtons: NoButton` lets clicks, link hits
                // and text selection fall straight through to the web view.
                // Disabled the moment the mail is tall enough to scroll itself.
                MouseArea {
                    anchors.fill: parent
                    z: 2
                    acceptedButtons: Qt.NoButton
                    propagateComposedEvents: true
                    enabled: !!root.scroller && root.htmlContentHeight > 0
                             && root.htmlContentHeight <= root.sheetHeight + 1
                    onWheel: function (wheel) {
                        var f = root.scroller
                        if (!f) { wheel.accepted = false; return }
                        var max = Math.max(0, f.contentHeight - f.height)
                        var dy = wheel.angleDelta.y !== 0 ? wheel.angleDelta.y
                                                          : wheel.pixelDelta.y
                        f.contentY = Math.max(0, Math.min(max, f.contentY - dy))
                        wheel.accepted = true
                    }
                }
            }

            // Plain / Markdown mail: native rich text, no Loader needed, it
            // is cheap enough to just toggle visible with the rest.
            TextEdit {
                width: parent.width
                visible: root.expanded && !root.htmlMode
                readOnly: true
                selectByMouse: true
                persistentSelection: true
                wrapMode: TextEdit.Wrap
                textFormat: root.msg.body_format === "markdown" ? TextEdit.MarkdownText : TextEdit.PlainText
                text: root.bodyText()
                font.family: Theme.fontFamily
                font.pixelSize: 13
                color: Theme.textPrimary
                selectionColor: Theme.selection
                selectedTextColor: Theme.textPrimary
                palette.link: Theme.accent
                Behavior on color { ColorAnimation { duration: Theme.anim } }
                onLinkActivated: function (link) { win.openExternalUrl(link) }
            }

            Rectangle {
                id: rule
                width: parent.width; height: 1
                color: Theme.hairline
                opacity: 0.5
                Behavior on color { ColorAnimation { duration: Theme.anim } }
            }
        }
    }
}
