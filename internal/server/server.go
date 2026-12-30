// Package server is Foray's HTTP API, served on this machine's mesh
// addresses and on loopback.
//
// A list exists only on its own mesh: asked from any other, it is not there
// (the rule shrooms-agent applies to sessions). Whoever the mesh names may
// read and edit a list on it — that is the access control, and the point:
// the people on the home mesh share the home list. A caller the mesh cannot
// name is no one and changes nothing. Loopback is this machine: the list's
// session's tools and the CLI, which may name themselves.
package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/vpavlin/foray/internal/store"
	"rsc.io/qr"
)

// Headers callers use.
const (
	// AsHeader names a caller on loopback: the list's session's tools say
	// which session they are. Ignored from the mesh.
	AsHeader = "X-Foray-As"
	// FromSessionHeader is the agent session a suggestion comes from, as its
	// agent says — the same header, and the same trust, as shrooms-agent's
	// file drop: the machine is the mesh's word, the session its agent's.
	FromSessionHeader = "X-Shrooms-From-Session"
)

// Ask is a sender refused because it is not allowed to suggest: the apps
// offer to allow it.
type Ask struct {
	From  string    `json:"from"`
	Title string    `json:"title"`
	At    time.Time `json:"at"`
}

type list struct {
	conf  ListConfig
	store *store.List
	asks  []Ask
}

// Server holds the lists.
type Server struct {
	mu      sync.Mutex
	cfg     *Config
	cfgPath string
	lists   map[string]*list
	log     *slog.Logger

	// Who names a caller's address, "phone.home"; "" for one the mesh does
	// not know.
	Who func(netip.Addr) string
	// Self is this machine's name on the mesh.
	Self func() string
	// Notify tells a list's session something; set by main to post to
	// shrooms-agent, and by tests to record.
	Notify func(l ListConfig, text string)
	// Addr is this machine's address on a mesh.
	Addr func(mesh string) (netip.Addr, bool)
	// Trust sets whether a helper — MACHINE/SESSION, found on the list's
	// mesh — takes tasks from caged agents (shrooms-agent's accept_caged).
	// Set by main; nil leaves helpers' settings alone.
	Trust func(mesh, agent string, on bool) error

	// Assist sets up a list's assistant on this machine (internal/assist);
	// nil where assistants cannot be made here.
	Assist Assistants
	// ServeSocket starts serving the API on a list's socket, for an
	// assistant made while the service runs.
	ServeSocket func(path string) error

	// applied is the writes answered, by Idempotency-Key (once.go).
	applied onceCache
}

// New opens every configured list.
func New(cfg *Config, cfgPath string, log *slog.Logger) (*Server, error) {
	s := &Server{cfg: cfg, cfgPath: cfgPath, lists: map[string]*list{}, log: log,
		Who: func(netip.Addr) string { return "" }, Self: func() string { return "" },
		Notify: func(ListConfig, string) {}, Addr: func(string) (netip.Addr, bool) { return netip.Addr{}, false }}
	for _, lc := range cfg.Lists {
		st, err := store.Load(cfg.Data + "/" + lc.Name + ".jsonl")
		if err != nil {
			return nil, fmt.Errorf("list %s: %w", lc.Name, err)
		}
		s.lists[lc.Name] = &list{conf: lc, store: st}
	}
	return s, nil
}

// Assistants is internal/assist's Setup, as the server uses it.
type Assistants interface {
	Folder(list string) error
	Socket(list string) string
	Start(list, mesh string) error
}

type ctxKey struct{}

// where a request arrived: a mesh's address, or loopback.
type where struct {
	mesh  string
	local bool
}

// ConnContext marks connections accepted on a mesh's address with its label;
// the server for loopback marks them local.
func ConnContext(mesh string, local bool) func(context.Context, net.Conn) context.Context {
	return func(ctx context.Context, _ net.Conn) context.Context {
		return context.WithValue(ctx, ctxKey{}, where{mesh: mesh, local: local})
	}
}

func whereOf(r *http.Request) where {
	w, _ := r.Context().Value(ctxKey{}).(where)
	return w
}

// caller is who is asking: on loopback, this machine (or the session its
// tools say they are); from the mesh, the name the mesh gives the address.
func (s *Server) caller(r *http.Request) string {
	if whereOf(r).local {
		if as := strings.TrimSpace(r.Header.Get(AsHeader)); as != "" {
			return as
		}
		return s.Self()
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return ""
	}
	a, err := netip.ParseAddr(host)
	if err != nil {
		return ""
	}
	return s.Who(a)
}

// visible is the list, if the request may see it.
func (s *Server) visible(r *http.Request, name string) (*list, bool) {
	s.mu.Lock()
	l, ok := s.lists[name]
	s.mu.Unlock()
	if !ok {
		return nil, false
	}
	w := whereOf(r)
	return l, w.local || w.mesh == l.conf.Mesh
}

