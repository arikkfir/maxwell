package web_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
	"github.com/google/uuid"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
	"cobranch.app/kfirs/maxwell/relay/api"
	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/database/databasetest"
	"cobranch.app/kfirs/maxwell/relay/internal/google"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
	"cobranch.app/kfirs/maxwell/relay/internal/web"
)

const (
	agentID       = "https://agent.example/oauth/client"
	agentRedirect = "https://agent.example/callback"
	localAgentID  = "https://local.example/client"
	macID         = "maxwell-mac"
	macRedirect   = "app.maxwell.mac:/connected"
)

func TestMain(m *testing.M) {
	if _, err := telemetry.Setup(context.Background(), telemetry.Config{Version: "test"}, os.Stdout); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}

// documents are the Client ID Metadata Documents that the tests' agents publish.
type documents map[string]string

func (d documents) Fetch(_ context.Context, clientID string) ([]byte, error) {
	document, isFound := d[clientID]
	if !isFound {
		return nil, errors.New("no such document")
	}
	return []byte(document), nil
}

// relay is a whole relay with a database of its own, and a Google that signs in whoever a test says.
type relay struct {
	*testing.T
	url    string
	server *httptest.Server
	google *fakeGoogle
}

func startRelay(t *testing.T) *relay {
	t.Helper()
	provider := startGoogle(t)
	server := httptest.NewUnstartedServer(nil)
	relayURL := "https://" + server.Listener.Addr().String()
	identity := google.New(provider.server.URL, fakeClientID, fakeClientSecret, relayURL+web.GoogleCallbackPath, http.DefaultClient)
	db := databasetest.Open(t)
	service, err := accounts.New(db, identity, documents{
		agentID:      `{"client_id":"` + agentID + `","client_name":"Agent <b>One</b>","redirect_uris":["` + agentRedirect + `"]}`,
		localAgentID: `{"client_id":"` + localAgentID + `","client_name":"Local","redirect_uris":["http://127.0.0.1/callback"]}`,
	}, relayURL, relayURL+web.MCPPath)
	if err != nil {
		t.Fatal(err)
	}
	server.Config.Handler = web.New(web.Config{URL: relayURL, Version: "test"}, service, tunnel.New(), db.Ping)
	server.StartTLS()
	t.Cleanup(server.Close)
	return &relay{T: t, url: relayURL, server: server, google: provider}
}

// browser is an owner's browser, signed in to Google as one person. It stops where a redirect leaves the relay and Google.
type browser struct {
	*relay
	client *http.Client
}

func (r *relay) browserOf(subject string) *browser {
	r.Helper()
	jar, err := cookiejar.New(nil)
	if err != nil {
		r.Fatal(err)
	}
	client := *r.server.Client()
	client.Jar = jar
	client.CheckRedirect = func(request *http.Request, _ []*http.Request) error {
		if !strings.HasPrefix(request.URL.String(), r.url) && !strings.HasPrefix(request.URL.String(), r.google.server.URL) {
			return http.ErrUseLastResponse
		}
		r.google.subject = subject
		return nil
	}
	return &browser{relay: r, client: &client}
}

// result is a page, or where the browser was sent.
type result struct {
	status   int
	body     string
	header   http.Header
	location *url.URL
}

func (b *browser) do(request *http.Request, err error) result {
	b.Helper()
	if err != nil {
		b.Fatal(err)
	}
	response, err := b.client.Do(request)
	if err != nil {
		b.Fatal(err)
	}
	defer func() { _ = response.Body.Close() }()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		b.Fatal(err)
	}
	location, _ := url.Parse(response.Header.Get("Location"))
	return result{status: response.StatusCode, body: string(body), header: response.Header, location: location}
}

func (b *browser) open(address string) result {
	b.Helper()
	return b.do(http.NewRequestWithContext(b.Context(), http.MethodGet, address, nil))
}

// signIn is an app's request, whose verifier the app keeps.
type signIn struct {
	clientID, redirectURI, verifier string
}

