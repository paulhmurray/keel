package records

// Integration tests for the Postgres store. They run only when
// KEEL_TEST_DATABASE_URL points at a disposable database, e.g.
//
//	KEEL_TEST_DATABASE_URL=postgres://keel:test@localhost:5439/keel_test?sslmode=disable go test ./internal/records/
//
// Each test gets a fresh schema with every migration applied (twice, to
// prove they are idempotent: the server re-runs them on every boot).

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

func pgStoreForTest(t *testing.T) (*pgStore, *pgxpool.Pool) {
	t.Helper()
	dsn := os.Getenv("KEEL_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("KEEL_TEST_DATABASE_URL not set")
	}
	ctx := context.Background()
	schema := "t_" + strings.ReplaceAll(uuid.NewString(), "-", "")
	admin, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := admin.Exec(ctx, "CREATE SCHEMA "+schema); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		admin.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE")
		admin.Close()
	})

	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		t.Fatal(err)
	}
	cfg.ConnConfig.RuntimeParams["search_path"] = schema + ",public"
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)

	files, _ := filepath.Glob("../../migrations/*.sql")
	sort.Strings(files)
	if len(files) == 0 {
		t.Fatal("no migrations found")
	}
	for pass := 0; pass < 2; pass++ {
		for _, f := range files {
			sql, _ := os.ReadFile(f)
			if _, err := pool.Exec(ctx, string(sql)); err != nil {
				t.Fatalf("pass %d, %s: %v", pass, filepath.Base(f), err)
			}
		}
	}
	return &pgStore{pool: pool}, pool
}

func addUser(t *testing.T, pool *pgxpool.Pool, plan string) string {
	t.Helper()
	id := uuid.NewString()
	if _, err := pool.Exec(context.Background(),
		`INSERT INTO users (id, email, password_hash, plan) VALUES ($1, $2, 'x', $3)`,
		id, id+"@test", plan); err != nil {
		t.Fatal(err)
	}
	return id
}

func testKeys() Keys {
	return Keys{
		WrappedKeys: []byte("wrapped"),
		KdfSalt:     bytes.Repeat([]byte{1}, 16),
		KdfParams:   []byte(`{"alg":"argon2id","m":65536,"t":3,"p":4}`),
	}
}

func TestPg_StateKeysMigrate(t *testing.T) {
	s, pool := pgStoreForTest(t)
	ctx := context.Background()
	u := addUser(t, pool, "solo")

	st, err := s.State(ctx, u)
	if err != nil || st.SyncVersion != 1 || st.HasKeys || st.LatestSeq != 0 || st.Plan != "solo" {
		t.Fatalf("fresh state %+v %v", st, err)
	}
	if _, err := s.State(ctx, uuid.NewString()); err != ErrNotFound {
		t.Errorf("unknown user: want ErrNotFound, got %v", err)
	}
	if _, err := s.GetKeys(ctx, u); err != ErrNotFound {
		t.Errorf("no keys yet: want ErrNotFound, got %v", err)
	}
	if err := s.Migrate(ctx, u); err != ErrNoKeys {
		t.Errorf("migrate without keys: want ErrNoKeys, got %v", err)
	}

	v, err := s.PutKeys(ctx, u, testKeys(), 0)
	if err != nil || v != 1 {
		t.Fatalf("create keys: %d %v", v, err)
	}
	if _, err := s.PutKeys(ctx, u, testKeys(), 0); err != ErrVersionMismatch {
		t.Errorf("second create: want mismatch, got %v", err)
	}
	k2 := testKeys()
	k2.WrappedKeys = []byte("rewrapped")
	k2.RecoveryWrap = []byte("recovery")
	if v, err := s.PutKeys(ctx, u, k2, 1); err != nil || v != 2 {
		t.Fatalf("rewrap: %d %v", v, err)
	}
	if _, err := s.PutKeys(ctx, u, k2, 1); err != ErrVersionMismatch {
		t.Errorf("stale rewrap: want mismatch, got %v", err)
	}
	got, err := s.GetKeys(ctx, u)
	if err != nil || string(got.WrappedKeys) != "rewrapped" || string(got.RecoveryWrap) != "recovery" || got.KeyVersion != 2 {
		t.Fatalf("read keys %+v %v", got, err)
	}

	if err := s.Migrate(ctx, u); err != nil {
		t.Fatal(err)
	}
	if err := s.Migrate(ctx, u); err != nil {
		t.Errorf("migrate must be idempotent: %v", err)
	}
	st, _ = s.State(ctx, u)
	if st.SyncVersion != 2 || !st.HasKeys {
		t.Errorf("after migrate %+v", st)
	}
}

