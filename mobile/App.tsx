// Foray: the household's shared lists. Plain words in the main flow: lists, things to do, who, when.
import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Alert, AppState, BackHandler, Dimensions, Keyboard, Linking, Modal, Platform, Pressable, RefreshControl, ScrollView, StyleSheet,
  Text, TextInput, ToastAndroid, View,
} from "react-native";
import { StatusBar } from "expo-status-bar";
import { SafeAreaProvider, SafeAreaView } from "react-native-safe-area-context";
import DateTimePicker from "@react-native-community/datetimepicker";
import * as Notifications from "expo-notifications";
import * as Clipboard from "expo-clipboard";
import { parseMarkdown, stripMarkdown, previewLine, Inline, Block } from "./src/md";
import { api, ApiError, MadeList } from "./src/api";
import { store, Machine } from "./src/store";
import { checkAll, findLists, Found } from "./src/poll";
import { enqueue, flush, makeOp, offline, pending, sendOp } from "./src/outbox";
import { registerBackground } from "./src/background";
import { findAgents } from "./src/agents";
import { Item, ListInfo, ListContext, State, applyChanges, dueBucket, dueLabel, whoLabel, hasContext, isQuestion, validAgent, trustProblems, Helper, arrange, SORTS, GROUPS, SortBy, GroupBy, HELP_KINDS, baseUrl, itemRef, parseForayLink, parseShareLink, NewOp, OutOp, withOutbox, moveBlocked, mergeFound, isUnsentId, listTargets, ListTarget, autoTitled } from "./src/model";

// The Shrooms palette, dark like the Basecamp view and the Shrooms app. Colour carries meaning:
// phosphor = primary / done, amber = overdue or needs attention, rust = errors, violet = the
// assistant, sky = links in text and "needs you". Everything else is bone and ash on void.
const C = {
  bg: "#0b0d0f", card: "#14181c", raised: "#1b2026", line: "#262d35",
  text: "#e2e7eb", sub: "#7d8791", faint: "#56606a",
  accent: "#35f0a0", accentSoft: "#1b2026", warn: "#f0b429", rust: "#e05252", violet: "#9a7bff", blue: "#5aa9ff",
};
const MONO = "monospace";
const toast = (m: string) => { if (Platform.OS === "android") ToastAndroid.show(m, ToastAndroid.SHORT); };
const msg = (e: unknown) => (e instanceof Error ? e.message : String(e));
const cap = (s: string) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : s);
const isoDay = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;

Notifications.setNotificationHandler({
  handleNotification: async () => ({ shouldShowBanner: true, shouldShowList: true, shouldPlaySound: false, shouldSetBadge: false }),
});

type Open = { base: string; list: ListInfo; draft?: string };   // draft: text shared from another app, for the capture box

// Bottom padding that keeps inputs above the keyboard. With Android's edge-to-edge layout the window
// often doesn't shrink for the keyboard; when it does, only the part it didn't cover is padded.
function useKeyboardPad(): number {
  const [pad, setPad] = useState(0);
  useEffect(() => {
    const full = Dimensions.get("window").height;
    const show = Keyboard.addListener("keyboardDidShow", (e) => {
      const shrunk = Math.max(0, full - Dimensions.get("window").height);
      setPad(Math.max(0, e.endCoordinates.height - shrunk));
    });
    const hide = Keyboard.addListener("keyboardDidHide", () => setPad(0));
    return () => { show.remove(); hide.remove(); };
  }, []);
  return pad;
}

// Hardware Back closes the screen on top instead of leaving the app.
function useBack(handler: () => void) {
  const ref = useRef(handler);
  ref.current = handler;
  useEffect(() => {
    const sub = BackHandler.addEventListener("hardwareBackPress", () => { ref.current(); return true; });
    return () => sub.remove();
  }, []);
}

export default function App() {
  return (
    <SafeAreaProvider>
      <SafeAreaView style={{ flex: 1, backgroundColor: C.bg }} edges={["top", "bottom"]}>
        <StatusBar style="light" />
        <Main />
      </SafeAreaView>
    </SafeAreaProvider>
  );
}

function Main() {
  const [machines, setMachines] = useState<Machine[] | null>(null);
  const [found, setFound] = useState<Found[]>([]);
  const [unreachable, setUnreachable] = useState<string[]>([]);
  const [loading, setLoading] = useState(false);
  const [open, setOpen] = useState<Open | null>(null);
  const [shared, setShared] = useState<string | null>(null);   // text shared from another app, waiting for a list
  const [openItem, setOpenItem] = useState<string | null>(null);
  const [settings, setSettings] = useState(false);
  const [stale, setStale] = useState<Set<string>>(new Set());   // computers whose lists are shown from the copy
  const [unsent, setUnsent] = useState<Record<string, number>>({});   // "base|list" → writes not sent yet

  // The lists this phone last saw show at once; each computer then replaces its own lists as it
  // answers, so one that is off doesn't hold up the others (docs/design.md §7.1).
  const shown = useRef<Found[]>([]);
  const show = useCallback((fs: Found[]) => { shown.current = fs; setFound(fs); store.setFound(fs); }, []);
  const updateList = useCallback((base: string, info: ListInfo) => {
    show(shown.current.map((f) => (f.base === base && f.list.name === info.name ? { ...f, list: { ...f.list, ...info } } : f)));
  }, [show]);
  const countUnsent = useCallback(() => store.outbox().then((ops) => {
    const c: Record<string, number> = {};
    for (const o of ops) c[o.base + "|" + o.list] = (c[o.base + "|" + o.list] || 0) + 1;
    setUnsent(c);
  }), []);
  const sendWaiting = useCallback((base: string) => flush(base).then((f) => {
    if (f.failed.length) Alert.alert("Not everything was accepted", f.failed.join("\n\n"));
    countUnsent();
  }).catch(() => {}), [countUnsent]);
  const refresh = useCallback(async () => {
    setLoading(true);
    try {
      const ms = await store.machines();
      setMachines(ms);
      const bases = new Set(ms.map((m) => baseUrl(m.address, m.port)));
      if (!shown.current.length) {
        const kept = (await store.found()).filter((f) => bases.has(f.base));
        if (kept.length) { shown.current = kept; setFound(kept); }
      }
      countUnsent();
      const r = await findLists((base, lists) => { show(mergeFound(shown.current, lists, [base])); sendWaiting(base); });
      show(shown.current.filter((f) => bases.has(f.base)));   // a forgotten computer's lists go
      setUnreachable(r.unreachable);
      setStale(new Set([...bases].filter((b) => !r.answered.includes(b))));
    } finally { setLoading(false); }
  }, [show, countUnsent, sendWaiting]);

  // foray://add?address=<overlay>[&port=N]: setting up by scanning a QR instead of typing.
  // foray://item?address=…&list=…&id=…: an item's reference; adds its machine if this phone lacks it,
  // then opens the list and the item.
  const onLink = useCallback(async (url: string | null) => {
    // Shared from another app: pick a list, and the text is waiting in its capture box.
    const sharedText = parseShareLink(url);
    if (sharedText) { setShared(sharedText); setOpen(null); setOpenItem(null); return; }
    const l = parseForayLink(url);
    if (!l) return;
    const ms = await store.machines();
    const known = ms.some((m) => baseUrl(m.address, m.port) === baseUrl(l.address, l.port));
    if (!known) await store.setMachines([...ms, { address: l.address, port: l.port }]);
    if (l.kind === "add") { toast("Added. Looking for lists…"); refresh(); return; }
    if (!known) toast("Added its machine. Opening…");
    await refresh();
    const { found: fs } = await findLists();
    const f = fs.find((x) => x.base === baseUrl(l.address, l.port) && x.list.name === l.list);
    if (!f) { toast("Couldn't reach that list. Is this phone on its mesh?"); return; }
    setOpen({ base: f.base, list: f.list }); setOpenItem(l.id);
  }, []);   // eslint-disable-line react-hooks/exhaustive-deps

  useEffect(() => {
    refresh();
    Linking.getInitialURL().then(onLink).catch(() => {});
    const linkSub = Linking.addEventListener("url", (e) => { onLink(e.url); });
    Notifications.requestPermissionsAsync().catch(() => {});
    registerBackground();
    // A tap on a notification opens its list and item.
    const sub = Notifications.addNotificationResponseReceivedListener((r) => {
      const d = r.notification.request.content.data as any;
      if (!d || !d.base || !d.list) return;
      findLists().then(({ found: fs }) => {
        const f = fs.find((x) => x.base === d.base && x.list.name === d.list);
        if (f) { setOpen({ base: f.base, list: f.list }); setOpenItem(d.item || null); }
      });
    });
    return () => { sub.remove(); linkSub.remove(); };
  }, [refresh, onLink]);

  // While the app is open: check every 30 s (notifications for lists not on screen).
  useEffect(() => {
    const t = setInterval(() => { if (AppState.currentState === "active") checkAll({ notify: true, quietList: open?.list.name }).then((r) => {
      show(mergeFound(shown.current, r.found, r.answered));
      setStale((st) => new Set([...st].filter((b) => !r.answered.includes(b))));
      countUnsent();
    }).catch(() => {}); }, 30000);
    return () => clearInterval(t);
  }, [open, show, countUnsent]);

  if (machines === null) return <View style={{ flex: 1 }} />;
  if (open) {
    const otherLists = found
      .filter((f) => f.base === open.base && f.list.mesh === open.list.mesh && f.list.name !== open.list.name)
      .map((f) => f.list);
    return <ListScreen key={open.base + "|" + open.list.name + "|" + (openItem || "") + "|" + (open.draft ? "s" : "")} base={open.base} info={open.list} otherLists={otherLists} initialItem={openItem}
      initialDraft={open.draft} onBack={() => { setOpen(null); setOpenItem(null); refresh(); }}
      onRenamed={(info) => { setOpen((o) => (o ? { ...o, list: info } : o)); updateList(open.base, info); }} />;
  }

  const byMesh = new Map<string, Found[]>();
  for (const f of found) { const k = f.list.mesh; (byMesh.get(k) || byMesh.set(k, []).get(k)!).push(f); }

  return (
    <View style={{ flex: 1 }}>
      <View style={s.header}>
        <Text style={s.appTitle}>Foray</Text>
        <Pressable hitSlop={10} onPress={() => setSettings(true)}><Text style={s.headerLink}>Computers</Text></Pressable>
      </View>
      <ScrollView contentContainerStyle={{ padding: 16, gap: 12 }} refreshControl={<RefreshControl refreshing={loading} onRefresh={refresh} colors={[C.accent]} progressBackgroundColor={C.card} />}>
        {!!shared && (
          <View style={[s.card, { borderColor: C.accent, borderWidth: 1 }]}>
            <Text style={s.body}>Add this to a list: pick one below.</Text>
            <Text style={s.sub} numberOfLines={4}>{shared}</Text>
            <Pressable hitSlop={8} onPress={() => setShared(null)}><Text style={[s.fold, { color: C.sub }]}>Never mind</Text></Pressable>
          </View>
        )}
        {machines.length === 0 && <AddMachine first onAdded={refresh} />}
        {machines.length > 0 && found.length === 0 && !loading && (
          <View style={s.card}>
            <Text style={s.body}>No lists found yet.</Text>
            <Text style={s.sub}>The computer that keeps your lists may be off, or this phone isn't connected to it. Pull down to try again.</Text>
          </View>
        )}
        {[...byMesh.entries()].map(([mesh, fs]) => (
          <View key={mesh} style={{ gap: 8 }}>
            {byMesh.size > 1 && <Text style={s.groupLabel}>{cap(mesh)}</Text>}
            {fs.map((f) => {
              const c = f.list.counts || {};
              const todo = (c.open || 0) + (c.inbox || 0);
              const n = unsent[f.base + "|" + f.list.name] || 0;
              return (
                <Pressable key={f.base + f.list.name} style={s.listCard} onPress={() => { setOpen({ base: f.base, list: f.list, draft: shared || undefined }); setShared(null); }}>
                  <Text style={s.listTitle}>{f.list.title || f.list.name}</Text>
                  <Text style={s.sub}>{[todo ? `${todo} to do` : "Nothing to do", c.waiting ? `${c.waiting} waiting` : "", stale.has(f.base) ? "as last seen" : ""].filter(Boolean).join(" · ")}</Text>
                  {n > 0 && <Text style={[s.sub, { color: C.warn }]}>{n === 1 ? "1 change" : `${n} changes`} not sent yet</Text>}
                </Pressable>
              );
            })}
          </View>
        ))}
        {found.length > 0 && <NewList targets={listTargets(found).filter((t) => !stale.has(t.base))} showMesh={byMesh.size > 1}
          onMade={(base, list) => {
            setOpen({ base, list }); setOpenItem(null);
            if (list.assistant_error) Alert.alert("The list is made, without an assistant", list.assistant_error);
          }} />}
        {unreachable.length > 0 && found.length > 0 && <Text style={s.hint}>Not answering right now: {unreachable.join(", ")}</Text>}
      </ScrollView>
      <Modal visible={settings} animationType="slide" onRequestClose={() => setSettings(false)}>
        <Settings onClose={() => { setSettings(false); refresh(); }} />
      </Modal>
    </View>
  );
}