// Handler is the API.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/whoami", s.whoami)
	mux.HandleFunc("GET /v1/lists", s.getLists)
	mux.HandleFunc("POST /v1/lists", s.createList)
	mux.HandleFunc("PATCH /v1/lists/{list}", s.withWriter(s.renameList))
	mux.HandleFunc("GET /v1/lists/{list}", s.withList(s.getList))
	mux.HandleFunc("GET /v1/lists/{list}/changes", s.withList(s.changes))
	mux.HandleFunc("GET /v1/lists/{list}/pair", s.withList(s.pair))
	mux.HandleFunc("GET /v1/lists/{list}/context", s.withList(s.getContext))
	mux.HandleFunc("PUT /v1/lists/{list}/context", s.withWriter(s.setContext))
	mux.HandleFunc("POST /v1/lists/{list}/items", s.withWriter(s.add))
	mux.HandleFunc("GET /v1/lists/{list}/items/{id}", s.withList(s.getItem))
	mux.HandleFunc("PATCH /v1/lists/{list}/items/{id}", s.withWriter(s.update))
	mux.HandleFunc("POST /v1/lists/{list}/items/{id}/comments", s.withWriter(s.comment))
	mux.HandleFunc("POST /v1/lists/{list}/items/{id}/move", s.withWriter(s.move))
	mux.HandleFunc("POST /v1/lists/{list}/items/{id}/ask", s.withWriter(s.ask))
	mux.HandleFunc("POST /v1/lists/{list}/items/{id}/help", s.withWriter(s.help))
	mux.HandleFunc("POST /v1/lists/{list}/suggest", s.withList(s.suggest))
	mux.HandleFunc("POST /v1/lists/{list}/allow", s.withWriter(s.allow))
	mux.HandleFunc("POST /v1/lists/{list}/assistant", s.withList(s.giveAssistant))
	mux.HandleFunc("POST /v1/lists/{list}/ignore", s.withWriter(s.ignore))
	return mux
}

type listHandler func(w http.ResponseWriter, r *http.Request, l *list, by string)

func (s *Server) withList(h listHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		l, ok := s.visible(r, r.PathValue("list"))
		if !ok {
			fail(w, http.StatusNotFound, errNoList)
			return
		}
		h(w, r, l, s.caller(r))
	}
}

// withWriter is withList for changes: from a caller the mesh names.
func (s *Server) withWriter(h listHandler) http.HandlerFunc {
	return s.withList(func(w http.ResponseWriter, r *http.Request, l *list, by string) {
		if by == "" {
			fail(w, http.StatusForbidden, errors.New("the mesh does not know who you are"))
			return
		}
		s.once(w, r, l, by, h)
	})
}

type listInfo struct {
	Name    string         `json:"name"`
	Title   string         `json:"title"`
	Mesh    string         `json:"mesh"`
	Session string         `json:"session"`
	Seq     int64          `json:"seq"`
	Counts  map[string]int `json:"counts"`
	// AssistantError says why an assistant asked for with the list was not
	// made; the list was.
	AssistantError string `json:"assistant_error,omitempty"`
}

// conf returns a copy of l's config taken under s.mu.
func (s *Server) conf(l *list) ListConfig {
	s.mu.Lock()
	c := l.conf
	c.SuggestFrom = append([]string(nil), l.conf.SuggestFrom...)
	s.mu.Unlock()
	return c
}

func info(l *list, c ListConfig) listInfo {
	counts := map[string]int{}
	for _, it := range l.store.Items() {
		counts[it.State]++
	}
	title := c.Title
	if title == "" {
		title = c.Name
	}
	return listInfo{Name: c.Name, Title: title, Mesh: c.Mesh, Session: c.Session,
		Seq: l.store.Seq(), Counts: counts}
}

func (s *Server) info(l *list) listInfo { return info(l, s.conf(l)) }

// whoami is what this service calls the caller, and whether it may write:
// an app tells "you" from somebody else by it, and says up front that a
// device the mesh does not know can only read.
func (s *Server) whoami(w http.ResponseWriter, r *http.Request) {
	name := s.caller(r)
	wh := whereOf(r)
	writeJSON(w, http.StatusOK, map[string]any{"name": name, "mesh": wh.mesh, "local": wh.local,
		"can_write": name != "", "can_assist": s.Assist != nil && s.mayAssist(r), "machine": s.Self()})
}

func (s *Server) getLists(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	names := make([]string, 0, len(s.lists))
	for n := range s.lists {
		names = append(names, n)
	}
	s.mu.Unlock()
	out := []listInfo{}
	for _, n := range names {
		if l, ok := s.visible(r, n); ok {
			out = append(out, s.info(l))
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"lists": out, "machine": s.Self()})
}