func TestPg_KeyCreateRace_ExactlyOneWins(t *testing.T) {
	s, pool := pgStoreForTest(t)
	u := addUser(t, pool, "solo")
	var wg sync.WaitGroup
	var mu sync.Mutex
	wins, losses := 0, 0
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := s.PutKeys(context.Background(), u, testKeys(), 0)
			mu.Lock()
			defer mu.Unlock()
			if err == nil {
				wins++
			} else if err == ErrVersionMismatch {
				losses++
			} else {
				t.Errorf("unexpected error: %v", err)
			}
		}()
	}
	wg.Wait()
	if wins != 1 || losses != 7 {
		t.Errorf("want 1 win / 7 mismatches, got %d / %d", wins, losses)
	}
}

func TestPg_PushConflictTombstonePull(t *testing.T) {
	s, pool := pgStoreForTest(t)
	ctx := context.Background()
	u := addUser(t, pool, "solo")

	res, err := s.Push(ctx, u, []PushRecord{rec(1, 0, "a"), rec(2, 0, "b")})
	if err != nil || len(res.Accepted) != 2 || res.LatestSeq != 2 {
		t.Fatalf("first push %+v %v", res, err)
	}
	res, err = s.Push(ctx, u, []PushRecord{rec(1, 1, "a2")})
	if err != nil || res.Accepted[0].Version != 2 || res.Accepted[0].Seq != 3 {
		t.Fatalf("update %+v %v", res, err)
	}
	// A device still on version 1 conflicts and receives the server copy;
	// the rest of its batch lands.
	res, err = s.Push(ctx, u, []PushRecord{rec(1, 1, "stale"), rec(3, 0, "c"), rec(4, 7, "ghost")})
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Accepted) != 1 || res.Accepted[0].Seq != 4 || len(res.Conflicts) != 2 {
		t.Fatalf("mixed batch %+v", res)
	}
	if c := res.Conflicts[0]; c.Version != 2 || string(c.Blob) != "a2" || c.Missing {
		t.Errorf("conflict copy %+v", c)
	}
	if c := res.Conflicts[1]; !c.Missing || c.Version != 0 {
		t.Errorf("ghost should be a missing conflict %+v", c)
	}

	del := PushRecord{Key: key(2), BaseVersion: 1, HLC: "h2", Deleted: true}
	if _, err := s.Push(ctx, u, []PushRecord{del}); err != nil {
		t.Fatal(err)
	}
	all, latest, err := s.Pull(ctx, u, 0, 100, MaxPullBytes)
	if err != nil || latest != 5 || len(all) != 3 {
		t.Fatalf("pull %d records latest %d: %v", len(all), latest, err)
	}
	for i := 1; i < len(all); i++ {
		if all[i].Seq <= all[i-1].Seq {
			t.Errorf("not in seq order: %+v", all)
		}
	}
	last := all[len(all)-1]
	if !last.Deleted || last.Blob != nil || !bytes.Equal(last.Key, key(2)) {
		t.Errorf("tombstone %+v", last)
	}
	page, _, _ := s.Pull(ctx, u, 3, 1, MaxPullBytes)
	if len(page) != 1 || page[0].Seq != 4 {
		t.Errorf("limit/since page %+v", page)
	}
}