func newSignIn(clientID, redirectURI string) signIn {
	return signIn{clientID: clientID, redirectURI: redirectURI, verifier: rand.Text() + rand.Text()}
}

func (s signIn) query() url.Values {
	challenge := sha256.Sum256([]byte(s.verifier))
	return url.Values{
		"response_type": {"code"}, "client_id": {s.clientID}, "redirect_uri": {s.redirectURI}, "state": {"the app's state"},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(challenge[:])}, "code_challenge_method": {"S256"},
	}
}

// askConsent takes the browser through Google to the consent page.
func (b *browser) askConsent(s signIn) result {
	b.Helper()
	page := b.open(b.url + "/oauth/authorize?" + s.query().Encode())
	if page.status != http.StatusOK || !strings.Contains(page.body, "<form") {
		b.Fatalf("no consent page: %d %s", page.status, page.body)
	}
	return page
}

var signInInput = regexp.MustCompile(`name="sign_in" value="([^"]+)"`)

// answer presses a button of the consent page.
func (b *browser) answer(page result, answer string) result {
	b.Helper()
	return b.post(url.Values{"sign_in": {signInInput.FindStringSubmatch(page.body)[1]}, "answer": {answer}}, "same-origin")
}

func (b *browser) post(form url.Values, fetchSite string) result {
	b.Helper()
	request, err := http.NewRequestWithContext(b.Context(), http.MethodPost, b.url+"/oauth/consent", strings.NewReader(form.Encode()))
	if err == nil {
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Sec-Fetch-Site", fetchSite)
	}
	return b.do(request, err)
}

// allow signs an app in, and answers the code it gets.
func (b *browser) allow(s signIn) string {
	b.Helper()
	sent := b.answer(b.askConsent(s), "allow")
	query := sent.location.Query()
	if query.Get("code") == "" || query.Get("state") != "the app's state" || query.Get("iss") != b.url {
		b.Fatalf("the app was sent %d %s", sent.status, sent.location)
	}
	return query.Get("code")
}

// tokens is an answer of the token endpoint.
type tokens struct {
	Access  string `json:"access_token"`
	Refresh string `json:"refresh_token"`
	Error   string `json:"error"`
}

func (r *relay) postForm(path string, form url.Values) (int, tokens) {
	r.Helper()
	response, err := r.server.Client().PostForm(r.url+path, form)
	if err != nil {
		r.Fatal(err)
	}
	defer func() { _ = response.Body.Close() }()
	var answer tokens
	if err := json.NewDecoder(response.Body).Decode(&answer); err != nil && !errors.Is(err, io.EOF) {
		r.Fatal(err)
	}
	return response.StatusCode, answer
}

func (r *relay) trade(s signIn, code string) (int, tokens) {
	r.Helper()
	return r.postForm("/oauth/token", url.Values{
		"grant_type": {"authorization_code"}, "client_id": {s.clientID}, "redirect_uri": {s.redirectURI},
		"code": {code}, "code_verifier": {s.verifier}, "resource": {r.url + web.MCPPath},
	})
}

func (r *relay) refresh(clientID, token string) (int, tokens) {
	r.Helper()
	return r.postForm("/oauth/token", url.Values{"grant_type": {"refresh_token"}, "client_id": {clientID}, "refresh_token": {token}})
}

// signInAgent has an owner let the tests' agent in.
func (r *relay) signInAgent(subject string) tokens {
	r.Helper()
	s := newSignIn(agentID, agentRedirect)
	status, got := r.trade(s, r.browserOf(subject).allow(s))
	if status != http.StatusOK || got.Access == "" || got.Refresh == "" {
		r.Fatalf("the agent's tokens: %d %+v", status, got)
	}
	return got
}

type bearer struct {
	token string
	next  http.RoundTripper
}

func (b bearer) RoundTrip(request *http.Request) (*http.Response, error) {
	request = request.Clone(request.Context())
	request.Header.Set("Authorization", "Bearer "+b.token)
	return b.next.RoundTrip(request)
}

