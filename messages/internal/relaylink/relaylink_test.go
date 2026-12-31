package relaylink

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/internal/agentgate"
	"cobranch.app/kfirs/maxwell/messages/internal/relayapi"
	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
)

const code = "the code"

// agentID is of the one agent that is signed in.
var agentID = uuid.New()

// fakeRelay is a relay with one account, which checks each request's signature as the relay does.
type fakeRelay struct {
	*testing.T
	*httptest.Server
	mac tunnelauth.Mac
	// calls are what agents ask, and answers what the Mac answered. Both are unbuffered.
	calls   chan relayapi.AgentRequest
	answers chan relayapi.Answer
	// pullCount is how many pulls the relay holds.
	pullCount atomic.Int32

	lock        sync.Mutex
	challenge   string
	publicKey   ed25519.PublicKey
	clockOffset time.Duration
	// failure answers in place of the relay, until it is nil.
	failure      http.HandlerFunc
	requestCount int
	// failingAnswerCount is how many of the Mac's next answers fail.
	failingAnswerCount int
}

func startRelay(t *testing.T) *fakeRelay {
	r := &fakeRelay{
		T: t, mac: tunnelauth.Mac{AccountID: uuid.New(), ID: uuid.New()}, calls: make(chan relayapi.AgentRequest),
		answers: make(chan relayapi.Answer),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/macs", r.join)
	mux.HandleFunc("GET /v1/macs/{macID}", r.signed(func(w http.ResponseWriter, _ *http.Request, _ []byte) {
		writeJSON(w, http.StatusOK, relayapi.Mac{Id: r.mac.ID, AccountID: r.mac.AccountID})
	}))
	mux.HandleFunc("DELETE /v1/macs/{macID}", r.signed(func(w http.ResponseWriter, request *http.Request, _ []byte) {
		if request.PathValue("macID") != r.mac.ID.String() || request.Header.Get("If-Match") != "*" {
			t.Errorf("got %s with If-Match %q", request.URL, request.Header.Get("If-Match"))
		}
		r.lock.Lock()
		r.publicKey = nil
		r.lock.Unlock()
		w.WriteHeader(http.StatusNoContent)
	}))
	mux.HandleFunc("GET /v1/agents", r.signed(func(w http.ResponseWriter, _ *http.Request, _ []byte) {
		writeJSON(w, http.StatusOK, []relayapi.Agent{{Id: agentID, Name: "Claude", ClientID: "https://claude.example/client", ETag: `"3"`}})
	}))
	mux.HandleFunc("DELETE /v1/agents/{agentID}", r.signed(func(w http.ResponseWriter, request *http.Request, _ []byte) {
		if request.PathValue("agentID") != agentID.String() {
			writeJSON(w, http.StatusNotFound, relayapi.Problem{Title: "The account has no such thing", Status: http.StatusNotFound})
			return
		}
		if request.Header.Get("If-Match") != `"3"` {
			writeJSON(w, http.StatusPreconditionFailed, relayapi.Problem{Title: "It changed", Status: http.StatusPreconditionFailed})
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	mux.HandleFunc("POST /v1/tunnel/next", r.signed(r.next))
	mux.HandleFunc("POST /v1/tunnel/answers/{requestID}", r.signed(func(w http.ResponseWriter, _ *http.Request, body []byte) {
		var answer relayapi.Answer
		if err := json.Unmarshal(body, &answer); err != nil {
			t.Error(err)
		}
		r.lock.Lock()
		r.failingAnswerCount--
		isFailing := r.failingAnswerCount >= 0
		r.lock.Unlock()
		if isFailing {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		r.answers <- answer
		w.WriteHeader(http.StatusNoContent)
	}))
	r.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		r.lock.Lock()
		r.requestCount++
		failure := r.failure
		w.Header().Set("Date", time.Now().Add(r.clockOffset).UTC().Format(http.TimeFormat))
		r.lock.Unlock()
		if failure != nil {
			failure(w, request)
			return
		}
		mux.ServeHTTP(w, request)
	}))
	t.Cleanup(r.Server.Close)
	return r
}

func (r *fakeRelay) set(change func()) {
	r.lock.Lock()
	defer r.lock.Unlock()
	change()
}

func (r *fakeRelay) join(w http.ResponseWriter, request *http.Request) {
	var joining relayapi.JoiningMac
	if err := json.NewDecoder(request.Body).Decode(&joining); err != nil {
		r.Error(err)
	}
	challenge := sha256.Sum256([]byte(joining.CodeVerifier))
	r.lock.Lock()
	defer r.lock.Unlock()
	if joining.Code != code || base64.RawURLEncoding.EncodeToString(challenge[:]) != r.challenge || joining.Name != "Dana's Mac" {
		writeJSON(w, http.StatusBadRequest, relayapi.Problem{Title: "The sign-in's code can't be used", Status: http.StatusBadRequest})
		return
	}
	r.publicKey = joining.PublicKey
	writeJSON(w, http.StatusCreated, relayapi.JoinedMac{
		Mac: relayapi.Mac{Id: r.mac.ID, AccountID: r.mac.AccountID, Name: joining.Name}, Email: "dana@example.com",
	})
}

func (r *fakeRelay) signed(handle func(w http.ResponseWriter, request *http.Request, body []byte)) http.HandlerFunc {
	return func(w http.ResponseWriter, request *http.Request) {
		body, err := io.ReadAll(request.Body)
		if err != nil {
			r.Error(err)
		}
		r.lock.Lock()
		publicKey, now := r.publicKey, time.Now().Add(r.clockOffset)
		r.lock.Unlock()
		err = tunnelauth.ErrInvalid
		if publicKey != nil {
			err = tunnelauth.Verify(strings.TrimPrefix(request.Header.Get("Authorization"), "Bearer "), publicKey, r.mac, r.URL, now,
				tunnelauth.Request{Method: request.Method, Path: request.URL.Path, Body: body})
		}
		if err != nil {
			writeJSON(w, http.StatusUnauthorized, relayapi.Problem{Title: err.Error(), Status: http.StatusUnauthorized})
			return
		}
		handle(w, request, body)
	}
}

func (r *fakeRelay) next(w http.ResponseWriter, request *http.Request, _ []byte) {
	r.pullCount.Add(1)
	defer r.pullCount.Add(-1)
	select {
	case call := <-r.calls:
		writeJSON(w, http.StatusOK, call)
	case <-request.Context().Done():
	}
}

func (r *fakeRelay) awaitPullCount(want int32) {
	r.Helper()
	for deadline := time.Now().Add(5 * time.Second); r.pullCount.Load() != want; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			r.Fatalf("the relay holds %d pulls, not %d", r.pullCount.Load(), want)
		}
	}
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	if status >= http.StatusBadRequest {
		w.Header().Set("Content-Type", "application/problem+json")
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body) // the Mac is gone
}

type gateFunc func(ctx context.Context, call agentgate.Call) agentgate.Answer

func (f gateFunc) Answer(ctx context.Context, call agentgate.Call) agentgate.Answer {
	return f(ctx, call)
}

// echo answers with the call itself.
var echo = gateFunc(func(_ context.Context, call agentgate.Call) agentgate.Answer {
	return agentgate.Answer{Text: call.AgentName + " " + string(call.Tool) + " " + string(call.Arguments)}
})

// testMac is a link that runs, with what it told the app.
type testMac struct {
	*testing.T
	*Link
	relay    *fakeRelay
	statuses chan Status
	sessions chan []byte
}

func startMac(relay *fakeRelay) *testMac {
	m := &testMac{T: relay.T, relay: relay, statuses: make(chan Status, 100), sessions: make(chan []byte, 100)}
	m.Link = New(relay.URL, echo,
		func(_ context.Context, session []byte) { m.sessions <- session },
		func(_ context.Context, status Status) { m.statuses <- status })
	m.minRetryInterval, m.maxRetryInterval = 10*time.Millisecond, 20*time.Millisecond
	var runs sync.WaitGroup
	ctx, cancel := context.WithCancel(relay.Context())
	runs.Go(func() { m.Link.Run(ctx) })
	relay.Cleanup(func() {
		cancel()
		runs.Wait()
	})
	m.awaitState(StateNotJoined)
	return m
}

// awaitState waits until the link says that it is in a state.
func (m *testMac) awaitState(state State) Status {
	m.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case status := <-m.statuses:
			if status.State == state {
				return status
			}
		case <-timeout:
			m.Fatalf("the link never was %s", state)
		}
	}
}

