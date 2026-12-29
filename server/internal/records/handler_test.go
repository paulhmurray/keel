package records

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/gin-gonic/gin"
)

func init() { gin.SetMode(gin.TestMode) }

// ── Fake store: the same semantics as pgStore, in memory ──────────────────

type fakeUser struct {
	plan        string
	syncVersion int
	keys        *Keys
	seq         int64
	recs        map[string]Record
}

type fakeStore struct {
	mu    sync.Mutex
	users map[string]*fakeUser
	fail  error
}

func newFake() *fakeStore { return &fakeStore{users: map[string]*fakeUser{}} }

func (f *fakeStore) add(id, plan string) *fakeUser {
	u := &fakeUser{plan: plan, syncVersion: 1, recs: map[string]Record{}}
	f.users[id] = u
	return u
}

func (f *fakeStore) user(id string) (*fakeUser, error) {
	if f.fail != nil {
		return nil, f.fail
	}
	u, ok := f.users[id]
	if !ok {
		return nil, ErrNotFound
	}
	return u, nil
}

func (f *fakeStore) State(_ context.Context, id string) (State, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	u, err := f.user(id)
	if err != nil {
		return State{}, err
	}
	return State{SyncVersion: u.syncVersion, HasKeys: u.keys != nil, LatestSeq: u.seq, Plan: u.plan}, nil
}

func (f *fakeStore) GetKeys(_ context.Context, id string) (Keys, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	u, err := f.user(id)
	if err != nil {
		return Keys{}, err
	}
	if u.keys == nil {
		return Keys{}, ErrNotFound
	}
	return *u.keys, nil
}

func (f *fakeStore) PutKeys(_ context.Context, id string, k Keys, expected int) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	u, err := f.user(id)
	if err != nil {
		return 0, err
	}
	cur := 0
	if u.keys != nil {
		cur = u.keys.KeyVersion
	}
	if expected != cur {
		return 0, ErrVersionMismatch
	}
	k.KeyVersion = cur + 1
	u.keys = &k
	return k.KeyVersion, nil
}

func (f *fakeStore) Push(_ context.Context, id string, recs []PushRecord) (PushResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	res := PushResult{Accepted: []Accepted{}, Conflicts: []Conflict{}}
	u, err := f.user(id)
	if err != nil {
		return res, err
	}
	for _, r := range recs {
		cur, found := u.recs[string(r.Key)]
		if !found {
			cur = Record{Key: r.Key}
		}
		if r.BaseVersion != cur.Version {
			res.Conflicts = append(res.Conflicts, Conflict{Record: cur, Missing: !found})
			continue
		}
		u.seq++
		blob := r.Blob
		if r.Deleted {
			blob = nil
		}
		u.recs[string(r.Key)] = Record{Key: r.Key, Version: cur.Version + 1, Seq: u.seq,
			HLC: r.HLC, Deleted: r.Deleted, Blob: blob}
		res.Accepted = append(res.Accepted, Accepted{Key: r.Key, Version: cur.Version + 1, Seq: u.seq})
	}
	res.LatestSeq = u.seq
	return res, nil
}

func (f *fakeStore) Pull(_ context.Context, id string, since int64, limit int, maxBytes int) ([]Record, int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	u, err := f.user(id)
	if err != nil {
		return nil, 0, err
	}
	out := []Record{}
	for _, r := range u.recs {
		if r.Seq > since {
			out = append(out, r)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Seq < out[j].Seq })
	if len(out) > limit {
		out = out[:limit]
	}
	size := 0
	for i, r := range out {
		if i > 0 && size+len(r.Blob) > maxBytes {
			out = out[:i]
			break
		}
		size += len(r.Blob)
	}
	return out, u.seq, nil
}

func (f *fakeStore) Migrate(_ context.Context, id string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	u, err := f.user(id)
	if err != nil {
		return err
	}
	if u.keys == nil {
		return ErrNoKeys
	}
	u.syncVersion = 2
	return nil
}

// ── Helpers ────────────────────────────────────────────────────────────────

