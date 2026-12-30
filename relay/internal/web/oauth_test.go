package web_test

import (
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

func TestSignInMetadata(t *testing.T) {
	r := startRelay(t)
	response, err := r.server.Client().Post(r.url+"/mcp", "application/json", strings.NewReader("{}"))
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	challenge := `resource_metadata="` + r.url + `/.well-known/oauth-protected-resource/mcp"`
	if got := response.Header.Get("WWW-Authenticate"); response.StatusCode != http.StatusUnauthorized || !strings.Contains(got, challenge) {
		t.Errorf("a call without a token got %d %q", response.StatusCode, got)
	}
	read := func(path string) (document map[string]any) {
		got := r.browserOf("dana").open(r.url + path)
		if err := json.Unmarshal([]byte(got.body), &document); err != nil {
			t.Fatalf("%s: %v in %q", path, err, got.body)
		}
		return document
	}
	resource := read("/.well-known/oauth-protected-resource/mcp")
	if servers, _ := resource["authorization_servers"].([]any); resource["resource"] != r.url+"/mcp" || len(servers) != 1 || servers[0] != r.url {
		t.Errorf("the resource says %v", resource)
	}
	server := read("/.well-known/oauth-authorization-server")
	if server["issuer"] != r.url || server["client_id_metadata_document_supported"] != true ||
		server["authorization_response_iss_parameter_supported"] != true {
		t.Errorf("the server says %v", server)
	}
}

func TestConsentPage(t *testing.T) {
	r := startRelay(t)
	page := r.browserOf("dana").askConsent(newSignIn(agentID, agentRedirect))
	for _, text := range []string{"dana@example.com", "Agent &lt;b&gt;One&lt;/b&gt;", "<b>agent.example</b>"} {
		if !strings.Contains(page.body, text) {
			t.Errorf("the page lacks %q: %s", text, page.body)
		}
	}
	policy := page.header.Get("Content-Security-Policy")
	if !strings.Contains(policy, "form-action 'self' https://agent.example") || !strings.Contains(policy, "frame-ancestors 'none'") {
		t.Errorf("the page's policy is %q", policy)
	}
	if strings.Contains(page.body, "nobody vouches") {
		t.Error("the page warns of a program on this computer, and there is none")
	}
	local := r.browserOf("dana").askConsent(newSignIn(localAgentID, "http://127.0.0.1:4321/callback"))
	if !strings.Contains(local.body, "nobody vouches") || !strings.Contains(local.header.Get("Content-Security-Policy"), "http://127.0.0.1:4321") {
		t.Errorf("the page of a program on this computer: %s", local.body)
	}
	r.joinMac("dana", "Dana's MacBook")
	mac := r.browserOf("dana").askConsent(newSignIn(macID, macRedirect))
	if !strings.Contains(mac.body, "takes the place of <b>Dana&#39;s MacBook</b>") ||
		!strings.Contains(mac.header.Get("Content-Security-Policy"), "form-action 'self' app.maxwell.mac:") {
		t.Errorf("the page of a second Mac: %s", mac.body)
	}
}

func TestRefusedSignIns(t *testing.T) {
	r := startRelay(t)
	s := newSignIn(agentID, agentRedirect)
	b := r.browserOf("dana")
	if sent := b.answer(b.askConsent(s), "deny"); sent.location.Query().Get("error") != "access_denied" {
		t.Errorf("a refusal sent the browser to %s", sent.location)
	}
	nobody := r.browserOf("nobody").open(r.url + "/oauth/authorize?" + s.query().Encode())
	if !strings.HasPrefix(nobody.location.String(), agentRedirect) || nobody.location.Query().Get("error") != "access_denied" {
		t.Errorf("giving up at Google sent the browser to %s", nobody.location)
	}
	with := func(name, value string) string {
		query := s.query()
		query.Set(name, value)
		return r.url + "/oauth/authorize?" + query.Encode()
	}
	for name, values := range map[string][2]string{
		"code_challenge_method": {"plain", "invalid_request"}, "resource": {"https://other.example", "invalid_target"},
		"response_type": {"token", "unsupported_response_type"},
	} {
		sent := b.open(with(name, values[0]))
		if got := sent.location.Query(); got.Get("error") != values[1] || got.Get("state") != "the app's state" {
			t.Errorf("%s %s sent the browser to %s", name, values[0], sent.location)
		}
	}
	for name, value := range map[string]string{"redirect_uri": "https://evil.example/callback", "client_id": "https://unknown.example/client"} {
		if page := b.open(with(name, value)); page.status != http.StatusBadRequest || page.header.Get("Location") != "" {
			t.Errorf("%s %s got %d to %q", name, value, page.status, page.header.Get("Location"))
		}
	}
}

func TestIDTokenOfAnotherSignIn(t *testing.T) {
	r := startRelay(t)
	r.google.nonce = "another sign-in's"
	page := r.browserOf("dana").open(r.url + "/oauth/authorize?" + newSignIn(agentID, agentRedirect).query().Encode())
	if page.status != http.StatusInternalServerError || !strings.Contains(page.body, "The sign-in stopped") {
		t.Errorf("it got %d: %s", page.status, page.body)
	}
}

func TestSignInStaysInItsBrowser(t *testing.T) {
	r := startRelay(t)
	b := r.browserOf("dana")
	page := b.askConsent(newSignIn(agentID, agentRedirect))
	form := url.Values{"sign_in": {signInInput.FindStringSubmatch(page.body)[1]}, "answer": {"allow"}}
	if got := r.browserOf("mallory").post(form, "same-origin"); got.status != http.StatusBadRequest {
		t.Errorf("another browser's answer got %d to %s", got.status, got.location)
	}
	if got := b.post(form, "cross-site"); got.status != http.StatusBadRequest {
		t.Errorf("another site's answer got %d to %s", got.status, got.location)
	}
	if got := b.post(form, "same-origin"); got.location.Query().Get("code") == "" {
		t.Errorf("the page's own answer got %d to %s", got.status, got.location)
	}
	if got := b.post(form, "same-origin"); got.status != http.StatusBadRequest {
		t.Errorf("a second answer got %d to %s", got.status, got.location)
	}
}

func TestCodeIsGoodOnce(t *testing.T) {
	r := startRelay(t)
	s := newSignIn(agentID, agentRedirect)
	code := r.browserOf("dana").allow(s)
	for name, wrong := range map[string]signIn{
		"another verifier": {s.clientID, s.redirectURI, "wrong"}, "another client": {localAgentID, s.redirectURI, s.verifier},
		"another redirect": {s.clientID, "https://agent.example/other", s.verifier}, "a Mac": {macID, "", s.verifier},
	} {
		if status, got := r.trade(wrong, code); status != http.StatusBadRequest || got.Error == "" {
			t.Errorf("%s got %d %+v", name, status, got)
		}
	}
	status, got := r.trade(s, code)
	if status != http.StatusOK {
		t.Fatalf("the code got %d %+v", status, got)
	}
	if _, err := r.connect(got.Access); err != nil {
		t.Error(err)
	}
	if _, second := r.trade(s, code); second.Error != "invalid_grant" {
		t.Errorf("the code's second trade got %+v", second)
	}
	if _, err := r.connect(got.Access); err == nil {
		t.Error("the agent whose code came twice is still signed in")
	}
}

func TestRefreshTokenIsGoodOnce(t *testing.T) {
	r := startRelay(t)
	first := r.signInAgent("dana")
	if _, got := r.refresh(localAgentID, first.Refresh); got.Error != "invalid_grant" {
		t.Errorf("another client's refresh got %+v", got)
	}
	if _, got := r.refresh(agentID, first.Access); got.Error != "invalid_grant" {
		t.Errorf("a refresh with an access token got %+v", got)
	}
	status, second := r.refresh(agentID, first.Refresh)
	if status != http.StatusOK || second.Refresh == first.Refresh {
		t.Fatalf("the refresh got %d %+v", status, second)
	}
	if _, err := r.connect(second.Access); err != nil {
		t.Error(err)
	}
	if _, got := r.refresh(agentID, first.Refresh); got.Error != "invalid_grant" {
		t.Errorf("the token's second refresh got %+v", got)
	}
	if _, err := r.connect(second.Access); err == nil {
		t.Error("the agent whose refresh token came twice is still signed in")
	}
}

func TestRevoke(t *testing.T) {
	r := startRelay(t)
	got := r.signInAgent("dana")
	for _, attempt := range []struct {
		clientID, token string
		isSignedOut     bool
	}{{localAgentID, got.Refresh, false}, {agentID, "unknown", false}, {agentID, got.Refresh, true}} {
		if status, _ := r.postForm("/oauth/revoke", url.Values{"client_id": {attempt.clientID}, "token": {attempt.token}}); status != http.StatusOK {
			t.Errorf("revoking %+v got %d", attempt, status)
		}
		if _, err := r.connect(got.Access); (err != nil) != attempt.isSignedOut {
			t.Errorf("after revoking %+v, a call got %v", attempt, err)
		}
	}
}
