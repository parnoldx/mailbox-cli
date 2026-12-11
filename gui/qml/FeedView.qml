import QtQuick
import QtQuick.Window
import QtWebEngine
import "MailFormat.js" as Fmt

// The Feed as a feed, one chronological column of cards (sender, subject, a few
// lines of the body) with a "Read more" that expands the whole article in place,
// and a rule marking where the reader got to last time. How far down you scroll
// and anything you expand is remembered in Mailbox.stateGet/Set("feed.mark"),
// keyed by message date.
//
// The whole column is ONE HTML document in ONE WebEngineView (qml/vendor/feed.html).
// The old design gave every card its own WebEngineView, and each one swallowed
// the wheel so the surrounding QML Flickable never scrolled over article content.
// Now there is a single scroll surface. This file keeps all the data work,
// listModel -> rows, body prefetch, watermark persistence, and drives the page
// through __set*()/__state(); the page sends discrete actions back as `feed:`
// URLs caught in onNavigationRequested.
Item {
    id: root

    // Only do work while The Feed is the visible bucket: the shared listModel
    // also carries Inbox, Screener and the rest.
    readonly property bool active: win.currentKey() === "Feed"

    property var rows: []            // newest-first, straight off listModel
    property int newCount: 0         // rows[0 .. newCount) arrived since last visit
    property string mark: ""         // the "yyyy-MM-dd HH:mm" watermark at load
    property string pendingMark: ""  // advanced as the reader scrolls / expands
    property int hi: -1              // keyboard highlight, kept in step with the page
    property bool _anyOpen: false    // any card expanded, refreshed by the poll
    property bool _ready: false      // feed.html has loaded and __set*() exist

    // id -> { html, text } once `message view` has answered.
    property var bodies: ({})

    // -- body prefetch, a few requests in flight at a time ------------------
    property var _queue: []
    property var _requested: ({})
    property var _retries: ({})
    property int _inflight: 0
    function needBody(id) {
        if (!active || _requested[id]) return
        _requested[id] = true
        _queue.push(id)
        _pump()
    }
    // An open card whose body never arrived (a transient `message view` error)
    // asks again from the __state() poll. Capped so a message that always
    // errors doesn't spin forever.
    function retryBody(id) {
        if (!id || _requested[id]) return
        var n = _retries[id] || 0
        if (n >= 5) return
        _retries[id] = n + 1
        needBody(id)
    }
    function _pump() {
        while (_inflight < 5 && _queue.length > 0) {
            _inflight++
            _fetchBody(_queue.shift())
        }
    }
    function _fetchBody(id) {
        Mailbox.call(["message", "view"], { positional: id }, function (r) {
            root._inflight--
            if (r && r.ok && r.data) {
                var d = r.data
                var rec = { html: d.body_html || "", text: d.body || "",
                            unsubscribe: d.unsubscribe || null }
                var nb = Object.assign({}, root.bodies)
                nb[d.id] = rec
                // The row id is a Thread id; `message view` may answer under a
                // different canonical id. Key the body under both so the card,
                // which only knows the row id, still finds it.
                if (d.id !== id) nb[id] = rec
                root.bodies = nb
                root._pushBody(d.id, rec)
                if (d.id !== id) root._pushBody(id, rec)
            } else {
                // Let retryBody() have another go.
                delete root._requested[id]
            }
            root._pump()
        })
    }

    // -- the read watermark ------------------------------------------------
    Timer { id: persistTimer; interval: 500; onTriggered: root._persist() }
    function _persist() {
        if (root.pendingMark && root.pendingMark !== root.mark)
            Mailbox.stateSet("feed.mark", root.pendingMark)
    }
    function markUpTo(dateRaw) {
        if (dateRaw && dateRaw > pendingMark) {
            pendingMark = dateRaw
            persistTimer.restart()
        }
    }
    function markAllRead() {
        if (rows.length > 0) markUpTo(rows[0].dateRaw)
        _persist()
        newCount = 0
        _pushData()
    }

    function reload() {
        if (!active) return
        var rs = listModel.rows
        mark = Mailbox.stateGet("feed.mark", "")
        pendingMark = mark
        var n = 0
        for (var i = 0; i < rs.length; i++)
            if ((rs[i].dateRaw || "") > mark) n++
        newCount = n
        rows = rs
        hi = rs.length > 0 ? 0 : -1
        _anyOpen = false
        _pushData()
        for (i = 0; i < rs.length; i++) needBody(rs[i].id)
    }

    onActiveChanged: {
        if (active) reload()
        else _persist()
    }
    onVisibleChanged: if (!visible) _persist()
    Component.onCompleted: reload()

    Connections {
        target: listModel
        function onChanged() { root.reload() }
    }
    Connections {
        target: Theme
        function onChanged() {
            if (root._ready)
                root._js("__setTheme(" + JSON.stringify(root._themeObj()) + ")")
        }
    }

    // -- QML -> page --------------------------------------------------------
    function _themeObj() {
        return {
            dark: Theme.dark,
            bg: "" + Theme.windowBg,
            fg: "" + Theme.textPrimary,
            dim: "" + Theme.textDim,
            accent: "" + Theme.accent,
            card: "" + Theme.cardBg,
            cardHover: "" + Theme.cardHover,
            hairline: "" + Theme.hairline,
            sel: "" + Theme.selection,
            green: "" + Theme.green,
            sheet: "" + (Theme.dark ? Theme.background : "#ffffff"),
            radius: Theme.radiusSmall
        }
    }
    function _dataObj() {
        var out = []
        for (var i = 0; i < rows.length; i++) {
            var r = rows[i]
            var seed = (r.fromAddr && r.fromAddr.length) ? r.fromAddr : (r.fromName || "")
            out.push({
                id: r.id,
                fromName: r.fromName || "",
                fromAddr: r.fromAddr || "",
                initials: Fmt.initials(r.fromName || r.fromAddr || ""),
                subject: r.subject || "",
                date: r.date || "",
                dateRaw: r.dateRaw || "",
                avatarColor: "" + Theme.avatarColor(seed)
            })
        }
        return {
            rows: out,
            newCount: newCount,
            header: {
                glyph: win.buckets[win.bucketIndex].glyph,
                title: "The Feed",
                // Only the useful half of the old status line survives: how
                // much is new since the last visit. "Nothing new" was noise.
                status: newCount > 0
                    ? (newCount + (newCount === 1 ? " new item since your last visit"
                                                  : " new items since your last visit"))
                    : ""
            }
        }
    }
    function _js(s, cb) { if (webLoader.item) webLoader.item.runJavaScript(s, cb || function () {}) }
    function _pushData() { if (_ready) _js("__setData(" + JSON.stringify(_dataObj()) + ")") }
    function _pushBody(id, rec) {
        if (_ready) _js("__setBody(" + JSON.stringify(id) + "," + JSON.stringify(rec) + ")")
    }

    // -- public API used by Main.qml -------------------------------------
    function move(d) { if (_ready) _js("__move(" + d + ")") }
    function openHighlighted() { if (_ready) _js("__toggleHi()") }
    function openFull() { if (_ready) _js("__openFullHi()") }
    function trashHighlighted() { if (_ready) _js("__trashHi()") }
    // Same contract as ThreadMessage.doUnsubscribe(): the daemon either
    // finishes it itself or hands back a link only a browser can complete.
    // On success the body record loses its offer and is pushed back, so the
    // pill flips to "unsubscribed", and stays gone across a view rebuild.
    // (The pill only exists once the body has loaded, so rec is always here.)
    function unsubId(id) {
        win.unsubscribeId(id, function (ok, kind, url) {
            if (ok && kind === "link" && url) win.openExternalUrl(url)
            if (!ok) return
            var rec = root.bodies[id]
            if (!rec) return
            var nb = Object.assign({}, root.bodies)
            nb[id] = Object.assign({}, rec, { unsubscribe: null })
            root.bodies = nb
            root._pushBody(id, nb[id])
        })
    }
    function anyOpen() { return _anyOpen }
    function collapseAll() {
        _anyOpen = false
        if (_ready) _js("__collapseAll()")
    }

    // Opaque floor. Main cross-fades this view against BucketView; without a
    // solid background the outgoing bucket header shows through for a few frames.
    Rectangle {
        anchors.fill: parent
        color: Theme.windowBg
        Behavior on color { ColorAnimation { duration: Theme.anim } }
    }

    property string _feedToken: ""

    // The feed page. Wrapped in a Loader so a Wayland remap (a workspace switch
    // away and back) that leaves QtWebEngine painting a black surface can be
    // shaken off by tearing the whole view down and rebuilding it, the only
    // thing that reliably works. State is round-tripped through the page.
    Loader {
        id: webLoader
        width: parent.width
        height: parent.height
        active: !root._reviving
        sourceComponent: WebEngineView {
            profile: PixelBlock.mailProfile()
            backgroundColor: Theme.windowBg
            url: "qrc:/qml/vendor/feed.html"
            // A click must not leave keyboard focus inside the page: a focused
            // WebEngineView eats plain-letter keys before the window Shortcuts
            // see them, and T/j/k go dead after one click. activeFocusOnPress:
            // false does the same, but on Qt 6.11 it swallows the click itself
            // (cards stop expanding, chips stop firing). The feed page has no
            // inputs, so whatever focus a click hands the view bounces straight
            // back to the app.
            onActiveFocusChanged: if (activeFocus) root.forceActiveFocus()
            // Arm the tracking-pixel blocker before the feed pulls any remote
            // image, main.cpp leaves it unarmed to keep Chromium off the
            // Inbox's start-up path.
            Component.onCompleted: PixelBlock.arm()

            onLoadingChanged: function (req) {
                if (req.status !== WebEngineView.LoadSucceededStatus) return
                root._ready = true
                root._feedToken = Mailbox.randomHex(16)
                root._js("__setToken(" + JSON.stringify(root._feedToken) + ")")
                root._js("__setDrLib(" + JSON.stringify(
                    (typeof DarkReaderJs === "string") ? DarkReaderJs : "") + ")")
                root._js("__setTheme(" + JSON.stringify(root._themeObj()) + ")")
                root._pushData()
                for (var id in root.bodies) root._pushBody(id, root.bodies[id])
                if (root._pendingRestore) {
                    root._js("__restore(" + JSON.stringify(root._pendingRestore) + ")")
                    root._pendingRestore = null
                    uncoverTimer.restart()
                } else {
                    root._covered = false
                }
            }

            onNavigationRequested: function (req) {
                var u = "" + req.url
                if (u.indexOf("feed:") === 0) {
                    req.reject()
                    var prefix = "feed:" + root._feedToken + "/"
                    if (!req.isMainFrame || root._feedToken.length === 0 || u.indexOf(prefix) !== 0)
                        return
                    var rest = u.substring(prefix.length)
                    if (rest.indexOf("openfull/") === 0)
                        win.openMessage(decodeURIComponent(rest.substring(9)))
                    else if (rest.indexOf("unsub/") === 0)
                        root.unsubId(decodeURIComponent(rest.substring(6)))
                    else if (rest.indexOf("trash/") === 0)
                        win.trashId(decodeURIComponent(rest.substring(6)))
                    else if (rest === "markall")
                        root.markAllRead()
                    else if (rest.indexOf("mark/") === 0)
                        root.markUpTo(decodeURIComponent(rest.substring(5)))
                    return
                }
                if (req.navigationType === WebEngineNavigationRequest.LinkClickedNavigation) {
                    win.openExternalUrl(req.url)
                    req.reject()
                    return
                }
                if (u !== "qrc:/qml/vendor/feed.html" && u.indexOf("about:srcdoc") !== 0 && u !== "about:blank")
                    req.reject()
            }
            onNewWindowRequested: function (req) { win.openExternalUrl(req.requestedUrl) }
        }
    }

    // Read the page's expand/scroll state back for Main.qml's Esc handler
    // (anyOpen must answer synchronously) and to persist the scroll watermark.
    Timer {
        interval: 400; repeat: true
        running: root.active && root._ready && !root._reviving
        onTriggered: root._js("__state()", function (s) {
            if (!s) return
            root._anyOpen = !!s.anyOpen
            if (s.mark) root.markUpTo(s.mark)
            if (typeof s.hi === "number" && s.hi >= 0) root.hi = s.hi
            var op = s.open || []
            for (var i = 0; i < op.length; i++)
                if (!root.bodies[op[i]]) root.retryBody(op[i])
        })
    }

    // --- QtWebEngine leaves a black GPU surface behind after its Wayland
    // surface is unmapped and remapped (a Hyprland workspace switch). Neither
    // Window.visibility nor expose events move on a workspace switch, the only
    // hint is the window losing focus for more than a moment. On the way back,
    // snapshot the page, rebuild the WebEngineView and put the page back.
    property bool _reviving: false
    property bool _covered: false
    property var _pendingRestore: null

    function _repaintCycle() {
        if (!_ready || !webLoader.item) { _covered = false; return }
        _covered = true
        _js("__state()", function (s) {
            root._pendingRestore = s || null
            root._ready = false
            root._reviving = true
            reviveTimer.restart()
        })
    }
    Timer { id: reviveTimer; interval: 60; onTriggered: root._reviving = false }
    Timer { id: uncoverTimer; interval: 200; onTriggered: root._covered = false }

    // Window hidden/minimised, or a bare workspace switch (SurfaceWatcher),
    // cover up, then snapshot + rebuild the page on the way back.
    WebRevive {
        window: Window.window
        onObscured: root._covered = true
        onNeedsRepaint: root._repaintCycle()
    }
    Rectangle {
        anchors.fill: parent
        z: 100
        visible: root._covered
        color: Theme.windowBg
    }
}