// signIn starts joining, and answers where the browser goes back to after the owner's yes.
func (m *testMac) signIn() string {
	m.Helper()
	address, err := url.Parse(m.StartJoining("Dana's Mac"))
	if err != nil {
		m.Fatal(err)
	}
	query := address.Query()
	if address.Path != "/oauth/authorize" || query.Get("client_id") != "maxwell-mac" || query.Get("code_challenge_method") != "S256" {
		m.Fatalf("the browser goes to %s", address)
	}
	m.relay.set(func() { m.relay.challenge = query.Get("code_challenge") })
	return query.Get("redirect_uri") + "?" + url.Values{"code": {code}, "state": {query.Get("state")}}.Encode()
}

// join joins the account, and answers the session that the app keeps.
func (m *testMac) join() []byte {
	m.Helper()
	if err := m.FinishJoining(m.Context(), m.signIn()); err != nil {
		m.Fatal(err)
	}
	m.awaitState(StateConnected)
	return <-m.sessions
}

// call has an agent ask something, and checks the Mac's answer.
func (m *testMac) call() {
	m.Helper()
	request := relayapi.AgentRequest{
		Id: uuid.New(), AgentID: uuid.New(), AgentName: "Claude", Tool: "list_contacts", Arguments: json.RawMessage(`{"text":"Dana"}`),
	}
	timeout := time.After(5 * time.Second)
	select {
	case m.relay.calls <- request:
	case <-timeout:
		m.Fatal("the Mac didn't pull")
	}
	select {
	case answer := <-m.relay.answers:
		if want := `Claude list_contacts {"text":"Dana"}`; answer.Text != want || answer.IsError {
			m.Fatalf("got answer %+v, want %s", answer, want)
		}
	case <-timeout:
		m.Fatal("the Mac didn't answer")
	}
}

