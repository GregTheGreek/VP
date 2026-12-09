package secrets

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/ironsh/iron-proxy/internal/hostmatch"
	"github.com/ironsh/iron-proxy/internal/transform"
	_ "github.com/ironsh/iron-proxy/internal/transform/denytokens"
)

const (
	phRealA = "sk-real-openai-key"
	phRealB = "sk-real-anthropic-key"
	phTokA  = "vpm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	phTokB  = "vpm_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

func phSha(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }

const phAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"

func phFrom(s string) string {
	var b strings.Builder
	b.WriteString("ph_")
	for i := 0; i < len(s); i++ {
		b.WriteByte(phAlphabet[int(s[i])%len(phAlphabet)])
	}
	return b.String()
}

func inContract(ps ...string) bool {
	for _, p := range ps {
		body, ok := strings.CutPrefix(p, "ph_")
		if !ok || len(body) < 24 || len(body) > 128 || strings.Trim(body, phAlphabet) != "" {
			return false
		}
	}
	for i, p := range ps {
		for j, q := range ps {
			if i != j && strings.Contains(p, q) {
				return false
			}
		}
	}
	return true
}

func phPipeline(t *testing.T, a, b string) (transform.Transformer, *Secrets) {
	cfg := fmt.Sprintf(`
tokens:
  - value: %q
    id: a
    reason: wrong_machine
    message: m
    allow_from: ["10.0.0.1"]
    allow_client: a
    allow_client_sha256: %q
  - value: %q
    id: b
    reason: wrong_machine
    message: m
    allow_from: ["10.0.0.2"]
    allow_client: b
    allow_client_sha256: %q
`, a, phSha(phTokA), b, phSha(phTokB))
	var node yaml.Node
	if err := yaml.Unmarshal([]byte(cfg), &node); err != nil {
		t.Fatal(err)
	}
	f, err := transform.Lookup("deny_tokens")
	if err != nil {
		t.Fatal(err)
	}
	deny, err := f(*node.Content[0], nil)
	if err != nil {
		t.Fatal(err)
	}
	entry := func(ph, env string) secretEntry {
		return secretEntry{
			Source:          envSource(env),
			Replace:         &replaceConfig{ProxyValue: ph, MatchHeaders: []string{"Authorization"}},
			Rules:           []hostmatch.RuleConfig{{Host: "api.openai.com"}},
			RequireApproval: true,
		}
	}
	s, err := newFromConfig(secretsConfig{Secrets: []secretEntry{entry(a, "OPENAI_API_KEY"), entry(b, "ANTHROPIC_API_KEY")}}, testRegistry())
	if err != nil {
		t.Fatal(err)
	}
	return deny, s
}

func holds(req *http.Request, real string) bool {
	has := func(s string) bool {
		if strings.Contains(s, real) {
			return true
		}
		for _, f := range strings.FieldsFunc(s, func(r rune) bool { return r == ' ' || r == ',' || r == '=' || r == '&' || r == '/' }) {
			for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
				if d, err := enc.DecodeString(f); err == nil && strings.Contains(string(d), real) {
					return true
				}
			}
		}
		return false
	}
	for k, vs := range req.Header {
		if has(k) {
			return true
		}
		for _, v := range vs {
			if has(v) {
				return true
			}
		}
	}
	u, _ := url.QueryUnescape(req.URL.String())
	return has(req.URL.String()) || has(u) || has(req.URL.Path)
}

func FuzzPlaceholders(f *testing.F) {
	f.Add("9f8e7d6c5b4a3f2e1d0c9b8a7f6e", "0a1b2c3d4e5f607182930a1b2c3d", uint8(0), false, false, "x")
	f.Add("aaaaaaaaaaaaaaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaaaaab", uint8(1), true, true, "")
	f.Add("Bearer_Basic_Authorization", "Proxy-Authorization-vp-xx", uint8(3), false, true, "Bearer ")
	f.Fuzz(func(t *testing.T, ra, rb string, form uint8, fromB, piggyback bool, junk string) {
		a, b := phFrom(ra), phFrom(rb)
		if !inContract(a, b) {
			return
		}
		for _, s := range []string{a, b, phRealA, phRealB} {
			if strings.Contains(junk, s) {
				return
			}
		}
		own, other, ownReal, otherReal, addr, tok := a, b, phRealA, phRealB, "10.0.0.1", phTokA
		if fromB {
			own, other, ownReal, otherReal, addr, tok = b, a, phRealB, phRealA, "10.0.0.2", phTokB
		}
		deny, s := phPipeline(t, a, b)
		req := httptest.NewRequest("POST", "https://api.openai.com/v1/chat", nil)
		req.Host = "api.openai.com"
		carried := true
		switch form % 7 {
		case 0:
			req.Header.Set("Authorization", "Bearer "+own)
		case 1:
			req.Header.Set("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("user:"+own)))
		case 2:
			req.URL.RawQuery = "key=" + url.QueryEscape(own) + "&j=" + url.QueryEscape(junk)
		case 3:
			req.URL.Path, req.URL.RawPath = "/v1/"+own, ""
		case 4:
			var p strings.Builder
			for _, c := range []byte(own) {
				fmt.Fprintf(&p, "%%%02X", c)
			}
			req.URL.RawQuery = "key=" + p.String()
		case 5:
			req.Header.Set("Authorization", "Bearer "+junk+own+junk)
		case 6:
			req.Header.Set("Authorization", "Bearer "+junk)
			carried = false
		}
		if junk != "" {
			req.Header.Add("X-Junk", junk)
		}
		if piggyback {
			req.Header.Set("X-Other", other)
		}
		req.RemoteAddr = addr + ":40000"
		req.Header.Set("Proxy-Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("vp:"+tok)))

		tctx := &transform.TransformContext{}
		res, err := deny.TransformRequest(context.Background(), tctx, req)
		if err != nil {
			t.Fatal(err)
		}
		if res.Action == transform.ActionContinue {
			if res, err = s.TransformRequest(context.Background(), tctx, req); err != nil {
				t.Fatal(err)
			}
		}
		passed := res.Action == transform.ActionContinue
		where := fmt.Sprintf("form %d own %q other %q piggyback %v junk %q: %v %v", form%7, own, other, piggyback, junk, req.Header, req.URL)
		if passed && holds(req, otherReal) {
			t.Fatalf("the other machine's real value left: %s", where)
		}
		if piggyback && passed {
			t.Fatalf("a request carrying the other machine's placeholder passed: %s", where)
		}
		if !piggyback && !passed {
			t.Fatalf("refused, though it carries only this machine's placeholder or none: %s", where)
		}
		swaps := map[uint8]bool{0: true, 1: true, 5: true}[form%7]
		if !piggyback && carried && swaps && !holds(req, ownReal) {
			t.Fatalf("own placeholder not swapped: %s", where)
		}
		if !carried && !piggyback && holds(req, ownReal) {
			t.Fatalf("a request without a placeholder got a real value: %s", where)
		}
	})
}
