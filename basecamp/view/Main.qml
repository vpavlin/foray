import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Foray in Basecamp: the household's lists, from the machines of the meshes
// this device is on.
//
// Written for the people who use the list, not for whoever runs the mesh: no
// addresses or mesh words in the main flow. The lists are found by asking the
// peers shrooms_core knows about (foray_core does the asking, since a view may
// not open a connection), and kept current by polling each list's changes.
Item {
    id: root
    anchors.fill: parent

    // --- palette: the Shrooms one, warmer for a household -----------------------
    readonly property color cVoid: "#0b0d0f"
    readonly property color cPanel: "#14181c"
    readonly property color cRaised: "#1b2026"
    readonly property color cLine: "#262d35"
    readonly property color cAsh: "#7d8791"
    readonly property color cBone: "#e2e7eb"
    readonly property color cPhosphor: "#35f0a0"
    readonly property color cAmber: "#f0b429"
    readonly property color cRust: "#e05252"
    readonly property color cViolet: "#9a7bff"
    readonly property color cSky: "#5aa9ff"

    property var bridge: typeof logos !== "undefined" ? logos : null
    readonly property bool haveCore: !!bridge && !!bridge.callModule

    function call(module, method, args) {
        if (!haveCore) return null
        var t = ""
        try { t = String(bridge.callModule(module, method, args || []) || "").trim() } catch (e) { return null }
        for (var i = 0; i < 2 && t.charAt(0) === '"'; i++) {
            try { t = String(JSON.parse(t)).trim() } catch (e2) { break }
        }
        if (t.charAt(0) !== "{" && t.charAt(0) !== "[") return null
        try { return JSON.parse(t) } catch (e3) { return null }
    }
    // A preference as kept: text. call() reads JSON only, so a plain value
    // ("due", a list's key) came back null and was never restored.
    function pref(key) {
        if (!haveCore) return ""
        var t = ""
        try { t = String(bridge.callModule("foray_core", "getPref", [key]) || "").trim() } catch (e) { return "" }
        for (var i = 0; i < 2 && t.charAt(0) === '"'; i++) {
            try { t = String(JSON.parse(t)) } catch (e2) { break }
        }
        return t
    }

    // --- kept on this machine (design §7.1) -------------------------------------
    //
    // The lists and each list as last read, shown at once while the network
    // catches up; and what was written while a list's machine did not answer,
    // sent when it does. The service still decides: nothing merges here.
    property var kept: ({})        // list key -> {items, asks, context, seq}
    property var outbox: []        // [{key, address, method, path, body}], oldest first
    function loadKept() {
        var k = null, o = null, l = null
        try { k = JSON.parse(pref("kept") || "{}") } catch (e) {}
        try { o = JSON.parse(pref("outbox") || "[]") } catch (e2) {}
        try { l = JSON.parse(pref("lists") || "[]") } catch (e3) {}
        root.kept = k || {}
        root.outbox = Array.isArray(o) ? o : []
        if (Array.isArray(l) && l.length > 0 && root.lists.length === 0) root.lists = l
    }
    function keep(key, d) {
        var k = Object.assign({}, root.kept)
        k[key] = d
        root.kept = k
        call("foray_core", "setPref", ["kept", JSON.stringify(k)])
    }
    function keepCurrent() {
        if (current !== null) keep(current.key, { items: items, asks: asks, context: context, seq: seq })
    }
    function saveOutbox() { call("foray_core", "setPref", ["outbox", JSON.stringify(root.outbox)]) }
    // Not an answer at all, as against the service saying no: only these wait.
    function unreachable(d) { return !d || /^(cannot reach|socket:|write:|read:)/.test(String(d.error || "")) }
    function waitingHere() {
        var n = 0
        for (var i = 0; i < outbox.length; i++) if (current !== null && outbox[i].key === current.key) n++
        return n
    }
    // A write, with its key: sent again it is applied once (design 7.1).
    // A core from before sendOnce (0.3.1) has no such method; plain send then.
    function newKey() { return "bc-" + Date.now().toString(36) + "-" + Math.floor(Math.random() * 1e9).toString(36) }
    function sendKeyed(address, method, path, body, key) {
        var d = call("foray_core", "sendOnce", [address, method, path, body, key])
        return d !== null ? d : call("foray_core", "send", [address, method, path, body])
    }
    // Oldest first; stops at the first that still finds no one.
    function flushOutbox() {
        if (outbox.length === 0) return
        var left = outbox.slice(), sent = false
        while (left.length > 0) {
            var w = left[0]
            var d = sendKeyed(w.address, w.method, w.path, w.body, w.id || newKey())
            if (unreachable(d)) break
            left.shift()
            sent = true
            if (d.error) root.said = "a change kept while offline was refused: " + explain(d.error)
        }
        root.outbox = left
        saveOutbox()
        if (sent) reloadList()
    }

    // --- finding the lists --------------------------------------------------------
    //
    // Every list on every machine that answered, as {key, address, machine, mesh,
    // name, title, session, counts}. A list is named by its machine and name
    // together, so two machines may each keep a "home".
    property var lists: []
    property string problem: ""

    function peersArg() {
        var st = call("shrooms_core", "status", [])
        if (!st || st.error) {
            root.problem = st && st.error ? "Shrooms is not running here: " + st.error
                                          : "Foray needs the Shrooms app installed in Basecamp."
            return ""
        }
        root.problem = ""
        var out = []
        // This machine may keep lists too.
        var ms = st.meshes || []
        for (var i = 0; i < ms.length; i++)
            if (ms[i].overlay && ms[i].disabled !== true) out.push((st.name || "this machine") + "|" + ms[i].label + "|" + ms[i].overlay)
        var ps = st.peers || []
        for (var j = 0; j < ps.length; j++)
            if (ps[j].online !== false && ps[j].overlay) out.push(ps[j].name + "|" + (ps[j].mesh || "") + "|" + ps[j].overlay)
        return out.join(";")
    }

    function readFound(found) {
        var out = []
        for (var i = 0; i < (found || []).length; i++) {
            var f = found[i], ls = (f.reply && f.reply.lists) || []
            for (var j = 0; j < ls.length; j++)
                out.push({ key: f.address + "/" + ls[j].name, address: f.address, machine: f.reply.machine || f.peer,
                           mesh: ls[j].mesh || f.mesh, name: ls[j].name, title: ls[j].title || ls[j].name,
                           session: ls[j].session || "", counts: ls[j].counts || {} })
        }
        out.sort(function (a, b) { return a.mesh === b.mesh ? (a.title < b.title ? -1 : 1) : (a.mesh < b.mesh ? -1 : 1) })
        return out
    }

    function findLists() {
        var arg = peersArg()
        if (arg === "") return
        var f = call("foray_core", "find", [arg])
        if (f === null) { root.problem = "Foray's core module is missing: install foray_core and restart Basecamp."; return }
        setLists(readFound(f))
    }
    // The lists found, once any are: until then the ones kept from last time
    // stay, rather than an empty screen while the machines are asked.
    function setLists(found) {
        if (found.length === 0) return
        root.lists = found
        call("foray_core", "setPref", ["lists", JSON.stringify(found)])
    }
    function pollFound() {
        var f = call("foray_core", "found", [])
        if (f !== null) {
            setLists(readFound(f))
            if (current === null && lists.length > 0) {
                var want = pref("last_list")
                var pick = lists[0]
                for (var i = 0; i < lists.length; i++) if (lists[i].key === want) pick = lists[i]
                openList(pick)
            }
        }
    }

    // --- starting a list ----------------------------------------------------------
    // A list is made by a machine that already keeps lists on a mesh, on that
    // mesh (POST /v1/lists): the view knows those from the lists it found.
    property bool makingList: false
    property int keeperPick: 0
    // Whether this device may give the new list an assistant there (its
    // owners, named on that machine), and whether it asked to.
    property bool canAssist: false
    property bool withAssistant: false
    function askCanAssist() {
        var ks = keepers()
        if (ks.length === 0) { root.canAssist = false; return }
        var me = call("foray_core", "get", [ks[Math.min(root.keeperPick, ks.length - 1)].address, "/v1/whoami"])
        root.canAssist = !!(me && me.can_assist)
        if (!root.canAssist) root.withAssistant = false
    }
    function keepers() {
        var seen = {}, out = []
        for (var i = 0; i < lists.length; i++) {
            var k = lists[i].address + "|" + lists[i].mesh
            if (seen[k]) continue
            seen[k] = true
            out.push({ address: lists[i].address, mesh: lists[i].mesh, machine: lists[i].machine })
        }
        return out
    }
    function makeList(title) {
        var ks = keepers()
        if (ks.length === 0 || String(title).trim() === "") return
        var k = ks[Math.min(root.keeperPick, ks.length - 1)]
        var d = call("foray_core", "send", [k.address, "POST", "/v1/lists",
                                            JSON.stringify({ title: String(title).trim(), assistant: root.canAssist && root.withAssistant })])
        if (!d || d.error) { root.said = d ? d.error : "no answer"; return }
        // The list was made; its assistant may not have been.
        root.said = d.assistant_error ? "The list is there, its assistant is not: " + d.assistant_error : ""
        root.makingList = false
        newListTitle.text = ""
        var made = { key: k.address + "/" + d.name, address: k.address, machine: k.machine, mesh: d.mesh || k.mesh,
                     name: d.name, title: d.title || d.name, session: d.session || "", counts: {} }
        root.lists = root.lists.concat([made])
        openList(made)
        findLists()
    }

    // --- the open list --------------------------------------------------------------
    property var current: null      // an entry of lists
    property var items: []
    property var asks: []
    property int seq: 0
    property string selectedId: ""
    property string said: ""
    // The list's pairing link and its QR, while it is shown.
    property var pairing: null
    // What the household tells its assistant about itself (GET .../context).
    property var context: ({})
    property bool editingContext: false
    property bool renamingList: false

    function listPath(sub) { return "/v1/lists/" + encodeURIComponent(current.name) + (sub || "") }
    function renameList(t) {
        if (current === null) return
        t = String(t).trim()
        if (t === "") return
        var d = call("foray_core", "send", [current.address, "PATCH", listPath(""), JSON.stringify({ title: t })])
        if (!d || d.error) { root.said = d ? d.error : "no answer"; return }
        root.said = ""
        root.renamingList = false
        renameListTitle.text = ""
        // A copy, so the title binding fires; the name (its id) never changes.
        var c = Object.assign({}, current, { title: d.title || t })
        root.current = c
        var ls = root.lists.slice()
        for (var i = 0; i < ls.length; i++)
            if (ls[i].key === c.key) ls[i] = Object.assign({}, ls[i], { title: c.title })
        root.lists = ls
        findLists()
    }
    function moveTargets() {
        var out = []
        if (current === null) return out
        for (var i = 0; i < lists.length; i++) {
            var l = lists[i]
            if (l.address === current.address && l.mesh === current.mesh && l.name !== current.name) out.push(l)
        }
        return out
    }
    function moveItem(id, target) {
        if (current === null || !target) return false
        // A change still waiting for the machine would be made to what the
        // move leaves behind: sent first, or the item stays.
        flushOutbox()
        var path = listPath("/items/" + id)
        if (outbox.some(function (o) { return o.key === current.key && (o.path + "/").indexOf(path + "/") === 0 })) {
            root.said = "not moved: your changes to it are not sent yet"
            return false
        }
        var d = sendKeyed(current.address, "POST", listPath("/items/" + id + "/move"), JSON.stringify({ to: target.name }), newKey())
        if (!d || d.error) { root.said = d ? explain(d.error) : "no answer"; return false }
        root.selectedId = ""
        root.said = "moved to " + (target.title || target.name)
        reloadList()
        findLists()
        return true
    }

    function openList(l) {
        // Unselected first: what was typed on the open item is saved to the list it is in.
        root.selectedId = ""
        root.current = l
        root.renamingList = false
        call("foray_core", "setPref", ["last_list", l.key])
        // As last read, at once; then only what changed since.
        var k = root.kept[l.key]
        if (k) {
            root.items = k.items || []
            root.asks = k.asks || []
            root.context = k.context || {}
            root.seq = k.seq || 0
            pollChanges()
        } else {
            root.items = []
            root.seq = 0
            reloadList()
        }
    }
    function reloadList() {
        if (current === null) return
        var d = call("foray_core", "get", [current.address, listPath("")])
        if (!d || d.error) { root.said = d ? d.error : "no answer"; return }
        root.items = d.items || []
        root.asks = d.asks || []
        root.context = d.context || {}
        root.seq = d.list ? d.list.seq : 0
        keepCurrent()
    }
    // What changed since the copy: each event is the whole item after it,
    // so items are replaced by id. A reset, or a seq that moved with no
    // events (the context, an ask), reads the list whole.
    function pollChanges() {
        if (current === null) return
        flushOutbox()
        var d = call("foray_core", "get", [current.address, listPath("/changes?since=" + root.seq)])
        if (!d || d.error || d.seq === root.seq) return
        var ev = d.events || []
        if (d.reset || ev.length === 0) { reloadList(); return }
        var its = root.items.slice()
        for (var i = 0; i < ev.length; i++) {
            if (!ev[i].item) continue
            var at = -1
            for (var j = 0; j < its.length; j++) if (its[j].id === ev[i].item.id) { at = j; break }
            if (at >= 0) its[at] = ev[i].item; else its.push(ev[i].item)
        }
        root.items = its
        root.seq = d.seq
        keepCurrent()
    }
    function write(method, sub, body) {
        var id = newKey()
        var d = sendKeyed(current.address, method, listPath(sub), JSON.stringify(body), id)
        // The list's machine did not answer: kept, and sent when it does,
        // with the same key: it may have been applied, only its answer lost.
        if (unreachable(d) && method !== "PUT") {
            var o = root.outbox.slice()
            o.push({ id: id, key: current.key, address: current.address, method: method, path: listPath(sub), body: JSON.stringify(body) })
            root.outbox = o
            saveOutbox()
            root.said = ""
            return { waiting: true }
        }
        if (!d || d.error) { root.said = d ? explain(d.error) : "no answer"; return null }
        root.said = ""
        reloadList()
        return d
    }

    // Markdown as the assistant writes it — **bold**, lists, links, code —
    // made into the rich text a Text shows. By hand rather than Qt's
    // MarkdownText, which colours links from the application palette
    // (unreadable here) and would fetch images from wherever they point:
    // comments and answers come from models and other agents. Images become
    // their alt text, raw HTML shows as text, and only http(s) and basecamp://
    // links are links.
    function mdToHtml(src, linkColor) {
        function esc(t) { return t.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;") }
        // Links become placeholders before emphasis, so a "_" or "__" in an
        // address (base64url is full of them) is never read as italics or bold
        // inside it; put back last.
        function inline(t) {
            var codes = [], links = []
            t = t.replace(/`([^`]+)`/g, function (m, c) { codes.push(c); return "\u0000" + (codes.length - 1) + "\u0000" })
            t = esc(t)
            t = t.replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
            function link(href, label) {
                links.push('<a href="' + href + '"><span style="color:' + linkColor + '">' + label + '</span></a>')
                return "\u0001" + (links.length - 1) + "\u0001"
            }
            // http(s), and basecamp:// — Basecamp's own links, which go through
            // its chooser and consent (an app's intent, or an app).
            t = t.replace(/\[([^\]]+)\]\(((?:https?|basecamp):\/\/[^)\s]+)\)/g, function (m, label, href) { return link(href, label) })
            t = t.replace(/(^|[\s(])((?:https?|basecamp):\/\/[^\s<)]*[^\s<).,;:!?])/g, function (m, pre, href) {
                var bc = href.match(/^basecamp:\/\/(intent|app)\/([\w.-]+)/)
                return pre + link(href, bc ? "Basecamp: " + bc[2] : href)
            })
            t = t.replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>").replace(/__([^_]+)__/g, "<b>$1</b>")
            t = t.replace(/(^|[^\w*])\*([^*\s][^*]*)\*/g, "$1<i>$2</i>").replace(/(^|\W)_([^_\s][^_]*)_(?=\W|$)/g, "$1<i>$2</i>")
            t = t.replace(/~~([^~]+)~~/g, "<s>$1</s>")
            t = t.replace(/\u0000(\d+)\u0000/g, function (m, i) { return "<code>" + esc(codes[+i]) + "</code>" })
            return t.replace(/\u0001(\d+)\u0001/g, function (m, i) { return links[+i] })
        }
        var lines = (src || "").replace(/\r/g, "").split("\n"), out = [], para = [], list = null, code = null
        function flushPara() { if (para.length) { out.push("<p>" + para.map(inline).join("<br>") + "</p>"); para = [] } }
        function closeList() { if (list) { out.push("</" + list + ">"); list = null } }
        for (var i = 0; i < lines.length; i++) {
            var l = lines[i], m
            if (code !== null) {
                if (/^\s*```/.test(l)) { out.push("<pre>" + esc(code.join("\n")) + "</pre>"); code = null } else code.push(l)
                continue
            }
            if (/^\s*```/.test(l)) { flushPara(); closeList(); code = []; continue }
            if (/^\s*$/.test(l)) { flushPara(); closeList(); continue }
            if ((m = l.match(/^(#{1,6})\s+(.*)$/))) { flushPara(); closeList(); out.push("<p><b>" + inline(m[2]) + "</b></p>"); continue }
            if ((m = l.match(/^\s*[-*+]\s+(.*)$/)) || (m = l.match(/^\s*\d+[.)]\s+(.*)$/))) {
                var kind = /^\s*\d/.test(l) ? "ol" : "ul"
                flushPara()
                if (list !== kind) { closeList(); out.push("<" + kind + ">"); list = kind }
                out.push("<li>" + inline(m[1]) + "</li>")
                continue
            }
            if (list && /^\s{2,}\S/.test(l) && out.length && /<\/li>$/.test(out[out.length - 1])) {
                out[out.length - 1] = out[out.length - 1].replace(/<\/li>$/, "<br>" + inline(l.trim()) + "</li>"); continue
            }
            closeList(); para.push(l)
        }
        if (code !== null) out.push("<pre>" + esc(code.join("\n")) + "</pre>")
        flushPara(); closeList()
        return out.join("")
    }
    // Helpers as lines, "machine/session — what for", and back.
    function helpersText(hs) {
        return (hs || []).map(function (h) { return h.agent + (h["for"] ? " — " + h["for"] : "") }).join("\n")
    }
    function parseHelpers(text) {
        var out = []
        String(text || "").split("\n").forEach(function (line) {
            var m = line.trim().match(/^(\S+\/\S+)\s*(?:[—–:-]\s*(.*))?$/)
            if (m) out.push({ agent: m[1], "for": (m[2] || "").trim() })
        })
        return out
    }
    // Who a help request goes to: "" leaves it to the assistant.
    property string helpTo: ""

    // Through foray_core: Basecamp's sandbox stops a view opening a remote
    // address itself. Should that fail too, the link is copied instead.
    function openLink(link) {
        if (!/^(https?|basecamp):\/\//.test(link)) return
        var r = call("foray_core", "openUrl", [link])
        if (r && !r.error) { root.said = ""; return }
        copyText(link)
        root.said = "could not open the link — copied it: " + link
    }
    // An item's reference for an agent: one line, its address on the mesh.
    // GET it and the agent has the item, its title and how to change it.
    function itemRef(it) {
        var a = String(current.address)
        var host = a.indexOf(":") >= 0 ? "[" + a + "]" : a
        return "http://" + host + ":7389/v1/lists/" + encodeURIComponent(current.name) + "/items/" + it.id
    }
    function copyText(t) {
        clipHelper.text = t; clipHelper.selectAll(); clipHelper.copy(); clipHelper.text = ""
    }
    TextEdit { id: clipHelper; visible: false }

    // Read-only, selectable and copyable — a draft is for pasting.
    component MdText: TextArea {
        property string source: ""
        text: root.mdToHtml(source, root.cSky)
        textFormat: TextEdit.RichText
        readOnly: true; selectByMouse: true; wrapMode: TextEdit.Wrap
        color: cBone; font.pixelSize: 13
        padding: 0; leftPadding: 0; rightPadding: 0; topPadding: 0; bottomPadding: 0
        background: null
        onLinkActivated: (link) => root.openLink(link)
        // A hand over a link, as anywhere else links are.
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.NoButton
            cursorShape: parent.hoveredLink ? Qt.PointingHandCursor : Qt.IBeamCursor
        }
    }

    // A due date the way people set one: a chip for the usual days, a month
    // to click a day in, or typed (2026-11-20, or with a time in RFC 3339).
    // Typing a date was the only way, and nobody wants to type a date.
    // Inline rather than a Popup: it opens under the chips, in the pane.
    component DuePicker: ColumnLayout {
        id: dp
        property string value: ""
        signal picked(string due)
        property bool calendarOpen: false
        property int shownYear: 2000
        property int shownMonth: 0
        spacing: 6
        // Typing breaks the field's binding; a picked day must still show.
        onValueChanged: dueTyped.text = value
        readonly property alias typed: dueTyped.text
        // What was typed is forgotten: the value alone does that only when it changes.
        function reset() { dueTyped.text = Qt.binding(function () { return dp.value }) }
        function toggleCalendar() {
            var m = value.match(/^(\d{4})-(\d\d)-\d\d/)
            var t = m ? new Date(+m[1], +m[2] - 1, 1) : root.now()
            shownYear = t.getFullYear(); shownMonth = t.getMonth()
            calendarOpen = !calendarOpen
        }
        function shift(n) {
            var t = new Date(shownYear, shownMonth + n, 1)
            shownYear = t.getFullYear(); shownMonth = t.getMonth()
        }
        function pick(day) {
            calendarOpen = false
            picked(day === "" ? "" : root.withDay(day, value))
        }
        Flow {
            Layout.fillWidth: true
            spacing: 6
            Repeater {
                model: [["today", "today"], ["tomorrow", "tomorrow"], ["weekend", "this weekend"], ["nextweek", "next week"]]
                delegate: Rectangle {
                    radius: 11; implicitHeight: 22; implicitWidth: chipLabel.implicitWidth + 18
                    color: "transparent"
                    border.color: dp.value.slice(0, 10) === root.quickDay(modelData[0]) ? cPhosphor : cLine
                    Text { id: chipLabel; anchors.centerIn: parent; text: modelData[1]; color: cBone; font.pixelSize: 11 }
                    MouseArea { objectName: dp.objectName + "-chip-" + modelData[0]; anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor; onClicked: dp.pick(root.quickDay(modelData[0])) }
                }
            }
            Rectangle {
                radius: 11; implicitHeight: 22; implicitWidth: calLabel.implicitWidth + 18
                color: dp.calendarOpen ? cRaised : "transparent"; border.color: dp.calendarOpen ? cSky : cLine
                Text { id: calLabel; anchors.centerIn: parent; text: "pick a day ▾"; color: cSky; font.pixelSize: 11 }
                MouseArea { objectName: dp.objectName + "-calendar"; anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor; onClicked: dp.toggleCalendar() }
            }
            Rectangle {
                visible: dp.value !== ""
                radius: 11; implicitHeight: 22; implicitWidth: clearLabel.implicitWidth + 18
                color: "transparent"; border.color: cLine
                Text { id: clearLabel; anchors.centerIn: parent; text: "clear"; color: cAsh; font.pixelSize: 11 }
                MouseArea { objectName: dp.objectName + "-chip-clear"; anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor; onClicked: dp.pick("") }
            }
        }
        Rectangle {
            visible: dp.calendarOpen
            implicitWidth: calGrid.implicitWidth + 16; implicitHeight: calCol.implicitHeight + 16
            radius: 8; color: cRaised; border.color: cLine
            ColumnLayout {
                id: calCol
                anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
                anchors.margins: 8
                spacing: 4
                RowLayout {
                    Layout.fillWidth: true
                    Text { text: "‹"; color: cSky; font.pixelSize: 16; leftPadding: 4; rightPadding: 8
                           MouseArea { objectName: dp.objectName + "-prev"; anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: dp.shift(-1) } }
                    Text {
                        objectName: dp.objectName + "-month"
                        Layout.fillWidth: true; horizontalAlignment: Text.AlignHCenter
                        // The standalone name: "MMMM" gives the genitive in
                        // Czech ("listopadu"), which is wrong on its own.
                        text: Qt.locale().standaloneMonthName(dp.shownMonth, Locale.LongFormat) + " " + dp.shownYear
                        color: cBone; font.pixelSize: 12
                    }
                    Text { text: "›"; color: cSky; font.pixelSize: 16; leftPadding: 8; rightPadding: 4
                           MouseArea { objectName: dp.objectName + "-next"; anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: dp.shift(1) } }
                }
                Grid {
                    id: calGrid
                    columns: 7; spacing: 2
                    Repeater {
                        model: 7
                        delegate: Text {
                            width: 30; horizontalAlignment: Text.AlignHCenter
                            text: Qt.locale().dayName((Qt.locale().firstDayOfWeek + index) % 7, Locale.ShortFormat)
                            color: cAsh; font.pixelSize: 10
                        }
                    }
                    Repeater {
                        model: dp.calendarOpen ? root.calDays(dp.shownYear, dp.shownMonth) : []
                        delegate: Rectangle {
                            readonly property bool chosen: modelData.iso === dp.value.slice(0, 10)
                            width: 30; height: 24; radius: 6
                            color: chosen ? cPanel : "transparent"
                            border.color: chosen ? cPhosphor : (modelData.iso === root.isoDay(root.now()) ? cSky : "transparent")
                            Text { anchors.centerIn: parent; text: modelData.day; color: modelData.inMonth ? cBone : cLine; font.pixelSize: 12 }
                            MouseArea { objectName: dp.objectName + "-day-" + modelData.iso; anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor; onClicked: dp.pick(modelData.iso) }
                        }
                    }
                }
            }
        }
        RowLayout {
            Layout.fillWidth: true
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 26; radius: 6; color: cRaised; border.color: dueTyped.activeFocus ? cPhosphor : cLine
                TextInput {
                    id: dueTyped
                    objectName: dp.objectName + "-typed"
                    anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                    verticalAlignment: TextInput.AlignVCenter
                    color: cBone; font.pixelSize: 12; clip: true
                    text: dp.value
                    onEditingFinished: if (text.trim() !== dp.value) dp.picked(text.trim())
                    Text { visible: !parent.text; text: "or type 2026-11-20, or 2026-11-20T09:00:00+01:00"; color: cLine; font.pixelSize: 12
                           width: parent.width; elide: Text.ElideRight; anchors.verticalCenter: parent.verticalCenter }
                }
            }
            Text { visible: dp.value !== ""; text: root.dueText(dp.value); color: cAsh; font.pixelSize: 11 }
        }
    }

    function itemById(id) {
        for (var i = 0; i < items.length; i++) if (items[i].id === id) return items[i]
        return null
    }
    readonly property var selected: selectedId === "" ? null : itemById(selectedId)

    // What shows, in order: what to do (soonest due first), waiting, the inbox,
    // and what is done, folded.
    property bool showDone: false
    // How the list is ordered and grouped; each device keeps its own.
    property string sortBy: "due"     // due, created, updated, title
    property string groupBy: "state"  // state, none, who, tag
    function setView(sort, group) {
        sortBy = sort; groupBy = group
        call("foray_core", "setPref", ["sort", sort])
        call("foray_core", "setPref", ["group", group])
    }
    Component.onCompleted: {
        loadKept()
        // The last list, as kept, before any machine is asked.
        var want = pref("last_list")
        for (var i = 0; i < lists.length; i++) if (lists[i].key === want && kept[want]) { openList(lists[i]); break }
        var s = pref("sort"), g = pref("group")
        if (["due", "created", "updated", "title"].indexOf(s) >= 0) sortBy = s
        if (["state", "none", "who", "tag"].indexOf(g) >= 0) groupBy = g
        var p = pref("panes").split(",")
        if (p.length === 2 && +p[0] > 0 && +p[1] > 0) { leftWidth = +p[0]; rightWidth = +p[1] }
    }
    function dueKey(it) { return it.due ? it.due : "9999" }
    function cmp(a, b) {
        function by(x, y) { return x < y ? -1 : (x > y ? 1 : 0) }
        switch (sortBy) {
        case "created": return by(b.created || "", a.created || "")          // newest first
        case "updated": return by(b.updated || "", a.updated || "")          // last changed first
        case "title": return String(a.title).localeCompare(String(b.title), Qt.locale().name)
        default: return by(dueKey(a), dueKey(b)) || by(b.updated || "", a.updated || "")
        }
    }
    // Waiting on them: the assistant's last word on it is a question.
    function needsYou(it) {
        var c = it.comments || []
        if (!c.length || !current || it.state === "done" || it.state === "dropped") return false
        var last = c[c.length - 1]
        return last.by === current.session && /\?\s*$/.test(last.text || "")
    }
    readonly property var rows: {
        var out = []
        function push(label, list, folded, key) {
            if (list.length === 0) return
            list.sort(cmp)
            out.push({ header: true, label: label, count: list.length, state: key })
            if (!folded) for (var i = 0; i < list.length; i++) out.push({ header: false, item: list[i] })
        }
        var active = items.filter(function (it) { return it.state === "inbox" || it.state === "open" || it.state === "waiting" })
        var needs = active.filter(needsYou)
        push("Needs you", needs, false, "needs")
        var rest = active.filter(function (it) { return !needsYou(it) })
        if (groupBy === "none") {
            push("To do", rest, false, "open")
        } else if (groupBy === "who" || groupBy === "tag") {
            var groups = {}, order = []
            rest.forEach(function (it) {
                var keys = groupBy === "who" ? [it.who || ""] : ((it.tags && it.tags.length) ? it.tags : [""])
                keys.forEach(function (k) {
                    if (!groups[k]) { groups[k] = []; order.push(k) }
                    groups[k].push(it)
                })
            })
            order.sort(function (x, y) { return x === "" ? 1 : (y === "" ? -1 : x.localeCompare(y)) })
            order.forEach(function (k) {
                push(k !== "" ? (groupBy === "tag" ? "#" + k : k) : (groupBy === "who" ? "Anyone" : "No tag"), groups[k], false, groupBy + ":" + k)
            })
        } else {
            push("New", rest.filter(function (it) { return it.state === "inbox" }), false, "inbox")
            push("To do", rest.filter(function (it) { return it.state === "open" }), false, "open")
            push("Waiting", rest.filter(function (it) { return it.state === "waiting" }), false, "waiting")
        }
        push("Done", items.filter(function (it) { return it.state === "done" }), !showDone, "done")
        return out
    }
    readonly property int pendingSuggestions: items.filter(function (it) { return it.state === "suggested" }).length

    // The view's "now". The harness fixes it, so what "this weekend" means
    // can be checked on any day of the week.
    property var clock: null
    function now() { return clock ? new Date(clock.getTime()) : new Date() }
    function isoDay(t) {
        function two(n) { return (n < 10 ? "0" : "") + n }
        return t.getFullYear() + "-" + two(t.getMonth() + 1) + "-" + two(t.getDate())
    }
    // The day a date chip means. "This weekend" is the coming Saturday, or
    // today when it is already the weekend; "next week" is the next Monday.
    function quickDay(kind) {
        var t = now(), dow = t.getDay(), add = 0
        t.setHours(12, 0, 0, 0)
        if (kind === "tomorrow") add = 1
        else if (kind === "weekend") add = dow === 0 ? 0 : 6 - dow
        else if (kind === "nextweek") add = dow === 0 ? 1 : 8 - dow
        t.setDate(t.getDate() + add)
        return isoDay(t)
    }
    // A day picked for a due that had a time keeps the time: moving a 9:00
    // appointment to Friday should not drop the 9:00.
    function withDay(day, old) {
        return /^\d{4}-\d\d-\d\dT/.test(old || "") ? day + old.slice(10) : day
    }
    // A month as the calendar shows it: six weeks from the locale's first
    // day of the week, the days of the months either side included.
    function calDays(year, month) {
        var off = (new Date(year, month, 1).getDay() - Qt.locale().firstDayOfWeek + 7) % 7, out = []
        for (var i = 0; i < 42; i++) {
            var t = new Date(year, month, 1 - off + i, 12)
            out.push({ iso: isoDay(t), day: t.getDate(), inMonth: t.getMonth() === month })
        }
        return out
    }

    // --- adding -----------------------------------------------------------------
    //
    // What needs doing goes in as typed, with its context, as the item's
    // notes and without a title: the service titles it with the first words
    // and the list's session names it when it triages. A title from More… is
    // the person's, and the session leaves it alone.
    property bool addingMore: false
    property string addDue: ""
    function captureBody(words, title, due, who, tags) {
        var b = {}
        if (String(words || "").trim() !== "") b.notes = String(words).trim()
        if (String(title || "").trim() !== "") b.title = String(title).trim()
        if (!b.notes && !b.title) return null
        if (String(due || "").trim() !== "") b.due = String(due).trim()
        if (String(who || "").trim() !== "") b.who = String(who).trim()
        var ts = String(tags || "").split(",").map(function (t) { return t.trim() }).filter(function (t) { return t !== "" })
        if (ts.length) b.tags = ts
        return b
    }
    function addCaptured() {
        if (current === null) return
        var b = captureBody(capture.text, moreTitle.text, root.addDue, moreWho.text, moreTags.text)
        if (!b) return
        // Refused, the words stay, to fix and send again.
        if (!root.write("POST", "/items", b)) return
        capture.text = ""; moreTitle.text = ""; moreWho.text = ""; moreTags.text = ""
        root.addDue = ""
    }
    // A service from before items could be words alone refuses them with
    // its own words, which do not say what to do.
    function explain(e) {
        if (/needs a title/.test(String(e)))
            return "This list's machine runs an older Foray, which needs a title: give one under More…, or update Foray on " + (current ? current.machine : "that machine") + "."
        return e
    }
    // A title the service made from the first words, until the list's
    // session names it.
    function provisional(it) { return !!it && it.title_by === "auto" }

    // "today", "tomorrow", "Tue 14 Oct", from a due date or date-time.
    function dueText(d) {
        if (!d) return ""
        var t = new Date(d.length === 10 ? d + "T12:00:00" : d)
        if (isNaN(t.getTime())) return d
        var today = now(); today.setHours(12, 0, 0, 0)
        var day = new Date(t.getTime()); day.setHours(12, 0, 0, 0)
        var diff = Math.round((day - today) / 86400000)
        var s = diff === 0 ? "today" : diff === 1 ? "tomorrow" : diff === -1 ? "yesterday"
              : day.toLocaleDateString(Qt.locale(), "ddd d MMM")
        if (d.length > 10) s += " " + t.toLocaleTimeString(Qt.locale(), "HH:mm")
        return s
    }
    function overdue(it) {
        if (!it.due || it.state === "done" || it.state === "dropped") return false
        var t = new Date(it.due.length === 10 ? it.due + "T23:59:59" : it.due)
        return t < now()
    }
    // Who said it, as a person would read it: the session is "the assistant".
    function byText(by) {
        if (!by) return ""
        if (current && by === current.session) return "assistant"
        return String(by).split(".")[0]
    }

    Timer { interval: 900; running: true; repeat: false; onTriggered: root.findLists() }
    Timer { interval: 20000; running: true; repeat: true; onTriggered: root.findLists() }
    Timer { interval: 1200; running: true; repeat: true; onTriggered: { root.pollFound() } }
    Timer { interval: 3000; running: root.current !== null; repeat: true; onTriggered: root.pollChanges() }

    // --- the page ------------------------------------------------------------------
    Rectangle { anchors.fill: parent; color: cVoid }

    // Three panes the dividers between resize; each device keeps its widths.
    property real leftWidth: 230
    property real rightWidth: 380
    function savePanes() {
        call("foray_core", "setPref", ["panes", Math.round(listsPane.width) + "," + Math.round(itemPane.width)])
    }

    SplitView {
        id: panes
        anchors.fill: parent
        anchors.margins: 18
        orientation: Qt.Horizontal
        onResizingChanged: if (!resizing) root.savePanes()
        handle: Item {
            implicitWidth: 16
            Rectangle {
                anchors.centerIn: parent
                width: 2; height: 44; radius: 1
                color: SplitHandle.pressed ? cPhosphor : (SplitHandle.hovered ? cAsh : cLine)
            }
        }

        // The lists, by mesh.
        ColumnLayout {
            id: listsPane
            SplitView.preferredWidth: root.leftWidth
            SplitView.minimumWidth: 140
            SplitView.maximumWidth: 480
            spacing: 8
            Text { text: "Foray"; color: cBone; font.pixelSize: 24; font.weight: Font.DemiBold }
            Text {
                visible: root.problem !== ""
                text: root.problem
                color: cAmber; font.pixelSize: 12; wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }
            Text {
                visible: root.problem === "" && root.lists.length === 0
                text: "Looking for lists on your machines…"
                color: cAsh; font.pixelSize: 12; wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }
            Repeater {
                model: root.lists
                delegate: Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: listCol.implicitHeight + 18
                    radius: 10
                    color: root.current && root.current.key === modelData.key ? cRaised : cPanel
                    border.color: root.current && root.current.key === modelData.key ? cPhosphor : cLine
                    ColumnLayout {
                        id: listCol
                        anchors.fill: parent; anchors.margins: 9
                        spacing: 2
                        Text { text: modelData.title; color: cBone; font.pixelSize: 16 }
                        Text {
                            text: (modelData.counts.open || 0) + " to do"
                                  + (modelData.counts.inbox ? " · " + modelData.counts.inbox + " new" : "")
                                  + " · " + modelData.mesh
                            color: cAsh; font.pixelSize: 11
                        }
                    }
                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.openList(modelData) }
                }
            }
            Text {
                visible: root.lists.length > 0 && !root.makingList
                text: "+ new list"
                color: cSky; font.pixelSize: 12
                MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: { root.keeperPick = 0; root.withAssistant = false; root.makingList = true; root.askCanAssist(); newListTitle.forceActiveFocus() } }
            }
            ColumnLayout {
                visible: root.makingList
                Layout.fillWidth: true
                spacing: 6
                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 36; radius: 8
                    color: cPanel; border.color: newListTitle.activeFocus ? cPhosphor : cLine
                    TextInput {
                        id: newListTitle
                        objectName: "newListTitle"
                        anchors.fill: parent; anchors.leftMargin: 10; anchors.rightMargin: 10
                        color: cBone; font.pixelSize: 14; clip: true
                        verticalAlignment: TextInput.AlignVCenter
                        onAccepted: root.makeList(text)
                        Text { visible: !parent.text; text: "Name of the new list"; color: cAsh; font.pixelSize: 14; anchors.verticalCenter: parent.verticalCenter }
                    }
                }
                // Where it lives, when lists come from more than one place.
                Repeater {
                    model: root.makingList && root.keepers().length > 1 ? root.keepers() : []
                    delegate: Text {
                        text: (index === root.keeperPick ? "● " : "○ ") + modelData.mesh + " · " + modelData.machine
                        color: index === root.keeperPick ? cBone : cAsh; font.pixelSize: 11
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: { root.keeperPick = index; root.askCanAssist() } }
                    }
                }
                Text {
                    visible: root.canAssist
                    text: (root.withAssistant ? "☑ " : "☐ ") + "with an assistant"
                    color: root.withAssistant ? cBone : cAsh; font.pixelSize: 12
                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.withAssistant = !root.withAssistant }
                }
                RowLayout {
                    Text {
                        text: "create"
                        color: newListTitle.text.trim() !== "" ? cPhosphor : cAsh; font.pixelSize: 12
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.makeList(newListTitle.text) }
                    }
                    Text {
                        text: "cancel"
                        color: cAsh; font.pixelSize: 12
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: { root.makingList = false; newListTitle.text = "" } }
                    }
                }
                Text { visible: root.said !== ""; text: root.said; color: cRust; font.pixelSize: 11; wrapMode: Text.WordWrap; Layout.fillWidth: true }
                Text {
                    text: "Everyone on " + (root.keepers().length ? root.keepers()[Math.min(root.keeperPick, root.keepers().length - 1)].mesh : "the mesh") + " will see it." + (root.withAssistant ? " Its assistant runs on " + (root.keepers().length ? root.keepers()[Math.min(root.keeperPick, root.keepers().length - 1)].machine : "its machine") + " and uses the model budget." : "")
                    color: cAsh; font.pixelSize: 10; wrapMode: Text.WordWrap
                    Layout.fillWidth: true
                }
            }
            Item { Layout.fillHeight: true }
        }

        // The list.
        ColumnLayout {
            SplitView.fillWidth: true
            SplitView.minimumWidth: 320
            spacing: 10
            visible: root.current !== null

            RowLayout {
                Layout.fillWidth: true
                Text { text: root.current ? root.current.title : ""; color: cBone; font.pixelSize: 22 }
                Item { Layout.fillWidth: true }
                Text {
                    text: "rename"
                    color: cSky; font.pixelSize: 12
                    MouseArea {
                        anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            root.renamingList = !root.renamingList
                            renameListTitle.text = root.current ? (root.current.title || "") : ""
                        }
                    }
                }
                Text {
                    visible: root.current !== null && root.current.session !== ""
                    text: (root.context.place || root.context.notes) ? "about us" : "tell the assistant about you"
                    color: (root.context.place || root.context.notes) ? cSky : cAmber; font.pixelSize: 12
                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.editingContext = true }
                }
                Text {
                    text: "add a phone"
                    color: cSky; font.pixelSize: 12
                    MouseArea {
                        anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            var p = root.call("foray_core", "get", [root.current.address, root.listPath("/pair")])
                            root.pairing = (p && !p.error) ? p : null
                            if (!p || p.error) root.said = p ? p.error : "no answer"
                        }
                    }
                }
                Text {
                    visible: root.pendingSuggestions > 0
                    text: root.pendingSuggestions + " suggestion" + (root.pendingSuggestions > 1 ? "s" : "") + " with the assistant"
                    color: cViolet; font.pixelSize: 11
                }
            }

            ColumnLayout {
                visible: root.renamingList
                Layout.fillWidth: true
                spacing: 6
                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 36; radius: 8
                    color: cPanel; border.color: renameListTitle.activeFocus ? cPhosphor : cLine
                    TextInput {
                        id: renameListTitle
                        objectName: "renameListTitle"
                        anchors.fill: parent; anchors.leftMargin: 10; anchors.rightMargin: 10
                        color: cBone; font.pixelSize: 14; clip: true
                        verticalAlignment: TextInput.AlignVCenter
                        onAccepted: root.renameList(text)
                        Text { visible: !parent.text; text: "New title"; color: cAsh; font.pixelSize: 14; anchors.verticalCenter: parent.verticalCenter }
                    }
                }
                RowLayout {
                    Text {
                        text: "save"
                        color: renameListTitle.text.trim() !== "" ? cPhosphor : cAsh; font.pixelSize: 12
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.renameList(renameListTitle.text) }
                    }
                    Text {
                        text: "cancel"
                        color: cAsh; font.pixelSize: 12
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: { root.renamingList = false; renameListTitle.text = "" } }
                    }
                }
            }

            // Somebody's agent wants to suggest things.
            Repeater {
                model: root.asks
                delegate: Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: askRow.implicitHeight + 14
                    radius: 8; color: cPanel; border.color: cAmber
                    RowLayout {
                        id: askRow
                        anchors.fill: parent; anchors.margins: 7
                        Text {
                            text: modelData.from + " wants to suggest things for this list" + (modelData.title ? " — “" + modelData.title + "”" : "")
                            color: cBone; font.pixelSize: 12; wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }
                        Text { text: "allow"; color: cPhosphor; font.pixelSize: 12
                               MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.write("POST", "/allow", { from: modelData.from }) } }
                        Text { text: "ignore"; color: cAsh; font.pixelSize: 12
                               MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.write("POST", "/ignore", { from: modelData.from }) } }
                    }
                }
            }

            // Add: what needs doing, in words, with its context. A title box
            // made people write a title and drop the context, or write the
            // context and get an item nobody could find in the list.
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: Math.min(Math.max(capture.implicitHeight, 44), 160)
                radius: 10
                color: cPanel; border.color: capture.activeFocus ? cPhosphor : cLine
                RowLayout {
                    anchors.fill: parent; anchors.leftMargin: 2; anchors.rightMargin: 8
                    ScrollView {
                        Layout.fillWidth: true; Layout.fillHeight: true
                        TextArea {
                            id: capture
                            objectName: "capture"
                            wrapMode: TextEdit.Wrap; selectByMouse: true
                            color: cBone; font.pixelSize: 15
                            background: null
                            placeholderTextColor: cAsh
                            placeholderText: root.current && root.current.session !== ""
                                             ? "What needs doing? Add the context — the list's assistant names it."
                                             : "What needs doing? Add the context — its first words are its title."
                            // Enter adds, as it did when this was one line;
                            // Shift+Enter is a new line. Ctrl+Enter adds too.
                            Keys.onPressed: (event) => {
                                if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && !(event.modifiers & Qt.ShiftModifier)) {
                                    root.addCaptured()
                                    event.accepted = true
                                }
                            }
                        }
                    }
                    Text { text: "Add"; color: capture.text.trim() !== "" || moreTitle.text.trim() !== "" ? cPhosphor : cAsh; font.pixelSize: 14
                           Layout.alignment: Qt.AlignVCenter
                           MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.addCaptured() } }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                Text {
                    text: root.addingMore ? "Less" : "More…"
                    color: cSky; font.pixelSize: 12
                    MouseArea { objectName: "more"; anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.addingMore = !root.addingMore }
                }
                Item { Layout.fillWidth: true }
                Text { text: "Enter adds · Shift+Enter for a new line"; color: cLine; font.pixelSize: 10 }
            }
            // All optional. A title given here is the person's: the
            // assistant does not rename it.
            GridLayout {
                visible: root.addingMore
                Layout.fillWidth: true
                columns: 2; columnSpacing: 10; rowSpacing: 6
                Text { text: "title"; color: cAsh; font.pixelSize: 12 }
                Rectangle {
                    Layout.fillWidth: true; implicitHeight: 28; radius: 6; color: cPanel; border.color: moreTitle.activeFocus ? cPhosphor : cLine
                    TextInput {
                        id: moreTitle
                        objectName: "moreTitle"
                        anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                        verticalAlignment: TextInput.AlignVCenter
                        color: cBone; font.pixelSize: 13; clip: true
                        onAccepted: root.addCaptured()
                        Text { visible: !parent.text; text: "leave it to the assistant"; color: cLine; font.pixelSize: 13; anchors.verticalCenter: parent.verticalCenter }
                    }
                }
                Text { text: "due"; color: cAsh; font.pixelSize: 12; Layout.alignment: Qt.AlignTop; Layout.topMargin: 3 }
                DuePicker {
                    objectName: "addDue"
                    Layout.fillWidth: true
                    value: root.addDue
                    onPicked: (due) => root.addDue = due
                }
                Text { text: "who"; color: cAsh; font.pixelSize: 12 }
                Rectangle {
                    Layout.fillWidth: true; implicitHeight: 28; radius: 6; color: cPanel; border.color: moreWho.activeFocus ? cPhosphor : cLine
                    TextInput {
                        id: moreWho
                        objectName: "moreWho"
                        anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                        verticalAlignment: TextInput.AlignVCenter
                        color: cBone; font.pixelSize: 13; clip: true
                        onAccepted: root.addCaptured()
                        Text { visible: !parent.text; text: "anyone"; color: cLine; font.pixelSize: 13; anchors.verticalCenter: parent.verticalCenter }
                    }
                }
                Text { text: "tags"; color: cAsh; font.pixelSize: 12 }
                Rectangle {
                    Layout.fillWidth: true; implicitHeight: 28; radius: 6; color: cPanel; border.color: moreTags.activeFocus ? cPhosphor : cLine
                    TextInput {
                        id: moreTags
                        objectName: "moreTags"
                        anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                        verticalAlignment: TextInput.AlignVCenter
                        color: cBone; font.pixelSize: 13; clip: true
                        onAccepted: root.addCaptured()
                        Text { visible: !parent.text; text: "car, shopping"; color: cLine; font.pixelSize: 13; anchors.verticalCenter: parent.verticalCenter }
                    }
                }
            }
            Text { visible: root.said !== ""; text: root.said; color: cRust; font.pixelSize: 12 }
            Text { objectName: "waiting"; visible: root.waitingHere() > 0; color: cAmber
                   text: root.waitingHere() + (root.waitingHere() === 1 ? " change waits" : " changes wait") + " for " + (root.current ? root.current.machine : "its machine") + " to answer"
                   font.pixelSize: 12 }

            // Sort and group.
            Flow {
                Layout.fillWidth: true
                spacing: 6
                Text { text: "sort"; color: cAsh; font.pixelSize: 11; height: 20; verticalAlignment: Text.AlignVCenter }
                Repeater {
                    model: [["due", "due"], ["created", "newest"], ["updated", "changed"], ["title", "A–Z"]]
                    delegate: Text {
                        text: modelData[1]; height: 20; verticalAlignment: Text.AlignVCenter
                        color: root.sortBy === modelData[0] ? cPhosphor : cAsh; font.pixelSize: 11
                        font.underline: root.sortBy === modelData[0]
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.setView(modelData[0], root.groupBy) }
                    }
                }
                Item { width: 14; height: 20 }
                Text { text: "group"; color: cAsh; font.pixelSize: 11; height: 20; verticalAlignment: Text.AlignVCenter }
                Repeater {
                    model: [["state", "state"], ["none", "none"], ["who", "who"], ["tag", "tag"]]
                    delegate: Text {
                        text: modelData[1]; height: 20; verticalAlignment: Text.AlignVCenter
                        color: root.groupBy === modelData[0] ? cPhosphor : cAsh; font.pixelSize: 11
                        font.underline: root.groupBy === modelData[0]
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.setView(root.sortBy, modelData[0]) }
                    }
                }
            }

            ListView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                spacing: 6
                model: root.rows
                delegate: Item {
                    width: ListView.view.width
                    implicitHeight: modelData.header ? head.implicitHeight + 14 : card.implicitHeight
                    RowLayout {
                        id: head
                        visible: modelData.header === true
                        anchors.left: parent.left; anchors.bottom: parent.bottom
                        Text { text: modelData.label || ""; color: cAsh; font.pixelSize: 13; font.weight: Font.DemiBold }
                        Text { text: String(modelData.count || ""); color: cLine; font.pixelSize: 12 }
                        Text {
                            visible: modelData.state === "done"
                            text: root.showDone ? "hide" : "show"
                            color: cAsh; font.pixelSize: 11; font.underline: true
                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.showDone = !root.showDone }
                        }
                    }
                    Rectangle {
                        id: card
                        visible: modelData.header !== true
                        width: parent.width
                        readonly property var it: modelData.item || ({})
                        implicitHeight: cardRow.implicitHeight + 18
                        radius: 10
                        color: root.selectedId === it.id ? cRaised : cPanel
                        border.color: root.selectedId === it.id ? cPhosphor : cLine
                        RowLayout {
                            id: cardRow
                            anchors.fill: parent; anchors.margins: 9
                            spacing: 10
                            // The tick: done, or not.
                            Rectangle {
                                width: 20; height: 20; radius: 10
                                color: card.it.state === "done" ? cPhosphor : "transparent"
                                border.color: card.it.state === "done" ? cPhosphor : cAsh
                                Text { anchors.centerIn: parent; visible: card.it.state === "done"; text: "✓"; color: cVoid; font.pixelSize: 13 }
                                MouseArea {
                                    anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                    onClicked: root.write("PATCH", "/items/" + card.it.id, { state: card.it.state === "done" ? "open" : "done" })
                                }
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2
                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: 8
                                    // Provisional until the assistant names it:
                                    // the first words of the notes, in italics.
                                    Text {
                                        objectName: "cardTitle-" + (card.it.id || "")
                                        text: card.it.title || ""
                                        color: card.it.state === "done" || root.provisional(card.it) ? cAsh : cBone
                                        font.pixelSize: 15; font.strikeout: card.it.state === "done"
                                        font.italic: root.provisional(card.it)
                                        elide: Text.ElideRight; Layout.fillWidth: true
                                    }
                                    Text {
                                        objectName: "cardNaming-" + (card.it.id || "")
                                        visible: root.provisional(card.it) && root.current !== null && root.current.session !== ""
                                                 && card.it.state !== "done" && card.it.state !== "dropped"
                                        text: "naming…"; color: cViolet; font.pixelSize: 11
                                    }
                                }
                                Text {
                                    readonly property var bits: {
                                        var b = []
                                        if (card.it.due) b.push((root.overdue(card.it) ? "overdue · " : "") + root.dueText(card.it.due))
                                        if (card.it.who) b.push(card.it.who)
                                        if ((card.it.help || []).length) {
                                            var h = card.it.help[card.it.help.length - 1]
                                            b.push(h.state === "completed" ? "answer ready" : h.state === "working" ? "assistant on it"
                                                   : h.state === "failed" ? "help failed" : "help: " + h.state)
                                        }
                                        if ((card.it.comments || []).length) b.push(card.it.comments.length + " note" + (card.it.comments.length > 1 ? "s" : ""))
                                        for (var i = 0; i < (card.it.tags || []).length; i++) b.push("#" + card.it.tags[i])
                                        return b
                                    }
                                    visible: bits.length > 0
                                    text: bits.join(" · ")
                                    color: root.overdue(card.it) ? cAmber : cAsh
                                    font.pixelSize: 11
                                }
                            }
                        }
                        MouseArea {
                            anchors.fill: parent; anchors.leftMargin: 34
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.selectedId = card.it.id
                        }
                    }
                }
            }
        }

        // One item.
        Rectangle {
            id: itemPane
            SplitView.preferredWidth: root.rightWidth
            SplitView.minimumWidth: 300
            visible: root.selected !== null
            radius: 12; color: cPanel; border.color: cLine
            Flickable {
                anchors.fill: parent; anchors.margins: 14
                contentHeight: detail.implicitHeight
                clip: true
                ColumnLayout {
                    id: detail
                    width: parent.width
                    spacing: 10
                    readonly property var it: root.selected || ({})

                    // The fields hold what is being typed, so they are filled from the
                    // item, not bound to it: a binding would put the saved text back
                    // whenever anything in the list changes, over words not yet saved.
                    // The item whose values the fields show, and what each field was
                    // last filled with (only a field whose text differs was edited):
                    property string shownId: ""
                    property string filledTitle: ""
                    property string filledNotes: ""
                    property string filledWho: ""
                    property string filledTags: ""
                    function fill(it, force) {
                        var title = it.title || ""
                        var notes = it.notes || ""
                        var who = it.who || ""
                        var tags = (it.tags || []).join(", ")
                        if (force || titleEdit.text === filledTitle) { titleEdit.text = title; filledTitle = title }
                        if (force || notesEdit.text === filledNotes) { notesEdit.text = notes; filledNotes = notes }
                        if (force || whoEdit.text === filledWho) { whoEdit.text = who; filledWho = who }
                        if (force || tagsEdit.text === filledTags) { tagsEdit.text = tags; filledTags = tags }
                    }
                    // What was typed in the text fields and not yet saved. Each is
                    // compared with what it was last filled with, not with the item
                    // as it is now: a field saved earlier and then changed on a phone
                    // would otherwise write the old words back over the phone's.
                    function typed() {
                        var p = {}
                        if (titleEdit.text !== filledTitle && titleEdit.text.trim() !== "") p.title = titleEdit.text
                        if (notesEdit.text !== filledNotes) p.notes = notesEdit.text
                        if (whoEdit.text !== filledWho) p.who = whoEdit.text.trim()
                        if (tagsEdit.text !== filledTags) p.tags = tagsEdit.text.split(",")
                        return p
                    }
                    // What was typed and not yet saved, saved to the item it was typed for.
                    function saveTo(it) {
                        if (!it || !it.id) return
                        var p = typed()
                        if (Object.keys(p).length) root.write("PATCH", "/items/" + it.id, p)
                    }
                    // Before a move, saveTo's fields and the date and summary, which
                    // saveTo leaves out: a click elsewhere in the pane does not take
                    // the focus from a field, which is when it saves. True once
                    // nothing is left unsaved; a save that waits for the machine
                    // keeps the item where it is (root.moveItem).
                    function savePending() {
                        if (!it || !it.id) return false
                        var p = typed()
                        if (dueEdit.typed.trim() !== (it.due || "")) p.due = dueEdit.typed.trim()
                        if (summaryBox.editing && summaryEdit.text !== (it.summary || "")) p.summary = summaryEdit.text
                        if (Object.keys(p).length === 0) return true
                        if (root.write("PATCH", "/items/" + it.id, p) === null) return false
                        if (p.title !== undefined) filledTitle = titleEdit.text
                        if (p.notes !== undefined) filledNotes = notesEdit.text
                        if (p.who !== undefined) filledWho = whoEdit.text
                        if (p.tags !== undefined) filledTags = tagsEdit.text
                        return true
                    }
                    function commit(field, patch) {
                        if (!it || !it.id) return
                        var d = root.write("PATCH", "/items/" + it.id, patch)
                        if (!d) return
                        if (field === "title") filledTitle = titleEdit.text
                        else if (field === "notes") filledNotes = notesEdit.text
                        else if (field === "who") filledWho = whoEdit.text
                        else if (field === "tags") filledTags = tagsEdit.text
                        if (!d.waiting) fill(it, false)
                    }
                    Component.onCompleted: { shownId = root.selectedId; fill(it, true) }
                    // A change to the shown item, from anyone: fields not being typed in follow it.
                    onItChanged: if ((it.id || "") === shownId) fill(it, false)
                    Connections {
                        target: root
                        function onSelectedIdChanged() {
                            detail.saveTo(root.itemById(detail.shownId))
                            detail.shownId = root.selectedId
                            detail.fill(root.selected || ({}), true)
                            dueEdit.reset()   // a date typed on one item is not another's
                        }
                    }
                    // Saved first, so the item goes with all that was typed;
                    // it stays where it is when that cannot be saved.
                    function moveTo(target) {
                        var id = it.id
                        if (savePending() && root.moveItem(id, target)) moveBox.open = false
                    }

                    TextInput {
                        id: titleEdit
                        objectName: "itemTitle"
                        Layout.fillWidth: true
                        color: root.provisional(detail.it) ? cAsh : cBone; font.pixelSize: 19; wrapMode: TextInput.Wrap
                        font.italic: root.provisional(detail.it)
                        onEditingFinished: if (text !== detail.filledTitle && text.trim() !== "") detail.commit("title", { title: text })
                    }
                    Text {
                        objectName: "itemNaming"
                        visible: root.provisional(detail.it)
                        Layout.fillWidth: true; wrapMode: Text.WordWrap
                        text: root.current && root.current.session !== ""
                              ? "A title for now, from the first words: the assistant names it when it looks at it. A title you type is yours."
                              : "A title for now, from the first words: type one to name it."
                        color: cViolet; font.pixelSize: 11
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        Text {
                            text: "added by " + root.byText(detail.it.added_by)
                                  + (detail.it.suggested_by ? " · suggested by " + detail.it.suggested_by : "")
                            color: cAsh; font.pixelSize: 11
                        }
                        Item { Layout.fillWidth: true }
                        Text {
                            visible: detail.it.state !== "dropped" && root.moveTargets().length > 0
                            text: moveBox.open ? "cancel move" : "move"
                            color: cSky; font.pixelSize: 11; Layout.rightMargin: 10
                            MouseArea { objectName: "itemMove"; anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                        onClicked: moveBox.open = !moveBox.open }
                        }
                        Text {
                            text: "copy reference"; color: cSky; font.pixelSize: 11
                            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                        onClicked: { root.copyText(root.itemRef(detail.it)); root.said = "copied a reference to “" + detail.it.title + "” — give it to an agent" } }
                        }
                    }

                    // Move to another list on the same machine and mesh.
                    Rectangle {
                        id: moveBox
                        property bool open: false
                        Layout.fillWidth: true
                        visible: open && detail.it.state !== "dropped"
                        implicitHeight: moveCol.implicitHeight + 16
                        radius: 8; color: cRaised; border.color: cLine
                        Connections {
                            target: detail
                            function onItChanged() { moveBox.open = false }
                        }
                        ColumnLayout {
                            id: moveCol
                            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
                            anchors.margins: 8
                            spacing: 6
                            Text { text: "Move to another list"; color: cAsh; font.pixelSize: 11 }
                            Flow {
                                Layout.fillWidth: true; spacing: 8
                                Repeater {
                                    model: moveBox.open ? root.moveTargets() : []
                                    delegate: Rectangle {
                                        radius: 12; implicitHeight: 26; implicitWidth: mvLabel.implicitWidth + 22
                                        color: "transparent"; border.color: cPhosphor
                                        Text { id: mvLabel; anchors.centerIn: parent; text: modelData.title || modelData.name; color: cBone; font.pixelSize: 12 }
                                        MouseArea { objectName: "moveTo-" + modelData.name; anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                    onClicked: detail.moveTo(modelData) }
                                    }
                                }
                            }
                        }
                    }

                    // The summary: what is known, kept by the assistant,
                    // rendered; "edit" shows the markdown to change.
                    Rectangle {
                        id: summaryBox
                        Layout.fillWidth: true
                        property bool editing: false
                        visible: !!detail.it.summary || editing
                        implicitHeight: summaryCol.implicitHeight + 16
                        radius: 8; color: cRaised; border.color: cLine
                        Connections {
                            target: root
                            function onSelectedIdChanged() { summaryBox.editing = false }
                        }
                        ColumnLayout {
                            id: summaryCol
                            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
                            anchors.margins: 8
                            spacing: 6
                            RowLayout {
                                Layout.fillWidth: true
                                Text { text: "summary" + (detail.it.summary_by ? " · " + root.byText(detail.it.summary_by) : ""); color: cAsh; font.pixelSize: 11 }
                                Item { Layout.fillWidth: true }
                                Text {
                                    text: summaryBox.editing ? "cancel" : "edit"; color: cSky; font.pixelSize: 11
                                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: { summaryEdit.text = detail.it.summary || ""; summaryBox.editing = !summaryBox.editing } }
                                }
                                Text {
                                    visible: summaryBox.editing; text: "save"; color: cPhosphor; font.pixelSize: 11; Layout.leftMargin: 10
                                    MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                                onClicked: if (root.write("PATCH", "/items/" + detail.it.id, { summary: summaryEdit.text })) summaryBox.editing = false }
                                }
                            }
                            MdText { visible: !summaryBox.editing; source: detail.it.summary || ""; Layout.fillWidth: true }
                            TextArea {
                                id: summaryEdit
                                visible: summaryBox.editing
                                Layout.fillWidth: true
                                wrapMode: TextEdit.Wrap; selectByMouse: true
                                color: cBone; font.pixelSize: 12; font.family: "monospace"
                                background: Rectangle { color: cPanel; radius: 6; border.color: cLine }
                                placeholderText: "**The gist**, then - a list, [links](https://…)"
                            }
                        }
                    }
                    Text {
                        visible: !detail.it.summary && !summaryBox.editing
                        text: "+ summary"; color: cSky; font.pixelSize: 11
                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                    onClicked: { summaryEdit.text = ""; summaryBox.editing = true } }
                    }

                    // State, in words.
                    Flow {
                        Layout.fillWidth: true
                        spacing: 8
                        Repeater {
                            model: [["open", "to do"], ["waiting", "waiting"], ["done", "done"], ["dropped", "drop"]]
                            delegate: Rectangle {
                                radius: 12
                                implicitHeight: 26; implicitWidth: stLabel.implicitWidth + 22
                                color: detail.it.state === modelData[0] ? cRaised : "transparent"
                                border.color: detail.it.state === modelData[0] ? cPhosphor : cLine
                                Text { id: stLabel; anchors.centerIn: parent; text: modelData[1]; color: cBone; font.pixelSize: 12 }
                                MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: root.write("PATCH", "/items/" + detail.it.id, { state: modelData[0] }) }
                            }
                        }
                    }

                    GridLayout {
                        columns: 2; columnSpacing: 10; rowSpacing: 6
                        Layout.fillWidth: true
                        Text { text: "due"; color: cAsh; font.pixelSize: 12; Layout.alignment: Qt.AlignTop; Layout.topMargin: 3 }
                        DuePicker {
                            id: dueEdit
                            objectName: "itemDue"
                            Layout.fillWidth: true
                            value: detail.it.due || ""
                            onPicked: (due) => { if (due !== (detail.it.due || "")) root.write("PATCH", "/items/" + detail.it.id, { due: due }) }
                        }
                        Text { text: "who"; color: cAsh; font.pixelSize: 12 }
                        TextInput {
                            id: whoEdit
                            Layout.fillWidth: true; color: cBone; font.pixelSize: 13
                            onEditingFinished: if (text !== detail.filledWho) detail.commit("who", { who: text.trim() })
                            Text { visible: !parent.text; text: "anyone"; color: cLine; font.pixelSize: 12 }
                        }
                        Text { text: "tags"; color: cAsh; font.pixelSize: 12 }
                        TextInput {
                            id: tagsEdit
                            objectName: "itemTags"
                            Layout.fillWidth: true; color: cBone; font.pixelSize: 13
                            onEditingFinished: if (text !== detail.filledTags) detail.commit("tags", { tags: text.split(",") })
                        }
                    }
                    TextEdit {
                        id: notesEdit
                        objectName: "itemNotes"
                        Layout.fillWidth: true
                        color: cBone; font.pixelSize: 13; wrapMode: TextEdit.Wrap
                        onActiveFocusChanged: if (!activeFocus && text !== detail.filledNotes) detail.commit("notes", { notes: text })
                        Text { visible: !parent.text; text: "Notes"; color: cLine; font.pixelSize: 13 }
                    }

                    // Help from the assistant.
                    Text { visible: (root.current && root.current.session !== ""); text: "Ask the assistant to"; color: cAsh; font.pixelSize: 12; Layout.topMargin: 6 }
                    Flow {
                        visible: root.current && root.current.session !== ""
                        Layout.fillWidth: true; spacing: 8
                        Repeater {
                            model: [["analyze", "analyze"], ["find out", "find out"], ["compare", "compare options"], ["draft", "draft a message"], ["plan", "plan the steps"]]
                            delegate: Rectangle {
                                radius: 12; implicitHeight: 26; implicitWidth: helpLabel.implicitWidth + 22
                                color: "transparent"; border.color: cViolet
                                Text { id: helpLabel; anchors.centerIn: parent; text: modelData[1]; color: cViolet; font.pixelSize: 12 }
                                MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                            onClicked: root.write("POST", "/items/" + detail.it.id + "/ask", { kind: modelData[0], text: askText.text.trim(), to: root.helpTo }) }
                            }
                        }
                    }
                    // Who: the assistant decides, or one of the list's helpers.
                    Flow {
                        visible: root.current && root.current.session !== "" && (root.context.helpers || []).length > 0
                        Layout.fillWidth: true; spacing: 8
                        Text { text: "via"; color: cAsh; font.pixelSize: 11; height: 18; verticalAlignment: Text.AlignVCenter }
                        Repeater {
                            model: [""].concat((root.context.helpers || []).map(function (h) { return h.agent }))
                            delegate: Text {
                                text: modelData === "" ? "the assistant decides" : modelData
                                height: 18; verticalAlignment: Text.AlignVCenter; font.pixelSize: 11
                                color: root.helpTo === modelData ? cPhosphor : cAsh
                                font.underline: root.helpTo === modelData
                                MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.helpTo = modelData }
                            }
                        }
                    }
                    TextInput {
                        id: askText
                        visible: root.current && root.current.session !== ""
                        Layout.fillWidth: true; color: cBone; font.pixelSize: 12
                        Text { visible: !parent.text; text: "…what exactly (optional)"; color: cLine; font.pixelSize: 12 }
                    }
                    Repeater {
                        model: detail.it.help || []
                        delegate: Rectangle {
                            Layout.fillWidth: true
                            implicitHeight: helpCol.implicitHeight + 14
                            radius: 8; color: cRaised; border.color: modelData.state === "completed" ? cPhosphor : cLine
                            ColumnLayout {
                                id: helpCol
                                anchors.fill: parent; anchors.margins: 7
                                spacing: 3
                                Text { text: (modelData.kind || "help") + " · " + modelData.state; color: cAsh; font.pixelSize: 11 }
                                Text { visible: !!modelData.ask; text: modelData.ask || ""; color: cAsh; font.pixelSize: 12; wrapMode: Text.WordWrap; Layout.fillWidth: true }
                                MdText { visible: !!modelData.answer; source: modelData.answer; Layout.fillWidth: true }
                            }
                        }
                    }

                    // The conversation on the item.
                    Text { visible: (detail.it.comments || []).length > 0; text: "Notes"; color: cAsh; font.pixelSize: 12; Layout.topMargin: 6 }
                    Repeater {
                        model: detail.it.comments || []
                        delegate: ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 1
                            Text { text: root.byText(modelData.by); color: modelData.by === (root.current ? root.current.session : "") ? cViolet : cAsh; font.pixelSize: 11 }
                            MdText { source: modelData.text; Layout.fillWidth: true }
                        }
                    }
                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: 36; radius: 8; color: cRaised; border.color: cLine
                        TextInput {
                            id: reply
                            objectName: "itemReply"
                            anchors.fill: parent; anchors.leftMargin: 10; anchors.rightMargin: 10
                            verticalAlignment: TextInput.AlignVCenter
                            color: cBone; font.pixelSize: 13; clip: true
                            // An unsent note belongs to its item: picking another item keeps
                            // it aside, and coming back brings it back.
                            property var drafts: ({})
                            property string draftFor: ""
                            Connections {
                                target: root
                                function onSelectedIdChanged() {
                                    if (reply.draftFor !== "") reply.drafts[reply.draftFor] = reply.text
                                    reply.draftFor = root.selectedId
                                    reply.text = reply.drafts[root.selectedId] || ""
                                }
                            }
                            onAccepted: if (text.trim() !== "") { root.write("POST", "/items/" + detail.it.id + "/comments", { text: text }); text = "" }
                            Text { visible: !parent.text; text: "Add a note or answer the assistant…"; color: cAsh; font.pixelSize: 13; anchors.verticalCenter: parent.verticalCenter }
                        }
                    }
                }
            }
        }
    }

    // A phone scans this to find the list: the Foray app, on a phone that is
    // on the same Shrooms mesh.
    Rectangle {
        anchors.fill: parent
        visible: root.pairing !== null
        color: "#cc000000"
        MouseArea { anchors.fill: parent; onClicked: root.pairing = null }
        Rectangle {
            anchors.centerIn: parent
            width: 360; height: 470; radius: 14
            color: cPanel; border.color: cLine
            ColumnLayout {
                anchors.fill: parent; anchors.margins: 20
                spacing: 12
                Text { text: "Add a phone to " + (root.current ? root.current.title : ""); color: cBone; font.pixelSize: 17 }
                Text {
                    Layout.fillWidth: true; wrapMode: Text.WordWrap
                    text: "On the phone: install Shrooms and join this mesh, then open Foray and scan this."
                    color: cAsh; font.pixelSize: 12
                }
                Canvas {
                    id: pairQr
                    Layout.alignment: Qt.AlignHCenter
                    width: 280; height: 280
                    readonly property var rows: root.pairing ? root.pairing.qr : []
                    onRowsChanged: requestPaint()
                    onPaint: {
                        var ctx = getContext("2d")
                        ctx.reset()
                        ctx.fillStyle = "#ffffff"; ctx.fillRect(0, 0, width, height)
                        var n = rows.length
                        if (!n) return
                        var cell = Math.floor(width / (n + 8)), off = Math.floor((width - cell * n) / 2)
                        ctx.fillStyle = "#000000"
                        for (var y = 0; y < n; y++)
                            for (var x = 0; x < n; x++)
                                if (rows[y].charAt(x) === "1") ctx.fillRect(off + x * cell, off + y * cell, cell, cell)
                    }
                }
                TextEdit {
                    Layout.fillWidth: true; readOnly: true; selectByMouse: true; wrapMode: TextEdit.WrapAnywhere
                    text: root.pairing ? root.pairing.link : ""
                    color: cAsh; font.pixelSize: 10
                }
                Text { text: "close"; color: cAsh; font.pixelSize: 12; Layout.alignment: Qt.AlignHCenter
                       MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.pairing = null } }
            }
        }
    }

    // About us: the list's context, which the assistant reads before it
    // triages or asks another agent for help.
    Rectangle {
        anchors.fill: parent
        visible: root.editingContext
        color: "#cc000000"
        // Edits that were cancelled go: the fields start from the list's.
        onVisibleChanged: if (visible) {
            ctxPlace.text = root.context.place || ""
            ctxLanguage.text = root.context.language || ""
            ctxCurrency.text = root.context.currency || ""
            ctxNotes.text = root.context.notes || ""
            ctxHelpers.text = root.helpersText(root.context.helpers)
            root.said = ""
        }
        MouseArea { anchors.fill: parent; onClicked: root.editingContext = false }
        Rectangle {
            anchors.centerIn: parent
            width: Math.min(parent.width - 40, 520); height: Math.min(parent.height - 40, 560); radius: 14
            color: cPanel; border.color: cLine
            MouseArea { anchors.fill: parent }
            ColumnLayout {
                anchors.fill: parent; anchors.margins: 20
                spacing: 10
                Text { text: "About us"; color: cBone; font.pixelSize: 17 }
                Text {
                    Layout.fillWidth: true; wrapMode: Text.WordWrap
                    text: "The assistant reads this before it helps, and passes on what a request needs — so prices come in your currency and places near you. Everybody on the list can change it."
                    color: cAsh; font.pixelSize: 12
                }
                GridLayout {
                    Layout.fillWidth: true
                    columns: 2; columnSpacing: 10; rowSpacing: 8
                    Text { text: "place"; color: cAsh; font.pixelSize: 12 }
                    Rectangle {
                        Layout.fillWidth: true; implicitHeight: 30; radius: 6; color: cRaised; border.color: cLine
                        TextInput { id: ctxPlace; anchors.fill: parent; anchors.margins: 7; color: cBone; font.pixelSize: 13; clip: true
                                    text: root.context.place || ""
                                    Text { visible: !parent.text; text: "Prague, Czechia"; color: cLine; font.pixelSize: 13 } }
                    }
                    Text { text: "language"; color: cAsh; font.pixelSize: 12 }
                    Rectangle {
                        Layout.fillWidth: true; implicitHeight: 30; radius: 6; color: cRaised; border.color: cLine
                        TextInput { id: ctxLanguage; anchors.fill: parent; anchors.margins: 7; color: cBone; font.pixelSize: 13; clip: true
                                    text: root.context.language || ""
                                    Text { visible: !parent.text; text: "what the assistant answers in"; color: cLine; font.pixelSize: 13 } }
                    }
                    Text { text: "currency"; color: cAsh; font.pixelSize: 12 }
                    Rectangle {
                        Layout.fillWidth: true; implicitHeight: 30; radius: 6; color: cRaised; border.color: cLine
                        TextInput { id: ctxCurrency; anchors.fill: parent; anchors.margins: 7; color: cBone; font.pixelSize: 13; clip: true
                                    text: root.context.currency || ""
                                    Text { visible: !parent.text; text: "CZK"; color: cLine; font.pixelSize: 13 } }
                    }
                }
                Text { text: "anything else worth knowing"; color: cAsh; font.pixelSize: 12 }
                Rectangle {
                    Layout.fillWidth: true; Layout.fillHeight: true; radius: 6; color: cRaised; border.color: cLine
                    Flickable {
                        id: ctxFlick
                        anchors.fill: parent; anchors.margins: 8; clip: true
                        contentHeight: ctxNotes.paintedHeight
                        TextEdit {
                            id: ctxNotes
                            width: ctxFlick.width
                            text: root.context.notes || ""
                            color: cBone; font.pixelSize: 13; wrapMode: TextEdit.Wrap
                            Text { visible: !parent.text; width: parent.width; wrapMode: Text.WordWrap; color: cLine; font.pixelSize: 13
                                   text: "The car: 2019 Octavia, tyres 205/55 R16\nWe shop at …\nThe kids: …" }
                        }
                    }
                }
                Text { text: "helpers — agents the assistant may ask, one per line: machine/session — what for"; color: cAsh; font.pixelSize: 12 }
                Rectangle {
                    Layout.fillWidth: true; implicitHeight: 74; radius: 6; color: cRaised; border.color: cLine
                    Flickable {
                        id: helpFlick
                        anchors.fill: parent; anchors.margins: 8; clip: true
                        contentHeight: ctxHelpers.paintedHeight
                        TextEdit {
                            id: ctxHelpers
                            width: helpFlick.width
                            text: root.helpersText(root.context.helpers)
                            color: cBone; font.pixelSize: 12; font.family: "monospace"; wrapMode: TextEdit.Wrap
                            Text { visible: !parent.text; width: parent.width; wrapMode: Text.WordWrap; color: cLine; font.pixelSize: 12
                                   text: "jimmy-crib/vpavlin — Logos apps, Scala\nduet/duet — research" }
                        }
                    }
                }
                Text {
                    visible: !!root.context.by
                    text: "last changed by " + root.byText(root.context.by || "")
                    color: cAsh; font.pixelSize: 11
                }
                Text { visible: root.said !== ""; text: root.said; color: cRust; font.pixelSize: 12; Layout.fillWidth: true; wrapMode: Text.WordWrap }
                RowLayout {
                    Layout.fillWidth: true
                    Item { Layout.fillWidth: true }
                    Text { text: "cancel"; color: cAsh; font.pixelSize: 13
                           MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.editingContext = false } }
                    Text { text: "Save"; color: cPhosphor; font.pixelSize: 14; Layout.leftMargin: 16
                           MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor
                                       onClicked: {
                                           var d = root.write("PUT", "/context", { place: ctxPlace.text, language: ctxLanguage.text,
                                                                                    currency: ctxCurrency.text, notes: ctxNotes.text,
                                                                                    helpers: root.parseHelpers(ctxHelpers.text) })
                                           // A helper the service could not set up stays open to say why.
                                           var bad = []
                                           for (var k in (d && d.trust) || {})
                                               if (d.trust[k] !== "accepting" && d.trust[k] !== "no longer accepting") bad.push(k + ": " + d.trust[k])
                                           if (bad.length) root.said = "Saved, but " + bad.join("; ")
                                           else if (d) root.editingContext = false
                                       } } }
                }
            }
        }
    }
}