func TestMacJoinsAndAnswers(t *testing.T) {
	relay := startRelay(t)
	mac := startMac(relay)
	session := mac.join()
	mac.call()
	mac.call()
	// The helper starts again, as when the app does.
	restarted := startMac(relay)
	if err := restarted.Connect(session); err != nil {
		t.Fatal(err)
	}
	if status := restarted.awaitState(StateConnected); status.Email != "dana@example.com" || status.AgentURL != relay.URL+"/mcp" {
		t.Errorf("got status %+v", status)
	}
}

func TestBrowserComesBackWithoutTheOwnersYes(t *testing.T) {
	mac := startMac(startRelay(t))
	if err := mac.FinishJoining(t.Context(), "app.maxwell.mac:/connected?code=x&state="); !errors.Is(err, errSignInOver) {
		t.Errorf("a sign-in that nobody started got %v", err)
	}
	callback := mac.signIn()
	if err := mac.FinishJoining(t.Context(), callback+"x"); !errors.Is(err, errSignInOver) {
		t.Errorf("another sign-in's state got %v", err)
	}
	if err := mac.FinishJoining(t.Context(), callback+"&error=access_denied"); !errors.Is(err, errSignInCancelled) {
		t.Errorf("the owner's no got %v", err)
	}
	if err := mac.FinishJoining(t.Context(), callback); !errors.Is(err, errSignInOver) {
		t.Errorf("a callback that came twice got %v", err)
	}
	if len(mac.sessions) != 0 {
		t.Error("the app was told to keep a session")
	}
}

func TestWrongClock(t *testing.T) {
	relay := startRelay(t)
	relay.clockOffset = -time.Hour
	mac := startMac(relay)
	mac.join()
	mac.call()
	relay.set(func() { relay.clockOffset = time.Hour })
	mac.call()
}

