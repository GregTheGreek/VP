package secrets

import (
	"context"
	"encoding/base64"
	"fmt"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/ironsh/iron-proxy/internal/transform"
)

const fuzzReal = "sk-real-openai-key"

func FuzzSecretsSwap(f *testing.F) {
	f.Add("abc123", "x", "/v1/chat", true, false)
	f.Add("a", "Bearer ph_a ph_a", "/ph_a", true, true)
	f.Add("zz", "\x00\xff", "/%2F", false, false)
	f.Fuzz(func(t *testing.T, tail, junk, path string, sameHost, basic bool) {
		ph := "ph_" + strings.Map(func(r rune) rune {
			if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' {
				return r
			}
			return -1
		}, tail)
		if len(ph) < 4 || strings.Contains(fuzzReal, ph) {
			return
		}
		e := defaultEntry()
		e.ProxyValue = ph
		e.MatchHeaders = nil
		s, err := newFromConfig(secretsConfig{Secrets: []secretEntry{e}}, testRegistry())
		if err != nil {
			t.Fatal(err)
		}
		host := "api.openai.com"
		if !sameHost {
			host = "attacker.example"
		}
		if _, err := url.ParseRequestURI(path); err != nil || !strings.HasPrefix(path, "/") || strings.ContainsAny(path, " \t\r\n#?") {
			path = "/"
		}
		req := httptest.NewRequest("POST", "http://"+host+path, nil)
		req.Host = host
		auth := "Bearer " + ph
		if basic {
			auth = "Basic " + base64.StdEncoding.EncodeToString([]byte("user:"+ph))
		}
		req.Header.Set("Authorization", auth)
		req.Header.Set("X-Fuzz", junk)
		before := fmt.Sprint(req.Header)
		tctx := &transform.TransformContext{}
		res, err := s.TransformRequest(context.Background(), tctx, req)
		if err != nil || res.Action != transform.ActionContinue {
			t.Fatalf("transform: %v %v", res, err)
		}
		if a := fmt.Sprint(tctx.DrainAnnotations()); strings.Contains(a, fuzzReal) {
			t.Fatalf("annotations hold the real value: %s", a)
		}
		got := req.Header.Get("Authorization")
		if !sameHost {
			if after := fmt.Sprint(req.Header); after != before || strings.Contains(after, fuzzReal) {
				t.Fatalf("other host: headers changed: %s -> %s", before, after)
			}
			return
		}
		want := "Bearer " + fuzzReal
		if basic {
			want = "Basic " + base64.StdEncoding.EncodeToString([]byte("user:"+fuzzReal))
		}
		if got != want {
			t.Fatalf("Authorization %q, want %q", got, want)
		}
	})
}