// createList makes a new list, on the mesh the request came from, with no
// assistant: anybody on a mesh may start a list there, as anybody on it may
// add to one. An assistant session is the machine's to set up
// (scripts/setup.sh), since it needs a cage there. From loopback, the mesh
// is named, and has to be one this machine is on.
//
// The apps had no way to start a list at all: lists were made only by
// setup.sh on the machine that keeps them (Václav, 2026-11-01: "I have no
// clue how to create a new list").
func (s *Server) createList(w http.ResponseWriter, r *http.Request) {
	by := s.caller(r)
	if by == "" {
		fail(w, http.StatusForbidden, errors.New("the mesh does not know who you are"))
		return
	}
	var a struct {
		Name, Title, Mesh string
		Assistant         bool
	}
	if !decode(w, r, &a) {
		return
	}
	if a.Assistant && !s.mayAssist(r) {
		fail(w, http.StatusForbidden, errors.New("only the owners named on this machine may start an assistant"))
		return
	}
	if a.Assistant && s.Assist == nil {
		fail(w, http.StatusBadRequest, errors.New("this machine cannot run assistants"))
		return
	}
	wh := whereOf(r)
	mesh := wh.mesh
	if wh.local {
		mesh = strings.TrimSpace(a.Mesh)
		if mesh == "" {
			fail(w, http.StatusBadRequest, errors.New("which mesh is the list on?"))
			return
		}
		if _, ok := s.Addr(mesh); !ok {
			fail(w, http.StatusBadRequest, fmt.Errorf("this machine is not on mesh %q", mesh))
			return
		}
	} else if a.Mesh != "" && a.Mesh != mesh {
		fail(w, http.StatusBadRequest, errors.New("a list is made on the mesh you ask from"))
		return
	}
	title := strings.TrimSpace(a.Title)
	name := strings.TrimSpace(a.Name)
	if name == "" {
		name = slug(title)
	}
	if title == "" {
		title = name
	}
	if !listName.MatchString(name) {
		fail(w, http.StatusBadRequest, fmt.Errorf("%q: a list's name is lowercase letters, digits, - and _, up to 32", name))
		return
	}
	if len(title) > 80 {
		fail(w, http.StatusBadRequest, errors.New("a title is up to 80 characters"))
		return
	}

	s.mu.Lock()
	if l, dup := s.lists[name]; dup {
		c := l.conf
		s.mu.Unlock()
		// The same list asked for again — a retry whose answer was lost, or
		// two people starting "Nákup" at once — is that list, not a refusal:
		// the phone sends no Idempotency-Key here, and saw "already a list"
		// for the one it had just made. Once the list is renamed, that retry
		// no longer matches and gets 409: by then the list is long made.
		if c.Mesh == mesh && c.Title == title {
			writeJSON(w, http.StatusOK, info(l, c))
			return
		}
		fail(w, http.StatusConflict, fmt.Errorf("there is a list called %q already", name))
		return
	}
	st, err := store.Load(s.cfg.Data + "/" + name + ".jsonl")
	if err != nil {
		s.mu.Unlock()
		fail(w, http.StatusInternalServerError, err)
		return
	}
	lc := ListConfig{Name: name, Title: title, Mesh: mesh}
	s.cfg.Lists = append(s.cfg.Lists, lc)
	if err := s.cfg.Save(s.cfgPath); err != nil {
		s.cfg.Lists = s.cfg.Lists[:len(s.cfg.Lists)-1]
		s.mu.Unlock()
		fail(w, http.StatusInternalServerError, err)
		return
	}
	l := &list{conf: lc, store: st}
	s.lists[name] = l
	s.mu.Unlock()
	s.log.Info("list created", "list", name, "mesh", mesh, "by", by)
	if a.Assistant {
		if err := s.assistant(l, by); err != nil {
			// The list stands; its assistant can be asked for again.
			li := s.info(l)
			li.AssistantError = err.Error()
			writeJSON(w, http.StatusCreated, li)
			return
		}
	}
	writeJSON(w, http.StatusCreated, s.info(l))
}

// renameList changes a list's title. Titles are display-only: the name is
// the id, in data files, links, pairing and the assistant's session, and
// never changes.
func (s *Server) renameList(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var a struct {
		Title string
		Name  *string
	}
	if !decode(w, r, &a) {
		return
	}
	if a.Name != nil && *a.Name != l.conf.Name {
		fail(w, http.StatusBadRequest, errors.New("a list's name does not change"))
		return
	}
	title := strings.TrimSpace(a.Title)
	if title == "" {
		fail(w, http.StatusBadRequest, errors.New("a list needs a title"))
		return
	}
	if len(title) > 80 {
		fail(w, http.StatusBadRequest, errors.New("a title is up to 80 characters"))
		return
	}
	s.mu.Lock()
	old := l.conf.Title
	if old == title {
		c := l.conf
		s.mu.Unlock()
		writeJSON(w, http.StatusOK, info(l, c))
		return
	}
	l.conf.Title = title
	idx := -1
	for i := range s.cfg.Lists {
		if s.cfg.Lists[i].Name == l.conf.Name {
			idx = i
			s.cfg.Lists[i].Title = title
		}
	}
	if err := s.cfg.Save(s.cfgPath); err != nil {
		l.conf.Title = old
		if idx >= 0 {
			s.cfg.Lists[idx].Title = old
		}
		s.mu.Unlock()
		fail(w, http.StatusInternalServerError, err)
		return
	}
	c := l.conf
	s.mu.Unlock()
	s.log.Info("list renamed", "list", l.conf.Name, "from", old, "to", title, "by", by)
	writeJSON(w, http.StatusOK, info(l, c))
}

