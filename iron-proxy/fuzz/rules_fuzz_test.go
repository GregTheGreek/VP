package proxy

import (
	"crypto/tls"
	"net/http"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/ironsh/iron-proxy/internal/hostmatch"
)

var tlsState tls.ConnectionState

func FuzzRules(f *testing.F) {
	f.Add("api.github.com", "/repos/*", "GET", "https://api.github.com/repos/x", "api.github.com", true, uint16(0), false)
	f.Add("httpbin.org", "/anything/openai/*", "POST", "https://httpbin.org/anything/openai%2F..%2Fadmin", "httpbin.org:443", true, uint16(0), false)
	f.Add("api.openai.com", "/v1/chat/completions", "post", "http://API.OPENAI.COM./v1/chat/completions", "API.openai.com", false, uint16(0), false)
	f.Add("api.openai.com", "/v1/*", "GET", "https://api.openai.com/v1x/models", "", true, uint16(0), false)
	f.Add("api.openai.com", "/v1/*", "GET", "https://api.openai.com/v1x", "", true, uint16(0), false)
	f.Add("httpbin.org", "/anything/*", "GET", "https://httpbin.org:8443/anything/x", "", true, uint16(0), false)
	f.Add("httpbin.org", "/anything/*", "GET", "http://httpbin.org:443/anything/x", "", false, uint16(0), false)
	f.Add("svc.internal", "/*", "GET", "http://svc.internal:8080/x", "svc.internal:08080", false, uint16(8080), true)
	f.Add("svC.internAl", "/0*", "GET", "http://svC.internAl:8080/00", "svC.internAl:8080", false, uint16(8080), true)
	f.Add("api.github.com", "/repos/*/*/contents/*", "GET", "https://api.github.com/repos/a/contents/x", "", true, uint16(0), false)
	f.Add("api.github.com", "/repos/*/*/issues/[0-9]*", "POST", "https://api.github.com/repos/a/b/issues/12/x", "", true, uint16(0), false)
	f.Add("httpbin.org", "/mcp*", "POST", "https://httpbin.org/mcp0%5Cadmin", "", true, uint16(0), false)
	f.Add("svC.internAl", "//*", "GET", "/", "svC.internAl:8080", false, uint16(8080), true)
	f.Add("httpbin.org", "/a[/]b", "GET", "https://httpbin.org/a/b", "", true, uint16(0), false)
	f.Add("Api.githuB.Com", "/*/a/*", "POST", "A://Api.githuB.Com//a", "", true, uint16(0), false)
	f.Add("httpBin.org", "/*0", "GET", "A://httpBin.org/;0", "", false, uint16(0), true)
	f.Add("httpbin.org", "/anything/a/b", "GET", "https://httpbin.org/anything/a%2Fb", "", true, uint16(0), false)
	f.Add("httpbin.org", "/anything/ok/*", "GET", "https://httpbin.org/anything/ok%2fx", "", true, uint16(0), false)
	f.Add("httpbin.org", "/anything/gl/*", "GET", "https://httpbin.org/anything/gl/group%2Fproj/issues", "", true, uint16(0), false)
	f.Fuzz(func(t *testing.T, ruleHost, rulePath, method, target, hostHeader string, tls bool, grantPort uint16, plain bool) {
		ruleHost = strings.ToLower(ruleHost)
		if ruleHost == "" || strings.ContainsAny(ruleHost, "*?[\\/: \t\r\n") || !strings.HasPrefix(rulePath, "/") ||
			strings.ContainsAny(rulePath, "\\ \t\r\n,;") {
			return
		}
		if _, err := path.Match(rulePath, ""); err != nil {
			return
		}
		ports := []int{443}
		if plain {
			ports = []int{80}
		}
		if grantPort != 0 {
			ports = []int{int(grantPort)}
		}
		rules, err := hostmatch.CompileRulesAllowRequireTLS([]hostmatch.RuleConfig{{Host: ruleHost, Methods: []string{"GET", "POST"}, Paths: []string{rulePath}, Ports: ports, RequireTLS: !plain}}, "fuzz")
		if err != nil {
			return
		}
		u, err := url.ParseRequestURI(target)
		if err != nil || method == "" {
			return
		}
		req := &http.Request{Method: method, URL: u, Host: hostHeader, Header: http.Header{}}
		if req.Host == "" {
			req.Host = u.Host
		}
		scheme := "http"
		if tls {
			req.TLS = &tlsState
			scheme = "https"
		}
		hostOnly := hostmatch.StripPort(req.Host)
		if u.Opaque != "" || !hostmatch.IsCanonicalHost(hostOnly) || containsDotSegments(u.Path) {
			return
		}
		if !hostmatch.MatchAnyRule(rules, req) {
			return
		}
		if strings.ToLower(hostOnly) != ruleHost {
			t.Fatalf("rule host %q matched Host %q (%q)", ruleHost, req.Host, hostOnly)
		}
		up, err := url.Parse((&url.URL{Scheme: scheme, Host: req.Host, Path: "/"}).String())
		if err != nil {
			t.Fatalf("rule matched Host %q, which the proxy can't send upstream", req.Host)
		}
		dial := up.Port()
		if dial == "" {
			dial = map[string]string{"https": "443", "http": "80"}[scheme]
		}
		n, err := strconv.Atoi(dial)
		if err != nil || strings.Trim(dial, "0123456789") != "" || !slices.Contains(ports, n) {
			t.Fatalf("rule ports %v matched Host %q (tls %v), which dials port %q", ports, req.Host, tls, dial)
		}
		if !plain && scheme != "https" {
			t.Fatalf("TLS-only rule matched a request the proxy sends upstream as %s://%s", scheme, req.Host)
		}
		if method != "GET" && method != "POST" {
			t.Fatalf("method %q matched GET, POST", method)
		}
		for _, keepSlash := range []bool{false, true} {
			var segs []string
			for _, raw := range strings.Split(u.EscapedPath(), "/") {
				seg, err := url.PathUnescape(raw)
				if err != nil {
					seg = raw
				}
				if keepSlash {
					seg = strings.ReplaceAll(seg, "/", "%2F")
				}
				segs = append(segs, seg)
			}
			p := "/" + strings.ReplaceAll(strings.Join(segs, "/"), "\\", "/")
			segs = strings.Split(p, "/")
			for i, s := range segs {
				segs[i], _, _ = strings.Cut(s, ";")
			}
			resolved := path.Clean(strings.Join(segs, "/"))
			if !globSegments(rulePath, resolved) {
				t.Fatalf("rule %q matched %q, which resolves to %q", rulePath, u.EscapedPath(), resolved)
			}
		}
	})
}

func globSegments(pattern, resolved string) bool {
	base, subtree := strings.CutSuffix(pattern, "/*")
	segs := func(p string) []string {
		if p = path.Clean("/" + p); p == "/" {
			return nil
		}
		return strings.Split(p[1:], "/")
	}
	want, got := segs(base), segs(resolved)
	if subtree && len(got) > len(want) {
		got = got[:len(want)]
	}
	if len(got) != len(want) {
		return false
	}
	for i := range want {
		if ok, _ := path.Match(want[i], got[i]); !ok {
			return false
		}
	}
	return true
}
