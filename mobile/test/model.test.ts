import assert from "node:assert/strict";
import { validAgent, trustProblems, agentBase, arrange, needsYou, hasContext, isQuestion, dueBucket, dueLabel, sections, applyChanges, whoLabel, notesFromChanges, dueTodayNotes, baseUrl, listTargets } from "../src/model.ts";
import type { Item, ListInfo, Change } from "../src/model.ts";

const now = new Date(2026, 9, 11, 14, 0);   // Sun 11 Oct 2026, 14:00 local
assert.equal(dueBucket(undefined, now), "");
assert.equal(dueBucket("2026-10-11", now), "today");
assert.equal(dueBucket("2026-10-10", now), "overdue");
assert.equal(dueBucket("2026-10-12", now), "tomorrow");
assert.equal(dueBucket("2026-10-20", now), "later");
assert.equal(dueBucket(new Date(2026, 9, 11, 9, 0).toISOString(), now), "overdue", "earlier today with a time");
assert.equal(dueBucket("garbage", now), "");
assert.equal(dueLabel("2026-10-11", now), "Today");
assert.equal(dueLabel("2026-10-12", now), "Tomorrow");
assert.equal(dueLabel("2026-10-14", now), "Wed");
assert.equal(dueLabel("2026-11-01", now), "1 Nov");
assert.equal(dueLabel("2027-01-05", now), "5 Jan 2027");
assert.equal(dueLabel(new Date(2026, 9, 12, 9, 5).toISOString(), now), "Tomorrow 09:05");

const it = (id: string, state: Item["state"], extra: Partial<Item> = {}): Item => ({ id, title: id, state, ...extra });
const s = sections([
  it("a", "open"), it("b", "open", { due: "2026-10-20" }), it("c", "open", { due: "2026-10-12" }),
  it("w", "waiting"), it("i", "inbox"), it("d", "done"), it("x", "dropped"), it("s", "suggested"),
]);
assert.deepEqual(s.open.map((x) => x.id), ["c", "b", "a"], "due soonest first, undated last");
assert.deepEqual(s.done.map((x) => x.id).sort(), ["d", "x"]);
assert.deepEqual([s.waiting.length, s.inbox.length, s.suggested.length], [1, 1, 1]);

const items = applyChanges([it("a", "open"), it("b", "open")], [
  { seq: 5, at: "", by: "p", op: "update", item: it("a", "done") },
  { seq: 4, at: "", by: "p", op: "update", item: it("a", "waiting") },
  { seq: 6, at: "", by: "p", op: "add", item: it("n", "open") },
]);
assert.equal(items.find((x) => x.id === "a")!.state, "done", "the latest event wins, whatever the order received");
assert.equal(items.length, 3);

assert.equal(whoLabel("phone.home", "foray-home", "laptop.home"), "phone");
assert.equal(whoLabel("phone.home", "foray-home", "phone.home"), "you");
assert.equal(whoLabel("foray-home", "foray-home", ""), "the assistant");
assert.equal(whoLabel("jimmy-crib/foray-home", "foray-home", ""), "the assistant");
assert.equal(whoLabel("k11/research", "foray-home", ""), "research");

const list: ListInfo = { name: "home", title: "Home", mesh: "home", session: "foray-home", seq: 0 };
const asked = it("t", "open", { title: "tires", comments: [{ by: "phone.home", at: "1", text: "hi" }, { by: "foray-home", at: "2", text: "Which car?" }] });
const helped = it("g", "open", { title: "garage", help: [{ task: "k11/research:7", kind: "find out", state: "completed", answer: "Two are open." }, { task: "k11/research:8", kind: "compare", state: "working" }] });
const ev: Change[] = [
  { seq: 1, at: "", by: "foray-home", op: "comment", item: asked },
  { seq: 2, at: "", by: "foray-home", op: "help", item: helped },
  { seq: 3, at: "", by: "laptop.home", op: "add", item: it("n", "open", { title: "milk" }) },
  { seq: 4, at: "", by: "phone.home", op: "add", item: it("m", "open", { title: "mine" }) },
  { seq: 5, at: "", by: "phone.home", op: "comment", item: it("t2", "open", { comments: [{ by: "phone.home", at: "3", text: "me" }] }) },
];
const notes = notesFromChanges(list, ev, new Set(), "phone.home");
assert.deepEqual(notes.map((n) => n.key), ["q:home:t:2", "h:home:g:k11/research:7", "a:home:n"]);
assert.equal(notes[0].body, "The assistant asks: Which car?");
assert.equal(notes[1].body, "Two are open.");
assert.deepEqual(notesFromChanges(list, ev, new Set(notes.map((n) => n.key)), "phone.home"), [], "never twice");
assert.deepEqual(notesFromChanges({ ...list, session: "" }, ev.slice(0, 1), new Set()), [], "no session: comments are just comments");