// mayAssist: this machine, or a device the config names as an owner.
func (s *Server) mayAssist(r *http.Request) bool {
	if whereOf(r).local {
		return true
	}
	who := s.caller(r)
	if who == "" {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, o := range s.cfg.Owners {
		if o == who {
			return true
		}
	}
	return false
}

// giveAssistant gives an existing list an assistant on this machine.
func (s *Server) giveAssistant(w http.ResponseWriter, r *http.Request, l *list, by string) {
	if s.Assist == nil {
		fail(w, http.StatusBadRequest, errors.New("this machine cannot run assistants"))
		return
	}
	if !s.mayAssist(r) {
		fail(w, http.StatusForbidden, errors.New("only the owners named on this machine may start an assistant"))
		return
	}
	if err := s.assistant(l, by); err != nil {
		fail(w, http.StatusInternalServerError, err)
		return
	}
	writeJSON(w, http.StatusOK, s.info(l))
}

// assistant sets up the list's assistant on this machine: its folder, the
// list served on a socket in it, the session (internal/assist). Run again,
// it repairs what is missing.
func (s *Server) assistant(l *list, by string) error {
	name := l.conf.Name
	if err := s.Assist.Folder(name); err != nil {
		return fmt.Errorf("the assistant's folder: %w", err)
	}
	sock := s.Assist.Socket(name)
	session := "foray-" + name
	s.mu.Lock()
	had := l.conf.Socket == sock
	l.conf.Socket = sock
	l.conf.Session = session
	for i := range s.cfg.Lists {
		if s.cfg.Lists[i].Name == name {
			s.cfg.Lists[i].Socket, s.cfg.Lists[i].Session = sock, session
		}
	}
	err := s.cfg.Save(s.cfgPath)
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if !had && s.ServeSocket != nil {
		if err := s.ServeSocket(sock); err != nil {
			return fmt.Errorf("serving the list on %s: %w", sock, err)
		}
	}
	if err := s.Assist.Start(name, l.conf.Mesh); err != nil {
		return err
	}
	s.log.Info("assistant set up", "list", name, "session", session, "by", by)
	return nil
}

// Meshes is the meshes this service's lists are on, as they are now: a list
// made through the API can be on one the service did not serve at start.
func (s *Server) Meshes() map[string]bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]bool{}
	for _, l := range s.lists {
		out[l.conf.Mesh] = true
	}
	return out
}

// plain is a letter without its accent, for names: titles here are often
// Czech ("Nákup" is nakup, not n-kup).
var plain = strings.NewReplacer(
	"á", "a", "ä", "a", "à", "a", "â", "a", "å", "a", "č", "c", "ç", "c", "ď", "d", "é", "e", "ě", "e", "è", "e",
	"ê", "e", "ë", "e", "í", "i", "ì", "i", "î", "i", "ï", "i", "ľ", "l", "ĺ", "l", "ł", "l", "ň", "n", "ñ", "n",
	"ó", "o", "ö", "o", "ô", "o", "ò", "o", "ø", "o", "ř", "r", "ŕ", "r", "š", "s", "ś", "s", "ß", "ss", "ť", "t",
	"ú", "u", "ů", "u", "ü", "u", "ù", "u", "û", "u", "ý", "y", "ÿ", "y", "ž", "z", "ź", "z", "ż", "z")

// slug makes a list's name from its title: "Weekend trip" is weekend-trip.
func slug(title string) string {
	var b strings.Builder
	dash := false
letters:
	for _, c := range plain.Replace(strings.ToLower(title)) {
		switch {
		case c >= 'a' && c <= 'z' || c >= '0' && c <= '9':
			b.WriteRune(c)
			dash = false
		case b.Len() > 0 && !dash:
			b.WriteByte('-')
			dash = true
		}
		if b.Len() >= 32 {
			break letters
		}
	}
	return strings.Trim(b.String(), "-")
}

func (s *Server) getList(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	var states []string
	if q := r.URL.Query().Get("states"); q != "" {
		states = strings.Split(q, ",")
	}
	s.mu.Lock()
	asks := append([]Ask(nil), l.asks...)
	c := l.conf
	allowed := append([]string(nil), l.conf.SuggestFrom...)
	s.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"list": info(l, c), "items": l.store.Items(states...),
		"asks": asks, "suggest_from": allowed, "context": l.store.Context()})
}

