import QtQuick

// The Foray view against a real `foray serve` on loopback: foray_core's calls
// are answered by HTTP to 127.0.0.1, shrooms_core's status by a stand-in.
// Run by basecamp/test/live.sh, which starts the service.
Item {
    id: top
    width: 1400; height: 860
    property string base: "http://127.0.0.1:" + Qt.application.arguments[Qt.application.arguments.length - 2]
    readonly property var demoQr: ["1111111010111111", "1000001001100001", "1011101110101101", "1011101001001101", "1000001011000001", "1111111010111111"]
    property string outDir: Qt.application.arguments[Qt.application.arguments.length - 1]

    property var keys: []
    property var sent: []
    property bool oldService: false
    function http(method, path, body, key, as) {
        var x = new XMLHttpRequest()
        x.open(method, base + path, false)
        if (body) x.setRequestHeader("Content-Type", "application/json")
        if (key) x.setRequestHeader("Idempotency-Key", key)
        if (as) x.setRequestHeader("X-Foray-As", as)
        x.send(body || null)
        return x.responseText || "{}"
    }
    // The core's prefs, kept here; and the list's machine not answering.
    property var prefs: ({ last_list: "fd00::1/home" })
    property bool down: false
    readonly property string refused: JSON.stringify({ error: "cannot reach fd00::1: Connection refused" })
    QtObject {
        id: fake
        property var callModule: function (module, method, args) {
            if (module === "shrooms_core" && method === "status")
                return JSON.stringify({ name: "laptop", meshes: [{ label: "home", overlay: "fd00::1" }], peers: [] })
            if (module !== "foray_core") return ""
            if (method === "find" || method === "found")
                return JSON.stringify([{ address: "fd00::1", peer: "laptop", mesh: "home", reply: JSON.parse(top.http("GET", "/v1/lists")) }])
            if (method === "get") return top.down ? top.refused : top.http("GET", args[1])
            if (method === "send") return top.down ? top.refused : top.http(args[1], args[2], args[3])
            if (method === "sendOnce") {
                top.keys.push(args[4]); top.sent.push({ method: args[1], path: args[2], body: args[3] })
                // A service from before items could be words alone.
                if (top.oldService && args[1] === "POST" && /\/items$/.test(args[2]) && !JSON.parse(args[3]).title)
                    return JSON.stringify({ error: "an item needs a title" })
                return top.down ? top.refused : top.http(args[1], args[2], args[3], args[4])
            }
            if (method === "getPref") return top.prefs[args[0]] || ""
            if (method === "setPref") { top.prefs[args[0]] = args[1]; return JSON.stringify({ ok: true }) }
            return JSON.stringify({ ok: true })
        }
    }
    Main { id: view; anchors.fill: parent; bridge: fake }

    function count(title) { return JSON.parse(top.http("GET", "/v1/lists/home")).items.filter(function (i) { return i.title === title }).length }
    // Kept, caught up, and written while the list's machine does not answer
    // (design §7.1).
    function offline() {
        var key = view.current.key
        var kept = JSON.parse(top.prefs.kept || "{}")[key]
        console.error("KEPT items=" + (kept ? kept.items.length === view.items.length : false) + " seq=" + (kept ? kept.seq === view.seq : false)
                      + " sort=" + view.pref("sort") + " lists=" + JSON.parse(top.prefs.lists || "[]").length)
        // Another device adds one: caught up from the changes, not read whole.
        var before = view.items.length
        top.http("POST", "/v1/lists/home/items", JSON.stringify({ title: "Eggs" }))
        view.pollChanges()
        console.error("CAUGHTUP=" + (view.items.length === before + 1) + " " + (view.items.filter(function (i) { return i.title === "Eggs" }).length === 1))
        // Its machine goes away: the list stays, a write waits.
        top.down = true
        view.openList(view.current)
        var shown = view.items.length
        var r = view.write("POST", "/items", { title: "Offline milk" })
        console.error("OUTBOX shown=" + (shown === before + 1) + " waits=" + (r && r.waiting) + " n=" + view.waitingHere()
                      + " kept=" + JSON.parse(top.prefs.outbox || "[]").length + " service=" + top.count("Offline milk") + " said=" + JSON.stringify(view.said))
        // A refusal is not kept: only no answer is.
        top.down = false
        var bad = view.write("PATCH", "/items/nonexistent", { state: "done" })
        console.error("REFUSED kept=" + view.outbox.length + " said=" + (view.said !== ""))
        // It answers again: sent, oldest first, and the list read.
        view.pollChanges()
        // The resend carried the key the first try had; sent once more with
        // it (its answer lost), the service applies it once.
        var k = top.keys.filter(function (x, i) { return top.keys.indexOf(x) !== i })
        top.http("POST", "/v1/lists/home/items", JSON.stringify({ title: "Offline milk" }), k[0])
        console.error("ONCE resentWithSameKey=" + (k.length > 0) + " service=" + top.count("Offline milk"))
        console.error("SENT service=" + top.count("Offline milk") + " left=" + view.outbox.length + " shown=" + view.items.filter(function (i) { return i.title === "Offline milk" }).length)
        top.capture()
    }

    // --- checked: these say FAIL, and live.sh fails, when they do not hold ----
    property int passed: 0
    property int failed: 0
    function check(name, ok, detail) {
        if (ok) passed++; else failed++
        console.error((ok ? "ok   " : "FAIL ") + name + (ok ? "" : " — " + detail))
    }
    // The view's own controls, by objectName: clicked as a person would,
    // so a chip or a day wired to the wrong thing is caught.
    function find(item, name) {
        if (!item) return null
        if (item.objectName === name) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) { var f = find(kids[i], name); if (f) return f }
        if (item.contentItem && kids.indexOf(item.contentItem) < 0) return find(item.contentItem, name)
        return null
    }
    function click(name) {
        var m = find(view, name)
        if (!m) { check("found " + name, false, "no such control"); return }
        m.clicked(null)
    }
    function lastPost() {
        for (var i = top.sent.length - 1; i >= 0; i--) if (top.sent[i].method === "POST" && /\/items$/.test(top.sent[i].path)) return JSON.parse(top.sent[i].body)
        return null
    }
    function served(id) { return JSON.parse(top.http("GET", "/v1/lists/home/items/" + id)) }

    // Words typed on an item and not yet saved are not lost.
    function unsaved() {
        var a = view.items[0], o = view.items[1], notes = find(view, "itemNotes")
        var other = function (it, body) { top.http("PATCH", "/v1/lists/home/items/" + it.id, JSON.stringify(body), "", "phone.home"); view.pollChanges() }
        view.selectedId = a.id
        notes.forceActiveFocus()
        notes.insert(notes.length, " — ask about the warranty")
        other(o, { who: "Jana" })   // a phone changes another item while this one is typed in
        check("unsaved: typing survives a change elsewhere in the list", notes.activeFocus && /ask about the warranty$/.test(notes.text), notes.activeFocus + " " + notes.text)
        view.selectedId = o.id
        check("unsaved: saved to its item when another is picked", /ask about the warranty$/.test(top.served(a.id).notes || ""), top.served(a.id).notes)
        check("unsaved: the other item shows its own notes", notes.text === (top.served(o.id).notes || ""), notes.text)
        notes.focus = false
        other(o, { notes: "from the phone" })
        check("unsaved: a field not typed in follows the item", notes.text === "from the phone", notes.text)
        // Focused but nothing typed: a remote change is followed and not overwritten on blur.
        view.selectedId = a.id
        notes.forceActiveFocus()
        other(a, { notes: "PHONE WROTE THIS" })
        notes.focus = false
        check("unsaved: focused untouched field does not overwrite a remote edit", top.served(a.id).notes === "PHONE WROTE THIS" && notes.text === "PHONE WROTE THIS", top.served(a.id).notes + " / " + notes.text)
    }

    // An item moves with what was typed on it, or it stays.
    function moving() {
        var errands = function () { return JSON.parse(top.http("GET", "/v1/lists/errands")).items }
        var it = view.write("POST", "/items", { title: "Snow chains", notes: "for the Octavia" })
        view.selectedId = it.id
        var notes = find(view, "itemNotes"), tags = find(view, "itemTags"), due = find(view, "itemDue-typed")
        var press = function () { top.click("itemMove"); top.click("moveTo-errands") }

        // Refused: it stays, and so do the words.
        due.insert(0, "someday")
        press()
        check("move: not while a field cannot be saved", errands().length === 0 && top.served(it.id).state === "open" && view.said !== "" && due.text === "someday",
              errands().length + " " + top.served(it.id).state + " " + view.said)
        view.selectedId = ""
        view.selectedId = it.id
        check("move: a date typed on one item is not kept for the next", due.text === "", due.text)

        // The machine does not answer: the words wait, and the item with them.
        notes.forceActiveFocus()
        notes.insert(notes.length, ", size 80")
        top.down = true
        press()
        check("move: not while the words wait to be sent", view.waitingHere() === 1 && view.selectedId === it.id && /not sent yet/.test(view.said), view.waitingHere() + " " + view.said)
        top.down = false
        view.pollChanges()
        check("move: the words were sent to the item", top.served(it.id).notes === "for the Octavia, size 80" && errands().length === 0, top.served(it.id).notes)

        notes.forceActiveFocus()
        notes.insert(notes.length, " — ask about the warranty")
        tags.insert(tags.length, "car")
        var before = top.sent.length
        press()
        var m = errands()[0] || {}
        check("move: goes with what was typed", m.notes === "for the Octavia, size 80 — ask about the warranty" && (m.tags || []).join() === "car", JSON.stringify(m))
        check("move: the original is dropped, and nothing is saved to it after", top.served(it.id).state === "dropped" && top.sent.length === before + 2 && /\/move$/.test(top.sent[top.sent.length - 1].path),
              JSON.stringify(top.sent.slice(before)))
        check("move: the pane closes and says where it went", view.selectedId === "" && view.said === "moved to Errands", view.said)

        // Saved before the move, then changed on a phone: the move goes with
        // the phone's words, not the ones the field was last saved with.
        var it2 = view.write("POST", "/items", { title: "Ice scraper", notes: "the blue one" })
        view.selectedId = it2.id
        notes.forceActiveFocus()
        notes.insert(notes.length, " or red")
        notes.focus = false
        top.http("PATCH", "/v1/lists/home/items/" + it2.id, JSON.stringify({ notes: "PHONE: the green one" }), "", "phone.home")
        view.pollChanges()
        press()
        var m2 = errands().filter(function (x) { return x.title === "Ice scraper" })[0] || {}
        check("move: a phone's edit survives a move", m2.notes === "PHONE: the green one", JSON.stringify(m2))
    }

    // Capture first, More…, provisional titles, and the date chips and calendar.
    function capture() {
        top.unsaved()
        top.moving()
        var box = find(view, "capture")
        // Words alone: sent as notes, no title; the service titles them for now.
        box.text = "winter tyres for the Octavia, 205/55 R16 — compare prices at the shops nearby"
        view.addCaptured()
        var b = lastPost()
        check("notes only: no title sent", b && b.notes && b.title === undefined && b.due === undefined, JSON.stringify(b))
        check("notes only: the box empties", box.text === "", box.text)
        var auto = view.items.filter(function (i) { return i.title_by === "auto" })[0]
        check("notes only: the service titles it provisionally", !!auto && auto.title.indexOf("winter tyres") === 0, JSON.stringify(auto))
        view.selectedId = auto.id
        settle.next = function () {
            var ct = find(view, "cardTitle-" + auto.id), cn = find(view, "cardNaming-" + auto.id)
            check("provisional: italic in the list, naming… shown", ct && ct.font.italic && cn && cn.visible, ct ? ct.font.italic + "/" + (cn && cn.visible) : "no card")
            var it = find(view, "itemTitle"), hint = find(view, "itemNaming")
            check("provisional: italic when opened, with a word why", it && it.font.italic && hint && hint.visible, it ? it.font.italic : "no title")
            top.shot("foray-naming.png", top.named.bind(null, auto))
        }
        settle.restart()
    }
    // The list's session names it: no longer provisional.
    function named(auto) {
        top.http("PATCH", "/v1/lists/home/items/" + auto.id, JSON.stringify({ title: "Winter tyres" }), "", "foray-home")
        var named = top.served(auto.id)
        view.pollChanges()
        settle.next = function () {
            check("named: no longer italic", named.title_by === "foray-home" && !find(view, "itemTitle").font.italic && !find(view, "cardTitle-" + auto.id).font.italic,
                  JSON.stringify(named.title_by))
            top.dates()
        }
        settle.restart()
    }

    function dates() {
        // A Thursday, 2026-11-12, mid-morning.
        view.clock = new Date(2026, 10, 12, 10, 0)
        var want = { today: "2026-11-12", tomorrow: "2026-11-13", weekend: "2026-11-14", nextweek: "2026-11-16" }
        view.addingMore = true
        for (var k in want) {
            top.click("addDue-chip-" + k)
            check("chip " + k + " on a Thursday", view.addDue === want[k], view.addDue)
        }
        top.click("addDue-chip-clear")
        check("chip clear", view.addDue === "", view.addDue)
        // The other days of the week, where "this weekend" and "next week" turn.
        var days = [[new Date(2026, 10, 14, 9), "2026-11-14", "2026-11-16"],   // Saturday
                    [new Date(2026, 10, 15, 23), "2026-11-15", "2026-11-16"],  // Sunday, late
                    [new Date(2026, 10, 16, 0, 5), "2026-11-21", "2026-11-23"], // Monday, just after midnight
                    [new Date(2026, 11, 31, 18), "2027-01-02", "2027-01-04"]]  // over the year
        days.forEach(function (d) {
            view.clock = d[0]
            check("weekend/next week from " + d[0].toDateString(), view.quickDay("weekend") === d[1] && view.quickDay("nextweek") === d[2],
                  view.quickDay("weekend") + " " + view.quickDay("nextweek"))
        })
        view.clock = new Date(2026, 10, 12, 10, 0)

        // More…: the person's title is sent, and theirs; due, who, tags with it.
        top.click("addDue-chip-tomorrow")
        find(view, "capture").text = "the one at the crossroads, not the big one"
        find(view, "moreTitle").text = "Book the tyre change"
        find(view, "moreWho").text = "Jana"
        find(view, "moreTags").text = "car, ,autumn"
        view.addCaptured()
        var b = lastPost()
        check("More…: title, due, who and tags sent", b && b.title === "Book the tyre change" && b.due === "2026-11-13" && b.who === "Jana"
              && JSON.stringify(b.tags) === '["car","autumn"]' && b.notes.indexOf("crossroads") > 0, JSON.stringify(b))
        var mine = view.items.filter(function (i) { return i.title === "Book the tyre change" })[0]
        check("More…: the person's title is not provisional", !!mine && !view.provisional(mine) && view.addDue === "", JSON.stringify(mine))

        // Calendar: opened on the item, moved a month, a day clicked.
        view.selectedId = mine.id
        settle.next = function () {
            top.click("itemDue-calendar")
            var month = find(view, "itemDue-month")
            var nov = month ? month.text : ""
            top.click("itemDue-next")
            var dec = month ? month.text : ""
            top.click("itemDue-prev")
            check("calendar opens on the due's month and moves", nov !== "" && dec !== nov && month.text === nov && /2026/.test(nov), nov + " / " + dec)
            settle.next = function () {
                top.click("itemDue-day-2026-11-20")
                check("calendar: a clicked day is the due", top.served(mine.id).due === "2026-11-20", top.served(mine.id).due)
                // A time the due had stays when a chip moves the day.
                top.http("PATCH", "/v1/lists/home/items/" + mine.id, JSON.stringify({ due: "2026-11-20T09:00:00+01:00" }))
                view.pollChanges()
                settle.next = function () {
                    top.click("itemDue-chip-weekend")
                    check("chip keeps the time", top.served(mine.id).due === "2026-11-14T09:00:00+01:00", top.served(mine.id).due)
                    top.click("itemDue-chip-clear")
                    check("clear empties the due", !top.served(mine.id).due, top.served(mine.id).due)
                    top.older()
                }
                settle.restart()
            }
            settle.restart()
        }
        settle.restart()
    }

    // A list on a machine with a service from before notes-only items.
    function older() {
        top.oldService = true
        var box = find(view, "capture")
        view.addingMore = false
        find(view, "moreTitle").text = ""
        box.text = "call grandma about Sunday"
        view.addCaptured()
        check("older service: says what to do", /older Foray/.test(view.said) && /title/.test(view.said), view.said)
        check("older service: the words stay", box.text === "call grandma about Sunday", box.text)
        find(view, "moreTitle").text = "Call grandma"
        view.addCaptured()
        check("older service: with a title it goes", top.count("Call grandma") === 1 && box.text === "" && view.said === "", view.said)
        top.oldService = false
        // An unsent note stays with its item: not shown on another, back when you return.
        var two = view.items.slice(0, 2), reply = find(view, "itemReply")
        view.selectedId = two[0].id
        reply.text = "ask about the warranty"
        view.selectedId = two[1].id
        check("unsent note: not shown on another item", reply.text === "", reply.text)
        view.selectedId = two[0].id
        check("unsent note: back on its own item", reply.text === "ask about the warranty", reply.text)
        reply.text = ""
        // Shown as a person would see it: More… open, the calendar out.
        view.addingMore = true
        top.click("addDue-calendar")
        find(view, "capture").text = "the kids' winter boots — Ema is 31 now, Ondra 34; waterproof, under 1500 Kč a pair"
        settle.next = function () { top.shot("foray-capture.png", function () {
            console.error("CHECKS passed=" + top.passed + " failed=" + top.failed)
            Qt.quit()
        }) }
        settle.restart()
    }

    function shot(name, next) {
        top.grabToImage(function (r) { r.saveToFile(top.outDir + "/" + name); console.error("SHOT " + name); next() })
    }
    Timer { id: settle; interval: 700; property var next: null; onTriggered: if (next) next() }
    Timer {
        interval: 2500; running: true
        onTriggered: {
            console.error("ROWS0=" + view.rows.map(function (r) { return r.header ? "[" + r.label + "]" : r.item.title }).join(" | "))
            console.error("LISTS=" + view.lists.length + " CURRENT=" + (view.current ? view.current.name : "-") + " ITEMS=" + view.items.length)
            var tires = view.items.filter(function (i) { return i.title === "Buy winter tires" })[0]
            view.selectedId = tires ? tires.id : ""
            settle.next = function () { top.shot("foray-list.png", function () {
                // Tick one done, through the view, and check the service took it.
                var milk = view.items.filter(function (i) { return i.title === "Milk and bread" })[0]
                view.write("PATCH", "/items/" + milk.id, { state: "done" })
                console.error("DONE=" + JSON.parse(top.http("GET", "/v1/lists/home")).items.filter(function (i) { return i.state === "done" }).length)
                view.pairing = { link: "foray://add?address=fd7b::1&list=home", qr: JSON.parse(top.http("GET", "/v1/lists/home")).items.length ? top.demoQr : [] }
                settle.next = function () { top.shot("foray-pair.png", function () {
                    // About us: saved through the view, read back from the service.
                    view.pairing = null
                    view.write("PUT", "/context", { place: "Prague, Czechia", language: "English", currency: "CZK",
                                                    notes: "Car: 2019 Octavia, tyres 205/55 R16.\nWe shop at Albert and Rohlik.",
                                                    helpers: view.parseHelpers("duet/duet — research\njimmy-crib/vpavlin: Logos apps, Scala\nnot a helper") })
                    var c = JSON.parse(top.http("GET", "/v1/lists/home/context"))
                    console.error("CONTEXT=" + c.place + "|" + c.currency + "|" + (c.notes.indexOf("Octavia") >= 0) + "|" + JSON.stringify(c.helpers))
                    view.editingContext = true
                    settle.next = function () { top.shot("foray-about.png", function () {
                        view.editingContext = false
                        view.setView("title", "tag")
                        console.error("ROWS=" + view.rows.map(function (r) { return r.header ? "[" + r.label + "]" : r.item.title }).join(" | "))
                        settle.next = function () { top.shot("foray-sorted.png", function () { view.setView("due", "state"); top.offline() }) }
                        settle.restart()
                    }) }
                    settle.restart()
                }) }
                settle.restart()
            }) }
            settle.restart()
        }
    }
}
