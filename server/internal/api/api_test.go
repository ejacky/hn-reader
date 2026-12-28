//go:build !cloud

package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"hn-reader/internal/config"
	"hn-reader/internal/storage"

	"github.com/gin-gonic/gin"
)

func TestLocalSummarizeUsesCacheAndRejectsBlockedURL(t *testing.T) {
	gin.SetMode(gin.TestMode)

	var llmCalls int32
	llm := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&llmCalls, 1)
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"Summary: test summary.\nKey Points:\n- one\n- two"}}]}`))
	}))
	defer llm.Close()

	hn := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/item/1.json") {
			_, _ = w.Write([]byte(`{"id":1,"type":"story","title":"Canonical Title","url":"","text":"<p>This Ask HN submission has a substantial body that explains the question in enough detail for a useful summary to be generated.</p>"}`))
			return
		}
		if strings.HasSuffix(r.URL.Path, "/item/2.json") {
			_, _ = w.Write([]byte(`{"id":2,"type":"story","title":"Blocked","url":"http://127.0.0.1/secret"}`))
			return
		}
		if strings.HasSuffix(r.URL.Path, "/item/4.json") {
			_, _ = w.Write([]byte(`{"id":4,"type":"story","title":"Empty Story","url":""}`))
			return
		}
		_, _ = w.Write([]byte(`{"id":3,"type":"comment"}`))
	}))
	defer hn.Close()

	repo, err := storage.NewSqlite(":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer repo.Close()

	cfg := &config.Config{
		LLMBaseURL:        llm.URL,
		LLMAPIKey:         "test",
		LLMModel:          "test-model",
		LLMTimeout:        5 * time.Second,
		LLMDailyBudget:    100,
		LLMMaxConcurrency: 1,
		HNBaseURL:         hn.URL,
	}
	s := NewLocal(cfg, repo, "test", "abc123")
	defer s.Close(context.Background())

	r := gin.New()
	s.RegisterRoutes(r)

	post := func(path, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, path, bytes.NewBufferString(body))
		req.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		r.ServeHTTP(w, req)
		return w
	}

	first := post("/api/summarize/article", `{"hn_id":1,"url":"","title":"Client Title","lang":"en"}`)
	if first.Code != http.StatusOK {
		t.Fatalf("first status = %d, body=%s", first.Code, first.Body.String())
	}
	var resp SummarizeArticleResp
	if err := json.Unmarshal(first.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Summary != "test summary." || len(resp.KeyPoints) != 2 {
		t.Fatalf("unexpected response: %+v", resp)
	}

	second := post("/api/summarize/article", `{"hn_id":1,"url":"","title":"Client Title","lang":"en"}`)
	if second.Code != http.StatusOK {
		t.Fatalf("second status = %d", second.Code)
	}
	if got := atomic.LoadInt32(&llmCalls); got != 1 {
		t.Fatalf("cache miss: LLM calls = %d", got)
	}

	blocked := post("/api/summarize/article", `{"hn_id":2,"url":"http://127.0.0.1/secret","title":"Blocked","lang":"en"}`)
	if blocked.Code != http.StatusBadRequest || !strings.Contains(blocked.Body.String(), "invalid_url") {
		t.Fatalf("blocked status = %d, body=%s", blocked.Code, blocked.Body.String())
	}

	invalid := post("/api/summarize/article", `{"hn_id":3,"url":"","title":"Comment","lang":"en"}`)
	if invalid.Code != http.StatusBadRequest || !strings.Contains(invalid.Body.String(), "invalid_hn_id") {
		t.Fatalf("invalid status = %d, body=%s", invalid.Code, invalid.Body.String())
	}

	// No article body (and no self-post text): fail clearly instead of asking
	// the LLM to summarize the title as if it were the article.
	empty := post("/api/summarize/article", `{"hn_id":4,"url":"","title":"Empty Story","lang":"en"}`)
	if empty.Code != http.StatusUnprocessableEntity || !strings.Contains(empty.Body.String(), "content_unavailable") {
		t.Fatalf("empty content status = %d, body=%s", empty.Code, empty.Body.String())
	}
	if got := atomic.LoadInt32(&llmCalls); got != 1 {
		t.Fatalf("empty content called the LLM: calls = %d", got)
	}
	if cached, err := repo.GetArticle("", 4, "en"); err != nil || cached != nil {
		t.Fatalf("empty content must not be cached: cached=%v err=%v", cached, err)
	}
}

func TestHealthReportsVersionAndCommit(t *testing.T) {
	gin.SetMode(gin.TestMode)
	repo, err := storage.NewSqlite(":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer repo.Close()
	s := NewLocal(&config.Config{LLMAPIKey: "test"}, repo, "1.3.4", "d631202abcdef")
	defer s.Close(context.Background())
	r := gin.New()
	s.RegisterRoutes(r)
	req := httptest.NewRequest(http.MethodGet, "/health", nil)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("health status = %d body=%s", w.Code, w.Body.String())
	}
	var got map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got["version"] != "1.3.4" || got["commit"] != "d631202abcdef" {
		t.Fatalf("unexpected health payload: %v", got)
	}
	if got["env"] != "local" {
		t.Fatalf("local health env = %q, want local", got["env"])
	}
}

func TestHealthReportsEnvironment(t *testing.T) {
	cases := []struct {
		name  string
		cloud bool
		env   string
		want  string
	}{
		{"local ignores raw env", false, "staging", "local"},
		{"cloud direct config defaults to production", true, "", "production"},
		{"cloud production", true, "production", "production"},
		{"cloud staging", true, "staging", "staging"},
		{"cloud trims and lowercases", true, " STAGING ", "staging"},
		{"cloud rejects local as unknown", true, "local", "unknown"},
		{"cloud unknown value", true, "qa", "unknown"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			gin.SetMode(gin.TestMode)
			repo, err := storage.NewSqlite(":memory:")
			if err != nil {
				t.Fatal(err)
			}
			cfg := &config.Config{LLMAPIKey: "test", Environment: tc.env}
			var s *Server
			if tc.cloud {
				s = NewCloud(cfg, repo, "1.3.5", "abc")
			} else {
				s = NewLocal(cfg, repo, "1.3.5", "abc")
			}
			r := gin.New()
			s.RegisterRoutes(r)
			w := httptest.NewRecorder()
			r.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/health", nil))
			var got map[string]string
			if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
				t.Fatal(err)
			}
			if got["env"] != tc.want {
				t.Fatalf("env = %q, want %q; body=%s", got["env"], tc.want, w.Body.String())
			}
			if got["status"] != "ok" || got["version"] != "1.3.5" || got["commit"] != "abc" || got["db"] != "ok" {
				t.Fatalf("existing health fields changed: %v", got)
			}
			s.Close(context.Background())
			repo.Close()
		})
	}
}

func TestUnavailableHealthStillReportsEnvironment(t *testing.T) {
	gin.SetMode(gin.TestMode)
	repo, err := storage.NewSqlite(":memory:")
	if err != nil {
		t.Fatal(err)
	}
	s := NewCloud(&config.Config{LLMAPIKey: "test", Environment: "staging"}, repo, "1.3.5", "abc")
	defer s.Close(context.Background())
	if err := repo.Close(); err != nil {
		t.Fatal(err)
	}

	r := gin.New()
	s.RegisterRoutes(r)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/health", nil))
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("health status = %d, want 503; body=%s", w.Code, w.Body.String())
	}
	var got map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got["env"] != "staging" || got["status"] != "unavailable" || got["db"] != "error" {
		t.Fatalf("unavailable health payload = %v", got)
	}
}