// getItem is one item, with how to change it: what an agent handed an
// item's address (the app's "copy reference") needs to work on it.
func (s *Server) getItem(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	it, ok := l.store.Get(r.PathValue("id"))
	if !ok {
		fail(w, http.StatusNotFound, fmt.Errorf("no item %q", r.PathValue("id")))
		return
	}
	out := map[string]any{}
	b, _ := json.Marshal(it)
	json.Unmarshal(b, &out)
	out["list"] = s.info(l)
	out["api"] = map[string]string{
		"read":    "GET this address",
		"update":  `PATCH this address, JSON with any of: title, notes, summary (markdown), state (open, waiting, done, dropped), due (2026-10-20), who, tags`,
		"comment": `POST this address + "/comments", {"text": "..."}`,
		"note":    "Changes are recorded as your machine's. The summary is the item's current state in markdown: rewrite it whole, and keep what people wrote.",
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) getContext(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	writeJSON(w, http.StatusOK, l.store.Context())
}

// setContext replaces what the household tells its session about itself.
// Only people change it: the session reads it, and a model that could
// rewrite its own brief could be talked into rewriting it.
func (s *Server) setContext(w http.ResponseWriter, r *http.Request, l *list, by string) {
	if s.isSession(l, by) {
		fail(w, http.StatusForbidden, errors.New("the context is the people's to change; suggest a change in a comment"))
		return
	}
	var c store.Context
	if !decode(w, r, &c) {
		return
	}
	before := l.store.Context()
	c, err := l.store.SetContext(by, c)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	trust := s.trustHelpers(l, before.Helpers, c.Helpers)
	s.tell(l, by, fmt.Sprintf("[foray %s] %s changed the list's context: read it again (get_context).", l.conf.Name, by))
	out := map[string]any{}
	b, _ := json.Marshal(c)
	json.Unmarshal(b, &out)
	if len(trust) > 0 {
		out["trust"] = trust
	}
	writeJSON(w, http.StatusOK, out)
}

// trustHelpers lets a list's new helpers take its session's tasks — its
// session is caged, and a session outside a cage refuses caged agents
// unless told otherwise (shrooms ADR-044) — and takes that back from a
// helper no list here has any more. What happened, per helper, is returned:
// "accepting", "no longer accepting", or why not.
func (s *Server) trustHelpers(l *list, before, after []store.Helper) map[string]string {
	if s.Trust == nil || s.conf(l).Session == "" {
		return nil
	}
	had := map[string]bool{}
	for _, h := range before {
		had[h.Agent] = true
	}
	out := map[string]string{}
	for _, h := range after {
		if had[h.Agent] {
			delete(had, h.Agent)
			continue
		}
		if err := s.Trust(l.conf.Mesh, h.Agent, true); err != nil {
			out[h.Agent] = err.Error()
		} else {
			out[h.Agent] = "accepting"
		}
	}
	for agent := range had {
		if s.helperElsewhere(l, agent) {
			continue
		}
		if err := s.Trust(l.conf.Mesh, agent, false); err != nil {
			out[agent] = err.Error()
		} else {
			out[agent] = "no longer accepting"
		}
	}
	return out
}

// helperElsewhere: another list here, on the same mesh, still has it.
func (s *Server) helperElsewhere(l *list, agent string) bool {
	s.mu.Lock()
	others := make([]*list, 0, len(s.lists))
	for _, o := range s.lists {
		if o != l && o.conf.Mesh == l.conf.Mesh {
			others = append(others, o)
		}
	}
	s.mu.Unlock()
	for _, o := range others {
		for _, h := range o.store.Context().Helpers {
			if h.Agent == agent {
				return true
			}
		}
	}
	return false
}

// changes is what happened after since. When the caller's since is not one
// this list can continue from — ahead of it, as after the log was replaced,
// or behind what it still keeps, once old changes are compacted away — the
// answer is {"reset": true}: read the whole list again. A phone that was off
// for a week must never miss changes silently.
func (s *Server) changes(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	since, _ := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
	ev, seq := l.store.Since(since)
	if since > seq || (since > 0 && since < l.store.Oldest()-1) {
		writeJSON(w, http.StatusOK, map[string]any{"seq": seq, "reset": true, "events": []any{}})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"seq": seq, "events": ev})
}

// pair is what a phone scans to find the list: a foray:// link with this
// machine's address on the list's mesh, and the QR of it as rows of 0 and 1
// for an app to draw. Nothing secret in it — the mesh is the access control,
// and a phone that is not on it can do nothing with the address.
func (s *Server) pair(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	a, ok := s.Addr(l.conf.Mesh)
	if !ok {
		fail(w, http.StatusConflict, fmt.Errorf("this machine is not on the %s mesh", l.conf.Mesh))
		return
	}
	link := "foray://add?address=" + a.String() + "&list=" + l.conf.Name
	code, err := qr.Encode(link, qr.M)
	if err != nil {
		fail(w, http.StatusInternalServerError, err)
		return
	}
	rows := make([]string, code.Size)
	for y := range rows {
		b := make([]byte, code.Size)
		for x := range b {
			b[x] = '0'
			if code.Black(x, y) {
				b[x] = '1'
			}
		}
		rows[y] = string(b)
	}
	writeJSON(w, http.StatusOK, map[string]any{"link": link, "address": a.String(), "qr": rows})
}