// "+ New list": a title, and where when lists come from more than one computer. Made on the mesh
// the chosen computer is reached through (POST /v1/lists), then opened. Needs that computer to
// answer now: unlike items, a new list isn't queued.
function NewList({ targets, showMesh, onMade }: { targets: ListTarget[]; showMesh: boolean; onMade: (base: string, list: MadeList) => void }) {
  const [editing, setEditing] = useState(false);
  const [title, setTitle] = useState("");
  const [where, setWhere] = useState(0);
  const [busy, setBusy] = useState(false);
  const [canAssist, setCanAssist] = useState<Record<string, boolean>>({});   // base → whoami's can_assist
  const [assistant, setAssistant] = useState(false);
  const chosen = targets[Math.min(where, targets.length - 1)]?.base;
  // An assistant is only for the computer's owners: ask the chosen computer whether this phone is one.
  useEffect(() => {
    if (!editing || !chosen || chosen in canAssist) return;
    api.whoami(chosen).then((w) => setCanAssist((c) => ({ ...c, [chosen]: !!w.can_assist }))).catch(() => {});
  }, [editing, chosen]);   // eslint-disable-line react-hooks/exhaustive-deps
  if (!editing) return (
    <Pressable hitSlop={8} onPress={() => setEditing(true)}><Text style={s.headerLink}>+ New list</Text></Pressable>
  );
  const t = targets[Math.min(where, targets.length - 1)];
  const withAssistant = assistant && !!t && !!canAssist[t.base];
  const label = (x: ListTarget) => showMesh ? `${cap(x.mesh)} · ${x.machine}` : x.machine;
  const make = async () => {
    const tt = title.trim();
    if (!tt || !t) return;
    setBusy(true);
    try {
      const list = await api.createList(t.base, tt, withAssistant);
      setEditing(false); setTitle(""); setAssistant(false);
      onMade(t.base, list);
    } catch (e: any) {
      const msg = e instanceof ApiError && e.status === 409 ? "There's already a list with that name. Try another title."
        : e instanceof ApiError && e.status === 403 ? "That computer doesn't know this phone, so it can't make a list for it."
        : e?.message || "Couldn't make the list.";
      Alert.alert("No new list", msg);
    } finally { setBusy(false); }
  };
  return (
    <View style={s.card}>
      <Text style={s.cardTitle}>New list</Text>
      <TextInput style={[s.input, { marginTop: 10 }]} value={title} onChangeText={setTitle} placeholder="Title, e.g. Weekend shopping" placeholderTextColor={C.faint}
        autoFocus onSubmitEditing={make} />
      {targets.length > 1 && (
        <View style={[s.chips, { marginTop: 10 }]}>
          {targets.map((x, i) => (
            <Pressable key={x.base} style={[s.chip, i === where && s.chipOn]} onPress={() => setWhere(i)}><Text style={s.chipT}>{label(x)}</Text></Pressable>
          ))}
        </View>
      )}
      {targets.length === 0 && <Text style={[s.hint, { marginTop: 10 }]}>None of the computers keeping your lists is answering right now.</Text>}
      {!!t && canAssist[t.base] && (
        <View style={{ marginTop: 10 }}>
          <View style={s.chips}>
            <Pressable style={[s.chip, assistant && s.chipOn]} onPress={() => setAssistant((a) => !a)}><Text style={s.chipT}>{assistant ? "✓ " : ""}With an assistant</Text></Pressable>
          </View>
          <Text style={[s.hint, { marginTop: 6 }]}>An assistant on {t.machine} helps with the list's items. Setting it up takes a moment.</Text>
        </View>
      )}
      <View style={{ flexDirection: "row", gap: 10, marginTop: 10 }}>
        <Pressable onPress={make} disabled={busy || !title.trim() || !t} style={[s.primaryBtn, { flex: 1 }, (busy || !title.trim() || !t) && { opacity: 0.5 }]}>
          <Text style={s.primaryBtnT}>{busy ? (withAssistant ? "Making it and its assistant…" : "Making…") : "Make the list"}</Text>
        </Pressable>
        <Pressable onPress={() => { setEditing(false); setTitle(""); }} style={[s.chip, { justifyContent: "center", paddingHorizontal: 16 }]}><Text style={s.chipT}>Cancel</Text></Pressable>
      </View>
    </View>
  );
}

function AddMachine({ first, onAdded }: { first?: boolean; onAdded: () => void }) {
  const [addr, setAddr] = useState("");
  const [busy, setBusy] = useState(false);
  const add = async () => {
    const a = addr.trim();
    if (!a) return;
    setBusy(true);
    try {
      const portMatch = /\]:(\d+)$|^[^:]+:(\d+)$/.exec(a);
      const m: Machine = { address: a, port: portMatch ? Number(portMatch[1] || portMatch[2]) : 7389 };
      try { await api.lists(baseUrl(m.address, m.port)); }
      catch { Alert.alert("No answer from that address", "Check the address, and that this phone is connected to the same network as that computer. You can add it anyway."); }
      const ms = await store.machines();
      if (!ms.some((x) => x.address === m.address && x.port === m.port)) await store.setMachines([...ms, m]);
      setAddr(""); onAdded();
    } finally { setBusy(false); }
  };
  return (
    <View style={s.card}>
      {first && <Text style={s.cardTitle}>Welcome to Foray</Text>}
      <Text style={s.sub}>{first ? "Foray keeps your household's lists on one of your computers. Type its address once; whoever set Foray up can tell you what it is." : "Add another computer that keeps lists."}</Text>
      <TextInput style={[s.input, { marginTop: 10 }]} value={addr} onChangeText={setAddr} placeholder="Computer address" placeholderTextColor={C.faint}
        autoCapitalize="none" autoCorrect={false} onSubmitEditing={add} />
      <Pressable onPress={add} disabled={busy || !addr.trim()} style={[s.primaryBtn, { marginTop: 10 }, (busy || !addr.trim()) && { opacity: 0.5 }]}>
        <Text style={s.primaryBtnT}>{busy ? "Looking…" : "Add"}</Text>
      </Pressable>
    </View>
  );
}

function Settings({ onClose }: { onClose: () => void }) {
  const [ms, setMs] = useState<Machine[]>([]);
  const load = useCallback(() => { store.machines().then(setMs); }, []);
  useEffect(load, [load]);
  const remove = (m: Machine) => Alert.alert("Forget this computer?", "Its lists stay where they are; this phone just stops showing them.", [
    { text: "Keep", style: "cancel" },
    { text: "Forget", style: "destructive", onPress: async () => { await store.setMachines(ms.filter((x) => x !== m)); await store.forget(baseUrl(m.address, m.port)); load(); } },
  ]);
  return (
    <SafeAreaView style={{ flex: 1, backgroundColor: C.bg }}>
      <View style={s.header}>
        <Pressable hitSlop={10} onPress={onClose}><Text style={s.headerLink}>‹ Back</Text></Pressable>
        <Text style={s.screenTitle}>Computers</Text>
        <View style={{ width: 50 }} />
      </View>
      <ScrollView contentContainerStyle={{ padding: 16, gap: 12 }}>
        {ms.map((m) => (
          <View key={m.address + m.port} style={[s.card, { flexDirection: "row", alignItems: "center" }]}>
            <Text style={[s.body, { flex: 1 }]} numberOfLines={1}>{m.address}{m.port !== 7389 ? `  (port ${m.port})` : ""}</Text>
            <Pressable hitSlop={8} onPress={() => remove(m)}><Text style={{ fontFamily: MONO, color: C.rust }}>Forget</Text></Pressable>
          </View>
        ))}
        <AddMachine onAdded={load} />
      </ScrollView>
    </SafeAreaView>
  );
}

