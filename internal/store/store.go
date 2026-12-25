// Package store keeps one list as an append-only log of changes.
//
// Every change is a line of JSON carrying the item as it is after the change,
// so the state is the last line written for each item: no merge logic, nothing
// to get wrong when reading back. The log is also what a later sync between
// devices would replicate (docs/design.md, phase 4) — so it is the format from
// the start rather than a table that would have to become one.
package store

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// States an item moves through.
const (
	// Suggested is an agent's suggestion the list's session has not yet
	// decided on: it accepts it into the inbox, folds it into another item,
	// or drops it. Who suggested it is recorded by the service, never by the
	// session, so a model cannot be talked into misattributing one.
	Suggested = "suggested"
	Inbox     = "inbox"   // accepted, waiting for a person to take it on
	Open      = "open"    // to do
	Waiting   = "waiting" // on somebody or something
	Done      = "done"
	Dropped   = "dropped"
)

var states = map[string]bool{Suggested: true, Inbox: true, Open: true, Waiting: true, Done: true, Dropped: true}

// ValidState says whether s is a state an item can be in.
func ValidState(s string) bool { return states[s] }

// Item is one thing to do.
type Item struct {
	ID    string `json:"id"`
	Title string `json:"title"`
	// TitleBy is TitleAuto while the title is only the first words of the
	// notes, until the list's session names the item; empty once a person
	// gave it, or the session's name for the one it gave.
	TitleBy string `json:"title_by,omitempty"`
	Notes   string `json:"notes,omitempty"`
	// Summary is what is known about the item, in markdown: the gist, the
	// facts that matter, the links to act on and the sources. The session
	// writes and keeps it current; people may edit it, and SummaryBy says
	// who changed it last.
	Summary     string    `json:"summary,omitempty"`
	SummaryBy   string    `json:"summary_by,omitempty"`
	State       string    `json:"state"`
	Due         string    `json:"due,omitempty"` // 2006-01-02, or RFC 3339 with a time
	Who         string    `json:"who,omitempty"`
	Tags        []string  `json:"tags,omitempty"`
	AddedBy     string    `json:"added_by,omitempty"`
	SuggestedBy string    `json:"suggested_by,omitempty"` // an agent, MACHINE/SESSION
	Created     time.Time `json:"created"`
	Updated     time.Time `json:"updated"`
	Comments    []Comment `json:"comments,omitempty"`
	Help        []Help    `json:"help,omitempty"`
	Calendar    string    `json:"calendar,omitempty"` // the Scala event it is mirrored to
	MovedTo     string    `json:"moved_to,omitempty"` // the list it was moved to; this one is what stayed behind, dropped
}

// Comment is a line of conversation on an item: a question the session asks,
// a person's answer, a note.
type Comment struct {
	By   string    `json:"by"`
	At   time.Time `json:"at"`
	Text string    `json:"text"`
}

// Help is one request to an agent for an item: find out, compare, draft, plan.
type Help struct {
	Task    string    `json:"task"`   // the A2A task id, MACHINE/SESSION:ID
	Worker  string    `json:"worker"` // MACHINE/SESSION
	Kind    string    `json:"kind"`
	State   string    `json:"state"` // working, input-required, completed, failed, …
	Ask     string    `json:"ask,omitempty"`
	Answer  string    `json:"answer,omitempty"`
	Updated time.Time `json:"updated"`
}

// running is whether an answer may still come.
func (h Help) running() bool {
	switch h.State {
	case "completed", "failed", "canceled", "rejected":
		return false
	}
	return true
}

// Event is one line of the log.
type Event struct {
	Seq  int64     `json:"seq"`
	At   time.Time `json:"at"`
	By   string    `json:"by"`
	Op   string    `json:"op"` // add, update, comment, help, context
	Item Item      `json:"item"`
	// Context is the list's context as it is after an op "context". Those
	// events are kept out of Since: apps apply events by item, and this one
	// has none.
	Context *Context `json:"context,omitempty"`
}