const alice = "550e8400-e29b-41d4-a716-446655440000"
const bob = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"

func router(s Store, userID string) *gin.Engine {
	h := NewHandler(s)
	r := gin.New()
	r.Use(func(c *gin.Context) { c.Set("userID", userID); c.Next() })
	r.GET("/v2/state", h.GetState)
	r.GET("/v2/keys", h.GetKeys)
	r.PUT("/v2/keys", h.PutKeys)
	r.POST("/v2/records", h.PushRecords)
	r.GET("/v2/records", h.PullRecords)
	r.POST("/v2/migrate", h.Migrate)
	return r
}

func do(r *gin.Engine, method, path string, body any) *httptest.ResponseRecorder {
	var buf bytes.Buffer
	if s, ok := body.(string); ok {
		buf.WriteString(s)
	} else if body != nil {
		json.NewEncoder(&buf).Encode(body)
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	return w
}

func key(n byte) []byte { return bytes.Repeat([]byte{n}, KeyLen) }

func rec(n byte, base int64, blob string) PushRecord {
	return PushRecord{Key: key(n), BaseVersion: base, HLC: "0000000001:0000:dev-a", Blob: []byte(blob)}
}

func validKeys() map[string]any {
	return map[string]any{
		"wrapped_keys":         []byte("wrapped-dek-and-index-key"),
		"kdf_salt":             bytes.Repeat([]byte{7}, 16),
		"kdf_params":           map[string]any{"alg": "argon2id", "m": 65536, "t": 3, "p": 4},
		"expected_key_version": 0,
	}
}

func decode[T any](t *testing.T, w *httptest.ResponseRecorder) T {
	t.Helper()
	var v T
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil {
		t.Fatalf("bad json %q: %v", w.Body.String(), err)
	}
	return v
}

type pullBody struct {
	Records   []Record `json:"records"`
	Next      int64    `json:"next"`
	LatestSeq int64    `json:"latest_seq"`
	HasMore   bool     `json:"has_more"`
}

// ── Plan gate ──────────────────────────────────────────────────────────────

func TestFreePlanIsRefused(t *testing.T) {
	s := newFake()
	s.add(alice, "free")
	for _, c := range []struct{ m, p string }{
		{"GET", "/v2/state"}, {"GET", "/v2/keys"}, {"GET", "/v2/records"}, {"POST", "/v2/migrate"},
	} {
		if w := do(router(s, alice), c.m, c.p, nil); w.Code != http.StatusForbidden {
			t.Errorf("%s %s: expected 403, got %d", c.m, c.p, w.Code)
		}
	}
}

func TestUnknownUserIs401(t *testing.T) {
	if w := do(router(newFake(), alice), "GET", "/v2/state", nil); w.Code != http.StatusUnauthorized {
		t.Errorf("expected 401, got %d", w.Code)
	}
}

func TestStoreErrorIs500(t *testing.T) {
	s := newFake()
	s.fail = errors.New("db down")
	if w := do(router(s, alice), "GET", "/v2/state", nil); w.Code != http.StatusInternalServerError {
		t.Errorf("expected 500, got %d", w.Code)
	}
}

// ── Keys ───────────────────────────────────────────────────────────────────

func TestKeys_CreateThenRead(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	if w := do(r, "GET", "/v2/keys", nil); w.Code != http.StatusNotFound {
		t.Fatalf("expected 404 before setup, got %d", w.Code)
	}
	w := do(r, "PUT", "/v2/keys", validKeys())
	if w.Code != http.StatusOK {
		t.Fatalf("create: %d %s", w.Code, w.Body.String())
	}
	got := decode[Keys](t, do(r, "GET", "/v2/keys", nil))
	if string(got.WrappedKeys) != "wrapped-dek-and-index-key" || got.KeyVersion != 1 {
		t.Errorf("unexpected keys %+v", got)
	}
}

func TestKeys_SecondDeviceCannotOverwrite(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	do(r, "PUT", "/v2/keys", validKeys())
	// Another device races to create its own data key: refused.
	if w := do(r, "PUT", "/v2/keys", validKeys()); w.Code != http.StatusConflict {
		t.Fatalf("expected 409, got %d", w.Code)
	}
	// A passphrase change against the current version is accepted.
	k := validKeys()
	k["expected_key_version"] = 1
	k["wrapped_keys"] = []byte("rewrapped")
	if w := do(r, "PUT", "/v2/keys", k); w.Code != http.StatusOK {
		t.Fatalf("rewrap: %d %s", w.Code, w.Body.String())
	}
	if got := decode[Keys](t, do(r, "GET", "/v2/keys", nil)); got.KeyVersion != 2 {
		t.Errorf("expected key_version 2, got %d", got.KeyVersion)
	}
}

func TestKeys_Validation(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	cases := map[string]func(m map[string]any){
		"no wrap":      func(m map[string]any) { delete(m, "wrapped_keys") },
		"short salt":   func(m map[string]any) { m["kdf_salt"] = []byte("short") },
		"no params":    func(m map[string]any) { delete(m, "kdf_params") },
		"array params": func(m map[string]any) { m["kdf_params"] = []int{1} },
		"neg version":  func(m map[string]any) { m["expected_key_version"] = -1 },
		"huge wrap":    func(m map[string]any) { m["wrapped_keys"] = bytes.Repeat([]byte{1}, maxWrapBytes+1) },
	}
	for name, mut := range cases {
		k := validKeys()
		mut(k)
		if w := do(router(s, alice), "PUT", "/v2/keys", k); w.Code != http.StatusBadRequest {
			t.Errorf("%s: expected 400, got %d", name, w.Code)
		}
	}
}

// ── Push ───────────────────────────────────────────────────────────────────

func TestPush_NewRecordsGetIncreasingSeq(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	w := do(router(s, alice), "POST", "/v2/records",
		map[string]any{"records": []PushRecord{rec(1, 0, "a"), rec(2, 0, "b")}})
	if w.Code != http.StatusOK {
		t.Fatalf("%d %s", w.Code, w.Body.String())
	}
	res := decode[PushResult](t, w)
	if len(res.Accepted) != 2 || len(res.Conflicts) != 0 {
		t.Fatalf("unexpected %+v", res)
	}
	if res.Accepted[0].Seq != 1 || res.Accepted[1].Seq != 2 || res.Accepted[0].Version != 1 || res.LatestSeq != 2 {
		t.Errorf("unexpected seq/version %+v", res)
	}
}

func TestPush_StaleBaseVersionIsAConflictWithServerCopy(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 0, "v1")}})
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 1, "v2 from desktop")}})
	// The web still thinks version 1 is current.
	res := decode[PushResult](t, do(r, "POST", "/v2/records",
		map[string]any{"records": []PushRecord{rec(1, 1, "v2 from web"), rec(2, 0, "other")}}))
	if len(res.Conflicts) != 1 || len(res.Accepted) != 1 {
		t.Fatalf("expected 1 conflict + 1 accepted, got %+v", res)
	}
	c := res.Conflicts[0]
	if c.Version != 2 || string(c.Blob) != "v2 from desktop" || c.Missing {
		t.Errorf("conflict should carry the server copy, got %+v", c)
	}
	// The accepted record in the same batch still landed.
	if res.Accepted[0].Seq != 3 {
		t.Errorf("expected seq 3, got %d", res.Accepted[0].Seq)
	}
}

