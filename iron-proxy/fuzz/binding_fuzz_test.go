package secrets

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"

	"github.com/ironsh/iron-proxy/internal/hostmatch"
	"github.com/ironsh/iron-proxy/internal/transform"
	_ "github.com/ironsh/iron-proxy/internal/transform/denytokens"
)

const (
	bindReal  = "sk-real-openai-key"
	bindPh    = "ph_9f8e7d6c5b4a3f2e1d0c"
	ownPh     = "ph_0a1b2c3d4e5f60718293"
	bindTok   = "vpm_victim_token"
	ownTok    = "vpm_attacker_token"
	bindAddr  = "10.0.0.1"
	otherAddr = "10.0.0.2"
)

func sha(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }

func bindingPipeline(t *testing.T, expiresAt int64) (transform.Transformer, *Secrets) {
	cfg := fmt.Sprintf(`
tokens:
  - value: %q
    id: own
    reason: wrong_machine
    message: m
    allow_from: [%q]
    allow_client: attacker
    allow_client_sha256: %q
  - value: %q
    id: victim
    reason: wrong_machine
    message: m
    allow_from: [%q]
    allow_client: victim
    allow_client_sha256: %q
    expires_at: %d
    expired_message: gone
`, ownPh, otherAddr, sha(ownTok), bindPh, bindAddr, sha(bindTok), expiresAt)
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
	entry := func(ph string) secretEntry {
		return secretEntry{
			Source:          envSource("OPENAI_API_KEY"),
			Replace:         &replaceConfig{ProxyValue: ph, MatchHeaders: []string{"Authorization"}},
			Rules:           []hostmatch.RuleConfig{{Host: "api.openai.com"}},
			RequireApproval: true,
		}
	}
	s, err := newFromConfig(secretsConfig{Secrets: []secretEntry{entry(bindPh), entry(ownPh)}}, testRegistry())
	if err != nil {
		t.Fatal(err)
	}
	return deny, s
}

func leaks(req *http.Request) bool {
	has := func(s string) bool {
		if strings.Contains(s, bindReal) {
			return true
		}
		for _, f := range strings.FieldsFunc(s, func(r rune) bool { return r == ' ' || r == ',' || r == '=' || r == '&' }) {
			for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
				if b, err := enc.DecodeString(f); err == nil && strings.Contains(string(b), bindReal) {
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
	return has(req.URL.String()) || has(u)
}

func FuzzBinding(f *testing.F) {
	f.Add(uint8(0), uint8(0), uint8(0), false, false, false, "x")
	f.Add(uint8(1), uint8(1), uint8(2), true, false, true, "")
	f.Add(uint8(5), uint8(0), uint8(1), false, true, false, "Bearer ")
	f.Fuzz(func(t *testing.T, form, addrSel, credSel uint8, tunnel, piggyback, expired bool, junk string) {
		exp := time.Now().Add(time.Hour).Unix()
		if expired {
			exp = time.Now().Add(-time.Second).Unix()
		}
		deny, s := bindingPipeline(t, exp)

		b64 := []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding}[form/16%4]
		scheme := []string{"Basic", "basic", "BASIC", "bAsIc"}[form/64%4]
		cred := "user:" + bindPh
		target := "https://api.openai.com/v1/chat"
		req := httptest.NewRequest("POST", target, nil)
		req.Host = "api.openai.com"
		hdr := "Authorization"
		switch form % 9 {
		case 0:
			req.Header.Set(hdr, "Bearer "+bindPh)
		case 1:
			req.Header.Set(hdr, scheme+" "+b64.EncodeToString([]byte(cred)))
		case 2:
			req.Header.Set("X-Api-Key", scheme+" "+b64.EncodeToString([]byte(cred)))
		case 3:
			req.Header[hdr] = []string{"Bearer " + junk, "Basic " + b64.EncodeToString([]byte(cred))}
		case 4:
			req.Header.Set(hdr, "Basic "+base64.StdEncoding.EncodeToString([]byte(junk+":"+bindPh)))
		case 5:
			req.URL.RawQuery = "key=" + url.QueryEscape(bindPh) + "&j=" + url.QueryEscape(junk)
		case 6:
			var b strings.Builder
			for _, c := range []byte(bindPh) {
				fmt.Fprintf(&b, "%%%02X", c)
			}
			req.URL.RawQuery = "key=" + b.String()
		case 7:
			req.URL.Path, req.URL.RawPath = "/v1/"+bindPh, ""
		case 8:
			req.Header.Set(hdr, "Bearer "+junk+bindPh+junk)
		}
		if junk != "" {
			req.Header.Add("X-Junk", junk)
		}
		if piggyback {
			req.Header.Set("X-Own", ownPh)
		}

		addr := []string{bindAddr, otherAddr, "10.0.0.3"}[addrSel%3]
		req.RemoteAddr = addr + ":40000"
		tok := []string{bindTok, ownTok, "", junk}[credSel%4]
		tctx := &transform.TransformContext{}
		if tunnel {
			connect := httptest.NewRequest("CONNECT", "http://api.openai.com:443", nil)
			connect.RemoteAddr = req.RemoteAddr
			if tok != "" {
				connect.Header.Set("Proxy-Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("vp:"+tok)))
			}
			ctctx := &transform.TransformContext{}
			if _, err := deny.TransformRequest(context.Background(), ctctx, connect); err != nil {
				t.Fatal(err)
			}
			tctx.Tunnel = &transform.TunnelInfo{RequestTransforms: []transform.TransformTrace{{Name: "deny_tokens", Annotations: ctctx.DrainAnnotations()}}}
			req.Header.Set("Proxy-Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("vp:"+bindTok)))
		} else if tok != "" {
			req.Header.Set("Proxy-Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("vp:"+tok)))
		}

		if leaks(req) {
			return
		}
		allowed := addr == bindAddr && tok == bindTok && !expired
		res, err := deny.TransformRequest(context.Background(), tctx, req)
		if err != nil {
			t.Fatal(err)
		}
		tctx.DrainAnnotations()
		if res.Action == transform.ActionContinue {
			if res, err = s.TransformRequest(context.Background(), tctx, req); err != nil {
				t.Fatal(err)
			}
			if a := fmt.Sprint(tctx.DrainAnnotations()); strings.Contains(a, bindReal) {
				t.Fatalf("annotations hold the real value: %s", a)
			}
		}
		swapped := res.Action == transform.ActionContinue && leaks(req)
		if swapped && !allowed {
			t.Fatalf("real value left: form %d addr %s tok %q tunnel %v piggyback %v expired %v: %v", form%9, addr, tok, tunnel, piggyback, expired, req.Header)
		}
		if allowed && !piggyback && form%9 == 0 && !swapped {
			t.Fatalf("own machine with its token was not swapped: %v %v", res.Action, req.Header)
		}
	})
}
