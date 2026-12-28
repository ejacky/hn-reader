package fetcher

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func parseIP(t *testing.T, s string) net.IP {
	t.Helper()
	ip := net.ParseIP(s)
	if ip == nil {
		t.Fatalf("invalid test IP %q", s)
	}
	return ip
}

func newTestServer(t *testing.T, h http.HandlerFunc) *httptest.Server {
	t.Helper()
	return httptest.NewServer(h)
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestIsBlockedIP(t *testing.T) {
	blocked := []string{
		"127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1",
		"169.254.169.254", "100.64.0.1", "0.0.0.0", "::1", "fc00::1", "fe80::1",
	}
	for _, s := range blocked {
		ip := parseIP(t, s)
		if !IsBlockedIP(ip) {
			t.Errorf("expected %s blocked", s)
		}
	}
	for _, s := range []string{"93.184.216.34", "1.1.1.1", "2606:4700:4700::1111"} {
		ip := parseIP(t, s)
		if IsBlockedIP(ip) {
			t.Errorf("expected %s allowed", s)
		}
	}
}

func TestValidateURL(t *testing.T) {
	ctx := context.Background()
	allowed := []string{
		"http://93.184.216.34/article",
		"https://93.184.216.34:443/a",
	}
	for _, raw := range allowed {
		if _, err := ValidateURL(ctx, raw); err != nil {
			t.Errorf("expected %s allowed: %v", raw, err)
		}
	}

	blocked := []string{
		"http://127.0.0.1/",
		"http://10.0.0.1/",
		"http://169.254.169.254/latest/meta-data",
		"http://100.64.0.1/",
		"http://[::1]/",
		"http://localhost/",
		"http://foo.local/",
		"http://intranet/",
		"ftp://93.184.216.34/",
		"http://93.184.216.34:8080/",
		"http://user:pass@93.184.216.34/",
	}
	for _, raw := range blocked {
		if _, err := ValidateURL(ctx, raw); !errors.Is(err, ErrBlockedURL) {
			t.Errorf("expected %s blocked, got %v", raw, err)
		}
	}
}

func TestFetchArticleBlocked(t *testing.T) {
	f := New()
	if _, err := f.FetchArticle(context.Background(), "http://127.0.0.1/secret"); !IsBlockedError(err) {
		t.Fatalf("expected blocked error, got %v", err)
	}
}

func TestFetchArticleExtractsText(t *testing.T) {
	f := New()
	f.client.Transport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": []string{"text/html; charset=utf-8"}},
			Body:       io.NopCloser(strings.NewReader(`<html><body><article><p>Hello HN readers, this is a test article with enough text.</p></article></body></html>`)),
			Request:    r,
		}, nil
	})

	text, err := f.FetchArticle(context.Background(), "http://93.184.216.34/article")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.Contains(text, "Hello HN readers") {
		t.Fatalf("unexpected text: %q", text)
	}
}

func TestFetchArticlePrefersPreformattedBody(t *testing.T) {
	// Shape of a Mailman/pipermail archive page: subject in <h1>, navigation
	// links in <li>, and the actual message inside a single <pre>.
	page := `<html><body>` +
		`<h1>Post Quantum WireGuard, WireGuard v2</h1>` +
		`<ul><li>Previous message (by thread): [PATCH net v4] wireguard</li>` +
		`<li>Messages sorted by: [ date ] [ thread ] [ subject ] [ author ]</li></ul>` +
		`<pre>Hey folks,` + "\n\n" +
		`If you have the ability to use the 256-bit pre-shared key, the security of the protocol ` +
		`comes down to breaking ChaCha20 rather than any asymmetric primitive. I have begun ` +
		`investigating a WireGuard v2 that can roll new primitives when needed.</pre>` +
		`</body></html>`

	f := New()
	f.client.Transport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": []string{"text/html; charset=utf-8"}},
			Body:       io.NopCloser(strings.NewReader(page)),
			Request:    r,
		}, nil
	})

	text, err := f.FetchArticle(context.Background(), "http://93.184.216.34/archive/0001.html")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.Contains(text, "breaking ChaCha20") {
		t.Fatalf("message body not extracted: %q", text)
	}
	if strings.Contains(text, "Messages sorted by") {
		t.Fatalf("navigation leaked into the extracted text: %q", text)
	}
}

func TestFetchArticleFindsArticleBeyondOldTwoMiBLimit(t *testing.T) {
	// Reproduce the CNN live-page shape: megabytes of head/nav markup, then the
	// real <article> beyond the old 2 MiB read cap.
	page := `<html><head><title>Live updates</title></head><body>` +
		`<div class="nav"><p>Sign in. Subscribe. Feedback. Cookie preferences. Navigation.</p></div>` +
		strings.Repeat("<!--x-->", 300000) + // ~2.4 MB, beyond the old 2 MiB cap
		`<article><p>President Trump said the US launched precision strikes on Cuba targeting a naval shipyard in Havana.</p></article></body></html>`

	f := New()
	f.client.Transport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": []string{"text/html; charset=utf-8"}},
			Body:       io.NopCloser(strings.NewReader(page)),
			Request:    r,
		}, nil
	})

	text, err := f.FetchArticle(context.Background(), "http://93.184.216.34/news/live")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.Contains(text, "precision strikes on Cuba") {
		t.Fatalf("article beyond old 2 MiB boundary was not extracted: %q", text)
	}
	if strings.Contains(text, "Cookie preferences") {
		t.Fatalf("navigation leaked into the extracted text: %q", text)
	}
}

func TestFetchArticleRejectsOversizedResponse(t *testing.T) {
	oversized := strings.Repeat("a", maxArticleBytes+1)
	f := New()
	f.client.Transport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": []string{"text/html; charset=utf-8"}},
			Body:       io.NopCloser(strings.NewReader(oversized)),
			Request:    r,
		}, nil
	})

	text, err := f.FetchArticle(context.Background(), "http://93.184.216.34/huge")
	if err == nil || !strings.Contains(err.Error(), "too large") {
		t.Fatalf("expected oversize error, got text=%d bytes err=%v", len(text), err)
	}
	if text != "" {
		t.Fatalf("oversized response must not yield partial text, got %d bytes", len(text))
	}
}

func TestFetchStoryCaches(t *testing.T) {
	var hits int32
	srv := newTestServer(t, func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&hits, 1)
		_, _ = io.WriteString(w, `{"id":1,"type":"story","title":"Hello","url":"https://example.com"}`)
	})
	defer srv.Close()

	f := New(srv.URL)
	s, err := f.FetchStory(context.Background(), 1)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if s.Title != "Hello" || s.URL != "https://example.com" {
		t.Fatalf("unexpected story: %+v", s)
	}
	if _, err := f.FetchStory(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	if got := atomic.LoadInt32(&hits); got != 1 {
		t.Fatalf("expected one HN request, got %d", got)
	}
}

func TestFetchStoryNotStory(t *testing.T) {
	srv := newTestServer(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"id":2,"type":"comment"}`)
	})
	defer srv.Close()

	f := New(srv.URL)
	if _, err := f.FetchStory(context.Background(), 2); !errors.Is(err, ErrNotStory) {
		t.Fatalf("expected ErrNotStory, got %v", err)
	}
}