const due = dueTodayNotes(list, [it("a", "open", { due: "2026-10-11" }), it("b", "done", { due: "2026-10-11" }), it("c", "open", { due: "2026-10-09" }), it("d", "open", { due: "2026-10-12" })], now, new Set());
assert.deepEqual(due.map((n) => [n.item, n.title]), [["a", "Due today"], ["c", "Overdue"]]);

assert.equal(baseUrl("fd00:1::5", 7389), "http://[fd00:1::5]:7389");
assert.equal(baseUrl("[fd00::1]:7390", 7389), "http://[fd00::1]:7390");
assert.equal(baseUrl("server.home.mesh", 7389), "http://server.home.mesh:7389");
assert.equal(baseUrl("http://10.0.0.2:8000/", 7389), "http://10.0.0.2:8000");

assert.equal(hasContext(null), false);
assert.equal(hasContext({ place: "  ", notes: "" , by: "x", updated: "t" }), false, "by/updated alone isn't content");
assert.equal(hasContext({ currency: "CZK" }), true);

assert.equal(isQuestion("Which car?"), true);
assert.equal(isQuestion("**Kdy** to potřebuješ?\n"), true);
assert.equal(isQuestion("Is it the \"blue one?\""), true);
assert.equal(isQuestion("Shrnutí doplněno: dvě garáže mají v sobotu otevřeno."), false);
assert.equal(isQuestion("Why? Because it's cheaper."), false, "a question mark in the middle doesn't make it a question");
const noteEv = [{ seq: 1, at: "", by: "foray-home", op: "comment", item: it("u", "open", { title: "tires", comments: [{ by: "foray-home", at: "9", text: "Shrnutí doplněno." }] }) }];
assert.equal(notesFromChanges(list, noteEv as Change[], new Set())[0].body, "The assistant: Shrnutí doplněno.");

// arrange: needs-you first, groups, sorts
{
  const q = (by: string, text: string) => ({ comments: [{ by, at: "1", text }] });
  const xs: Item[] = [
    it("a", "open", { title: "Banana", due: "2026-10-20", updated: "2026-10-01", created: "2026-09-01", who: "Anna", tags: ["food", "shop"] }),
    it("b", "open", { title: "apple", updated: "2026-10-05", created: "2026-09-05" }),
    it("c", "open", { title: "Cherry", due: "2026-10-12", updated: "2026-10-02", created: "2026-09-02", who: "Václav", tags: ["food"] }),
    it("d", "waiting", { title: "Dentist", ...q("foray-home", "Which day suits you?") }),
    it("e", "inbox", { title: "Eggs", ...q("foray-home", "Shrnutí doplněno.") }),
    it("f", "done", { title: "Fig", updated: "2026-10-09" }),
    it("g", "dropped", { title: "Grapes", updated: "2026-10-10" }),
    it("h", "suggested", { title: "Honey" }),
    it("i", "done", { title: "Ice", ...q("foray-home", "Done?") }),
  ];
  const ids = (l: Item[]) => l.map((x) => x.id);
  let r = arrange(xs, "foray-home", "due", "state");
  assert.deepEqual(ids(r.needs), ["d"], "a session question on an active item; not a note, not a done item");
  assert.deepEqual(r.groups.map((g) => g.title), ["New", "To do"], "Waiting is empty once d moved to Needs you");
  assert.deepEqual(ids(r.groups[1].items), ["c", "a", "b"], "due soonest, undated last");
  assert.deepEqual(ids(r.done), ["g", "f", "i"]);
  assert.deepEqual(ids(r.suggested), ["h"]);
  assert.equal(needsYou(xs[3], ""), false, "no session, nobody asks");
  r = arrange(xs, "foray-home", "az", "none");
  assert.deepEqual(r.groups.map((g) => g.title), ["To do"]);
  assert.deepEqual(ids(r.groups[0].items), ["b", "a", "c", "e"], "A–Z ignores case");
  r = arrange(xs, "foray-home", "newest", "who");
  assert.deepEqual(r.groups.map((g) => g.title), ["Anna", "Václav", "Anyone"]);
  assert.deepEqual(ids(r.groups[2].items), ["b", "e"], "Anyone last; newest = latest created first, none last");
  r = arrange(xs, "foray-home", "changed", "tag");
  assert.deepEqual(r.groups.map((g) => g.title), ["#food", "#shop", "No tag"]);
  assert.deepEqual(ids(r.groups[0].items), ["c", "a"], "an item with two tags is under both; changed = newest update first");
  assert.deepEqual(ids(r.groups[1].items), ["a"]);
}

