package middleware

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/gin-gonic/gin"
)

var testOrigins = []string{
	"https://app.keel-app.dev",
	" https://staging.keel-app.dev/ ", // trimmed, trailing slash ignored
	"http://localhost:*",
	"https://*.keel-web.pages.dev",
	"ftp://bad.example", // ignored: not http(s)
	"",
}

func TestCORS_Allowed(t *testing.T) {
	c := NewCORS(testOrigins)
	cases := map[string]bool{
		"https://app.keel-app.dev":          true,
		"https://staging.keel-app.dev":      true,
		"http://localhost:8765":             true,
		"http://localhost":                  true,
		"https://abc123.keel-web.pages.dev": true,
		"https://keel-web.pages.dev":        false, // wildcard needs a subdomain
		"https://a.b.keel-web.pages.dev":    false, // exactly one label
		"https://evil-keel-web.pages.dev":   false,
		"https://x.keel-web.pages.dev:8443": false, // no port on wildcard
		"http://app.keel-app.dev":           false, // scheme must match
		"https://app.keel-app.dev.evil.com": false,
		"https://localhost:8765":            false, // pattern is http only
		"http://localhost.evil.com:80":      false,
		"null":                              false,
		"":                                  false,
		"ftp://bad.example":                 false,
		"https://user@app.keel-app.dev":     false,
	}
	for origin, want := range cases {
		if got := c.Allowed(origin); got != want {
			t.Errorf("Allowed(%q) = %v, want %v", origin, got, want)
		}
	}
}

func TestCORS_EmptyConfigAllowsNothing(t *testing.T) {
	if NewCORS([]string{""}).Allowed("https://app.keel-app.dev") {
		t.Error("an empty allow-list must refuse every origin")
	}
}

func corsRouter() *gin.Engine {
	r := gin.New()
	r.Use(NewCORS(testOrigins).Middleware())
	r.GET("/v2/state", func(c *gin.Context) { c.String(http.StatusOK, "ok") })
	return r
}

func send(r *gin.Engine, method, origin string, preflight bool) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, "/v2/state", nil)
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	if preflight {
		req.Header.Set("Access-Control-Request-Method", "GET")
		req.Header.Set("Access-Control-Request-Headers", "authorization")
	}
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	return w
}

func TestCORS_PreflightAllowed(t *testing.T) {
	w := send(corsRouter(), http.MethodOptions, "https://app.keel-app.dev", true)
	if w.Code != http.StatusNoContent {
		t.Fatalf("expected 204, got %d", w.Code)
	}
	h := w.Header()
	if h.Get("Access-Control-Allow-Origin") != "https://app.keel-app.dev" {
		t.Errorf("allow-origin = %q", h.Get("Access-Control-Allow-Origin"))
	}
	if h.Get("Access-Control-Allow-Headers") != "Authorization, Content-Type" {
		t.Errorf("allow-headers = %q", h.Get("Access-Control-Allow-Headers"))
	}
	if h.Get("Access-Control-Allow-Credentials") != "" {
		t.Error("credentials must never be allowed (bearer tokens only)")
	}
	if h.Get("Access-Control-Max-Age") == "" {
		t.Error("preflight should be cacheable")
	}
}

func TestCORS_PreflightRefused(t *testing.T) {
	w := send(corsRouter(), http.MethodOptions, "https://evil.example", true)
	if w.Code != http.StatusForbidden {
		t.Fatalf("expected 403, got %d", w.Code)
	}
	if w.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Error("a refused origin must get no allow-origin header")
	}
}

func TestCORS_SimpleRequestFromAllowedOrigin(t *testing.T) {
	w := send(corsRouter(), http.MethodGet, "http://localhost:3000", false)
	if w.Code != http.StatusOK || w.Header().Get("Access-Control-Allow-Origin") != "http://localhost:3000" {
		t.Errorf("got %d, allow-origin %q", w.Code, w.Header().Get("Access-Control-Allow-Origin"))
	}
	if w.Header().Get("Vary") != "Origin" {
		t.Errorf("Vary = %q, want Origin", w.Header().Get("Vary"))
	}
}

func TestCORS_DisallowedOriginGetsNoHeader(t *testing.T) {
	// The handler still runs (CORS is enforced by the browser), but the
	// browser will refuse to hand the response to the page.
	w := send(corsRouter(), http.MethodGet, "https://evil.example", false)
	if w.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Error("no allow-origin header for a refused origin")
	}
}

func TestCORS_DesktopRequestUntouched(t *testing.T) {
	w := send(corsRouter(), http.MethodGet, "", false)
	if w.Code != http.StatusOK || w.Header().Get("Vary") != "" || w.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Errorf("a request without Origin must pass straight through: %d %v", w.Code, w.Header())
	}
}