func TestPg_UsersAreIsolated(t *testing.T) {
	s, pool := pgStoreForTest(t)
	ctx := context.Background()
	a, b := addUser(t, pool, "solo"), addUser(t, pool, "solo")
	if _, err := s.Push(ctx, a, []PushRecord{rec(1, 0, "alice")}); err != nil {
		t.Fatal(err)
	}
	recs, latest, _ := s.Pull(ctx, b, 0, 100, MaxPullBytes)
	if len(recs) != 0 || latest != 0 {
		t.Fatalf("bob sees %+v (latest %d)", recs, latest)
	}
	res, err := s.Push(ctx, b, []PushRecord{rec(1, 0, "bob")})
	if err != nil || len(res.Accepted) != 1 || res.Accepted[0].Seq != 1 {
		t.Fatalf("same blind key under bob %+v %v", res, err)
	}
}

// Many devices pushing at once: every accepted record gets a distinct,
// gap-free sequence number, and a device pulling with a cursor while the
// pushes are in flight never misses a record.
func TestPg_ConcurrentPushes_SeqIsOrderedAndPullsMissNothing(t *testing.T) {
	s, pool := pgStoreForTest(t)
	ctx := context.Background()
	u := addUser(t, pool, "solo")

	const devices, batches, perBatch = 6, 10, 5
	var wg sync.WaitGroup
	stop := make(chan struct{})
	seen := map[string]bool{}
	var cursor int64
	var pullErr error

	// A follower pulling continuously, as a second device would.
	pullerDone := make(chan struct{})
	go func() {
		defer close(pullerDone)
		drain := func() {
			for {
				recs, _, err := s.Pull(ctx, u, cursor, 7, MaxPullBytes)
				if err != nil {
					pullErr = err
					return
				}
				if len(recs) == 0 {
					return
				}
				for _, r := range recs {
					seen[string(r.Key)] = true
					cursor = r.Seq
				}
			}
		}
		for {
			select {
			case <-stop:
				drain()
				return
			default:
				drain()
			}
		}
	}()

	for d := 0; d < devices; d++ {
		wg.Add(1)
		go func(d int) {
			defer wg.Done()
			for b := 0; b < batches; b++ {
				var batch []PushRecord
				for i := 0; i < perBatch; i++ {
					k := bytes.Repeat([]byte{0}, KeyLen)
					copy(k, fmt.Sprintf("d%02db%02di%02d", d, b, i))
					batch = append(batch, PushRecord{Key: k, HLC: "h", Blob: []byte("x")})
				}
				if _, err := s.Push(ctx, u, batch); err != nil {
					t.Errorf("push: %v", err)
					return
				}
			}
		}(d)
	}
	wg.Wait()
	close(stop)
	<-pullerDone
	if pullErr != nil {
		t.Fatal(pullErr)
	}

	total := devices * batches * perBatch
	all, latest, err := s.Pull(ctx, u, 0, total+10, MaxPullBytes)
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != total || latest != int64(total) {
		t.Fatalf("want %d records and latest %d, got %d and %d", total, total, len(all), latest)
	}
	for i, r := range all {
		if r.Seq != int64(i+1) {
			t.Fatalf("seq not gap-free: position %d has seq %d", i, r.Seq)
		}
	}
	if len(seen) != total {
		t.Errorf("the follower missed records: saw %d of %d", len(seen), total)
	}
}

func TestPg_PullByteBudget_AlwaysAtLeastOneRecord(t *testing.T) {
	s, pool := pgStoreForTest(t)
	ctx := context.Background()
	u := addUser(t, pool, "solo")
	if _, err := s.Push(ctx, u, []PushRecord{rec(1, 0, "aaaa"), rec(2, 0, "bbbb"), rec(3, 0, "cccc")}); err != nil {
		t.Fatal(err)
	}
	page, _, err := s.Pull(ctx, u, 0, 100, 9)
	if err != nil || len(page) != 2 {
		t.Fatalf("budget 9 bytes over 4-byte blobs: want 2 records, got %d (%v)", len(page), err)
	}
	one, _, _ := s.Pull(ctx, u, 0, 100, 1)
	if len(one) != 1 || one[0].Seq != 1 {
		t.Errorf("a record larger than the budget must still come back alone: %+v", one)
	}
}