func TestPush_BaseVersionForUnknownRecordIsMissingConflict(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	res := decode[PushResult](t, do(router(s, alice), "POST", "/v2/records",
		map[string]any{"records": []PushRecord{rec(9, 4, "x")}}))
	if len(res.Conflicts) != 1 || !res.Conflicts[0].Missing {
		t.Errorf("expected a missing conflict, got %+v", res)
	}
}

func TestPush_TombstoneDropsTheBlob(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 0, "secret")}})
	del := PushRecord{Key: key(1), BaseVersion: 1, HLC: "0000000002:0000:dev-a", Deleted: true}
	if w := do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{del}}); w.Code != http.StatusOK {
		t.Fatalf("%d %s", w.Code, w.Body.String())
	}
	p := decode[pullBody](t, do(r, "GET", "/v2/records", nil))
	if len(p.Records) != 1 || !p.Records[0].Deleted || p.Records[0].Blob != nil {
		t.Errorf("expected a bare tombstone, got %+v", p.Records)
	}
}

func TestPush_Validation(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	big := rec(1, 0, "")
	big.Blob = bytes.Repeat([]byte{1}, MaxRecordBytes+1)
	tooMany := make([]PushRecord, MaxBatch+1)
	for i := range tooMany {
		tooMany[i] = PushRecord{Key: append(bytes.Repeat([]byte{0}, KeyLen-2), byte(i>>8), byte(i)),
			HLC: "h", Blob: []byte("b")}
	}
	cases := map[string][]PushRecord{
		"empty":         {},
		"short key":     {{Key: []byte("short"), HLC: "h", Blob: []byte("b")}},
		"negative base": {{Key: key(1), BaseVersion: -1, HLC: "h", Blob: []byte("b")}},
		"no hlc":        {{Key: key(1), Blob: []byte("b")}},
		"long hlc":      {{Key: key(1), HLC: strings.Repeat("h", MaxHLCLen+1), Blob: []byte("b")}},
		"no blob":       {{Key: key(1), HLC: "h"}},
		"deleted+blob":  {{Key: key(1), HLC: "h", Deleted: true, Blob: []byte("b")}},
		"duplicate":     {rec(1, 0, "a"), rec(1, 0, "b")},
		"huge blob":     {big},
		"too many":      tooMany,
	}
	for name, recs := range cases {
		w := do(router(s, alice), "POST", "/v2/records", map[string]any{"records": recs})
		if w.Code != http.StatusBadRequest && w.Code != http.StatusRequestEntityTooLarge {
			t.Errorf("%s: expected 400/413, got %d", name, w.Code)
		}
	}
	if w := do(router(s, alice), "POST", "/v2/records", "{not json"); w.Code != http.StatusBadRequest {
		t.Errorf("bad json: expected 400, got %d", w.Code)
	}
	if got := s.users[alice].seq; got != 0 {
		t.Errorf("nothing should have been stored, seq=%d", got)
	}
}