// connect opens an MCP session with an access token.
func (r *relay) connect(token string) (*mcp.ClientSession, error) {
	return mcp.NewClient(&mcp.Implementation{Name: "test", Version: "1"}, nil).Connect(r.Context(), &mcp.StreamableClientTransport{
		Endpoint: r.url + web.MCPPath, HTTPClient: &http.Client{Transport: bearer{token, r.server.Client().Transport}},
		DisableStandaloneSSE: true, MaxRetries: -1,
	}, nil)
}

// called is what an agent's call ended with.
type called struct {
	text    string
	isError bool
}

func (r *relay) call(ctx context.Context, token string, name string, arguments any) called {
	r.Helper()
	session, err := r.connect(token)
	if err != nil {
		r.Error(err)
		return called{}
	}
	defer func() { _ = session.Close() }()
	got, err := session.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: arguments})
	if err != nil {
		return called{text: err.Error(), isError: true}
	}
	return called{text: got.Content[0].(*mcp.TextContent).Text, isError: got.IsError}
}

// testMac is a Mac that joined, as Maxwell on it signs its requests.
type testMac struct {
	*relay
	key ed25519.PrivateKey
	// joining is the body that it joined with.
	joining []byte
	mac     tunnelauth.Mac
	eTag    string
	client  *http.Client
}

func (r *relay) joinMac(subject, name string) *testMac {
	r.Helper()
	publicKey, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		r.Fatal(err)
	}
	s := newSignIn(macID, macRedirect)
	body, err := json.Marshal(api.JoiningMac{Code: r.browserOf(subject).allow(s), CodeVerifier: s.verifier, PublicKey: publicKey, Name: name})
	if err != nil {
		r.Fatal(err)
	}
	m := &testMac{relay: r, key: key, joining: body, client: r.server.Client()}
	response, content := m.send(r.Context(), http.MethodPost, "/v1/macs", body, nil)
	var joined api.JoinedMac
	if err := json.Unmarshal(content, &joined); err != nil || response.StatusCode != http.StatusCreated {
		r.Fatalf("the Mac didn't join: %d %s", response.StatusCode, content)
	}
	if joined.Email != subject+"@example.com" || response.Header.Get("Location") != "/v1/macs/"+joined.Mac.Id.String() {
		r.Errorf("the Mac joined as %+v at %q", joined, response.Header.Get("Location"))
	}
	m.mac, m.eTag = tunnelauth.Mac{AccountID: joined.Mac.AccountID, ID: joined.Mac.Id}, response.Header.Get("ETag")
	return m
}

// send makes a signed request, with nothing signed for a Mac that is yet to join.
func (m *testMac) send(ctx context.Context, method, path string, body []byte, header map[string]string) (*http.Response, []byte) {
	m.Helper()
	token := ""
	if m.mac.ID != uuid.Nil {
		var err error
		if token, err = tunnelauth.Sign(m.key, m.mac, m.url, time.Now(), tunnelauth.Request{Method: method, Path: path, Body: body}); err != nil {
			m.Fatal(err)
		}
	}
	return m.sendAs(ctx, token, method, path, body, header)
}

func (m *testMac) sendAs(ctx context.Context, token, method, path string, body []byte, header map[string]string) (*http.Response, []byte) {
	m.Helper()
	request, err := http.NewRequestWithContext(ctx, method, m.url+path, bytes.NewReader(body))
	if err != nil {
		m.Fatal(err)
	}
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	for name, value := range header {
		request.Header.Set(name, value)
	}
	response, err := m.client.Do(request)
	if err != nil {
		if ctx.Err() == nil {
			m.Error(err)
		}
		return &http.Response{Header: http.Header{}}, nil
	}
	defer func() { _ = response.Body.Close() }()
	content, err := io.ReadAll(response.Body)
	if err != nil {
		m.Error(err)
	}
	return response, content
}