assert.equal(validAgent("k11/research"), true);
assert.equal(validAgent(" duet/duet "), true);
assert.equal(validAgent("research"), false);
assert.equal(validAgent("a/b/c"), false);
assert.deepEqual(trustProblems({ "k11/research": "accepting", "x/y": "no longer accepting", "duet/duet": "duet is not on this list's mesh" }),
  ["duet/duet: duet is not on this list's mesh"]);
assert.deepEqual(trustProblems(undefined), []);
assert.equal(agentBase("http://[fdb0::1]:7389"), "http://[fdb0::1]:7387");

console.log("MODEL OK");

// ── item references and links ──
{
  const M = await import("../src/model.ts");
  const base = M.baseUrl("fd00:1::5", 7389);
  assert.equal(M.itemRef(base, { name: "office" }, { id: "a1b2" }), "http://[fd00:1::5]:7389/v1/lists/office/items/a1b2");
  const link = M.itemLink("fd00:1::5", 7389, "office", "a1b2");
  assert.equal(link, "foray://item?address=fd00:1::5&list=office&id=a1b2");
  assert.deepEqual(M.parseForayLink(link), { kind: "item", address: "fd00:1::5", port: 7389, list: "office", id: "a1b2" });
  assert.equal(M.itemRef(M.baseUrl("10.0.0.2", 8000), { name: "home list" }, { id: "x" }), "http://10.0.0.2:8000/v1/lists/home%20list/items/x");
  assert.deepEqual(M.parseForayLink(M.itemLink("10.0.0.2", 8000, "home list", "x")), { kind: "item", address: "10.0.0.2", port: 8000, list: "home list", id: "x" });
  assert.deepEqual(M.parseForayLink("foray://add?address=fd00::1&port=7390"), { kind: "add", address: "fd00::1", port: 7390 });
  assert.equal(M.parseForayLink("foray://item?address=fd00::1&list=x"), null);
  assert.equal(M.parseForayLink("https://example.com"), null);
  assert.equal(M.parseForayLink("foray://add?address=%E0%A4%A"), null);
}

// ── the outbox (docs/design.md §7.1) ──
{
  const { withOutbox, remapOps, mergeFound, isUnsentId, moveBlocked } = await import("../src/model.ts");
  type Op = import("../src/model.ts").OutOp;
  const base = "http://[fd00::1]:7389", at = "2026-10-16T19:00:00Z";
  const kept = [it("a", "open", { comments: [{ by: "k", at: "", text: "hi" }] }), it("b", "open")];
  const ops: Op[] = [
    { id: "unsent-1", at, base, list: "home", kind: "add", body: { title: "Milk", state: "open" } },
    { id: "unsent-2", at, base, list: "home", kind: "patch", item: "b", body: { state: "done" } },
    { id: "unsent-3", at, base, list: "home", kind: "comment", item: "a", text: "on it" },
    { id: "unsent-4", at, base, list: "home", kind: "patch", item: "gone", body: { title: "x" } },
  ];
  const shown = withOutbox(kept, ops, "phone.home");
  assert.deepEqual(shown.map((x) => x.id), ["a", "b", "unsent-1"], "kept order, the unsent add last, a write to a vanished item skipped");
  assert.equal(shown[1].state, "done");
  assert.equal(shown[1].unsent, true);
  assert.equal(shown[2].title, "Milk");
  assert.equal(shown[2].unsent, true);
  assert.equal(shown[2].added_by, "phone.home");
  assert.deepEqual(shown[0].comments!.map((c) => [c.text, !!c.unsent]), [["hi", false], ["on it", true]]);
  assert.equal(kept[1].state, "open", "the kept copy itself is never changed");
  assert.equal(withOutbox(kept, [], "me"), kept, "nothing waiting: the same array");
  assert.ok(isUnsentId("unsent-1") && !isUnsentId("a") && !isUnsentId(undefined));

  // Moving copies what the service has: nothing of the item may still be only on the phone.
  const clean = { dirty: false, reply: "" };
  assert.equal(moveBlocked(kept[1], [], clean), null, "nothing waiting: it can move");
  assert.equal(moveBlocked(it("c", "open"), ops, clean), null, "other items' writes don't hold it");
  assert.equal(moveBlocked(shown[1], [], clean)?.title, "Not sent yet", "marked unsent on screen");
  assert.equal(moveBlocked(kept[1], ops, clean)?.title, "Not sent yet", "a change in the outbox, not marked on screen yet");
  assert.equal(moveBlocked(kept[0], ops, clean)?.title, "Not sent yet", "a note in the outbox");
  assert.equal(moveBlocked({ id: "unsent-1" }, ops, clean)?.title, "Not sent yet", "added on the phone");
  assert.equal(moveBlocked(kept[1], [], { dirty: true, reply: "" })?.title, "Save your changes first");
  assert.equal(moveBlocked(kept[1], [], { dirty: false, reply: "call them" })?.title, "Send your note first");
  assert.equal(moveBlocked(kept[1], [], { dirty: false, reply: "  " }), null, "blanks are not a note");

  const later: Op[] = [
    { id: "unsent-5", at, base, list: "home", kind: "comment", item: "unsent-1", text: "2 l" },
    { id: "unsent-6", at, base, list: "home", kind: "patch", item: "b", body: { who: "k" } },
  ];
  const re = remapOps(later, "unsent-1", "i42");
  assert.equal((re[0] as any).item, "i42", "a note on an unsent item follows it to its real id");
  assert.equal((re[1] as any).item, "b");

  const f = (b: string, name: string, mesh = "home") => ({ base: b, machine: b, list: { name, title: name, mesh, seq: 1 } });
  const prev = [f("A", "shop"), f("B", "garden"), f("A", "old")];
  const merged = mergeFound(prev, [f("A", "shop"), f("A", "new")], ["A"]);
  assert.deepEqual(merged.map((x) => x.base + ":" + x.list.name), ["B:garden", "A:new", "A:shop"], "A replaces its own lists; B, not answering, keeps its copy");
  assert.deepEqual(mergeFound(prev, [], ["B"]).map((x) => x.list.name), ["old", "shop"], "a computer that answered with no lists has none");

  const tf = (b: string, machine: string, mesh: string) => ({ base: b, machine, list: { mesh } });
  assert.deepEqual(listTargets([tf("A", "crib", "office"), tf("B", "pi", "home"), tf("A", "crib", "office")]),
    [{ base: "B", machine: "pi", mesh: "home" }, { base: "A", machine: "crib", mesh: "office" }], "one per computer, by mesh");
  assert.deepEqual(listTargets([]), [], "no lists: nowhere known to make one");
}