// isSession is whether by is the list's own session, which is not told about
// its own changes.
func (s *Server) isSession(l *list, by string) bool {
	c := s.conf(l)
	return c.Session != "" && by == c.Session
}

func (s *Server) tell(l *list, by, text string) {
	c := s.conf(l)
	if c.Session == "" || by == c.Session {
		return
	}
	go s.Notify(c, text)
}

func (s *Server) add(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var n store.New
	if !decode(w, r, &n) {
		return
	}
	// Only /suggest says who suggested something; from here, nobody did.
	n.SuggestedBy = ""
	it, err := l.store.Add(by, n)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	if it.TitleBy == store.TitleAuto {
		// The words themselves, since the title is only their beginning.
		s.tell(l, by, fmt.Sprintf("[foray %s] %s added an item without a title (item %s): %q. Give it a title and triage it.",
			l.conf.Name, by, it.ID, clipText(it.Notes, 600)))
	} else {
		s.tell(l, by, fmt.Sprintf("[foray %s] %s added %q (item %s). Triage it.", l.conf.Name, by, it.Title, it.ID))
	}
	writeJSON(w, http.StatusCreated, it)
}

func (s *Server) update(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var p store.Patch
	if !decode(w, r, &p) {
		return
	}
	before, _ := l.store.Get(r.PathValue("id"))
	if p.Title != nil && s.isSession(l, by) {
		// The session names what was only provisionally titled; a title a
		// person gave stays theirs, whatever the session sends.
		if before.TitleBy != store.TitleAuto {
			p.Title = nil
		} else {
			p.TitleBy = by
		}
	}
	it, err := l.store.Update(by, r.PathValue("id"), p)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	// A person's correction to the summary is the session's to keep.
	if it.Summary != before.Summary {
		s.tell(l, by, fmt.Sprintf("[foray %s] %s edited the summary of %q (item %s): keep what they changed when you update it.",
			l.conf.Name, by, it.Title, it.ID))
	}
	writeJSON(w, http.StatusOK, it)
}

func (s *Server) comment(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var c struct{ Text string }
	if !decode(w, r, &c) {
		return
	}
	it, err := l.store.Comment(by, r.PathValue("id"), c.Text)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	s.tell(l, by, fmt.Sprintf("[foray %s] %s on %q (item %s): %s", l.conf.Name, by, it.Title, it.ID, strings.TrimSpace(c.Text)))
	writeJSON(w, http.StatusOK, it)
}

// move copies an item (preserving notes, summary, comments and help) to
// another list on the same machine and mesh, and marks the original dropped.
// Only people move items: a list's assistant is scoped to its own list.
func (s *Server) move(w http.ResponseWriter, r *http.Request, l *list, by string) {
	if s.isSession(l, by) {
		fail(w, http.StatusForbidden, errors.New("moving an item is for people, not the list's assistant"))
		return
	}
	var a struct{ To string }
	if !decode(w, r, &a) {
		return
	}
	to := strings.TrimSpace(a.To)
	if to == "" {
		fail(w, http.StatusBadRequest, errors.New("which list should this item move to?"))
		return
	}
	if to == l.conf.Name {
		fail(w, http.StatusBadRequest, errors.New("the item is already on that list"))
		return
	}
	dst, ok := s.visible(r, to)
	if !ok || dst.conf.Mesh != l.conf.Mesh {
		fail(w, http.StatusNotFound, errNoList)
		return
	}
	id := r.PathValue("id")
	if _, ok := l.store.Get(id); !ok {
		fail(w, http.StatusNotFound, fmt.Errorf("no item %q", id))
		return
	}
	dropped, moved, err := l.store.Move(by, id, dst.conf.Name, dst.store)
	if err != nil {
		code := http.StatusInternalServerError
		var cannot store.CannotMove
		if errors.As(err, &cannot) {
			code = http.StatusConflict
		}
		fail(w, code, err)
		return
	}
	s.tell(dst, by, fmt.Sprintf("[foray %s] %s moved %q here from %s (item %s).", dst.conf.Name, by, moved.Title, l.conf.Name, moved.ID))
	s.tell(l, by, fmt.Sprintf("[foray %s] %s moved %q (item %s) to %s.", l.conf.Name, by, dropped.Title, dropped.ID, dst.conf.Name))
	writeJSON(w, http.StatusOK, map[string]any{"from": dropped, "to": moved})
}

