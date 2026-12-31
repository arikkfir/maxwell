package web_test

import (
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
	"cobranch.app/kfirs/maxwell/relay/api"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
)

func TestOnlyTheMacsOwnSignatureCounts(t *testing.T) {
	r := startRelay(t)
	mac := r.joinMac("dana", "Dana's Mac")
	const path = "/v1/agents"
	sign := func(m *testMac, relayURL string, at time.Time, signed tunnelauth.Request) string {
		token, err := tunnelauth.Sign(m.key, m.mac, relayURL, at, signed)
		if err != nil {
			t.Fatal(err)
		}
		return token
	}
	request := tunnelauth.Request{Method: http.MethodGet, Path: path}
	stranger := *mac
	stranger.key = r.joinMac("eli", "Eli's Mac").key
	for name, attempt := range map[string]struct {
		token  string
		status int
	}{
		"its own":            {sign(mac, r.url, time.Now(), request), http.StatusOK},
		"none":               {"", http.StatusUnauthorized},
		"another key's":      {sign(&stranger, r.url, time.Now(), request), http.StatusUnauthorized},
		"one for another":    {sign(mac, "https://other.example", time.Now(), request), http.StatusUnauthorized},
		"an old one":         {sign(mac, r.url, time.Now().Add(-5*time.Minute), request), http.StatusUnauthorized},
		"one of another way": {sign(mac, r.url, time.Now(), tunnelauth.Request{Method: http.MethodDelete, Path: path}), http.StatusUnauthorized},
		"one of a body":      {sign(mac, r.url, time.Now(), tunnelauth.Request{Method: http.MethodGet, Path: path, Body: []byte("a")}), http.StatusUnauthorized},
	} {
		response, content := mac.sendAs(t.Context(), attempt.token, http.MethodGet, path, nil, nil)
		if response.StatusCode != attempt.status {
			t.Errorf("%s got %d %s", name, response.StatusCode, content)
		}
	}
}

func TestSecondMacTakesThePlace(t *testing.T) {
	r := startRelay(t)
	first := r.joinMac("dana", "Old Mac")
	second := r.joinMac("dana", "New Mac")
	if response, _ := first.send(t.Context(), http.MethodGet, "/v1/agents", nil, nil); response.StatusCode != http.StatusUnauthorized {
		t.Errorf("the first Mac got %d", response.StatusCode)
	}
	path := "/v1/macs/" + second.mac.ID.String()
	response, content := second.send(t.Context(), http.MethodGet, path, nil, nil)
	var got api.Mac
	if err := json.Unmarshal(content, &got); err != nil || got.Name != "New Mac" || response.Header.Get("ETag") != second.eTag {
		t.Errorf("the second Mac read %s, %v", content, err)
	}
	if response, _ := second.send(t.Context(), http.MethodGet, path, nil, map[string]string{"If-None-Match": second.eTag}); response.StatusCode != http.StatusNotModified {
		t.Errorf("reading it unchanged got %d", response.StatusCode)
	}
	if response, _ := second.send(t.Context(), http.MethodGet, "/v1/macs/"+first.mac.ID.String(), nil, nil); response.StatusCode != http.StatusNotFound {
		t.Errorf("reading the first Mac got %d", response.StatusCode)
	}
}

func TestMacWhoseCodeComesTwiceStopsPulling(t *testing.T) {
	r := startRelay(t)
	mac := r.joinMac("dana", "Dana's Mac")
	time.AfterFunc(200*time.Millisecond, func() {
		if response, content := (&testMac{relay: r, client: mac.client}).send(t.Context(), http.MethodPost, "/v1/macs", mac.joining, nil); response.StatusCode != http.StatusBadRequest {
			t.Errorf("joining again got %d %s", response.StatusCode, content)
		}
	})
	startTime := time.Now()
	response, _ := mac.send(t.Context(), http.MethodPost, "/v1/tunnel/next", nil, nil)
	if duration := time.Since(startTime); response.StatusCode != http.StatusNoContent || duration > tunnel.PullTimeout/2 {
		t.Errorf("the pull got %d after %v", response.StatusCode, duration)
	}
	if response, _ := mac.send(t.Context(), http.MethodPost, "/v1/tunnel/next", nil, nil); response.StatusCode != http.StatusUnauthorized {
		t.Errorf("the next pull got %d", response.StatusCode)
	}
}