// Capture: an item added with notes only gets a provisional title until the assistant names it.
{
  const { provisionalTitle, autoTitled, withOutbox } = await import("../src/model.ts");
  assert.equal(provisionalTitle("Buy tyres"), "Buy tyres");
  assert.equal(provisionalTitle("  buy new\nwinter tyres  "), "buy new winter tyres", "spaces and lines folded");
  const long = "buy new winter tyres for the Octavia, compare what fits, budget about 12000 CZK and book the change";
  const p = provisionalTitle(long);
  assert.ok(p.length <= 61 && p.endsWith("…"), "cut at about 60 characters: " + p);
  assert.equal(p, "buy new winter tyres for the Octavia, compare what fits…", "at a word, without a trailing comma");
  assert.ok(provisionalTitle("x".repeat(100)).length === 61, "one long word: cut anyway");
  assert.equal(provisionalTitle(undefined), "");
  const at = "2026-11-12T10:00:00Z";
  const shown = withOutbox([], [{ id: "unsent-1", at, base: "B", list: "l", kind: "add", body: { notes: long, state: "open" } }], "me");
  assert.equal(shown[0].title, p, "kept on the phone: the provisional title");
  assert.ok(autoTitled(shown[0]), "and marked as provisional");
  const named = withOutbox([], [{ id: "unsent-2", at, base: "B", list: "l", kind: "add", body: { title: "Tyres", notes: long } }], "me");
  assert.equal(named[0].title, "Tyres");
  assert.ok(!autoTitled(named[0]), "a title the person gave is theirs");
  const edited = withOutbox([{ id: "i1", title: "buy new…", state: "open", title_by: "auto" }],
    [{ id: "o1", at, base: "B", list: "l", kind: "patch", item: "i1", body: { title: "Winter tyres" } }], "me");
  assert.ok(!autoTitled(edited[0]), "a person's title edit ends the provisional mark");
  const other = withOutbox([{ id: "i1", title: "buy new…", state: "open", title_by: "auto" }],
    [{ id: "o1", at, base: "B", list: "l", kind: "patch", item: "i1", body: { state: "done" } }], "me");
  assert.ok(autoTitled(other[0]), "other changes leave it");
}

{
  const { parseShareLink, parseForayLink } = await import("../src/model.ts");
  assert.equal(parseShareLink("foray://share?text=" + encodeURIComponent("Look: https://x.cz/a?b=1&c=2\nok")), "Look: https://x.cz/a?b=1&c=2\nok");
  assert.equal(parseShareLink("foray://share?text="), null);
  assert.equal(parseShareLink("foray://add?address=fd00::1"), null);
  assert.equal(parseShareLink("foray://share?text=%E0%A4%A"), null, "bad encoding: nothing");
  assert.equal(parseForayLink("foray://share?text=hi"), null, "not a setup link");
}