// ask is a person asking the session to get help with an item: it is
// recorded on the item and handed to the session, which picks the agent.
func (s *Server) ask(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var a struct{ Kind, Text, To string }
	if !decode(w, r, &a) {
		return
	}
	// A helper named by the person: one of the list's, or none.
	if a.To = strings.TrimSpace(a.To); a.To != "" {
		found := false
		for _, h := range l.store.Context().Helpers {
			found = found || h.Agent == a.To
		}
		if !found {
			fail(w, http.StatusBadRequest, fmt.Errorf("%s is not one of this list's helpers (about us)", a.To))
			return
		}
	}
	if s.conf(l).Session == "" {
		fail(w, http.StatusConflict, errors.New("this list has no session to ask"))
		return
	}
	kind := strings.TrimSpace(a.Kind)
	if kind == "" {
		kind = "help"
	}
	text := "asks for " + kind
	if a.To != "" {
		text = "asks " + a.To + " for " + kind
	}
	if t := strings.TrimSpace(a.Text); t != "" {
		text += ": " + t
	}
	it, err := l.store.Comment(by, r.PathValue("id"), text)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	if kind == "analyze" {
		// The person leaves it to the session what, if anything, would help.
		s.tell(l, by, fmt.Sprintf("[foray %s] %s %s — on %q (item %s). Work out what would help with it (find out, compare, draft, plan — or nothing), do that the way you would if asked, and say what you did in a comment. If nothing would help, say why in one line.",
			l.conf.Name, by, text, it.Title, it.ID))
	} else if a.To != "" {
		s.tell(l, by, fmt.Sprintf("[foray %s] %s %s — on %q (item %s). Ask %s (they chose it), record it with record_help.",
			l.conf.Name, by, text, it.Title, it.ID, a.To))
	} else {
		s.tell(l, by, fmt.Sprintf("[foray %s] %s %s — on %q (item %s). Get it done: look it up yourself or ask the helper that fits, record it with record_help.",
			l.conf.Name, by, text, it.Title, it.ID))
	}
	writeJSON(w, http.StatusOK, it)
}

// help records a help request's progress: the session's tools, on loopback.
func (s *Server) help(w http.ResponseWriter, r *http.Request, l *list, by string) {
	if !whereOf(r).local {
		fail(w, http.StatusForbidden, errors.New("help is recorded by the list's session"))
		return
	}
	var h store.Help
	if !decode(w, r, &h) {
		return
	}
	it, err := l.store.SetHelp(by, r.PathValue("id"), h)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	writeJSON(w, http.StatusOK, it)
}

// sender is who a suggestion comes from: MACHINE/SESSION, the machine as the
// mesh names it and the session as its agent says.
func (s *Server) sender(r *http.Request) string {
	machine := s.caller(r)
	if whereOf(r).local {
		machine = s.Self()
	}
	machine, _, _ = strings.Cut(machine, ".")
	session := strings.TrimSpace(r.Header.Get(FromSessionHeader))
	if machine == "" || session == "" {
		return ""
	}
	return machine + "/" + session
}

func (s *Server) suggest(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	var n struct{ Title, Notes, Why string }
	if !decode(w, r, &n) {
		return
	}
	from := s.sender(r)
	if from == "" {
		fail(w, http.StatusBadRequest, errors.New("suggestions come from an agent's session: say which ("+FromSessionHeader+")"))
		return
	}
	s.mu.Lock()
	allowed := l.conf.allows(from)
	if !allowed {
		kept := []Ask{{From: from, Title: strings.TrimSpace(n.Title), At: time.Now().UTC()}}
		for _, a := range l.asks {
			if a.From != from && len(kept) < 10 {
				kept = append(kept, a)
			}
		}
		l.asks = kept
	}
	s.mu.Unlock()
	if !allowed {
		fail(w, http.StatusForbidden, fmt.Errorf("%s may not suggest items to %s: a person on its mesh can allow it in Foray",
			from, l.conf.Name))
		return
	}
	notes := strings.TrimSpace(n.Notes)
	if why := strings.TrimSpace(n.Why); why != "" {
		if notes != "" {
			notes += "\n\n"
		}
		notes += "Why: " + why
	}
	it, err := l.store.Add(from, store.New{Title: n.Title, Notes: notes, SuggestedBy: from})
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	s.tell(l, from, fmt.Sprintf("[foray %s] %s suggests %q (item %s, state suggested). Decide: accept it into the inbox, fold it into an item it repeats, or drop it.",
		l.conf.Name, from, it.Title, it.ID))
	writeJSON(w, http.StatusCreated, it)
}