// Context is what the household tells its session about itself, so that
// triage and help fit them: where they live, the language to answer in, the
// money, and anything else worth knowing ("the car is a 2019 Octavia,
// tyres 205/55 R16"). The people edit it; the session reads it.
type Context struct {
	Place    string `json:"place,omitempty"`
	Language string `json:"language,omitempty"`
	Currency string `json:"currency,omitempty"`
	Notes    string `json:"notes,omitempty"`
	// Helpers are the agents the session may ask for help, and what each is
	// good for. Adding one is the people trusting it with this list's tasks.
	Helpers []Helper  `json:"helpers,omitempty"`
	By      string    `json:"by,omitempty"`
	Updated time.Time `json:"updated,omitzero"`
}

// Helper is an agent a list's session may ask: MACHINE/SESSION.
type Helper struct {
	Agent string `json:"agent"`
	For   string `json:"for,omitempty"` // "Logos apps, Scala"
}

// ValidAgent says whether a is MACHINE/SESSION.
func ValidAgent(a string) bool {
	m, sess, ok := strings.Cut(a, "/")
	return ok && m != "" && sess != "" && !strings.ContainsAny(a, " \t\n") && !strings.Contains(sess, "/")
}

// MaxSummary bounds an item's summary: a page, not a report.
const MaxSummary = 8000

// MaxNotes bounds the context's notes: it goes into every request the
// session makes, and a cheap model reads all of it.
const MaxNotes = 4000

// List is one list: its log on disk and its state in memory.
type List struct {
	mu     sync.Mutex
	path   string
	items  map[string]*Item
	events []Event
	ctx    Context
	seq    int64
	now    func() time.Time
}

// Load reads a list's log, making it if it does not exist.
func Load(path string) (*List, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	l := &List{path: path, items: map[string]*Item{}, now: time.Now}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return l, nil
	}
	if err != nil {
		return nil, err
	}
	good := 0 // bytes up to the end of the last whole line read
	for line, rest := 1, data; len(rest) > 0; line++ {
		i := bytes.IndexByte(rest, '\n')
		if i < 0 {
			// No newline: a write cut short by a crash, the one damage an
			// append-only file can take. Cut off, or the next write would be
			// appended to it and turn a torn line into a corrupt one.
			break
		}
		raw := rest[:i]
		rest = rest[i+1:]
		if len(bytes.TrimSpace(raw)) > 0 {
			var e Event
			if err := json.Unmarshal(raw, &e); err != nil {
				return nil, fmt.Errorf("%s:%d: %w", path, line, err)
			}
			l.fold(e)
		}
		good = len(data) - len(rest)
	}
	if good < len(data) {
		if err := os.Truncate(path, int64(good)); err != nil {
			return nil, fmt.Errorf("cutting off a torn last line: %w", err)
		}
	}
	return l, nil
}

func (l *List) fold(e Event) {
	if e.Op == "context" {
		if e.Context != nil {
			l.ctx = *e.Context
		}
		if e.Seq > l.seq {
			l.seq = e.Seq
		}
		return
	}
	it := e.Item
	l.items[it.ID] = &it
	l.events = append(l.events, e)
	if e.Seq > l.seq {
		l.seq = e.Seq
	}
}

// write appends an event and applies it. Caller holds l.mu.
func (l *List) write(by, op string, it Item) (Item, error) {
	it.Updated = l.now().UTC()
	if err := l.append(Event{Seq: l.seq + 1, At: it.Updated, By: by, Op: op, Item: it}); err != nil {
		return Item{}, err
	}
	return it, nil
}

// append writes an event to the log and folds it in. Caller holds l.mu.
func (l *List) append(e Event) error {
	b, err := json.Marshal(e)
	if err != nil {
		return err
	}
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(append(b, '\n')); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	l.fold(e)
	return nil
}

// Context is the list's context.
func (l *List) Context() Context {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.ctx
}