func TestReplacedMacForgetsTheAccount(t *testing.T) {
	relay := startRelay(t)
	mac := startMac(relay)
	mac.join()
	relay.set(func() { relay.publicKey = nil })
	relay.CloseClientConnections()
	if status := mac.awaitState(StateReplaced); status.Email != "" {
		t.Errorf("got status %+v", status)
	}
	if session := <-mac.sessions; session != nil {
		t.Errorf("the app was told to keep %s", session)
	}
	mac.join()
	mac.call()
}

func TestRelayThatFailsIsTriedAgain(t *testing.T) {
	for name, failure := range map[string]http.HandlerFunc{
		"restarting": func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) },
		"stopping": func(w http.ResponseWriter, request *http.Request) {
			if request.Method == http.MethodGet {
				writeJSON(w, http.StatusOK, relayapi.Mac{})
				return
			}
			w.WriteHeader(http.StatusNoContent)
		},
		"hidden behind a hotel's page": func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "<h1>Welcome</h1>") },
		"cut off":                      func(http.ResponseWriter, *http.Request) { panic(http.ErrAbortHandler) },
	} {
		t.Run(name, func(t *testing.T) {
			relay := startRelay(t)
			mac := startMac(relay)
			mac.join()
			relay.set(func() { relay.failure, relay.requestCount = failure, 0 })
			relay.CloseClientConnections()
			mac.awaitState(StateOffline)
			time.Sleep(100 * time.Millisecond)
			relay.set(func() {
				if relay.requestCount > 50 {
					t.Errorf("got %d requests in a tenth of a second", relay.requestCount)
				}
				relay.failure = nil
			})
			mac.awaitState(StateConnected)
			mac.call()
		})
	}
}

func TestAnswerIsPostedAgain(t *testing.T) {
	relay := startRelay(t)
	mac := startMac(relay)
	mac.join()
	relay.set(func() { relay.failingAnswerCount = 2 })
	mac.call()
}

func TestPauseEndsThePullAtOnce(t *testing.T) {
	relay := startRelay(t)
	mac := startMac(relay)
	mac.join()
	mac.call()
	relay.awaitPullCount(1)
	mac.SetPaused(true)
	mac.awaitState(StatePaused)
	relay.awaitPullCount(0)
	mac.SetPaused(false)
	mac.awaitState(StateConnected)
	mac.call()
}

func TestOwnerSignsAnAgentOut(t *testing.T) {
	mac := startMac(startRelay(t))
	mac.join()
	agents, err := mac.ListAgents(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if len(agents) != 1 || agents[0].ID != agentID.String() || agents[0].Name != "Claude" {
		t.Fatalf("got agents %+v", agents)
	}
	if err := mac.SignOutAgent(t.Context(), agents[0].ID, `"2"`); !errors.Is(err, errRefused) {
		t.Errorf("an agent that changed got %v", err)
	}
	if err := mac.SignOutAgent(t.Context(), agents[0].ID, agents[0].ETag); err != nil {
		t.Error(err)
	}
	if err := mac.SignOutAgent(t.Context(), uuid.NewString(), "*"); err != nil {
		t.Errorf("an agent that is signed out already got %v", err)
	}
}

func TestDisconnect(t *testing.T) {
	relay := startRelay(t)
	mac := startMac(relay)
	mac.join()
	if err := mac.Disconnect(t.Context()); err != nil {
		t.Fatal(err)
	}
	mac.awaitState(StateNotJoined)
	if session := <-mac.sessions; session != nil {
		t.Errorf("the app was told to keep %s", session)
	}
	if relay.publicKey != nil {
		t.Error("the relay still knows the Mac")
	}
	if err := mac.Disconnect(t.Context()); !errors.Is(err, ErrNotJoined) {
		t.Errorf("a second time got %v", err)
	}
	mac.join()
	relay.set(func() {
		relay.failure = func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) }
	})
	if err := mac.Disconnect(t.Context()); !errors.Is(err, errOffline) {
		t.Errorf("without the relay got %v", err)
	}
	mac.awaitState(StateNotJoined)
	if session := <-mac.sessions; !bytes.Equal(session, nil) {
		t.Errorf("the app was told to keep %s", session)
	}
}
