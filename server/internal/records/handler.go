package records

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"

	"github.com/gin-gonic/gin"
)

// Limits. A record is one database row (or one Helm plan aggregate), so
// 1 MiB is generous; a batch is capped by count and by body size.
const (
	MaxBatch       = 500
	MaxRecordBytes = 1 << 20
	MaxBodyBytes   = 16 << 20
	MaxHLCLen      = 64
	KeyLen         = 32 // HMAC-SHA256
	DefaultPull    = 500
	MaxPull        = 1000
	// MaxPullBytes keeps one pull page well inside the 256 MB VM, however
	// large individual records are (1000 × 1 MiB would not be).
	MaxPullBytes   = 8 << 20
	maxWrapBytes   = 4096
	maxParamsBytes = 1024
)

type Handler struct {
	store Store
}

func NewHandler(store Store) *Handler {
	return &Handler{store: store}
}

func fail(c *gin.Context, status int, code, msg string) {
	c.AbortWithStatusJSON(status, gin.H{"error": msg, "code": code})
}

// requireSync loads the account state and enforces the plan gate — the
// same Solo plan the v1 blob sync requires.
func (h *Handler) requireSync(c *gin.Context) (State, bool) {
	st, err := h.store.State(c.Request.Context(), c.GetString("userID"))
	if errors.Is(err, ErrNotFound) {
		fail(c, http.StatusUnauthorized, "no_user", "account not found")
		return st, false
	}
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to read account")
		return st, false
	}
	if st.Plan != "solo" {
		fail(c, http.StatusForbidden, "plan_required", "sync requires a Solo plan")
		return st, false
	}
	return st, true
}

// GetState handles GET /v2/state.
func (h *Handler) GetState(c *gin.Context) {
	st, ok := h.requireSync(c)
	if !ok {
		return
	}
	c.JSON(http.StatusOK, st)
}

// GetKeys handles GET /v2/keys.
func (h *Handler) GetKeys(c *gin.Context) {
	if _, ok := h.requireSync(c); !ok {
		return
	}
	k, err := h.store.GetKeys(c.Request.Context(), c.GetString("userID"))
	if errors.Is(err, ErrNotFound) {
		fail(c, http.StatusNotFound, "no_keys", "keys not set up")
		return
	}
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to read keys")
		return
	}
	c.JSON(http.StatusOK, k)
}

type putKeysRequest struct {
	Keys
	ExpectedKeyVersion int `json:"expected_key_version"`
}

// PutKeys handles PUT /v2/keys: create (expected_key_version 0) or
// replace after a passphrase change (expected = current version).
func (h *Handler) PutKeys(c *gin.Context) {
	if _, ok := h.requireSync(c); !ok {
		return
	}
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 64<<10)
	var req putKeysRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		fail(c, http.StatusBadRequest, "bad_request", "invalid body")
		return
	}
	if msg := validateKeys(req.Keys); msg != "" {
		fail(c, http.StatusBadRequest, "bad_request", msg)
		return
	}
	if req.ExpectedKeyVersion < 0 {
		fail(c, http.StatusBadRequest, "bad_request", "expected_key_version must be >= 0")
		return
	}
	v, err := h.store.PutKeys(c.Request.Context(), c.GetString("userID"), req.Keys, req.ExpectedKeyVersion)
	if errors.Is(err, ErrVersionMismatch) {
		fail(c, http.StatusConflict, "key_version_mismatch",
			"keys changed on another device; read them again")
		return
	}
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to store keys")
		return
	}
	c.JSON(http.StatusOK, gin.H{"key_version": v})
}

func validateKeys(k Keys) string {
	switch {
	case len(k.WrappedKeys) == 0 || len(k.WrappedKeys) > maxWrapBytes:
		return "wrapped_keys missing or too large"
	case len(k.KdfSalt) < 16 || len(k.KdfSalt) > 64:
		return "kdf_salt must be 16–64 bytes"
	case len(k.RecoveryWrap) > maxWrapBytes:
		return "recovery_wrap too large"
	case len(k.KdfParams) == 0 || len(k.KdfParams) > maxParamsBytes:
		return "kdf_params missing or too large"
	}
	var obj map[string]any
	if err := json.Unmarshal(k.KdfParams, &obj); err != nil {
		return "kdf_params must be a JSON object"
	}
	return ""
}

