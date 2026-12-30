package web_test

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/relay/api"
)

func TestAgentSeesEveryTool(t *testing.T) {
	r := startRelay(t)
	session, err := r.connect(r.signInAgent("dana").Access)
	if err != nil {
		t.Fatal(err)
	}
	listed, err := session.ListTools(t.Context(), nil)
	if err != nil || len(listed.Tools) != len(agenttools.Tools) {
		t.Fatalf("the agent sees %+v, %v", listed, err)
	}
	for _, tool := range listed.Tools {
		described, _ := agenttools.Find(agenttools.Name(tool.Name))
		if tool.Description != described.Description || tool.Annotations.ReadOnlyHint != described.IsReadOnly ||
			*tool.Annotations.DestructiveHint != described.IsDestructive || tool.InputSchema == nil {
			t.Errorf("the agent sees %+v", tool)
		}
	}
	if got := session.InitializeResult().Instructions; got != agenttools.Instructions {
		t.Errorf("the agent is told %q", got)
	}
}

func TestMacAnswersItsOwnersAgent(t *testing.T) {
	r := startRelay(t)
	dana, eli := r.joinMac("dana", "Dana's Mac"), r.joinMac("eli", "Eli's Mac")
	token := r.signInAgent("dana").Access
	got := make(chan called, 1)
	go func() { got <- r.call(t.Context(), token, "list_contacts", map[string]any{"nameContains": "Noa"}) }()
	request, isFound := dana.next(t.Context())
	if !isFound || request.Tool != "list_contacts" || request.AgentName != "Agent <b>One</b>" {
		t.Fatalf("the Mac took %+v, %t", request, isFound)
	}
	var arguments map[string]string
	if err := json.Unmarshal(request.Arguments, &arguments); err != nil || arguments["nameContains"] != "Noa" {
		t.Errorf("the Mac was asked %s, %v", request.Arguments, err)
	}
	if status := eli.answer(request.Id, api.Answer{Text: "Eli's"}); status != http.StatusNotFound {
		t.Errorf("another account's Mac answered, and got %d", status)
	}
	if status := dana.answer(request.Id, api.Answer{Text: strings.Repeat("a", 1_000_001)}); status != http.StatusRequestEntityTooLarge {
		t.Errorf("an answer that is too long got %d", status)
	}
	if status := dana.answer(request.Id, api.Answer{Text: "Noa Levi", IsError: true}); status != http.StatusNoContent {
		t.Errorf("the Mac's answer got %d", status)
	}
	if answer := <-got; answer != (called{"Noa Levi", true}) {
		t.Errorf("the agent got %+v", answer)
	}
}

func TestAgentIsToldWhyNoMacAnswers(t *testing.T) {
	r := startRelay(t)
	token := r.signInAgent("dana").Access
	mac := &testMac{}
	// Until a Mac pulls, the relay takes it for one that a restart cut off, and lets the call wait.
	if got := func() called {
		ended := make(chan called, 1)
		go func() { ended <- r.call(t.Context(), token, "list_contacts", nil) }()
		mac = r.joinMac("dana", "Dana's Mac")
		return <-ended
	}(); !got.isError || !strings.Contains(got.text, "offline") {
		t.Errorf("a call that waited while the Mac joined got %+v", got)
	}
	ctx, leave := context.WithCancel(t.Context())
	time.AfterFunc(200*time.Millisecond, leave)
	mac.next(ctx)
	eventually(t, "a Mac that left counts as offline", func() bool {
		got := r.call(t.Context(), token, "list_contacts", nil)
		return got.isError && strings.Contains(got.text, "offline") && strings.Contains(got.text, "Nothing was read, changed or sent")
	})
	if response, _ := mac.send(t.Context(), http.MethodDelete, "/v1/macs/"+mac.mac.ID.String(), nil, map[string]string{"If-Match": mac.eTag}); response.StatusCode != http.StatusNoContent {
		t.Fatalf("disconnecting got %d", response.StatusCode)
	}
	again := r.signInAgent("dana").Access
	if got := r.call(t.Context(), again, "list_contacts", nil); !got.isError || !strings.Contains(got.text, "No Mac answers for this account yet") {
		t.Errorf("a call with no Mac got %+v", got)
	}
}

func TestAgentThatLeavesFreesItsPlace(t *testing.T) {
	r := startRelay(t)
	mac, token := r.joinMac("dana", "Dana's Mac"), r.signInAgent("dana").Access
	ctx, leave := context.WithCancel(t.Context())
	ended := make(chan called, 1)
	go func() { ended <- r.call(ctx, token, "list_contacts", nil) }()
	request, isFound := mac.next(t.Context())
	if !isFound {
		t.Fatal("the Mac took nothing")
	}
	leave()
	<-ended
	eventually(t, "nobody waits for the answer", func() bool {
		return mac.answer(request.Id, api.Answer{Text: "late"}) == http.StatusNotFound
	})
}

func TestWebPagesCannotCall(t *testing.T) {
	r := startRelay(t)
	request, err := http.NewRequestWithContext(t.Context(), http.MethodPost, r.url+"/mcp", strings.NewReader("{}"))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Origin", "https://evil.example")
	request.Header.Set("Authorization", "Bearer "+r.signInAgent("dana").Access)
	response, err := r.server.Client().Do(request)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("a web page's call got %d", response.StatusCode)
	}
}

// eventually waits for a condition that stays true once it is.
func eventually(t *testing.T, what string, isTrue func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		if isTrue() {
			return
		}
	}
	t.Errorf("%s: it never was so", what)
}
