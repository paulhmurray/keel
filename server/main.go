package main

import (
	"context"
	"embed"
	"io/fs"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"golang.org/x/time/rate"

	"github.com/keel/server/internal/auth"
	"github.com/keel/server/internal/billing"
	serverdb "github.com/keel/server/internal/db"
	"github.com/keel/server/internal/inbox"
	"github.com/keel/server/internal/links"
	"github.com/keel/server/internal/middleware"
	"github.com/keel/server/internal/records"
	"github.com/keel/server/internal/sync"
	"github.com/keel/server/internal/version"
)

//go:embed migrations/*.sql
var migrationsFS embed.FS

func main() {
	_, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	// Build migrations map from embedded FS
	migrations := make(map[string]string)
	err := fs.WalkDir(migrationsFS, "migrations", func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".sql") {
			return nil
		}
		content, err := migrationsFS.ReadFile(path)
		if err != nil {
			return err
		}
		// Use only the filename as key for sorting
		parts := strings.Split(path, "/")
		migrations[parts[len(parts)-1]] = string(content)
		return nil
	})
	if err != nil {
		log.Fatalf("failed to read migrations: %v", err)
	}

	db, err := serverdb.Connect(context.Background(), migrations)
	if err != nil {
		log.Fatalf("failed to connect to database: %v", err)
	}
	defer db.Close()

	log.Println("database connected and migrations applied")

	// Check required env vars
	if os.Getenv("JWT_SECRET") == "" {
		log.Fatal("JWT_SECRET environment variable is required")
	}

	// Set Gin mode
	if os.Getenv("GIN_MODE") == "" {
		gin.SetMode(gin.ReleaseMode)
	}

	// Unauthenticated routes (sign-in, register, version, webhook):
	// 30 requests per minute per IP, burst of 10 — slows password guessing.
	ipLimiter := middleware.NewRateLimiter(rate.Every(2*time.Second), 10)
	// Signed-in routes: per user, not per IP. A company network puts every
	// user behind one IP, and the web client pulls many pages at sign-in.
	userLimiter := middleware.NewRateLimiter(rate.Limit(5), 60)
	// Signed-in routes also get a loose per-IP flood guard ahead of the token
	// check, so requests with bad tokens can't skip limiting altogether.
	// Generous enough for a whole office of Keel users behind one IP.
	floodLimiter := middleware.NewRateLimiter(rate.Limit(20), 200)

	router := gin.New()
	router.Use(gin.Logger())
	router.Use(gin.Recovery())
	// CORS before any limiter, so browser preflights are never throttled.
	// Origins come from KEEL_CORS_ORIGINS; empty allows no browser origin.
	router.Use(middleware.NewCORSFromEnv().Middleware())
	// Nothing the API returns may sit in a browser's HTTP cache.
	router.Use(middleware.NoStore())

	// Health check — no rate limiter on this route, so uptime monitors
	// can poll it as often as they like without being throttled.
	// Pings the database so the endpoint reflects real health (process up
	// AND database reachable), not just "the binary is running" — that's
	// what makes it useful for catching outages early.
	router.GET("/health", func(c *gin.Context) {
		ctx, cancel := context.WithTimeout(c.Request.Context(), 2*time.Second)
		defer cancel()
		if err := db.Ping(ctx); err != nil {
			c.JSON(http.StatusServiceUnavailable, gin.H{
				"status":   "degraded",
				"database": "unreachable",
			})
			return
		}
		c.JSON(http.StatusOK, gin.H{"status": "ok"})
	})

	// Version endpoint — no auth required.
	// Source of truth is GitHub Releases (paulhmurray/keel). Cached 10 min.
	// Falls back to KEEL_LATEST_VERSION / KEEL_RELEASE_NOTES env vars if
	// GitHub is unreachable on a cold start.
	versionService := version.NewService()
	router.GET("/version/latest", ipLimiter.Middleware(), func(c *gin.Context) {
		info := versionService.Latest(c.Request.Context())
		c.JSON(http.StatusOK, gin.H{
			"version":         info.Version,
			"release_notes":   info.ReleaseNotes,
			"download_url":    version.DownloadURLs(info.Version),
			"minimum_version": "1.0.0",
			"critical":        false,
		})
	})

	// Handlers
	authHandler := auth.NewHandler(db)
	syncHandler := sync.NewHandler(db)
	billingHandler := billing.NewHandler(db)
	inboxHandler := inbox.NewHandler(db)
	linksHandler := links.NewHandler(db)
	recordsHandler := records.NewHandler(records.NewPgStore(db))

	// Auth routes (no JWT required)
	authGroup := router.Group("/auth")
	authGroup.Use(ipLimiter.Middleware())
	{
		authGroup.POST("/register", authHandler.Register)
		authGroup.POST("/login", authHandler.Login)
		authGroup.POST("/refresh", authHandler.Refresh)
	}

	// Billing webhook — no auth, Stripe validates signature internally
	router.POST("/billing/webhook", ipLimiter.Middleware(), billingHandler.Webhook)

	// Protected routes
	protected := router.Group("")
	protected.Use(floodLimiter.Middleware(), auth.JWTMiddleware(), userLimiter.UserMiddleware())
	{
		// Sync routes
		projects := protected.Group("/projects")
		{
			projects.GET("", syncHandler.ListProjects)
			projects.POST("", syncHandler.CreateProject)
			projects.PUT("/:id", syncHandler.UpdateProject)
			projects.DELETE("/:id", syncHandler.DeleteProject)
			projects.POST("/:id/sync", syncHandler.PushSync)
			projects.GET("/:id/sync", syncHandler.PullSync)
		}

		// Billing
		protected.POST("/billing/checkout", billingHandler.Checkout)
		protected.GET("/billing/portal", billingHandler.Portal)

		// Inbox relay
		protected.POST("/inbox", inboxHandler.Create)
		protected.GET("/inbox", inboxHandler.List)
		protected.GET("/inbox/:id/image", inboxHandler.GetImage)
		protected.PATCH("/inbox/:id", inboxHandler.UpdateStatus)

		// Programme links (Phase B). Bearer-code based: anyone with
		// the code can claim the opposite side, the server enforces
		// kind-complementarity + party limits.
		linksGroup := protected.Group("/links")
		{
			linksGroup.PUT("/:code/me", linksHandler.ClaimSide)
			linksGroup.GET("/:code", linksHandler.GetLink)
			linksGroup.DELETE("/:code/me", linksHandler.RevokeSide)
			// Cascade items (Phase C) — structural project data
			// flowing into the link channel.
			linksGroup.PUT("/:code/items", linksHandler.PushCascadeItem)
			linksGroup.GET("/:code/items", linksHandler.PullCascadeItems)
			linksGroup.DELETE("/:code/items/:kind/:id", linksHandler.DeleteCascadeItem)
		}

		// Sync v2: the per-user encrypted record stream shared by desktop
		// and web (spec/web-parity-v1-spec.md §4–§7).
		v2 := protected.Group("/v2")
		{
			v2.GET("/state", recordsHandler.GetState)
			v2.GET("/keys", recordsHandler.GetKeys)
			v2.PUT("/keys", recordsHandler.PutKeys)
			v2.POST("/records", recordsHandler.PushRecords)
			v2.GET("/records", recordsHandler.PullRecords)
			v2.POST("/migrate", recordsHandler.Migrate)
		}
	}

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	log.Printf("keel sync server listening on :%s", port)
	if err := router.Run(":" + port); err != nil {
		log.Fatalf("server error: %v", err)
	}
}