// SetContext replaces the list's context.
func (l *List) SetContext(by string, c Context) (Context, error) {
	c.Place = strings.TrimSpace(c.Place)
	c.Language = strings.TrimSpace(c.Language)
	c.Currency = strings.TrimSpace(c.Currency)
	c.Notes = strings.TrimSpace(c.Notes)
	for _, f := range []string{c.Place, c.Language, c.Currency} {
		if len(f) > 200 {
			return Context{}, errors.New("place, language and currency are a line each")
		}
	}
	if len(c.Notes) > MaxNotes {
		return Context{}, fmt.Errorf("the notes are longer than %d characters", MaxNotes)
	}
	if len(c.Helpers) > 20 {
		return Context{}, errors.New("at most 20 helpers")
	}
	seen := map[string]bool{}
	helpers := c.Helpers[:0:0]
	for _, h := range c.Helpers {
		h.Agent, h.For = strings.TrimSpace(h.Agent), strings.TrimSpace(h.For)
		if !ValidAgent(h.Agent) {
			return Context{}, fmt.Errorf("helper %q: want MACHINE/SESSION", h.Agent)
		}
		if len(h.For) > 200 {
			return Context{}, fmt.Errorf("helper %s: what it is for is a line", h.Agent)
		}
		if !seen[h.Agent] {
			seen[h.Agent] = true
			helpers = append(helpers, h)
		}
	}
	c.Helpers = helpers
	l.mu.Lock()
	defer l.mu.Unlock()
	c.By, c.Updated = by, l.now().UTC()
	if err := l.append(Event{Seq: l.seq + 1, At: c.Updated, By: by, Op: "context", Context: &c}); err != nil {
		return Context{}, err
	}
	return c, nil
}

// New is what can be given when adding an item.
type New struct {
	Title       string   `json:"title"`
	Notes       string   `json:"notes"`
	Due         string   `json:"due"`
	Who         string   `json:"who"`
	Tags        []string `json:"tags"`
	State       string   `json:"state"`
	SuggestedBy string   `json:"suggested_by"`
}

// TitleAuto marks a title made from the first words of the notes, which the
// list's session replaces when it triages the item.
const TitleAuto = "auto"

// provisional is a title from the notes' first words: something to read in
// the list until the session names the item.
func provisional(notes string) string {
	const max = 60
	words := strings.Fields(notes)
	t := ""
	for _, w := range words {
		next := strings.TrimSpace(t + " " + w)
		if len([]rune(next)) > max {
			if t == "" {
				return string([]rune(next)[:max-1]) + "…"
			}
			return t + "…"
		}
		t = next
	}
	return t
}