func TestOwnerSignsAnAgentOut(t *testing.T) {
	r := startRelay(t)
	mac, eli := r.joinMac("dana", "Dana's Mac"), r.joinMac("eli", "Eli's Mac")
	token := r.signInAgent("dana").Access
	list := func(m *testMac) (agents []api.Agent, eTag string) {
		response, content := m.send(t.Context(), http.MethodGet, "/v1/agents", nil, nil)
		if err := json.Unmarshal(content, &agents); err != nil {
			t.Fatalf("the agents: %d %s", response.StatusCode, content)
		}
		return agents, response.Header.Get("ETag")
	}
	agents, eTag := list(mac)
	if len(agents) != 1 || agents[0].ClientID != agentID || agents[0].ExpiryTime.Before(time.Now()) {
		t.Fatalf("the agents are %+v", agents)
	}
	for path, eTag := range map[string]string{"/v1/agents": eTag, "/v1/macs/" + mac.mac.ID.String(): mac.eTag} {
		response, _ := mac.send(t.Context(), http.MethodGet, path, nil, map[string]string{"If-None-Match": eTag})
		if response.StatusCode != http.StatusNotModified || response.Header.Get("ETag") != eTag {
			t.Errorf("reading %s unchanged got %d with ETag %s", path, response.StatusCode, response.Header.Get("ETag"))
		}
	}
	if theirs, _ := list(eli); len(theirs) != 0 {
		t.Errorf("another account sees %+v", theirs)
	}
	for _, attempt := range []struct {
		mac    *testMac
		header map[string]string
		status int
	}{
		{mac, nil, http.StatusPreconditionRequired},
		{mac, map[string]string{"If-Match": `"99"`}, http.StatusPreconditionFailed},
		{eli, map[string]string{"If-Match": agents[0].ETag}, http.StatusNotFound},
		{mac, map[string]string{"If-Match": agents[0].ETag}, http.StatusNoContent},
		{mac, map[string]string{"If-Match": agents[0].ETag}, http.StatusNotFound},
	} {
		response, content := attempt.mac.send(t.Context(), http.MethodDelete, "/v1/agents/"+agents[0].Id.String(), nil, attempt.header)
		if response.StatusCode != attempt.status {
			t.Errorf("signing out with %v got %d %s", attempt.header, response.StatusCode, content)
		}
	}
	if _, err := r.connect(token); err == nil {
		t.Error("the agent that was signed out still gets in")
	}
}

func TestDisconnectLeavesNothing(t *testing.T) {
	r := startRelay(t)
	mac := r.joinMac("dana", "Dana's Mac")
	token := r.signInAgent("dana").Access
	path := "/v1/macs/" + mac.mac.ID.String()
	if response, _ := mac.send(t.Context(), http.MethodDelete, path, nil, nil); response.StatusCode != http.StatusPreconditionRequired {
		t.Errorf("disconnecting without If-Match got %d", response.StatusCode)
	}
	if response, _ := mac.send(t.Context(), http.MethodDelete, path, nil, map[string]string{"If-Match": mac.eTag}); response.StatusCode != http.StatusNoContent {
		t.Errorf("disconnecting got %d", response.StatusCode)
	}
	if response, _ := mac.send(t.Context(), http.MethodGet, path, nil, nil); response.StatusCode != http.StatusUnauthorized {
		t.Errorf("the Mac that disconnected got %d", response.StatusCode)
	}
	if _, err := r.connect(token); err == nil {
		t.Error("an agent of the Mac that disconnected still gets in")
	}
}

func TestProblems(t *testing.T) {
	r := startRelay(t)
	mac := r.joinMac("dana", "Dana's Mac")
	for name, attempt := range map[string]struct {
		method, path, body string
		status             int
		problem            string
	}{
		"a code that is unknown": {http.MethodPost, "/v1/macs",
			`{"code":"a","codeVerifier":"b","publicKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","name":"Mac"}`, http.StatusBadRequest, "invalid-code"},
		"a key that is too short":      {http.MethodPost, "/v1/macs", `{"code":"a","codeVerifier":"b","publicKey":"AAAA","name":"Mac"}`, http.StatusBadRequest, "invalid-mac"},
		"a body that isn't JSON":       {http.MethodPost, "/v1/macs", `{`, http.StatusBadRequest, "bad-request"},
		"an ID that isn't one":         {http.MethodGet, "/v1/macs/1", "", http.StatusBadRequest, "bad-request"},
		"an answer that nobody awaits": {http.MethodPost, "/v1/tunnel/answers/" + mac.mac.ID.String(), `{"text":"a","isError":false}`, http.StatusNotFound, "not-awaited"},
	} {
		response, content := mac.send(t.Context(), attempt.method, attempt.path, []byte(attempt.body), nil)
		var problem api.Problem
		if err := json.Unmarshal(content, &problem); err != nil || response.StatusCode != attempt.status ||
			problem.Type != "https://getmaxwell.app/problems/"+attempt.problem || problem.Status != attempt.status || problem.TraceID == nil ||
			response.Header.Get("Content-Type") != "application/problem+json" {
			t.Errorf("%s got %d %s", name, response.StatusCode, content)
		}
	}
}

func TestLongRequestsAreRefusedUnread(t *testing.T) {
	r := startRelay(t)
	mac := r.joinMac("dana", "Dana's Mac")
	answerPath := "/v1/tunnel/answers/" + mac.mac.ID.String()
	for name, attempt := range map[string]struct {
		token, path string
		byteCount   int
		status      int
	}{
		"joining":                 {"", "/v1/macs", 100_000, http.StatusRequestEntityTooLarge},
		"asking":                  {"a", "/v1/tunnel/next", 100_000, http.StatusRequestEntityTooLarge},
		"answering at length":     {"a", answerPath, 100_000, http.StatusUnauthorized},
		"answering without end":   {"a", answerPath, 5_000_000, http.StatusRequestEntityTooLarge},
		"answering without a key": {"", answerPath, 5_000_000, http.StatusUnauthorized},
	} {
		response, _ := mac.sendAs(t.Context(), attempt.token, http.MethodPost, attempt.path, make([]byte, attempt.byteCount), nil)
		if response.StatusCode != attempt.status {
			t.Errorf("%s got %d, want %d", name, response.StatusCode, attempt.status)
		}
	}
}