// ── one list ─────────────────────────────────────────────────────────────────
function ListScreen({ base, info, otherLists, initialItem, initialDraft, onBack, onRenamed }: { base: string; info: ListInfo; otherLists: ListInfo[]; initialItem: string | null; initialDraft?: string; onBack: () => void; onRenamed: (info: ListInfo) => void }) {
  const [list, setList] = useState<ListInfo>(info);
  const [items, setItems] = useState<Item[]>([]);
  const [asks, setAsks] = useState<{ from: string; title: string }[]>([]);
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState("");
  const [readOnly, setReadOnly] = useState(false);
  const [me, setMe] = useState("");
  const [canAssist, setCanAssist] = useState(false);   // whoami: this phone is one of the computer's owners
  const [assisting, setAssisting] = useState(false);
  // Capture: one box of free text, sent as the item's notes; the list's assistant names it.
  const [draft, setDraft] = useState(initialDraft || "");
  const [more, setMore] = useState(false);
  const [mTitle, setMTitle] = useState("");
  const [mDue, setMDue] = useState("");
  const [mWho, setMWho] = useState("");
  const [mTags, setMTags] = useState("");
  const [mPicker, setMPicker] = useState(false);
  const [showDone, setShowDone] = useState(false);
  const [showSuggested, setShowSuggested] = useState(false);
  const [sel, setSel] = useState<string | null>(initialItem);
  const [ctx, setCtx] = useState<ListContext | null>(null);
  const [aboutOpen, setAboutOpen] = useState(false);
  const [renaming, setRenaming] = useState(false);
  const [newTitle, setNewTitle] = useState("");
  const [renamingBusy, setRenamingBusy] = useState(false);
  const [away, setAway] = useState(false);   // the computer isn't answering: showing what the phone kept
  const [unsent, setUnsent] = useState<OutOp[]>([]);
  const seq = useRef(0);

  const upsert = (it: Item) => setItems((xs) => applyChanges(xs, [{ seq: Number.MAX_SAFE_INTEGER, at: "", by: "", op: "update", item: it }]));
  const load = useCallback(async () => {
    try {
      const r = await api.list(base, info.name);
      setList(r.list); setItems(r.items || []); setAsks(r.asks || []);
      if (r.context && typeof r.context === "object") setCtx(r.context);
      seq.current = r.list.seq; setError(""); setAway(false); setLoaded(true);
    } catch (e) { if (offline(e)) setAway(true); else setError(msg(e)); setLoaded(true); }
  }, [base, info.name]);
  const reloadUnsent = useCallback(() => pending(base, info.name).then(setUnsent), [base, info.name]);
  // Send what this phone kept while the computer didn't answer, oldest first.
  const sendWaiting = useCallback(async () => {
    // Sent already, by the lists' check or the background task: still read the outbox again, or
    // the marks stay (and an add shows twice: the item caught up, and its unsent copy).
    if (!(await pending(base)).length) { reloadUnsent(); return; }
    const f = await flush(base);
    for (const x of f.sent) if (x.list === info.name) upsert(x.item);
    if (Object.keys(f.ids).length) setSel((cur) => (cur && f.ids[cur] ? f.ids[cur] : cur));
    if (f.failed.length) Alert.alert("Not everything was accepted", f.failed.join("\n\n"));
    else if (f.sent.length && !f.left) toast("Sent what was waiting");
    reloadUnsent();
  }, [base, info.name, reloadUnsent]);
  // Catch up from where the copy is: each event carries the whole item, so it replaces by id. A
  // reset, or a seq that moved with no item (the context, an ask), reads the list whole.
  const catchUp = useCallback(async () => {
    try {
      const ch = await api.changes(base, info.name, seq.current);
      setAway(false);
      if (ch.reset || (typeof ch.seq === "number" && ch.seq !== seq.current && !(ch.events || []).length)) await load();
      else {
        if (ch.events && ch.events.length) setItems((xs) => applyChanges(xs, ch.events));
        if (typeof ch.seq === "number") seq.current = ch.seq;
        setError("");
      }
      sendWaiting();
    } catch (e) { if (offline(e)) setAway(true); else setError(msg(e)); }
  }, [base, info.name, load, sendWaiting]);
  // Keep the copy current: whatever the service last said (never the unsent writes).
  useEffect(() => {
    if (!loaded) return;
    store.setCopy(base, info.name, { list, items, asks, context: ctx, seq: seq.current, at: new Date().toISOString() });
  }, [loaded, list, items, asks, ctx, base, info.name]);
  useEffect(() => {
    // The copy first, at once; then only what changed since.
    (async () => {
      const c = await store.copy(base, info.name);
      if (c) {
        setList(c.list); setItems(c.items); setAsks(c.asks || []); if (c.context) setCtx(c.context);
        seq.current = c.seq; setLoaded(true);
        catchUp();
      } else load();
    })();
    reloadUnsent();
    store.me().then((m) => setMe(m[base] || ""));
    // Who the computer says this phone is, and whether it may change the list.
    api.whoami(base).then(async (w) => {
      if (!w) return;
      if (w.name) { setMe(w.name); const m = await store.me(); m[base] = w.name; await store.setMe(m); }
      setReadOnly(w.can_write === false);
      setCanAssist(!!w.can_assist);
    }).catch(() => {});
  }, [base]);   // eslint-disable-line react-hooks/exhaustive-deps

  // Stay current while on screen: the change feed every 5 s.
  useEffect(() => {
    const t = setInterval(() => { if (AppState.currentState === "active") catchUp(); }, 5000);
    return () => clearInterval(t);
  }, [catchUp]);

  // An add, an update or a note: sent now, or kept in the outbox while the computer doesn't answer
  // (or while older writes still wait, so they arrive in the order they were made).
  const write = async (op: NewOp, ok?: string): Promise<boolean> => {
    // The id is made first: the first try already carries it as its Idempotency-Key, and a write that
    // can't reach the computer waits under that same id, so a resend after a lost answer counts once.
    const out = makeOp(base, info.name, op);
    const queued = (await pending(base)).length > 0 || (op.kind !== "add" && isUnsentId(op.item));
    if (!queued) {
      try { const it = await sendOp(base, info.name, out); upsert(it); if (ok) toast(ok); return true; }
      catch (e) {
        if (!offline(e)) {
          if (e instanceof ApiError && e.status === 403) setReadOnly(true);
          Alert.alert("Couldn't do that", msg(e)); return false;
        }
        setAway(true);
      }
    }
    await enqueue(out);
    await reloadUnsent();
    toast("Kept on this phone. It's sent when the computer answers");
    if (queued) sendWaiting();
    return true;
  };
  const guard = async (f: () => Promise<Item | void>, ok?: string) => {
    try { const it = await f(); if (it) upsert(it); if (ok) toast(ok); return true; }
    catch (e) {
      if (e instanceof ApiError && e.status === 403) setReadOnly(true);
      Alert.alert("Couldn't do that", msg(e)); return false;
    }
  };
  const renameTo = async () => {
    const t = newTitle.trim();
    if (!t || renamingBusy) return;
    setRenamingBusy(true); setError("");
    try {
      const l = await api.renameList(base, list.name, t);
      setList(l); onRenamed(l); setRenaming(false);
    } catch (e) {
      if (e instanceof ApiError && e.status === 403) setReadOnly(true);
      setError(msg(e));
    } finally { setRenamingBusy(false); }
  };
  const canAdd = !!draft.trim() || !!mTitle.trim();
  const addOne = async () => {
    const t = draft.trim(), title = mTitle.trim();
    if (!t && !title) return;
    const tags = mTags.split(",").map((x) => x.trim().replace(/^#/, "")).filter(Boolean);
    const body = { state: "open", ...(t ? { notes: t } : {}), ...(title ? { title } : {}),
                   ...(mDue ? { due: mDue } : {}), ...(mWho.trim() ? { who: mWho.trim() } : {}), ...(tags.length ? { tags } : {}) };
    const keep = { t, title, due: mDue, who: mWho, tags: mTags };
    setDraft(""); setMTitle(""); setMDue(""); setMWho(""); setMTags(""); setMore(false);
    Keyboard.dismiss();
    const ok = await write({ kind: "add", body });
    if (!ok) { setDraft(keep.t); setMTitle(keep.title); setMDue(keep.due); setMWho(keep.who); setMTags(keep.tags); setMore(!!(keep.title || keep.due || keep.who || keep.tags)); }
  };
  const knownWhoAll = useMemo(() => [...new Set(items.map((x) => (x.who || "").trim()).filter(Boolean))].slice(0, 6), [items]);
  const toggleDone = (it: Item) => write({ kind: "patch", item: it.id, body: { state: it.state === "done" ? "open" : "done" } }, it.state === "done" ? "Back on the list" : "Done");
  // What's shown: the service's items with this phone's unsent writes on top.
  const shownItems = useMemo(() => withOutbox(items, unsent, me), [items, unsent, me]);

  // Sort and group: each device remembers its own choice.
  const [view, setView] = useState<{ sort: SortBy; group: GroupBy }>({ sort: "due", group: "state" });
  const [viewOpen, setViewOpen] = useState(false);
  useEffect(() => { store.view().then((v) => { if (v) setView(v); }); }, []);
  const pickView = (v: { sort: SortBy; group: GroupBy }) => { setView(v); store.setView(v); };
  const sec = useMemo(() => arrange(shownItems, list.session, view.sort, view.group), [shownItems, list.session, view]);
  const now = new Date();
  const selected = shownItems.find((x) => x.id === sel) || null;
  useBack(() => { if (!selected && !aboutOpen) onBack(); });

  const Row = ({ it }: { it: Item }) => {
    const b = dueBucket(it.due, now), done = it.state === "done" || it.state === "dropped";
    const helpOpen = (it.help || []).filter((h) => h.state !== "completed" && h.state !== "failed" && h.state !== "canceled").length;
    const lastC = (it.comments || [])[(it.comments || []).length - 1];
    const asked = !!lastC && !!list.session && (lastC.by === list.session || lastC.by.endsWith("/" + list.session));
    return (
      <Pressable style={s.row} onPress={() => setSel(it.id)}>
        <Pressable hitSlop={10} onPress={() => toggleDone(it)} style={[s.check, done && { backgroundColor: C.accent, borderColor: C.accent }]}>
          {done && <Text style={{ fontFamily: MONO, color: C.bg, fontSize: 13, fontWeight: "700" }}>✓</Text>}
        </Pressable>
        <View style={{ flex: 1 }}>
          <Text style={[s.body, autoTitled(it) && { fontStyle: "italic", color: C.sub }, done && { color: C.faint, textDecorationLine: "line-through" }]}>{it.title}</Text>
          {(() => {
            const bits = [
              it.unsent ? "not sent yet" : "",
              autoTitled(it) && !done ? (list.session ? "naming…" : "untitled") : "",
              it.due ? dueLabel(it.due, now) : "",
              it.who || "",
              ...(it.tags || []).map((t) => "#" + t),
              (it.comments || []).length ? `${(it.comments || []).length} 💬` : "",
              helpOpen ? "help on the way" : "",
            ].filter(Boolean);
            return bits.length ? <Text style={[s.sub, !done && (b === "overdue" || b === "today") && { color: C.warn }]} numberOfLines={1}>{bits.join(" · ")}</Text> : null;
          })()}
          {asked && !done && (isQuestion(lastC!.text)
            ? <Text style={[s.sub, { color: C.blue }]} numberOfLines={1}>The assistant asked: {stripMarkdown(lastC!.text)}</Text>
            : <Text style={[s.sub, { color: C.faint }]} numberOfLines={1}>The assistant: {stripMarkdown(lastC!.text)}</Text>)}
          {!!(it.summary || "").trim() && !done && <Text style={s.sub} numberOfLines={1}>{previewLine(it.summary!)}</Text>}
        </View>
      </Pressable>
    );
  };
  const Section = ({ title, list: xs, tone }: { title: string; list: Item[]; tone?: string }) => xs.length ? (
    <View style={{ gap: 6 }}>
      <Text style={[s.groupLabel, tone ? { color: tone } : null]}>{title}{xs.length > 1 ? ` · ${xs.length}` : ""}</Text>
      <View style={s.card0}>{xs.map((it, i) => <View key={it.id} style={i > 0 && s.sep}><Row it={it} /></View>)}</View>
    </View>
  ) : null;

  // The item is a screen in this window, not a Modal: a Modal is its own Android window, which the
  // keyboard covers without resizing, hiding the reply box.
  if (aboutOpen) return <AboutUs base={base} list={list} ctx={ctx} me={me} readOnly={readOnly}
    onClose={() => setAboutOpen(false)} onSaved={(c) => setCtx(c)} onReadOnly={() => setReadOnly(true)} />;
  if (selected) return <ItemSheet base={base} list={list} otherLists={otherLists} item={selected} me={me} readOnly={readOnly} items={shownItems} helpers={ctx?.helpers || []}
    onClose={() => setSel(null)} onChanged={upsert} onWrite={write} onReadOnly={() => setReadOnly(true)} />;

  return (
    <View style={{ flex: 1 }}>
      <View style={s.header}>
        <Pressable hitSlop={10} onPress={onBack}><Text style={s.headerLink}>‹ Lists</Text></Pressable>
        <View style={{ flex: 1, alignItems: "center" }}>
          {readOnly ? <Text style={[s.screenTitle, { flex: 0 }]} numberOfLines={1}>{list.title || list.name}</Text> : (
            <Pressable hitSlop={8} onPress={() => { setNewTitle(list.title || list.name); setRenaming(true); }}>
              <Text style={[s.screenTitle, { flex: 0 }]} numberOfLines={1}>{list.title || list.name}</Text>
            </Pressable>
          )}
          <Pressable hitSlop={8} onPress={() => setAboutOpen(true)}>
            <Text style={{ fontFamily: MONO, fontSize: 13, color: hasContext(ctx) ? C.blue : C.warn }}>{hasContext(ctx) ? "About us" : "Tell the assistant about you"}</Text>
          </Pressable>
        </View>
        <Pressable hitSlop={10} onPress={() => setViewOpen(true)} style={{ width: 50, alignItems: "flex-end" }}>
          <Text style={[s.headerLink, { fontSize: 20 }]} accessibilityLabel="Sort and group">⇅</Text>
        </Pressable>
      </View>
      {renaming && !readOnly && (
        <View style={{ flexDirection: "row", gap: 8, alignItems: "center", paddingHorizontal: 16, paddingBottom: 8 }}>
          <TextInput style={[s.input, { flex: 1 }]} value={newTitle} onChangeText={setNewTitle} maxLength={80} autoFocus onSubmitEditing={renameTo} />
          <Pressable onPress={renameTo} disabled={renamingBusy || !newTitle.trim()} style={[s.primaryBtn, { paddingHorizontal: 14 }, (renamingBusy || !newTitle.trim()) && { opacity: 0.5 }]}>
            <Text style={s.primaryBtnT}>{renamingBusy ? "Saving…" : "Save"}</Text>
          </Pressable>
          <Pressable hitSlop={8} onPress={() => { setRenaming(false); setError(""); }}><Text style={s.headerLink}>Cancel</Text></Pressable>
        </View>
      )}
      {!readOnly && (
        <View style={s.capture}>
          <View style={{ flexDirection: "row", gap: 8, alignItems: "flex-end" }}>
            <TextInput style={[s.input, { flex: 1, maxHeight: 140, textAlignVertical: "top" }]} value={draft} onChangeText={setDraft}
              placeholder="What do you need to do?" placeholderTextColor={C.faint} multiline maxLength={8000} />
            <Pressable onPress={addOne} disabled={!canAdd} style={[s.primaryBtn, { paddingHorizontal: 16 }, !canAdd && { opacity: 0.5 }]}><Text style={s.primaryBtnT}>Add</Text></Pressable>
          </View>
          <View style={{ flexDirection: "row", justifyContent: "space-between", alignItems: "center" }}>
            <Pressable hitSlop={8} onPress={() => setMore(!more)}><Text style={s.fold}>{more ? "Less" : "More…"}</Text></Pressable>
            {!more && !!draft.trim() && <Text style={[s.sub, { color: C.faint }]} numberOfLines={1}>{list.session ? "The assistant names it" : "Named from the first words"}</Text>}
          </View>
          {more && (
            <View style={{ gap: 6 }}>
              <TextInput style={s.input} value={mTitle} onChangeText={setMTitle} placeholder="Title (else the assistant names it)" placeholderTextColor={C.faint} maxLength={200} />
              <View style={s.chips}>
                <Text style={[s.sub, { marginRight: 4 }]}>{mDue ? dueLabel(mDue, now) : "No date"}</Text>
                <Pressable style={s.chip} onPress={() => setMDue(isoDay(now))}><Text style={s.chipT}>Today</Text></Pressable>
                <Pressable style={s.chip} onPress={() => setMDue(isoDay(new Date(now.getFullYear(), now.getMonth(), now.getDate() + 1)))}><Text style={s.chipT}>Tomorrow</Text></Pressable>
                <Pressable style={s.chip} onPress={() => setMPicker(true)}><Text style={s.chipT}>Pick…</Text></Pressable>
                {!!mDue && <Pressable style={s.chip} onPress={() => setMDue("")}><Text style={s.chipT}>Clear</Text></Pressable>}
              </View>
              {mPicker && (
                <DateTimePicker value={/^\d{4}-\d{2}-\d{2}$/.test(mDue) ? new Date(mDue + "T12:00:00") : now} mode="date"
                  onChange={(e, d) => { setMPicker(false); if (e.type === "set" && d) setMDue(isoDay(d)); }} />
              )}
              <TextInput style={s.input} value={mWho} onChangeText={setMWho} placeholder="Who (anyone)" placeholderTextColor={C.faint} />
              {knownWhoAll.length > 0 && (
                <View style={s.chips}>{knownWhoAll.map((w) => <Pressable key={w} style={[s.chip, mWho === w && { borderColor: C.accent }]} onPress={() => setMWho(w)}><Text style={s.chipT}>{w}</Text></Pressable>)}</View>
              )}
              <TextInput style={s.input} value={mTags} onChangeText={setMTags} placeholder="Tags, e.g. car, shopping" placeholderTextColor={C.faint} autoCapitalize="none" />
            </View>
          )}
        </View>
      )}
      <ScrollView contentContainerStyle={{ padding: 16, paddingTop: 8, gap: 14 }} refreshControl={<RefreshControl refreshing={false} onRefresh={load} colors={[C.accent]} progressBackgroundColor={C.card} />} keyboardShouldPersistTaps="handled">
        {!!error && <Text style={[s.sub, { color: C.rust }]}>{error}</Text>}
        {away && <Text style={s.hint}>The computer with this list isn't answering. This is what the phone last saw; changes are kept here and sent when it answers.</Text>}
        {unsent.length > 0 && !away && <Text style={[s.hint, { color: C.warn }]}>{unsent.length === 1 ? "1 change" : `${unsent.length} changes`} not sent yet. Sending…</Text>}
        {readOnly && <Text style={s.hint}>This phone can look at the list but not change it.</Text>}
        {canAssist && !list.session && !away && loaded && (
          <View style={s.card}>
            <Text style={s.body}>This list has no assistant.</Text>
            <Text style={s.sub}>One can help with its items: find things out, compare, plan. Only you can add it, as an owner of this computer.</Text>
            <Pressable disabled={assisting} style={[s.primaryBtn, { marginTop: 10 }, assisting && { opacity: 0.5 }]} onPress={async () => {
              setAssisting(true);
              try {
                const l = await api.addAssistant(base, info.name);
                setList(l);
                if (l.assistant_error) Alert.alert("No assistant yet", l.assistant_error);
                else if (l.session) toast("The assistant is ready");
              } catch (e: any) { Alert.alert("No assistant yet", e?.message || "Couldn't set it up."); }
              finally { setAssisting(false); }
            }}>
              <Text style={s.primaryBtnT}>{assisting ? "Setting it up…" : "Add an assistant"}</Text>
            </Pressable>
          </View>
        )}
        {asks.map((a) => (
          <View key={a.from} style={[s.card, { backgroundColor: C.accentSoft }]}>
            <Text style={s.body}>{a.from} would like to suggest things for this list.</Text>
            {!!a.title && <Text style={s.sub}>First suggestion: “{a.title}”</Text>}
            <View style={{ flexDirection: "row", gap: 18, marginTop: 8 }}>
              <Pressable onPress={() => guard(async () => { await api.allow(base, info.name, a.from); load(); }, "Allowed")}><Text style={{ fontFamily: MONO, color: C.accent, fontWeight: "600" }}>Allow</Text></Pressable>
              <Pressable onPress={() => guard(async () => { await api.ignore(base, info.name, a.from); load(); }, "Ignored")}><Text style={{ fontFamily: MONO, color: C.sub }}>Ignore</Text></Pressable>
            </View>
          </View>
        ))}
        {loaded && !error && sec.needs.length === 0 && sec.groups.length === 0 && (
          <Text style={[s.sub, { textAlign: "center", marginTop: 20 }]}>Nothing to do. Add something above.</Text>
        )}
        <Section title="Needs you" list={sec.needs} tone={C.blue} />
        {sec.groups.map((g) => <Section key={g.key} title={g.title} list={g.items} />)}
        {sec.suggested.length > 0 && (
          <Pressable onPress={() => setShowSuggested(!showSuggested)}><Text style={s.fold}>{showSuggested ? "Hide" : "Show"} suggestions ({sec.suggested.length})</Text></Pressable>
        )}
        {showSuggested && <Section title="Suggested" list={sec.suggested} />}
        {sec.done.length > 0 && (
          <Pressable onPress={() => setShowDone(!showDone)}><Text style={s.fold}>{showDone ? "Hide" : "Show"} done ({sec.done.length})</Text></Pressable>
        )}
        {showDone && <Section title="Done" list={sec.done} />}
      </ScrollView>
      <Modal visible={viewOpen} transparent animationType="fade" onRequestClose={() => setViewOpen(false)}>
        <Pressable style={s.sheetBackdrop} onPress={() => setViewOpen(false)}>
          <Pressable style={s.sheet} onPress={() => {}}>
            <Text style={s.label}>Sort by</Text>
            <View style={s.chips}>{SORTS.map((o) => (
              <Pressable key={o.v} style={[s.chip, view.sort === o.v && s.chipOn]} onPress={() => pickView({ ...view, sort: o.v })}>
                <Text style={s.chipT}>{o.label}</Text>
              </Pressable>
            ))}</View>
            <Text style={s.label}>Group by</Text>
            <View style={s.chips}>{GROUPS.map((o) => (
              <Pressable key={o.v} style={[s.chip, view.group === o.v && s.chipOn]} onPress={() => pickView({ ...view, group: o.v })}>
                <Text style={s.chipT}>{o.label}</Text>
              </Pressable>
            ))}</View>
            <Text style={[s.hint, { marginTop: 10 }]}>What the assistant is waiting on you for always comes first. This phone remembers your choice.</Text>
            <Pressable onPress={() => setViewOpen(false)} style={[s.primaryBtn, { marginTop: 12 }]}><Text style={s.primaryBtnT}>Done</Text></Pressable>
          </Pressable>
        </Pressable>
      </Modal>
    </View>
  );
}

// ── about us: the household's context, which the assistant reads before it helps ─
function AboutUs({ base, list, ctx, me, readOnly, onClose, onSaved, onReadOnly }: {
  base: string; list: ListInfo; ctx: ListContext | null; me: string; readOnly: boolean;
  onClose: () => void; onSaved: (c: ListContext) => void; onReadOnly: () => void;
}) {
  const [place, setPlace] = useState(ctx?.place || "");
  const [language, setLanguage] = useState(ctx?.language || "");
  const [currency, setCurrency] = useState(ctx?.currency || "");
  const [notes, setNotes] = useState(ctx?.notes || "");
  const [helpers, setHelpers] = useState<Helper[]>(ctx?.helpers || []);
  const [cur, setCur] = useState<ListContext | null>(ctx);
  const [trustErr, setTrustErr] = useState<string[]>([]);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const kbPad = useKeyboardPad();
  // Read the freshest copy when the screen opens; fill the fields only if nothing was typed yet.
  const typed = useRef(false);
  useEffect(() => {
    api.context(base, list.name).then((c) => {
      if (!c) return;
      setCur(c);
      if (!typed.current) { setPlace(c.place || ""); setLanguage(c.language || ""); setCurrency(c.currency || ""); setNotes(c.notes || ""); setHelpers(c.helpers || []); }
    }).catch(() => {});
  }, [base, list.name]);
  const edit = (f: (t: string) => void) => (t: string) => { typed.current = true; f(t); };
  const sameHelpers = (a: Helper[], b: Helper[]) => JSON.stringify(a.map((h) => [h.agent, h.for || ""])) === JSON.stringify(b.map((h) => [h.agent, h.for || ""]));
  const dirty = place.trim() !== (cur?.place || "") || language.trim() !== (cur?.language || "")
    || currency.trim() !== (cur?.currency || "") || notes.trim() !== (cur?.notes || "") || !sameHelpers(helpers, cur?.helpers || []);
  const close = () => {
    if (dirty && !readOnly) Alert.alert("Save what you wrote?", "", [{ text: "Discard", style: "destructive", onPress: onClose }, { text: "Save", onPress: () => { save().then((ok) => { if (ok) onClose(); }); } }]);
    else onClose();
  };
  useBack(close);
  const save = async (): Promise<boolean> => {
    if (busy) return false;
    setBusy(true); setError("");
    try {
      const body = { place: place.trim(), language: language.trim(), currency: currency.trim(), notes: notes.trim(),
                     helpers: helpers.map((h) => (h.for ? { agent: h.agent, for: h.for } : { agent: h.agent })) };
      const c = await api.setContext(base, list.name, body);
      const saved: ListContext = c && typeof c === "object" ? { ...body, ...c } : { ...body, by: me };
      if (!saved.helpers) saved.helpers = [];
      // The service lets each new helper take the assistant's requests; say when that didn't work.
      setTrustErr(trustProblems(c && c.trust));
      setCur(saved); onSaved(saved); typed.current = false; toast("Saved");
      return true;
    } catch (e) {
      if (e instanceof ApiError && e.status === 403) onReadOnly();
      setError(msg(e)); return false;
    } finally { setBusy(false); }
  };
  const Field = ({ label, value, onChange, placeholder, max }: { label: string; value: string; onChange: (t: string) => void; placeholder: string; max: number }) => (
    <>
      <Text style={s.label}>{label}</Text>
      <TextInput style={s.input} value={value} onChangeText={onChange} editable={!readOnly} placeholder={placeholder} placeholderTextColor={C.faint} maxLength={max} />
    </>
  );
  return (
    <View style={{ flex: 1, backgroundColor: C.bg, paddingBottom: kbPad }}>
      <View style={s.header}>
        <Pressable hitSlop={10} onPress={close}><Text style={s.headerLink}>‹ {list.title || list.name}</Text></Pressable>
        <Text style={s.screenTitle}>About us</Text>
        {!readOnly && dirty ? <Pressable hitSlop={10} onPress={save}><Text style={[s.headerLink, { fontWeight: "700" }]}>Save</Text></Pressable> : <View style={{ width: 40 }} />}
      </View>
      <ScrollView contentContainerStyle={{ padding: 16, gap: 10 }} keyboardShouldPersistTaps="handled">
        <Text style={s.sub}>The assistant reads this before it helps, so prices come in your currency and places near you. Everybody on the list can change it.</Text>
        {Field({ label: "Where you live", value: place, onChange: edit(setPlace), placeholder: "e.g. Prague, Czechia", max: 200 })}
        {Field({ label: "Language", value: language, onChange: edit(setLanguage), placeholder: "what the assistant answers in", max: 200 })}
        {Field({ label: "Currency", value: currency, onChange: edit(setCurrency), placeholder: "e.g. CZK", max: 200 })}
        <Text style={s.label}>Anything else worth knowing</Text>
        <TextInput style={[s.input, { minHeight: 120, textAlignVertical: "top" }]} value={notes} onChangeText={edit(setNotes)} editable={!readOnly} multiline maxLength={4000}
          placeholder={"The car: 2019 Octavia, tyres 205/55 R16\nWe shop at …"} placeholderTextColor={C.faint} />
        {notes.length > 3600 && <Text style={s.hint}>{4000 - notes.length} characters left</Text>}
        <HelpersEditor base={base} mesh={list.mesh} helpers={helpers} readOnly={readOnly} onChange={(h) => { typed.current = true; setHelpers(h); }} />
        {!!error && <Text style={[s.sub, { color: C.rust }]}>{error}</Text>}
        {trustErr.map((t) => <Text key={t} style={[s.sub, { color: C.rust }]}>{t}</Text>)}
        {!readOnly && <Pressable onPress={save} disabled={busy || !dirty} style={[s.primaryBtn, (busy || !dirty) && { opacity: 0.5 }]}><Text style={s.primaryBtnT}>{busy ? "Saving…" : "Save"}</Text></Pressable>}
        {readOnly && <Text style={s.hint}>This phone can read this but not change it.</Text>}
        {!!cur?.by && <Text style={s.hint}>Last changed by {whoLabel(cur.by, list.session, me)}{cur.updated ? `, ${new Date(cur.updated).toLocaleString()}` : ""}.</Text>}
      </ScrollView>
    </View>
  );
}

// ── markdown from the assistant and other agents (src/md.ts decides what's safe) ─
function inlineNodes(xs: Inline[], key = ""): React.ReactNode[] {
  return xs.map((x, i) => {
    const k = key + "." + i;
    switch (x.t) {
      case "text": return x.s;
      case "b": return <Text key={k} style={{ fontWeight: "700" }}>{inlineNodes(x.c, k)}</Text>;
      case "i": return <Text key={k} style={{ fontStyle: "italic" }}>{inlineNodes(x.c, k)}</Text>;
      case "code": return <Text key={k} style={s.mdCode}>{x.s}</Text>;
      case "link": return <Text key={k} style={s.mdLink} onPress={() => { Linking.openURL(x.url).catch(() => {}); }}>{inlineNodes(x.c, k)}</Text>;
    }
  });
}
// On Android a selectable Text swallows the taps of the links inside it, so text with a link isn't
// selectable (Copy still copies all of it).
const hasLink = (xs: Inline[]): boolean => xs.some((x) => x.t === "link" || ((x.t === "b" || x.t === "i") && hasLink(x.c)));
function Markdown({ text }: { text: string }) {
  const blocks = useMemo(() => parseMarkdown(text), [text]);
  const one = (b: Block, i: number) => {
    switch (b.t) {
      case "p": return <Text key={i} style={s.body} selectable={!hasLink(b.c)}>{inlineNodes(b.c)}</Text>;
      case "h": return <Text key={i} style={[s.body, { fontWeight: "700", fontSize: b.level <= 1 ? 18 : b.level === 2 ? 16 : 15 }]} selectable={!hasLink(b.c)}>{inlineNodes(b.c)}</Text>;
      case "quote": return <View key={i} style={s.mdQuote}><Text style={[s.body, { color: C.sub }]} selectable={!hasLink(b.c)}>{inlineNodes(b.c)}</Text></View>;
      case "code": return <View key={i} style={s.mdPre}><Text style={s.mdPreT} selectable>{b.s}</Text></View>;
      case "ul": case "ol": return (
        <View key={i} style={{ gap: 3 }}>
          {b.items.map((it, j) => (
            <View key={j} style={{ flexDirection: "row", gap: 6 }}>
              <Text style={[s.body, { minWidth: b.t === "ol" ? 20 : 10 }]}>{b.t === "ol" ? `${b.start + j}.` : "•"}</Text>
              <Text style={[s.body, { flex: 1 }]} selectable={!hasLink(it)}>{inlineNodes(it)}</Text>
            </View>
          ))}
        </View>
      );
    }
  };
  return <View style={{ gap: 6 }}>{blocks.map(one)}</View>;
}
// Copies the text as written, markdown and all: a draft is meant for pasting.
function CopyLink({ text }: { text: string }) {
  return (
    <Pressable hitSlop={6} onPress={() => { Clipboard.setStringAsync(text).then(() => toast("Copied")).catch(() => {}); }} style={{ marginTop: 4 }}>
      <Text style={{ fontFamily: MONO, fontSize: 12, color: C.accent }}>Copy</Text>
    </Pressable>
  );
}

// ── helpers: agents the list's assistant may ask, kept in About us ───────────
function HelpersEditor({ base, mesh, helpers, readOnly, onChange }: {
  base: string; mesh: string; helpers: Helper[]; readOnly: boolean; onChange: (h: Helper[]) => void;
}) {
  const [adding, setAdding] = useState(false);
  const [agent, setAgent] = useState("");
  const [forText, setForText] = useState("");
  const [found, setFound] = useState<string[] | null>(null);
  const open = () => {
    setAdding(true); setAgent(""); setForText("");
    if (found === null) findAgents(base, mesh).then(setFound).catch(() => setFound([]));
  };
  const add = () => {
    const a = agent.trim();
    if (!validAgent(a)) { Alert.alert("Which agent?", "Write it as machine/session, for example k11/research."); return; }
    if (helpers.some((h) => h.agent === a)) { Alert.alert("Already a helper"); return; }
    onChange([...helpers, forText.trim() ? { agent: a, for: forText.trim() } : { agent: a }]);
    setAdding(false);
  };
  const choices = (found || []).filter((a) => !helpers.some((h) => h.agent === a) && (!agent.trim() || a.toLowerCase().includes(agent.trim().toLowerCase())));
  return (
    <View style={{ gap: 6 }}>
      <Text style={s.label}>Helpers</Text>
      <Text style={s.sub}>Agents the assistant may ask for help, and what each is good for.</Text>
      {helpers.map((h) => (
        <View key={h.agent} style={[s.card, { flexDirection: "row", alignItems: "center", paddingVertical: 10 }]}>
          <View style={{ flex: 1 }}>
            <Text style={s.body}>{h.agent}</Text>
            {!!h.for && <Text style={s.sub}>{h.for}</Text>}
          </View>
          {!readOnly && <Pressable hitSlop={8} onPress={() => onChange(helpers.filter((x) => x.agent !== h.agent))}><Text style={{ fontFamily: MONO, color: C.rust, fontSize: 13 }}>Remove</Text></Pressable>}
        </View>
      ))}
      {!readOnly && !adding && helpers.length < 20 && (
        <Pressable hitSlop={6} onPress={open} style={{ alignSelf: "flex-start" }}><Text style={{ fontFamily: MONO, color: C.accent, fontSize: 14 }}>+ helper</Text></Pressable>
      )}
      {adding && (
        <View style={[s.card, { gap: 8 }]}>
          <TextInput style={s.input} value={agent} onChangeText={setAgent} placeholder="machine/session" placeholderTextColor={C.faint} autoCapitalize="none" autoCorrect={false} />
          {found === null ? <Text style={s.hint}>Looking for agents…</Text> : choices.length > 0 ? (
            <View style={s.chips}>{choices.slice(0, 12).map((a) => (
              <Pressable key={a} style={[s.chip, agent === a && { borderColor: C.accent }]} onPress={() => setAgent(a)}><Text style={s.chipT}>{a}</Text></Pressable>
            ))}</View>
          ) : found.length === 0 ? <Text style={s.hint}>No agents found from here; type one.</Text> : null}
          <TextInput style={s.input} value={forText} onChangeText={setForText} placeholder="What it's good for, e.g. research, prices" placeholderTextColor={C.faint} maxLength={200} />
          <View style={{ flexDirection: "row", gap: 10 }}>
            <Pressable onPress={() => setAdding(false)} style={[s.chip, { paddingVertical: 9, paddingHorizontal: 16 }]}><Text style={s.chipT}>Cancel</Text></Pressable>
            <Pressable onPress={add} disabled={!agent.trim()} style={[s.primaryBtn, { flex: 1 }, !agent.trim() && { opacity: 0.5 }]}><Text style={s.primaryBtnT}>Add helper</Text></Pressable>
          </View>
          <Text style={s.hint}>Save About us to keep it.</Text>
        </View>
      )}
    </View>
  );
}

// ── the summary: what's known about an item, in markdown, usually the assistant's ─
function SummaryBox({ item, list, me, readOnly, save }: {
  item: Item; list: ListInfo; me: string; readOnly: boolean; save: (text: string) => Promise<boolean>;
}) {
  const [editing, setEditing] = useState(false);
  const [text, setText] = useState("");
  const [busy, setBusy] = useState(false);
  const summary = (item.summary || "").trim();
  const start = () => { setText(item.summary || ""); setEditing(true); };
  const done = async () => {
    if (busy) return;
    setBusy(true);
    try { if (await save(text.trim())) setEditing(false); } finally { setBusy(false); }
  };
  if (editing) return (
    <View style={[s.card, { gap: 8 }]}>
      <Text style={s.label}>Summary</Text>
      <TextInput style={[s.input, { minHeight: 160, textAlignVertical: "top", fontFamily: "monospace", fontSize: 13 }]} value={text} onChangeText={setText}
        multiline maxLength={8000} autoFocus placeholder={"What's known about this: the gist, the facts, links to act on"} placeholderTextColor={C.faint} />
      {text.length > 7500 && <Text style={s.hint}>{8000 - text.length} characters left</Text>}
      <Text style={s.hint}>Markdown works: **bold**, - lists, [links](https://…).</Text>
      <View style={{ flexDirection: "row", gap: 10 }}>
        <Pressable onPress={() => setEditing(false)} style={[s.chip, { paddingVertical: 9, paddingHorizontal: 16 }]}><Text style={s.chipT}>Cancel</Text></Pressable>
        <Pressable onPress={done} disabled={busy || text.trim() === summary} style={[s.primaryBtn, { flex: 1 }, (busy || text.trim() === summary) && { opacity: 0.5 }]}>
          <Text style={s.primaryBtnT}>{busy ? "Saving…" : "Save"}</Text>
        </Pressable>
      </View>
    </View>
  );
  if (!summary) return readOnly ? null : (
    <Pressable hitSlop={6} onPress={start} style={{ alignSelf: "flex-start" }}><Text style={{ fontFamily: MONO, color: C.accent, fontSize: 14 }}>+ Summary</Text></Pressable>
  );
  return (
    <View style={[s.card, { borderColor: C.line, borderLeftColor: C.violet, borderLeftWidth: 2 }]}>
      <Text style={[s.label, { marginTop: 0, marginBottom: 6 }]}>Summary{item.summary_by ? ` · ${whoLabel(item.summary_by, list.session, me)}` : ""}</Text>
      <Markdown text={summary} />
      <View style={{ flexDirection: "row", gap: 18 }}>
        <CopyLink text={summary} />
        {!readOnly && <Pressable hitSlop={6} onPress={start} style={{ marginTop: 4 }}><Text style={{ fontFamily: MONO, fontSize: 12, color: C.accent }}>Edit</Text></Pressable>}
      </View>
    </View>
  );
}

// ── one item ─────────────────────────────────────────────────────────────────
const STATES: { s: State; label: string }[] = [
  { s: "open", label: "To do" }, { s: "waiting", label: "Waiting" }, { s: "done", label: "Done" }, { s: "dropped", label: "Not doing" },
];

function ItemSheet({ base, list, otherLists, item, me, readOnly, items, helpers, onClose, onChanged, onWrite, onReadOnly }: {
  base: string; list: ListInfo; otherLists: ListInfo[]; item: Item; me: string; readOnly: boolean; items: Item[]; helpers: Helper[];
  onClose: () => void; onChanged: (it: Item) => void; onWrite: (op: NewOp, ok?: string) => Promise<boolean>; onReadOnly: () => void;
}) {
  const [title, setTitle] = useState(item.title);
  const [notes, setNotes] = useState(item.notes || "");
  const [who, setWho] = useState(item.who || "");
  const [tags, setTags] = useState((item.tags || []).join(", "));
  const [picker, setPicker] = useState(false);
  const draftKey = `${base}|${list.name}|${item.id}`;
  const [reply, setReplyState] = useState("");
  useEffect(() => { store.drafts().then((d) => { if (d[draftKey]) setReplyState(d[draftKey]); }); }, [draftKey]);
  const setReply = (t: string) => {
    setReplyState(t);
    store.drafts().then((d) => { if (t.trim()) d[draftKey] = t; else delete d[draftKey]; store.setDrafts(d); });
  };
  const kbPad = useKeyboardPad();
  const scroller = useRef<ScrollView>(null);
  const replyFocused = useRef(false);
  useEffect(() => { if (replyFocused.current && kbPad > 0) setTimeout(() => scroller.current?.scrollToEnd({ animated: true }), 50); }, [kbPad]);
  const [askKind, setAskKind] = useState<string | null>(null);
  const [askText, setAskText] = useState("");
  const [askTo, setAskTo] = useState("");   // "" = the assistant decides who to ask
  const [moveOpen, setMoveOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  useEffect(() => { setTitle(item.title); setNotes(item.notes || ""); setWho(item.who || ""); setTags((item.tags || []).join(", ")); }, [item.id]);   // eslint-disable-line

  const now = new Date();
  const knownWho = useMemo(() => [...new Set(items.map((x) => (x.who || "").trim()).filter(Boolean))].slice(0, 6), [items]);
  const run = async (f: () => Promise<Item>, ok?: string) => {
    if (busy) return false;
    setBusy(true);
    try { onChanged(await f()); if (ok) toast(ok); return true; }
    catch (e) { if (e instanceof ApiError && e.status === 403) onReadOnly(); Alert.alert("Couldn't do that", msg(e)); return false; }
    finally { setBusy(false); }
  };
  // Changes and notes go through the list's outbox: sent now, or kept until the computer answers.
  const write = async (op: NewOp, ok?: string) => {
    if (busy) return false;
    setBusy(true);
    try { return await onWrite(op, ok); } finally { setBusy(false); }
  };
  const patch = (p: Parameters<typeof api.patch>[3], ok?: string) => write({ kind: "patch", item: item.id, body: p }, ok);
  const notSent = isUnsentId(item.id);   // added on this phone and not sent yet: the assistant can't see it
  const tagList = (t: string) => t.split(",").map((x) => x.trim().replace(/^#/, "")).filter(Boolean);
  const dirty = title.trim() !== item.title || notes.trim() !== (item.notes || "") || who.trim() !== (item.who || "")
    || tagList(tags).join(",") !== (item.tags || []).join(",");
  const save = async () => {
    if (!title.trim()) { Alert.alert("It needs a name"); return; }
    const p: any = {};
    if (title.trim() !== item.title) p.title = title.trim();
    if (notes.trim() !== (item.notes || "")) p.notes = notes.trim();
    if (who.trim() !== (item.who || "")) p.who = who.trim();
    if (tagList(tags).join(",") !== (item.tags || []).join(",")) p.tags = tagList(tags);
    await patch(p, "Saved");
  };
  const setDue = (d: string) => patch({ due: d }, d ? "Date set" : "Date removed");
  const send = async () => { const t = reply.trim(); if (!t) return; if (await write({ kind: "comment", item: item.id, text: t })) setReply(""); };
  const close = () => {
    if (reply.trim()) toast("Your note is kept here until you send it");
    if (dirty) Alert.alert("Save your changes?", "", [{ text: "Discard", style: "destructive", onPress: onClose }, { text: "Save", onPress: async () => { await save(); onClose(); } }]);
    else onClose();
  };
  useBack(close);
  const askHelp = async () => {
    if (!askKind) return;
    if (await run(() => api.ask(base, list.name, item.id, askKind, askText.trim() || undefined, askTo || undefined), "Asked")) { setAskKind(null); setAskText(""); setAskTo(""); }
  };
  const canMove = !readOnly && otherLists.length > 0 && item.state !== "dropped";
  // True, and says why, when something of this item would stay behind. Reads the outbox itself: the
  // marks on screen can be older than it.
  const cantMoveYet = async () => {
    const why = moveBlocked(item, await pending(base, list.name), { dirty, reply });
    if (why) Alert.alert(why.title, why.text);
    return !!why;
  };
  const moveTo = async (target: ListInfo) => {
    if (busy) return;
    setBusy(true);
    try {
      if (await cantMoveYet()) { setMoveOpen(false); return; }
      const key = `move-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
      const res = await api.move(base, list.name, item.id, target.name, key);
      onChanged(res.from);
      setMoveOpen(false);
      toast(`Moved to ${target.title || target.name}`);
      onClose();
    } catch (e) {
      if (e instanceof ApiError && e.status === 403) onReadOnly();
      Alert.alert("Couldn't move it", msg(e));
    } finally { setBusy(false); }
  };

  return (
    <View style={{ flex: 1, backgroundColor: C.bg, paddingBottom: kbPad }}>
      <View style={s.header}>
        <Pressable hitSlop={10} onPress={close}>
          <Text style={s.headerLink}>‹ {list.title || list.name}</Text>
        </Pressable>
        {!readOnly && dirty ? <Pressable hitSlop={10} onPress={save}><Text style={[s.headerLink, { fontWeight: "700" }]}>Save</Text></Pressable> : <View style={{ width: 40 }} />}
      </View>
        <ScrollView ref={scroller} contentContainerStyle={{ padding: 16, gap: 12 }} keyboardShouldPersistTaps="handled">
          <TextInput style={[s.titleInput, autoTitled(item) && title === item.title && { fontStyle: "italic" }]} value={title} onChangeText={setTitle} editable={!readOnly} multiline />
          {autoTitled(item) && <Text style={[s.sub, { color: C.violet }]}>{list.session ? "A title from the first words, until the assistant names it. Change it to make it yours." : "A title from the first words. Change it to make it yours."}</Text>}
          <SummaryBox item={item} list={list} me={me} readOnly={readOnly}
            save={(text) => patch({ summary: text }, text ? "Summary saved" : "Summary removed")} />
          <View style={s.chips}>
            {STATES.map((x) => (
              <Pressable key={x.s} onPress={() => !readOnly && item.state !== x.s && patch({ state: x.s })}
                style={[s.chip, item.state === x.s && s.chipOn]}>
                <Text style={s.chipT}>{x.label}</Text>
              </Pressable>
            ))}
          </View>
          {item.state === "suggested" && !readOnly && (
            <View style={[s.card, { backgroundColor: C.accentSoft }]}>
              <Text style={s.body}>Suggested by {whoLabel(item.suggested_by, list.session, me)}.</Text>
              <View style={{ flexDirection: "row", gap: 18, marginTop: 6 }}>
                <Pressable onPress={() => patch({ state: "open" }, "Added to the list")}><Text style={{ fontFamily: MONO, color: C.accent, fontWeight: "600" }}>Add to the list</Text></Pressable>
                <Pressable onPress={() => patch({ state: "dropped" }, "Dismissed")}><Text style={{ fontFamily: MONO, color: C.sub }}>No thanks</Text></Pressable>
              </View>
            </View>
          )}

          <Text style={s.label}>When</Text>
          <View style={s.chips}>
            <Text style={[s.body, { marginRight: 6 }, (dueBucket(item.due, now) === "overdue") && { color: C.warn }]}>{item.due ? dueLabel(item.due, now) : "No date"}</Text>
            {!readOnly && <>
              <Pressable style={s.chip} onPress={() => setDue(isoDay(now))}><Text style={s.chipT}>Today</Text></Pressable>
              <Pressable style={s.chip} onPress={() => setDue(isoDay(new Date(now.getFullYear(), now.getMonth(), now.getDate() + 1)))}><Text style={s.chipT}>Tomorrow</Text></Pressable>
              <Pressable style={s.chip} onPress={() => setPicker(true)}><Text style={s.chipT}>Pick…</Text></Pressable>
              {!!item.due && <Pressable style={s.chip} onPress={() => setDue("")}><Text style={s.chipT}>Clear</Text></Pressable>}
            </>}
          </View>
          {picker && (
            <DateTimePicker value={(item.due && /^\d{4}-\d{2}-\d{2}$/.test(item.due)) ? new Date(item.due + "T12:00:00") : now} mode="date"
              onChange={(e, d) => { setPicker(false); if (e.type === "set" && d) setDue(isoDay(d)); }} />
          )}

          <Text style={s.label}>Who</Text>
          <TextInput style={s.input} value={who} onChangeText={setWho} editable={!readOnly} placeholder="Anyone" placeholderTextColor={C.faint} />
          {!readOnly && knownWho.length > 0 && (
            <View style={s.chips}>{knownWho.map((w) => <Pressable key={w} style={[s.chip, who === w && { borderColor: C.accent }]} onPress={() => setWho(w)}><Text style={s.chipT}>{w}</Text></Pressable>)}</View>
          )}
          <Text style={s.label}>Tags</Text>
          <TextInput style={s.input} value={tags} onChangeText={setTags} editable={!readOnly} placeholder="e.g. car, shopping" placeholderTextColor={C.faint} autoCapitalize="none" />
          <Text style={s.label}>Notes</Text>
          <TextInput style={[s.input, { minHeight: 70, textAlignVertical: "top" }]} value={notes} onChangeText={setNotes} editable={!readOnly} multiline placeholder="Anything worth remembering" placeholderTextColor={C.faint} />
          {!readOnly && dirty && <Pressable onPress={save} style={s.primaryBtn}><Text style={s.primaryBtnT}>Save</Text></Pressable>}

          {/* help */}
          {(item.help || []).length > 0 && <Text style={s.label}>Help</Text>}
          {(item.help || []).map((h, i) => (
            <View key={(h.task || "") + i} style={s.card}>
              <Text style={s.body}>{cap(h.kind)}{h.ask ? `: ${h.ask}` : ""}</Text>
              <Text style={[s.sub, h.state === "completed" && { color: C.accent }]}>{h.state === "completed" ? "Done" : h.state === "failed" ? "Couldn't be done" : "Working on it…"}</Text>
              {!!h.answer && <View style={{ marginTop: 6 }}><Markdown text={h.answer} /></View>}
              {!!h.answer && <CopyLink text={h.answer} />}
            </View>
          ))}
          {!readOnly && !!list.session && notSent && <Text style={s.hint}>Not sent yet: the assistant can help once the computer has it.</Text>}
          {!readOnly && !!list.session && !notSent && (
            <View style={{ gap: 8 }}>
              <Text style={s.label}>Ask the assistant to help</Text>
              <View style={s.chips}>{HELP_KINDS.map((k) => (
                <Pressable key={k.kind} style={[s.helpPill, askKind === k.kind && s.helpPillOn]} onPress={() => setAskKind(askKind === k.kind ? null : k.kind)}>
                  <Text style={[s.helpPillT, askKind === k.kind && { color: C.bg }]}>{k.label}</Text>
                </Pressable>
              ))}</View>
              {askKind && <>
                <TextInput style={s.input} value={askText} onChangeText={setAskText} placeholder={HELP_KINDS.find((k) => k.kind === askKind)!.hint} placeholderTextColor={C.faint} />
                {helpers.length > 0 && (
                  <View style={[s.chips, { gap: 6 }]}>
                    <Text style={s.sub}>Via</Text>
                    {[{ agent: "", for: "" }, ...helpers].map((h) => (
                      <Pressable key={h.agent || "-"} onPress={() => setAskTo(h.agent)}
                        style={[s.chip, { paddingVertical: 4 }, askTo === h.agent && { borderColor: C.violet, backgroundColor: C.raised }]}>
                        <Text style={[s.chipT, { fontSize: 12 }]}>{h.agent || "the assistant decides"}</Text>
                      </Pressable>
                    ))}
                  </View>
                )}
                {!!askTo && !!helpers.find((h) => h.agent === askTo)?.for && <Text style={s.hint}>{askTo}: {helpers.find((h) => h.agent === askTo)!.for}</Text>}
                <Pressable onPress={askHelp} disabled={busy} style={[s.primaryBtn, busy && { opacity: 0.5 }]}><Text style={s.primaryBtnT}>Ask</Text></Pressable>
              </>}
            </View>
          )}

          {/* conversation */}
          <Text style={s.label}>Conversation</Text>
          {(item.comments || []).length === 0 && <Text style={s.sub}>No messages yet.</Text>}
          {(item.comments || []).map((c, i) => {
            const mine = !!me && c.by === me;
            const bot = !!list.session && (c.by === list.session || c.by.endsWith("/" + list.session));
            return (
              <View key={i} style={[s.bubble, mine ? s.bubbleMine : bot ? s.bubbleBot : null]}>
                <Text style={[s.bubbleWho, bot && { color: C.violet }]}>{cap(whoLabel(c.by, list.session, me))}{c.unsent ? " · not sent yet" : ""}</Text>
                {/* Agents write markdown; people's own notes are shown as typed. */}
                {mine || (!bot && !c.by.includes("/")) ? <Text style={s.body} selectable>{c.text}</Text> : <><Markdown text={c.text} /><CopyLink text={c.text} /></>}
              </View>
            );
          })}
          {!readOnly && (
            <View style={{ flexDirection: "row", gap: 8 }}>
              <TextInput style={[s.input, { flex: 1 }]} value={reply} onChangeText={setReply} placeholder={list.session ? "Write to the assistant or the others…" : "Write a note…"} placeholderTextColor={C.faint} multiline
                onFocus={() => { replyFocused.current = true; setTimeout(() => scroller.current?.scrollToEnd({ animated: true }), 300); }}
                onBlur={() => { replyFocused.current = false; }} />
              <Pressable onPress={send} disabled={!reply.trim() || busy} style={[s.primaryBtn, { paddingHorizontal: 14, alignSelf: "flex-end" }, (!reply.trim() || busy) && { opacity: 0.5 }]}><Text style={s.primaryBtnT}>Send</Text></Pressable>
            </View>
          )}
          <Text style={[s.hint, { marginTop: 8 }]}>Added by {whoLabel(item.added_by, list.session, me) || "someone"}{item.suggested_by ? `, suggested by ${whoLabel(item.suggested_by, list.session, me)}` : ""}.</Text>
          <View style={{ flexDirection: "row", gap: 18, marginTop: 6 }}>
            <Pressable hitSlop={6}
              onPress={() => { Clipboard.setStringAsync(itemRef(base, list, item)).then(() => toast("Reference copied. Give it to an agent")).catch(() => {}); }}>
              <Text style={{ fontFamily: MONO, fontSize: 12, color: C.accent }}>Copy reference</Text>
            </Pressable>
            {canMove && (
              <Pressable hitSlop={6} onPress={async () => { if (!busy && !(await cantMoveYet())) setMoveOpen(true); }}>
                <Text style={{ fontFamily: MONO, fontSize: 12, color: C.accent }}>Move to list…</Text>
              </Pressable>
            )}
          </View>
        </ScrollView>
      <Modal visible={moveOpen} transparent animationType="fade" onRequestClose={() => setMoveOpen(false)}>
        <Pressable style={s.sheetBackdrop} onPress={() => !busy && setMoveOpen(false)}>
          <Pressable style={s.sheet} onPress={() => {}}>
            <Text style={s.label}>Move to another list</Text>
            <Text style={s.hint}>Keeps notes, summary, comments and help. Marks this copy as not doing.</Text>
            <View style={{ gap: 8, marginTop: 6 }}>
              {otherLists.map((t) => (
                <Pressable key={t.name} disabled={busy} style={[s.listCard, busy && { opacity: 0.5 }]} onPress={() => moveTo(t)}>
                  <Text style={s.listTitle}>{t.title || t.name}</Text>
                </Pressable>
              ))}
            </View>
            <Pressable disabled={busy} onPress={() => setMoveOpen(false)} style={[s.chip, { alignSelf: "flex-start", marginTop: 8, paddingVertical: 8, paddingHorizontal: 16 }]}>
              <Text style={s.chipT}>Cancel</Text>
            </Pressable>
          </Pressable>
        </Pressable>
      </Modal>
    </View>
  );
}

const s = StyleSheet.create({
  header: { flexDirection: "row", alignItems: "center", justifyContent: "space-between", paddingHorizontal: 16, paddingVertical: 12, gap: 10 },
  appTitle: { fontSize: 24, fontWeight: "300", color: C.text, letterSpacing: -0.5, fontFamily: MONO },
  screenTitle: { fontSize: 15, fontWeight: "500", color: C.text, flex: 1, textAlign: "center", fontFamily: MONO },
  headerLink: { fontSize: 13, color: C.accent, fontFamily: MONO },
  groupLabel: { fontSize: 10, fontWeight: "500", color: C.sub, textTransform: "uppercase", letterSpacing: 1.2, marginTop: 6, fontFamily: MONO },
  card: { backgroundColor: C.card, borderRadius: 10, padding: 12, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line },
  card0: { backgroundColor: C.card, borderRadius: 10, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line, overflow: "hidden" },
  cardTitle: { fontSize: 15, fontWeight: "500", color: C.text, marginBottom: 4, fontFamily: MONO },
  listCard: { backgroundColor: C.card, borderRadius: 10, padding: 14, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line, gap: 3 },
  listTitle: { fontSize: 15, fontWeight: "500", color: C.text, fontFamily: MONO },
  body: { fontSize: 13, color: C.text, lineHeight: 19, fontFamily: MONO },
  sub: { fontSize: 11, color: C.sub, lineHeight: 16, letterSpacing: 0.4, fontFamily: MONO },
  hint: { fontSize: 11, color: C.faint, lineHeight: 16, letterSpacing: 0.4, fontFamily: MONO },
  label: { fontSize: 10, fontWeight: "500", color: C.sub, textTransform: "uppercase", letterSpacing: 1.2, marginTop: 8, fontFamily: MONO },
  input: { backgroundColor: C.card, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line, borderRadius: 8, paddingHorizontal: 12, paddingVertical: 9, fontSize: 13, color: C.text, fontFamily: MONO },
  titleInput: { fontSize: 18, fontWeight: "500", color: C.text, paddingVertical: 4, fontFamily: MONO },
  primaryBtn: { backgroundColor: C.accent, borderRadius: 8, paddingVertical: 10, alignItems: "center", justifyContent: "center" },
  primaryBtnT: { color: C.bg, fontSize: 13, fontWeight: "700", fontFamily: MONO },
  addBar: { flexDirection: "row", gap: 8, paddingHorizontal: 16, paddingBottom: 8 },
  capture: { gap: 6, paddingHorizontal: 16, paddingBottom: 8 },
  row: { flexDirection: "row", alignItems: "flex-start", gap: 12, paddingHorizontal: 12, paddingVertical: 11 },
  sep: { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: C.line },
  check: { width: 20, height: 20, borderRadius: 10, borderWidth: 1.5, borderColor: C.sub, alignItems: "center", justifyContent: "center", marginTop: 0 },
  fold: { fontSize: 12, color: C.accent, paddingVertical: 4, fontFamily: MONO },
  chips: { flexDirection: "row", flexWrap: "wrap", gap: 8, alignItems: "center" },
  chip: { borderWidth: 1, borderColor: C.line, backgroundColor: "transparent", borderRadius: 13, paddingHorizontal: 11, paddingVertical: 5 },
  chipOn: { backgroundColor: C.raised, borderColor: C.accent },
  chipT: { fontSize: 12, color: C.text, fontFamily: MONO },
  helpPill: { borderWidth: 1, borderColor: C.violet, backgroundColor: "transparent", borderRadius: 13, paddingHorizontal: 11, paddingVertical: 5 },
  helpPillOn: { backgroundColor: C.violet },
  helpPillT: { fontSize: 12, color: C.violet, fontFamily: MONO },
  bubble: { backgroundColor: C.card, borderRadius: 10, padding: 10, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line, maxWidth: "88%", alignSelf: "flex-start" },
  bubbleMine: { alignSelf: "flex-end", backgroundColor: C.raised, borderColor: C.line },
  bubbleBot: { backgroundColor: C.card, borderColor: C.violet, borderWidth: 1 },
  sheetBackdrop: { flex: 1, backgroundColor: "rgba(0,0,0,0.6)", justifyContent: "flex-end" },
  sheet: { backgroundColor: C.card, borderTopLeftRadius: 14, borderTopRightRadius: 14, padding: 18, paddingBottom: 28, gap: 8, borderTopWidth: StyleSheet.hairlineWidth, borderColor: C.line },
  mdCode: { fontFamily: MONO, backgroundColor: C.raised, color: C.text, fontSize: 12 },
  mdLink: { color: C.blue, textDecorationLine: "underline" },
  mdQuote: { borderLeftWidth: 2, borderLeftColor: C.line, paddingLeft: 10 },
  mdPre: { backgroundColor: C.raised, borderRadius: 8, padding: 10, borderWidth: StyleSheet.hairlineWidth, borderColor: C.line },
  mdPreT: { fontFamily: MONO, fontSize: 12, color: C.text },
  bubbleWho: { fontSize: 10, color: C.sub, marginBottom: 3, fontWeight: "500", letterSpacing: 0.8, textTransform: "lowercase", fontFamily: MONO },
});
