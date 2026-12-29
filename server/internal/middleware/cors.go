package middleware

import (
	"net/http"
	"net/url"
	"os"
	"strings"

	"github.com/gin-gonic/gin"
)

// CORS lets the Keel web app (served from Cloudflare Pages, a different
// origin) call this API from a browser. Desktop clients send no Origin
// header and are unaffected.
//
// Allowed origins come from KEEL_CORS_ORIGINS, comma-separated. Each entry
// is an exact origin ("https://app.keel-app.dev") or one of two patterns:
//   - "http://localhost:*"            any port on localhost (development)
//   - "https://*.keel-web.pages.dev"  any one subdomain (preview deploys)
//
// Empty means no browser origin is allowed. No cookies are used (auth is a
// bearer token), so Allow-Credentials is never sent.
type CORS struct {
	exact    map[string]struct{}
	patterns []originPattern
}

type originPattern struct {
	scheme   string
	host     string // for subdomain patterns: the suffix after "*."
	anyPort  bool
	wildcard bool // "*." subdomain wildcard
}

// NewCORSFromEnv reads KEEL_CORS_ORIGINS.
func NewCORSFromEnv() *CORS {
	return NewCORS(strings.Split(os.Getenv("KEEL_CORS_ORIGINS"), ","))
}

// NewCORS builds the allow-list; malformed entries are ignored.
func NewCORS(origins []string) *CORS {
	c := &CORS{exact: map[string]struct{}{}}
	for _, raw := range origins {
		o := strings.TrimRight(strings.TrimSpace(raw), "/")
		if o == "" {
			continue
		}
		scheme, rest, ok := strings.Cut(o, "://")
		if !ok || (scheme != "http" && scheme != "https") || rest == "" {
			continue
		}
		switch {
		case strings.HasSuffix(rest, ":*"):
			c.patterns = append(c.patterns, originPattern{
				scheme: scheme, host: strings.TrimSuffix(rest, ":*"), anyPort: true,
			})
		case strings.HasPrefix(rest, "*."):
			c.patterns = append(c.patterns, originPattern{
				scheme: scheme, host: strings.TrimPrefix(rest, "*."), wildcard: true,
			})
		default:
			c.exact[scheme+"://"+rest] = struct{}{}
		}
	}
	return c
}

// Allowed reports whether a browser Origin header may call the API.
func (c *CORS) Allowed(origin string) bool {
	if origin == "" || origin == "null" {
		return false
	}
	if _, ok := c.exact[origin]; ok {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil || u.Host == "" || u.Path != "" || u.User != nil {
		return false
	}
	host, port := u.Hostname(), u.Port()
	for _, p := range c.patterns {
		if u.Scheme != p.scheme {
			continue
		}
		if p.anyPort && host == p.host {
			return true
		}
		if p.wildcard && port == "" {
			sub, ok := strings.CutSuffix(host, "."+p.host)
			// exactly one label: no dots, not empty
			if ok && sub != "" && !strings.Contains(sub, ".") {
				return true
			}
		}
	}
	return false
}

// Middleware answers preflight requests and stamps CORS headers on
// responses to allowed origins. Register it before the rate limiter so
// preflights are not counted against the caller.
func (c *CORS) Middleware() gin.HandlerFunc {
	return func(ctx *gin.Context) {
		origin := ctx.GetHeader("Origin")
		if origin == "" {
			ctx.Next() // not a browser cross-origin call (desktop, curl)
			return
		}
		h := ctx.Writer.Header()
		h.Add("Vary", "Origin")
		allowed := c.Allowed(origin)
		if allowed {
			h.Set("Access-Control-Allow-Origin", origin)
		}
		if ctx.Request.Method == http.MethodOptions &&
			ctx.GetHeader("Access-Control-Request-Method") != "" {
			h.Add("Vary", "Access-Control-Request-Method")
			h.Add("Vary", "Access-Control-Request-Headers")
			if !allowed {
				ctx.AbortWithStatus(http.StatusForbidden)
				return
			}
			h.Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
			h.Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
			h.Set("Access-Control-Max-Age", "7200")
			ctx.AbortWithStatus(http.StatusNoContent)
			return
		}
		ctx.Next()
	}
}
