package records

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type pgStore struct {
	pool *pgxpool.Pool
}

// NewPgStore is the Postgres-backed Store.
func NewPgStore(pool *pgxpool.Pool) Store {
	return &pgStore{pool: pool}
}

func (s *pgStore) State(ctx context.Context, userID string) (State, error) {
	var st State
	err := s.pool.QueryRow(ctx, `
		SELECT u.plan,
		       u.sync_version,
		       EXISTS(SELECT 1 FROM user_keys k WHERE k.user_id = u.id),
		       COALESCE((SELECT last_seq FROM user_seq q WHERE q.user_id = u.id), 0)
		FROM users u WHERE u.id = $1`, userID,
	).Scan(&st.Plan, &st.SyncVersion, &st.HasKeys, &st.LatestSeq)
	if errors.Is(err, pgx.ErrNoRows) {
		return st, ErrNotFound
	}
	return st, err
}

func (s *pgStore) GetKeys(ctx context.Context, userID string) (Keys, error) {
	var k Keys
	err := s.pool.QueryRow(ctx, `
		SELECT wrapped_keys, kdf_salt, kdf_params, recovery_wrap, key_version
		FROM user_keys WHERE user_id = $1`, userID,
	).Scan(&k.WrappedKeys, &k.KdfSalt, &k.KdfParams, &k.RecoveryWrap, &k.KeyVersion)
	if errors.Is(err, pgx.ErrNoRows) {
		return k, ErrNotFound
	}
	return k, err
}

func (s *pgStore) PutKeys(ctx context.Context, userID string, k Keys, expectedVersion int) (int, error) {
	var v int
	var err error
	if expectedVersion == 0 {
		// First device wins; a second device racing to create keys gets a
		// mismatch and must read the winner's keys instead.
		err = s.pool.QueryRow(ctx, `
			INSERT INTO user_keys (user_id, wrapped_keys, kdf_salt, kdf_params, recovery_wrap, key_version)
			VALUES ($1, $2, $3, $4, $5, 1)
			ON CONFLICT (user_id) DO NOTHING
			RETURNING key_version`,
			userID, k.WrappedKeys, k.KdfSalt, []byte(k.KdfParams), k.RecoveryWrap,
		).Scan(&v)
	} else {
		err = s.pool.QueryRow(ctx, `
			UPDATE user_keys
			SET wrapped_keys = $2, kdf_salt = $3, kdf_params = $4, recovery_wrap = $5,
			    key_version = key_version + 1, updated_at = NOW()
			WHERE user_id = $1 AND key_version = $6
			RETURNING key_version`,
			userID, k.WrappedKeys, k.KdfSalt, []byte(k.KdfParams), k.RecoveryWrap, expectedVersion,
		).Scan(&v)
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, ErrVersionMismatch
	}
	return v, err
}

func (s *pgStore) Push(ctx context.Context, userID string, recs []PushRecord) (PushResult, error) {
	res := PushResult{Accepted: []Accepted{}, Conflicts: []Conflict{}}
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return res, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck // no-op after commit

	if _, err := tx.Exec(ctx,
		`INSERT INTO user_seq (user_id, last_seq) VALUES ($1, 0) ON CONFLICT DO NOTHING`,
		userID); err != nil {
		return res, err
	}
	// Serialises this user's pushes: sequence numbers commit in order.
	var seq int64
	if err := tx.QueryRow(ctx,
		`SELECT last_seq FROM user_seq WHERE user_id = $1 FOR UPDATE`, userID,
	).Scan(&seq); err != nil {
		return res, err
	}

	for _, r := range recs {
		var cur Record
		err := tx.QueryRow(ctx, `
			SELECT key, version, seq, hlc, deleted, blob
			FROM records WHERE user_id = $1 AND key = $2`, userID, r.Key,
		).Scan(&cur.Key, &cur.Version, &cur.Seq, &cur.HLC, &cur.Deleted, &cur.Blob)
		found := err == nil
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return res, err
		}
		if !found {
			cur = Record{Key: r.Key}
		}
		if r.BaseVersion != cur.Version {
			res.Conflicts = append(res.Conflicts, Conflict{Record: cur, Missing: !found})
			continue
		}
		seq++
		blob := r.Blob
		if r.Deleted {
			blob = nil // a tombstone keeps no data
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO records (user_id, key, version, seq, hlc, deleted, blob, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, NOW())
			ON CONFLICT (user_id, key) DO UPDATE
			SET version = EXCLUDED.version, seq = EXCLUDED.seq, hlc = EXCLUDED.hlc,
			    deleted = EXCLUDED.deleted, blob = EXCLUDED.blob, updated_at = NOW()`,
			userID, r.Key, cur.Version+1, seq, r.HLC, r.Deleted, blob,
		); err != nil {
			return res, err
		}
		res.Accepted = append(res.Accepted, Accepted{Key: r.Key, Version: cur.Version + 1, Seq: seq})
	}

	if _, err := tx.Exec(ctx,
		`UPDATE user_seq SET last_seq = $2 WHERE user_id = $1`, userID, seq); err != nil {
		return res, err
	}
	if err := tx.Commit(ctx); err != nil {
		return res, err
	}
	res.LatestSeq = seq
	return res, nil
}

func (s *pgStore) Pull(ctx context.Context, userID string, since int64, limit int, maxBytes int) ([]Record, int64, error) {
	out := []Record{}
	var latest int64
	if err := s.pool.QueryRow(ctx,
		`SELECT COALESCE((SELECT last_seq FROM user_seq WHERE user_id = $1), 0)`, userID,
	).Scan(&latest); err != nil {
		return out, 0, err
	}
	rows, err := s.pool.Query(ctx, `
		SELECT key, version, seq, hlc, deleted, blob
		FROM records WHERE user_id = $1 AND seq > $2
		ORDER BY seq LIMIT $3`, userID, since, limit)
	if err != nil {
		return out, 0, err
	}
	defer rows.Close()
	size := 0
	for rows.Next() {
		var r Record
		if err := rows.Scan(&r.Key, &r.Version, &r.Seq, &r.HLC, &r.Deleted, &r.Blob); err != nil {
			return out, 0, err
		}
		if len(out) > 0 && size+len(r.Blob) > maxBytes {
			break
		}
		size += len(r.Blob)
		out = append(out, r)
	}
	return out, latest, rows.Err()
}

func (s *pgStore) Migrate(ctx context.Context, userID string) error {
	tag, err := s.pool.Exec(ctx, `
		UPDATE users SET sync_version = 2
		WHERE id = $1 AND EXISTS(SELECT 1 FROM user_keys WHERE user_id = $1)`, userID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrNoKeys
	}
	return nil
}