type pushRequest struct {
	Records []PushRecord `json:"records"`
}

// PushRecords handles POST /v2/records.
func (h *Handler) PushRecords(c *gin.Context) {
	if _, ok := h.requireSync(c); !ok {
		return
	}
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, MaxBodyBytes)
	var req pushRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) {
			fail(c, http.StatusRequestEntityTooLarge, "too_large", "batch too large")
			return
		}
		fail(c, http.StatusBadRequest, "bad_request", "invalid body")
		return
	}
	if msg := validatePush(req.Records); msg != "" {
		fail(c, http.StatusBadRequest, "bad_request", msg)
		return
	}
	res, err := h.store.Push(c.Request.Context(), c.GetString("userID"), req.Records)
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to store records")
		return
	}
	c.JSON(http.StatusOK, res)
}

func validatePush(recs []PushRecord) string {
	if len(recs) == 0 {
		return "records must not be empty"
	}
	if len(recs) > MaxBatch {
		return "at most " + strconv.Itoa(MaxBatch) + " records per batch"
	}
	seen := make(map[string]struct{}, len(recs))
	for i, r := range recs {
		at := "record " + strconv.Itoa(i) + ": "
		switch {
		case len(r.Key) != KeyLen:
			return at + "key must be 32 bytes"
		case r.BaseVersion < 0:
			return at + "base_version must be >= 0"
		case len(r.HLC) == 0 || len(r.HLC) > MaxHLCLen:
			return at + "hlc missing or too long"
		case r.Deleted && len(r.Blob) > 0:
			return at + "a deleted record carries no blob"
		case !r.Deleted && len(r.Blob) == 0:
			return at + "blob required"
		case len(r.Blob) > MaxRecordBytes:
			return at + "blob too large"
		}
		k := string(r.Key)
		if _, dup := seen[k]; dup {
			return at + "duplicate key in batch"
		}
		seen[k] = struct{}{}
	}
	return ""
}

// PullRecords handles GET /v2/records?since=&limit=.
func (h *Handler) PullRecords(c *gin.Context) {
	if _, ok := h.requireSync(c); !ok {
		return
	}
	since, err := strconv.ParseInt(c.DefaultQuery("since", "0"), 10, 64)
	if err != nil || since < 0 {
		fail(c, http.StatusBadRequest, "bad_request", "since must be a non-negative integer")
		return
	}
	limit, err := strconv.Atoi(c.DefaultQuery("limit", strconv.Itoa(DefaultPull)))
	if err != nil || limit < 1 {
		fail(c, http.StatusBadRequest, "bad_request", "limit must be a positive integer")
		return
	}
	if limit > MaxPull {
		limit = MaxPull
	}
	recs, latest, err := h.store.Pull(c.Request.Context(), c.GetString("userID"), since, limit, MaxPullBytes)
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to read records")
		return
	}
	next := since
	if n := len(recs); n > 0 {
		next = recs[n-1].Seq
	}
	if latest < next {
		latest = next // a push committed between the two reads
	}
	c.JSON(http.StatusOK, gin.H{
		"records":    recs,
		"next":       next,
		"latest_seq": latest,
		"has_more":   next < latest,
	})
}

// Migrate handles POST /v2/migrate: the account moves to the record
// stream, and the v1 blob endpoints refuse it from then on.
func (h *Handler) Migrate(c *gin.Context) {
	if _, ok := h.requireSync(c); !ok {
		return
	}
	err := h.store.Migrate(c.Request.Context(), c.GetString("userID"))
	if errors.Is(err, ErrNoKeys) {
		fail(c, http.StatusConflict, "no_keys", "set up keys before moving to sync v2")
		return
	}
	if err != nil {
		fail(c, http.StatusInternalServerError, "internal", "failed to migrate")
		return
	}
	c.JSON(http.StatusOK, gin.H{"sync_version": 2})
}