// Add adds an item. A person's item is open; one an agent suggested is
// Suggested until the list's session decides on it. With notes and no title,
// the item is written down as it is and named later (TitleAuto): what
// somebody types in passing is the task with its context, not a title.
func (l *List) Add(by string, n New) (Item, error) {
	title := strings.TrimSpace(n.Title)
	titleBy := ""
	if title == "" {
		title = provisional(n.Notes)
		titleBy = TitleAuto
	}
	if title == "" {
		return Item{}, errors.New("an item needs a title or notes")
	}
	if err := checkDue(n.Due); err != nil {
		return Item{}, err
	}
	state := n.State
	switch {
	case n.SuggestedBy != "":
		state = Suggested
	case state == "":
		state = Open
	case !ValidState(state):
		return Item{}, fmt.Errorf("no state called %q", state)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	it := Item{ID: l.newID(), Title: title, TitleBy: titleBy, Notes: strings.TrimSpace(n.Notes), State: state,
		Due: strings.TrimSpace(n.Due), Who: strings.TrimSpace(n.Who), Tags: cleanTags(n.Tags),
		AddedBy: by, SuggestedBy: n.SuggestedBy, Created: l.now().UTC()}
	return l.write(by, "add", it)
}

// Patch is a change to an item's fields; nil leaves a field as it is.
type Patch struct {
	Title    *string   `json:"title"`
	Notes    *string   `json:"notes"`
	Summary  *string   `json:"summary"`
	State    *string   `json:"state"`
	Due      *string   `json:"due"`
	Who      *string   `json:"who"`
	Tags     *[]string `json:"tags"`
	Calendar *string   `json:"calendar"`
	// TitleBy is set by the service, never read from a request: who the
	// title is from, when Title changes it.
	TitleBy string `json:"-"`
}

// Update changes an item.
func (l *List) Update(by, id string, p Patch) (Item, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	cur, ok := l.items[id]
	if !ok {
		return Item{}, fmt.Errorf("no item %q", id)
	}
	it := clone(*cur)
	if p.Title != nil {
		t := strings.TrimSpace(*p.Title)
		if t == "" {
			return Item{}, errors.New("an item needs a title")
		}
		if t != it.Title {
			it.Title = t
			// A person's title is theirs; the session's is marked as its own.
			it.TitleBy = p.TitleBy
		}
	}
	if p.Notes != nil {
		it.Notes = strings.TrimSpace(*p.Notes)
	}
	if p.Summary != nil {
		sum := strings.TrimSpace(*p.Summary)
		if len(sum) > MaxSummary {
			return Item{}, fmt.Errorf("the summary is longer than %d characters", MaxSummary)
		}
		if sum != it.Summary {
			it.Summary, it.SummaryBy = sum, by
		}
	}
	if p.State != nil {
		if !ValidState(*p.State) {
			return Item{}, fmt.Errorf("no state called %q", *p.State)
		}
		it.State = *p.State
		if it.State != Dropped {
			it.MovedTo = "" // taken up again here: an item of its own
		}
	}
	if p.Due != nil {
		if err := checkDue(*p.Due); err != nil {
			return Item{}, err
		}
		it.Due = strings.TrimSpace(*p.Due)
	}
	if p.Who != nil {
		it.Who = strings.TrimSpace(*p.Who)
	}
	if p.Tags != nil {
		it.Tags = cleanTags(*p.Tags)
	}
	if p.Calendar != nil {
		it.Calendar = *p.Calendar
	}
	return l.write(by, "update", it)
}

// Comment adds a line of conversation to an item.
func (l *List) Comment(by, id, text string) (Item, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return Item{}, errors.New("a comment needs text")
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	cur, ok := l.items[id]
	if !ok {
		return Item{}, fmt.Errorf("no item %q", id)
	}
	it := clone(*cur)
	it.Comments = append(it.Comments, Comment{By: by, At: l.now().UTC(), Text: text})
	return l.write(by, "comment", it)
}

// Import adds an existing item (for example, moved from another list) keeping
// its notes, summary, comments, help and timestamps. Its ID is kept when free
// on this list; otherwise a fresh ID is assigned.
func (l *List) Import(by string, src Item) (Item, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	it := clone(src)
	it.MovedTo = ""
	if it.ID == "" {
		it.ID = l.newID()
	} else if _, taken := l.items[it.ID]; taken {
		it.ID = l.newID()
	}
	if it.Created.IsZero() {
		it.Created = l.now().UTC()
	}
	return l.write(by, "add", it)
}

// CannotMove is why an item may not move as it is now.
type CannotMove string

func (e CannotMove) Error() string { return string(e) }

// moving serializes moves: a move holds the locks of both lists, and two in
// opposite directions would otherwise wait on each other.
var moving sync.Mutex

// Move copies an item to dst, the list called to, and marks this one dropped.
// This list stays locked throughout, so nothing written to the item meanwhile
// is left behind and a second move finds it dropped. The copy is written
// first: a crash in between never loses the item.
func (l *List) Move(by, id, to string, dst *List) (from, moved Item, err error) {
	moving.Lock()
	defer moving.Unlock()
	l.mu.Lock()
	defer l.mu.Unlock()
	cur, ok := l.items[id]
	if !ok {
		return Item{}, Item{}, fmt.Errorf("no item %q", id)
	}
	if cur.MovedTo != "" {
		return Item{}, Item{}, CannotMove(fmt.Sprintf("this item was already moved to %s", cur.MovedTo))
	}
	if cur.State == Dropped {
		return Item{}, Item{}, CannotMove("this item is marked not doing: change that before moving it")
	}
	for _, h := range cur.Help {
		if h.running() {
			who := h.Worker
			if who == "" {
				who = "a helper"
			}
			return Item{}, Item{}, CannotMove(fmt.Sprintf("%s is still working on this item: move it once the answer is in", who))
		}
	}
	if moved, err = dst.Import(by, *cur); err != nil {
		return Item{}, Item{}, err
	}
	it := clone(*cur)
	it.State, it.MovedTo = Dropped, to
	if from, err = l.write(by, "update", it); err != nil {
		return Item{}, Item{}, err
	}
	return from, moved, nil
}

// SetHelp records a help request, or its progress: one entry per task.
func (l *List) SetHelp(by, id string, h Help) (Item, error) {
	if h.Task == "" {
		return Item{}, errors.New("help needs the task it is")
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	cur, ok := l.items[id]
	if !ok {
		return Item{}, fmt.Errorf("no item %q", id)
	}
	if cur.MovedTo != "" {
		return Item{}, fmt.Errorf("item %q was moved to %s: its help is no longer recorded here", id, cur.MovedTo)
	}
	it := clone(*cur)
	h.Updated = l.now().UTC()
	found := false
	for i := range it.Help {
		if it.Help[i].Task == h.Task {
			old := it.Help[i]
			if h.Worker == "" {
				h.Worker = old.Worker
			}
			if h.Kind == "" {
				h.Kind = old.Kind
			}
			if h.Ask == "" {
				h.Ask = old.Ask
			}
			if h.Answer == "" {
				h.Answer = old.Answer
			}
			it.Help[i] = h
			found = true
		}
	}
	if !found {
		it.Help = append(it.Help, h)
	}
	return l.write(by, "help", it)
}

// Get is one item.
func (l *List) Get(id string) (Item, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	it, ok := l.items[id]
	if !ok {
		return Item{}, false
	}
	return clone(*it), true
}

// Items is every item, newest change first; states filters when given.
func (l *List) Items(states ...string) []Item {
	want := map[string]bool{}
	for _, s := range states {
		want[s] = true
	}
	l.mu.Lock()
	out := make([]Item, 0, len(l.items))
	for _, it := range l.items {
		if len(want) == 0 || want[it.State] {
			out = append(out, clone(*it))
		}
	}
	l.mu.Unlock()
	sort.Slice(out, func(i, j int) bool { return out[i].Updated.After(out[j].Updated) })
	return out
}

// Since is every change after seq, oldest first, and the newest seq: what an
// app polls to stay current without reading the whole list.
func (l *List) Since(seq int64) ([]Event, int64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	i := sort.Search(len(l.events), func(i int) bool { return l.events[i].Seq > seq })
	// Never nil: an app reads "events": [] more kindly than null.
	return append(make([]Event, 0, len(l.events)-i), l.events[i:]...), l.seq
}

// Oldest is the oldest change still kept: 1 while nothing has been compacted.
func (l *List) Oldest() int64 {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.events) == 0 {
		return l.seq + 1
	}
	return l.events[0].Seq
}

// Seq is the newest change's number.
func (l *List) Seq() int64 {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.seq
}

func (l *List) newID() string {
	const abc = "abcdefghjkmnpqrstuvwxyz23456789"
	for {
		b := make([]byte, 6)
		rand.Read(b)
		for i := range b {
			b[i] = abc[int(b[i])%len(abc)]
		}
		if _, taken := l.items[string(b)]; !taken {
			return string(b)
		}
	}
}

func checkDue(d string) error {
	d = strings.TrimSpace(d)
	if d == "" {
		return nil
	}
	if _, err := time.Parse("2006-01-02", d); err == nil {
		return nil
	}
	if _, err := time.Parse(time.RFC3339, d); err == nil {
		return nil
	}
	return fmt.Errorf("due %q: want 2006-01-02, or a date and time like 2006-01-02T15:04:05+02:00", d)
}

func cleanTags(in []string) []string {
	var out []string
	seen := map[string]bool{}
	for _, t := range in {
		t = strings.ToLower(strings.TrimSpace(t))
		if t != "" && !seen[t] {
			seen[t] = true
			out = append(out, t)
		}
	}
	return out
}

func clone(it Item) Item {
	it.Tags = append([]string(nil), it.Tags...)
	it.Comments = append([]Comment(nil), it.Comments...)
	it.Help = append([]Help(nil), it.Help...)
	return it
}
