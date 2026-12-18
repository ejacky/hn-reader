//go:build cloud

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"hn-reader/internal/api"
	"hn-reader/internal/config"
	"hn-reader/internal/site"
	"hn-reader/internal/storage"

	"github.com/gin-gonic/gin"
)

// version and Commit are stamped at build time from the git tag / commit:
//
//	-ldflags "-X main.version=1.3.4 -X main.Commit=<40-hex sha>"
//
// Release builds use the bare tag version (X.Y.Z); main/branch builds use
// "<last tag>+<sha7>" (or "0.0.0+<sha7>"). The source default is only a
// placeholder for local `go build` runs without ldflags.
var (
	version = "0.0.0"
	Commit  = ""
)

func main() {
	showVersion := flag.Bool("version", false, "print version and commit, then exit")
	flag.Parse()
	if *showVersion {
		fmt.Printf("%s %s\n", version, Commit)
		return
	}

	cfg := config.LoadCloud()

	repo, err := storage.NewPostgres(cfg.DatabaseURL)
	if err != nil {
		log.Fatalf("failed to connect to database: %v", err)
	}
	defer repo.Close()

	gin.SetMode(gin.ReleaseMode)
	r := gin.New()
	if err := r.SetTrustedProxies(cfg.TrustedProxies); err != nil {
		log.Fatalf("invalid TRUSTED_PROXIES: %v", err)
	}
	r.Use(gin.Logger())
	r.Use(gin.Recovery())
	r.Use(corsMiddleware())
	r.Use(bodyLimit(cfg.MaxBodyBytes))

	server := api.NewCloud(cfg, repo, version, Commit)
	server.RegisterRoutes(r)
	// The landing page lives in the same binary: the edge proxies the whole
	// hostname here, so nothing else has to be deployed or reloaded for it.
	site.Register(r, server.Environment())

	port := cfg.Port
	if port == "" {
		port = "8080"
	}
	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           r,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      150 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    1 << 20,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	go func() {
		log.Printf("HN Reader Cloud v%s (%s) listening on :%s", version, Commit, port)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("server failed: %v", err)
		}
	}()

	<-ctx.Done()
	log.Printf("shutting down...")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		log.Printf("http shutdown: %v", err)
	}
	server.Close(shutdownCtx)
}

func corsMiddleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Writer.Header().Set("Access-Control-Allow-Origin", "*")
		c.Writer.Header().Set("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
		c.Writer.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization")

		if c.Request.Method == http.MethodOptions {
			c.AbortWithStatus(http.StatusNoContent)
			return
		}
		c.Next()
	}
}

func bodyLimit(max int64) gin.HandlerFunc {
	return func(c *gin.Context) {
		if max > 0 && c.Request.Body != nil {
			c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, max)
		}
		c.Next()
	}
}
