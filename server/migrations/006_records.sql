-- Sync v2: per-user encrypted record stream (spec/web-parity-v1-spec.md §4, §5, §7).
-- Migrations re-run on every boot, so every statement must be idempotent.

-- 1 = project blobs (/projects/:id/sync); 2 = record stream (/v2/records).
-- Once an account moves to 2 the v1 blob endpoints refuse it, so an old
-- desktop cannot overwrite live data.
ALTER TABLE users ADD COLUMN IF NOT EXISTS sync_version INT NOT NULL DEFAULT 1;

-- The account's data key + index key, wrapped by a key derived from the
-- user's passphrase (which the server never sees). key_version guards
-- against two devices creating different data keys at once, and against
-- a passphrase change racing another device.
CREATE TABLE IF NOT EXISTS user_keys (
    user_id       UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    wrapped_keys  BYTEA NOT NULL,
    kdf_salt      BYTEA NOT NULL,
    kdf_params    JSONB NOT NULL,
    recovery_wrap BYTEA,
    key_version   INT NOT NULL DEFAULT 1,
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Per-user change sequence. The row is locked for the whole of a push, so
-- sequence numbers commit in order and a pull cursor can never skip a
-- record that committed late.
CREATE TABLE IF NOT EXISTS user_seq (
    user_id  UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    last_seq BIGINT NOT NULL DEFAULT 0
);

-- One row per synced record. `key` is a blind index (HMAC of table|id
-- under the user's index key), so the server learns neither table names
-- nor row ids. `blob` is AES-256-GCM ciphertext; NULL for a tombstone.
CREATE TABLE IF NOT EXISTS records (
    user_id    UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    key        BYTEA NOT NULL,
    version    BIGINT NOT NULL,
    seq        BIGINT NOT NULL,
    hlc        TEXT NOT NULL,
    deleted    BOOLEAN NOT NULL DEFAULT FALSE,
    blob       BYTEA,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, key)
);

CREATE UNIQUE INDEX IF NOT EXISTS records_user_seq_idx ON records(user_id, seq);