func (s *Server) allow(w http.ResponseWriter, r *http.Request, l *list, by string) {
	var a struct{ From string }
	if !decode(w, r, &a) {
		return
	}
	from := strings.TrimSpace(a.From)
	if !validSender(from) {
		fail(w, http.StatusBadRequest, fmt.Errorf("%q: want MACHINE/SESSION or MACHINE/*", from))
		return
	}
	s.mu.Lock()
	if !l.conf.allows(from) {
		l.conf.SuggestFrom = append(l.conf.SuggestFrom, from)
	}
	s.dropAsk(l, from)
	allowed := append([]string(nil), l.conf.SuggestFrom...)
	for i := range s.cfg.Lists {
		if s.cfg.Lists[i].Name == l.conf.Name {
			s.cfg.Lists[i].SuggestFrom = append([]string(nil), allowed...)
		}
	}
	err := s.cfg.Save(s.cfgPath)
	s.mu.Unlock()
	if err != nil {
		fail(w, http.StatusInternalServerError, err)
		return
	}
	s.log.Info("suggestions allowed", "list", l.conf.Name, "from", from, "by", by)
	writeJSON(w, http.StatusOK, map[string]any{"suggest_from": allowed})
}

func (s *Server) ignore(w http.ResponseWriter, r *http.Request, l *list, _ string) {
	var a struct{ From string }
	if !decode(w, r, &a) {
		return
	}
	s.mu.Lock()
	s.dropAsk(l, strings.TrimSpace(a.From))
	s.mu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

// dropAsk forgets a refused sender's request. Caller holds s.mu.
func (s *Server) dropAsk(l *list, from string) {
	kept := l.asks[:0]
	for _, a := range l.asks {
		if a.From != from {
			kept = append(kept, a)
		}
	}
	l.asks = kept
}

// AgentSocket is this machine's shrooms-agent's own socket, as it chooses
// it: the agent takes a request from this machine only there, not on its
// own mesh address, which any local user could reach (shrooms audit F-24).
func AgentSocket() string {
	if p := os.Getenv("SHROOMS_AGENT_SOCKET"); p != "" {
		return p
	}
	if d := os.Getenv("XDG_RUNTIME_DIR"); d != "" {
		return filepath.Join(d, "shrooms-agent", "agent.sock")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "state", "shrooms-agent", "agent.sock")
}

// selfClient reaches this machine's agent through its socket.
// AgentClient reaches this machine's shrooms-agent through its socket.
func AgentClient(timeout time.Duration) *http.Client { return selfClient(timeout) }

func selfClient(timeout time.Duration) *http.Client {
	sock := AgentSocket()
	return &http.Client{Timeout: timeout, Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", sock)
	}}}
}

// AgentNotifier posts to the list's session on this machine's shrooms-agent,
// through the agent's socket.
func AgentNotifier(addr func(mesh string) (netip.Addr, bool), port int, log *slog.Logger) func(ListConfig, string) {
	client := selfClient(30 * time.Second)
	return func(l ListConfig, text string) {
		body, _ := json.Marshal(map[string]string{"text": text})
		u := fmt.Sprintf("http://agent/v1/sessions/%s/messages", url.PathEscape(l.Session))
		resp, err := client.Post(u, "application/json", bytes.NewReader(body))
		if err != nil {
			log.Warn("could not tell the list's session", "list", l.Name, "session", l.Session, "err", err)
			return
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			log.Warn("the list's session refused a note", "list", l.Name, "session", l.Session, "status", resp.Status)
		}
	}
}

// AgentTrust sets a helper's accept_caged through its machine's
// shrooms-agent, found on the list's mesh: find is the mesh's names.
func AgentTrust(find func(machine, mesh string) (netip.Addr, bool), self func(mesh string) (netip.Addr, bool), port int) func(mesh, agent string, on bool) error {
	remote := &http.Client{Timeout: 15 * time.Second}
	local := selfClient(15 * time.Second)
	return func(mesh, agent string, on bool) error {
		machine, session, _ := strings.Cut(agent, "/")
		a, ok := find(machine, mesh)
		if !ok {
			return fmt.Errorf("%s is not on this list's mesh", machine)
		}
		body, _ := json.Marshal(map[string]bool{"accept_caged": on})
		client := remote
		u := fmt.Sprintf("http://%s/v1/sessions/%s", netip.AddrPortFrom(a, uint16(port)), url.PathEscape(session))
		// This machine's own agent through its socket: it refuses its own
		// mesh address (shrooms audit F-24).
		if me, ok := self(mesh); ok && me == a {
			client = local
			u = "http://agent/v1/sessions/" + url.PathEscape(session)
		}
		req, _ := http.NewRequest("PATCH", u, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			return fmt.Errorf("%s's agent: %w", machine, err)
		}
		defer resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			var e struct{ Error string }
			json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&e)
			if e.Error == "" {
				e.Error = resp.Status
			}
			return fmt.Errorf("%s: %s", agent, e.Error)
		}
		return nil
	}
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(v); err != nil {
		fail(w, http.StatusBadRequest, fmt.Errorf("unreadable request: %w", err))
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, code int, err error) {
	writeJSON(w, code, map[string]string{"error": err.Error()})
}

// clipText is s, cut at n characters for a note to the session.
func clipText(s string, n int) string {
	r := []rune(strings.TrimSpace(s))
	if len(r) <= n {
		return string(r)
	}
	return string(r[:n]) + "…"
}