func TestPush_BodyOverLimitIs413(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	// 17 records of ~1 MiB base64-encoded exceed the 16 MiB body cap.
	recs := make([]PushRecord, 17)
	for i := range recs {
		recs[i] = PushRecord{Key: key(byte(i + 1)), HLC: "h", Blob: bytes.Repeat([]byte{1}, MaxRecordBytes-1024)}
	}
	if w := do(router(s, alice), "POST", "/v2/records", map[string]any{"records": recs}); w.Code != http.StatusRequestEntityTooLarge {
		t.Errorf("expected 413, got %d", w.Code)
	}
}

// ── Pull ───────────────────────────────────────────────────────────────────

func TestPull_PagesInSeqOrder(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	var batch []PushRecord
	for i := byte(1); i <= 5; i++ {
		batch = append(batch, rec(i, 0, "r"+strconv.Itoa(int(i))))
	}
	do(r, "POST", "/v2/records", map[string]any{"records": batch})

	p1 := decode[pullBody](t, do(r, "GET", "/v2/records?since=0&limit=2", nil))
	if len(p1.Records) != 2 || p1.Next != 2 || !p1.HasMore || p1.LatestSeq != 5 {
		t.Fatalf("page 1 %+v", p1)
	}
	p2 := decode[pullBody](t, do(r, "GET", "/v2/records?since=2&limit=10", nil))
	if len(p2.Records) != 3 || p2.Next != 5 || p2.HasMore {
		t.Fatalf("page 2 %+v", p2)
	}
	if p2.Records[0].Seq != 3 || p2.Records[2].Seq != 5 {
		t.Errorf("not in seq order: %+v", p2.Records)
	}
	empty := decode[pullBody](t, do(r, "GET", "/v2/records?since=5", nil))
	if len(empty.Records) != 0 || empty.Next != 5 || empty.HasMore {
		t.Errorf("caught-up pull %+v", empty)
	}
}