// next pulls a request.
func (m *testMac) next(ctx context.Context) (api.AgentRequest, bool) {
	m.Helper()
	response, content := m.send(ctx, http.MethodPost, "/v1/tunnel/next", nil, nil)
	if response.StatusCode != http.StatusOK {
		return api.AgentRequest{}, false
	}
	var request api.AgentRequest
	if err := json.Unmarshal(content, &request); err != nil {
		m.Error(err)
	}
	return request, true
}

func (m *testMac) answer(id uuid.UUID, answer api.Answer) int {
	m.Helper()
	body, err := json.Marshal(answer)
	if err != nil {
		m.Fatal(err)
	}
	response, _ := m.send(m.Context(), http.MethodPost, "/v1/tunnel/answers/"+id.String(), body, nil)
	return response.StatusCode
}

const (
	fakeClientID     = "relay-client"
	fakeClientSecret = "relay-secret"
)

// fakeGoogle is an OpenID provider that signs in its subject without a question, and checks what the relay sends it.
type fakeGoogle struct {
	*testing.T
	server  *httptest.Server
	key     ed25519.PrivateKey
	subject string
	// nonce goes in its ID tokens in place of the relay's, unless it is empty.
	nonce string
	// grants are the codes it gave, with what the relay asked for.
	grants map[string]url.Values
}

func startGoogle(t *testing.T) *fakeGoogle {
	t.Helper()
	publicKey, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	g := &fakeGoogle{T: t, key: key, grants: map[string]url.Values{}}
	mux := http.NewServeMux()
	g.server = httptest.NewServer(mux)
	t.Cleanup(g.server.Close)
	mux.HandleFunc("GET /.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"issuer": g.server.URL, "authorization_endpoint": g.server.URL + "/authorize", "token_endpoint": g.server.URL + "/token",
			"jwks_uri": g.server.URL + "/keys", "id_token_signing_alg_values_supported": []string{"EdDSA"},
		})
	})
	mux.HandleFunc("GET /keys", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: publicKey, KeyID: "1", Algorithm: "EdDSA", Use: "sig"}}})
	})
	mux.HandleFunc("GET /authorize", func(w http.ResponseWriter, r *http.Request) {
		asked, answer := r.URL.Query(), url.Values{"state": {r.URL.Query().Get("state")}}
		if g.subject == "nobody" {
			answer.Set("error", "access_denied")
		} else {
			code := rand.Text()
			asked.Set("subject", g.subject)
			g.grants[code] = asked
			answer.Set("code", code)
		}
		http.Redirect(w, r, asked.Get("redirect_uri")+"?"+answer.Encode(), http.StatusFound)
	})
	mux.HandleFunc("POST /token", g.token)
	return g
}

func (g *fakeGoogle) token(w http.ResponseWriter, r *http.Request) {
	grant := g.grants[r.PostFormValue("code")]
	challenge := sha256.Sum256([]byte(r.PostFormValue("code_verifier")))
	id, secret, _ := r.BasicAuth()
	if id == "" {
		id, secret = r.PostFormValue("client_id"), r.PostFormValue("client_secret")
	}
	if grant == nil || id != fakeClientID || secret != fakeClientSecret || grant.Get("client_id") != fakeClientID ||
		grant.Get("code_challenge") != base64.RawURLEncoding.EncodeToString(challenge[:]) {
		http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
		return
	}
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.EdDSA, Key: jose.JSONWebKey{Key: g.key, KeyID: "1"}}, nil)
	if err != nil {
		g.Error(err)
		return
	}
	nonce := grant.Get("nonce")
	if g.nonce != "" {
		nonce = g.nonce
	}
	idToken, err := jwt.Signed(signer).Claims(map[string]any{
		"iss": g.server.URL, "sub": grant.Get("subject"), "aud": fakeClientID, "nonce": nonce,
		"email": grant.Get("subject") + "@example.com", "iat": time.Now().Unix(), "exp": time.Now().Add(time.Hour).Unix(),
	}).Serialize()
	if err != nil {
		g.Error(err)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"access_token": "unused", "token_type": "Bearer", "id_token": idToken})
}