func TestPull_UpdatedRecordMovesToTheEnd(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 0, "a"), rec(2, 0, "b")}})
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 1, "a2")}})
	p := decode[pullBody](t, do(r, "GET", "/v2/records?since=2", nil))
	if len(p.Records) != 1 || string(p.Records[0].Blob) != "a2" || p.Records[0].Seq != 3 {
		t.Errorf("a device at cursor 2 should see only the update, got %+v", p.Records)
	}
}

func TestPull_BadQuery(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	for _, q := range []string{"since=-1", "since=abc", "limit=0", "limit=x"} {
		if w := do(router(s, alice), "GET", "/v2/records?"+q, nil); w.Code != http.StatusBadRequest {
			t.Errorf("%s: expected 400, got %d", q, w.Code)
		}
	}
}

func TestUsersAreIsolated(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	s.add(bob, "solo")
	do(router(s, alice), "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 0, "alice's")}})
	p := decode[pullBody](t, do(router(s, bob), "GET", "/v2/records", nil))
	if len(p.Records) != 0 || p.LatestSeq != 0 {
		t.Errorf("bob must not see alice's records: %+v", p)
	}
	// Same blind key under bob starts fresh at version 0.
	res := decode[PushResult](t, do(router(s, bob), "POST", "/v2/records",
		map[string]any{"records": []PushRecord{rec(1, 0, "bob's")}}))
	if len(res.Accepted) != 1 || res.Accepted[0].Seq != 1 {
		t.Errorf("bob's own sequence should start at 1: %+v", res)
	}
}

// ── State + migrate ────────────────────────────────────────────────────────

func TestMigrate_NeedsKeysThenSwitchesVersion(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	if w := do(r, "POST", "/v2/migrate", nil); w.Code != http.StatusConflict {
		t.Fatalf("expected 409 without keys, got %d", w.Code)
	}
	do(r, "PUT", "/v2/keys", validKeys())
	do(r, "POST", "/v2/records", map[string]any{"records": []PushRecord{rec(1, 0, "a")}})
	if w := do(r, "POST", "/v2/migrate", nil); w.Code != http.StatusOK {
		t.Fatalf("migrate: %d %s", w.Code, w.Body.String())
	}
	if w := do(r, "POST", "/v2/migrate", nil); w.Code != http.StatusOK {
		t.Errorf("migrate must be idempotent, got %d", w.Code)
	}
	st := decode[State](t, do(r, "GET", "/v2/state", nil))
	if st.SyncVersion != 2 || !st.HasKeys || st.LatestSeq != 1 {
		t.Errorf("unexpected state %+v", st)
	}
}

func TestPull_PageStopsAtTheByteBudget(t *testing.T) {
	s := newFake()
	s.add(alice, "solo")
	r := router(s, alice)
	big := bytes.Repeat([]byte{9}, MaxRecordBytes-1024)
	var batch []PushRecord
	for i := byte(1); i <= 10; i++ {
		batch = append(batch, PushRecord{Key: key(i), HLC: "h", Blob: big})
	}
	if w := do(r, "POST", "/v2/records", map[string]any{"records": batch}); w.Code != http.StatusOK {
		t.Fatalf("push: %d", w.Code)
	}
	p := decode[pullBody](t, do(r, "GET", "/v2/records?since=0&limit=1000", nil))
	if len(p.Records) != 8 || !p.HasMore || p.Next != 8 {
		t.Fatalf("want 8 records (8 MiB budget) and has_more, got %d records, next %d, more %v",
			len(p.Records), p.Next, p.HasMore)
	}
	rest := decode[pullBody](t, do(r, "GET", "/v2/records?since=8", nil))
	if len(rest.Records) != 2 || rest.HasMore {
		t.Errorf("the next page should finish the stream: %d records, more %v", len(rest.Records), rest.HasMore)
	}
}
