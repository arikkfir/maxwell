package agentgate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

var errRefused = errors.New("refused")

// testPhone does what it is asked, but for the conversations that fail or that it holds up.
type testPhone struct {
	messaging.Phone
	service *messaging.Service
	store   *store.Store

	lock      sync.Mutex
	done      []string
	failingID string
	// startedNumbers are those that a conversation was asked for with.
	startedNumbers []string
	// heldUp keeps every change and send waiting until it is closed.
	heldUp chan struct{}
	// sendErr is what a send ends with, before the phone copies the message back.
	sendErr error
}

func (p *testPhone) did(ctx context.Context, id, what string) error {
	select {
	case <-p.heldUp:
	case <-ctx.Done():
		return ctx.Err()
	}
	p.lock.Lock()
	defer p.lock.Unlock()
	if id == p.failingID {
		return errRefused
	}
	p.done = append(p.done, what)
	return nil
}

func (p *testPhone) Done() []string {
	p.lock.Lock()
	defer p.lock.Unlock()
	return slices.Sorted(slices.Values(p.done))
}

func (p *testPhone) ChangeConversation(ctx context.Context, conversation store.Conversation, change messaging.Change) error {
	return p.did(ctx, conversation.ID, string(change)+" "+conversation.ID)
}

func (p *testPhone) DeleteMessage(ctx context.Context, messageID string) error {
	return p.did(ctx, messageID, "delete "+messageID)
}

func (p *testPhone) StartConversation(ctx context.Context, numbers []string) (store.Conversation, error) {
	p.lock.Lock()
	p.startedNumbers = append(p.startedNumbers, numbers...)
	p.lock.Unlock()
	conversation, err := p.store.GetConversation(ctx, map[string]string{"+972501111111": "1", "+972509999999": "hidden"}[numbers[0]])
	if errors.Is(err, store.ErrNotFound) {
		return conversation, errRefused
	}
	return conversation, err
}

func (p *testPhone) SendMessage(ctx context.Context, message messaging.OutgoingMessage) error {
	if err := p.did(ctx, message.ConversationID, "send "+message.Text); err != nil {
		return err
	}
	if p.sendErr != nil {
		return p.sendErr
	}
	return p.service.HandleMessage(ctx, store.Message{
		ID: "sent-" + message.Text, ConversationID: message.ConversationID, RequestID: message.RequestID, IsOutgoing: true,
		State: store.MessageStateSent, Text: message.Text, SentTime: store.Timestamp{Time: time.Now()},
	}, false)
}

func (p *testPhone) Explain(err error) string {
	if errors.Is(err, errRefused) {
		return "The Pixel refused."
	}
	return "Something went wrong."
}

type testGate struct {
	*testing.T
	*Service
	phone *testPhone
}

func openGate(t *testing.T) *testGate {
	t.Helper()
	messageStore, err := store.Open(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	heldUp := make(chan struct{})
	close(heldUp)
	phone := &testPhone{store: messageStore, heldUp: heldUp}
	notify := func(context.Context, messaging.Event) {}
	if phone.service, err = messaging.NewService(t.Context(), messageStore, phone, notify); err != nil {
		t.Fatal(err)
	}
	gate, err := NewService(t.Context(), messageStore, phone.service, notify)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	var runs sync.WaitGroup
	runs.Go(func() { phone.service.Run(ctx) })
	runs.Go(func() { gate.Run(ctx) })
	t.Cleanup(func() {
		cancel()
		runs.Wait()
		if err := messageStore.Close(); err != nil {
			t.Error(err)
		}
	})
	g := &testGate{t, gate, phone}
	g.save("1", "Dana", "+972501111111", store.FolderInbox)
	g.save("2", "Eli", "+972502222222", store.FolderInbox)
	g.save("3", "Noa", "+972503333333", store.FolderSpam)
	g.save("hidden", "Doctor", "+972509999999", store.FolderInbox)
	g.check(messageStore.SetHiddenFromAgents(t.Context(), []string{"hidden"}, true))
	return g
}

func (g *testGate) check(err error) {
	g.Helper()
	if err != nil {
		g.Fatal(err)
	}
}

func (g *testGate) save(id, name, number string, folder store.Folder) {
	g.Helper()
	g.check(g.store.SaveConversations(g.Context(), []store.Conversation{{
		ID: id, Name: name, Protocol: store.ProtocolRCS, Folder: folder,
		Participants: []store.Participant{{ID: "p" + id, Name: name, Number: number}, {ID: "me", IsSelf: true}},
	}}))
	g.receive(id, "m"+id, "hello from "+name)
}

func (g *testGate) receive(conversationID, id, text string) {
	g.Helper()
	_, err := g.store.SaveMessage(g.Context(), store.Message{
		ID: id, ConversationID: conversationID, SenderID: "p" + conversationID, State: store.MessageStateReceived, Text: text,
		SentTime: store.Timestamp{Time: time.Now()},
	})
	g.check(err)
}

// call answers what the agent reads, as the type it has.
func call[T any](g *testGate, tool agenttools.Name, arguments string) T {
	g.Helper()
	answer := g.Answer(g.Context(), Call{AgentID: "a1", AgentName: "Claude", Tool: tool, Arguments: json.RawMessage(arguments)})
	var body T
	if answer.IsError {
		g.Fatalf("%s %s answered the error %s", tool, arguments, answer.Text)
	}
	g.check(json.Unmarshal([]byte(answer.Text), &body))
	return body
}

type testBatch struct {
	BatchID    string          `json:"batchID"`
	IsComplete bool            `json:"isComplete"`
	Results    []batchItemBody `json:"results"`
	NextCursor string          `json:"nextCursor"`
}

func (b testBatch) outcomes() string {
	var outcomes []string
	for _, result := range b.Results {
		outcomes = append(outcomes, strings.TrimSpace(fmt.Sprintf("%s %s %s", result.ID, result.Outcome, result.Reason)))
	}
	return strings.Join(outcomes, "; ")
}

func (g *testGate) checkText(what, got, want string) {
	g.Helper()
	if got != want {
		g.Errorf("%s:\n got %s\nwant %s", what, got, want)
	}
}

func TestEachItemHasItsOwnResult(t *testing.T) {
	g := openGate(t)
	g.phone.failingID = "2"
	batch := call[testBatch](g, agenttools.UpdateConversations, `{"conversationIDs": ["1", "2", "hidden", "4", "1"], "folder": "archive"}`)
	g.checkText("results", batch.outcomes(), "1 done; 2 failed Could not archive it: The Pixel refused.; "+
		"hidden failed There is no such conversation.; 4 failed There is no such conversation.")
	if !batch.IsComplete || batch.BatchID != "" {
		t.Errorf("the batch is %+v", batch)
	}
	g.checkText("the phone's changes", strings.Join(g.phone.Done(), "; "), "archive 1")
	activities, err := g.ListActivity(t.Context(), 5)
	g.check(err)
	if len(activities) != 1 || activities[0].AgentName != "Claude" || activities[0].Details != "Dana, Eli and 2 more: archived" ||
		activities[0].Outcome != "1 done, 3 failed" || !activities[0].IsProblem {
		t.Errorf("the owner reads %+v", activities)
	}
}

func TestOnlyWhatDiffersIsChanged(t *testing.T) {
	g := openGate(t)
	call[testBatch](g, agenttools.UpdateConversations, `{"conversationIDs": ["1", "3"], "readState": "unread", "folder": "inbox", "isMuted": true}`)
	call[testBatch](g, agenttools.UpdateConversations, `{"conversationIDs": ["1", "3"], "readState": "unread", "folder": "inbox"}`)
	g.checkText("the phone's changes", strings.Join(g.phone.Done(), "; "), "markUnread 1; markUnread 3; restore 3")
	if muted, err := g.store.GetConversation(t.Context(), "3"); err != nil || !muted.IsMuted {
		t.Errorf("conversation 3 is %+v, %v", muted, err)
	}
}

func TestAgentReportsAndDeletes(t *testing.T) {
	g := openGate(t)
	g.checkText("reports", call[testBatch](g, agenttools.ReportSpam, `{"conversationIDs": ["1", "3"]}`).outcomes(), "1 done; 3 done")
	g.checkText("deleted messages", call[testBatch](g, agenttools.DeleteMessages, `{"messageIDs": ["m2", "mhidden"]}`).outcomes(),
		"m2 done; mhidden failed There is no such message.")
	g.checkText("deleted conversations", call[testBatch](g, agenttools.DeleteConversations, `{"conversationIDs": ["2", "hidden"]}`).outcomes(),
		"2 done; hidden failed There is no such conversation.")
	g.checkText("the phone's changes", strings.Join(g.phone.Done(), "; "), "delete 2; delete m2; reportSpam 1")
}

func TestLongBatchGoesOnWithoutItsCall(t *testing.T) {
	g := openGate(t)
	g.phone.heldUp, g.maxCallDuration = make(chan struct{}), 50*time.Millisecond
	batch := call[testBatch](g, agenttools.ReportSpam, `{"conversationIDs": ["1", "2"]}`)
	if batch.IsComplete || batch.BatchID == "" {
		t.Fatalf("the call answered %+v", batch)
	}
	close(g.phone.heldUp)
	arguments := `{"batchID": "` + batch.BatchID + `"}`
	eventually(t, func() bool { return call[testBatch](g, agenttools.GetBatch, arguments).IsComplete })
	g.checkText("results", call[testBatch](g, agenttools.GetBatch, arguments).outcomes(), "1 done; 2 done")
	eventually(t, func() bool {
		activities, err := g.ListActivity(t.Context(), 5)
		return err == nil && len(activities) == 1 && activities[0].Outcome == "2 done"
	})
}

func TestQuitCutsABatchShort(t *testing.T) {
	g := openGate(t)
	g.phone.heldUp, g.maxCallDuration = make(chan struct{}), 50*time.Millisecond
	ctx, cancel := context.WithCancel(t.Context())
	other, err := NewService(t.Context(), g.store, g.phone.service, func(context.Context, messaging.Event) {})
	g.check(err)
	other.maxCallDuration = g.maxCallDuration
	var runs sync.WaitGroup
	runs.Go(func() { other.Run(ctx) })
	batch := call[testBatch](&testGate{t, other, g.phone}, agenttools.ReportSpam, `{"conversationIDs": ["1", "2"]}`)
	cancel()
	runs.Wait()
	next, err := NewService(t.Context(), g.store, g.phone.service, func(context.Context, messaging.Event) {})
	g.check(err)
	batch = call[testBatch](&testGate{t, next, g.phone}, agenttools.GetBatch, `{"batchID": "`+batch.BatchID+`"}`)
	g.checkText("results", batch.outcomes(), "1 unknown; 2 unknown")
}

func outgoing(requestID uuid.UUID, rest string) string {
	return `{"messages": [{"requestID": "` + requestID.String() + `", ` + rest + `}]}`
}

func TestAgentSends(t *testing.T) {
	g := openGate(t)
	for rest, want := range map[string]string{
		`"conversationID": "2", "text": "to Eli"`:                                       "done",
		`"numbers": ["+972501111111"], "text": "to a number"`:                           "done",
		`"conversationID": "2", "text": "an answer", "replyToID": "m2"`:                 "done",
		`"conversationID": "2", "text": "an answer", "replyToID": "m1"`:                 "failed The message that replyToID names isn't in this conversation.",
		`"numbers": ["+972509999999"], "text": "to the one the owner hid"`:              "failed The owner keeps this number from agents.",
		`"conversationID": "hidden", "text": "to the one the owner hid"`:                "failed There is no such conversation.",
		`"numbers": ["1"], "text": "to nobody"`:                                         "failed The Pixel refused.",
		`"conversationID": "2", "text": " "`:                                            "failed The text is empty.",
		`"text": "to nobody"`:                                                           "failed Give either a conversationID or numbers.",
		`"conversationID": "2", "numbers": ["+972501111111"], "text": "to two at once"`: "failed Give either a conversationID or numbers.",
	} {
		id := uuid.New()
		batch := call[testBatch](g, agenttools.SendMessages, outgoing(id, rest))
		g.checkText(rest, batch.outcomes(), id.String()+" "+want)
	}
	g.check(g.store.RemoveConversations(t.Context(), []string{"hidden"}))
	id := uuid.New()
	batch := call[testBatch](g, agenttools.SendMessages, outgoing(id, `"numbers": ["+972 50-999-9999"], "text": "after its conversation is gone"`))
	g.checkText("a number of the past", batch.outcomes(), id.String()+" failed The owner keeps this number from agents.")
	g.checkText("sent", strings.Join(g.phone.Done(), "; "), "send an answer; send to Eli; send to a number")
	g.phone.lock.Lock()
	defer g.phone.lock.Unlock()
	g.checkText("numbers that the phone was asked for", strings.Join(slices.Sorted(slices.Values(g.phone.startedNumbers)), "; "), "+972501111111; 1")
}

func TestStoreKeepsLittleOfMadeUpIDs(t *testing.T) {
	g := openGate(t)
	batch := call[testBatch](g, agenttools.UpdateConversations, `{"conversationIDs": ["`+strings.Repeat("1", 1000)+`"], "folder": "archive"}`)
	g.checkText("results", batch.outcomes(), strings.Repeat("1", maxItemIDRuneCount)+"… failed There is no such conversation.")
}

func TestMessagesGoOutInTheirOrder(t *testing.T) {
	g := openGate(t)
	var messages []string
	for i := range 20 {
		messages = append(messages, fmt.Sprintf(`{"requestID": "%s", "conversationID": "%d", "text": "%02d"}`, uuid.New(), 1+i%2, i))
	}
	batch := call[testBatch](g, agenttools.SendMessages, `{"messages": [`+strings.Join(messages, ",")+`]}`)
	if !batch.IsComplete || strings.Count(batch.outcomes(), " done") != 20 {
		t.Errorf("results: %s", batch.outcomes())
	}
	g.phone.lock.Lock()
	defer g.phone.lock.Unlock()
	if !slices.IsSorted(g.phone.done) || len(g.phone.done) != 20 {
		t.Errorf("sent %v", g.phone.done)
	}
}

func TestRepeatedRequestSendsOnce(t *testing.T) {
	g := openGate(t)
	id := uuid.New()
	first := `"conversationID": "1", "text": "once"`
	for range 2 {
		batch := call[testBatch](g, agenttools.SendMessages, outgoing(id, first))
		g.checkText("results", batch.outcomes(), id.String()+" done")
		if batch.Results[0].ConversationID != "1" {
			t.Errorf("sent to %q", batch.Results[0].ConversationID)
		}
	}
	other := call[testBatch](g, agenttools.SendMessages, outgoing(id, `"conversationID": "1", "text": "twice"`))
	g.checkText("another text", other.outcomes(), id.String()+" failed "+string(errRepeatedRequestID))
	g.checkText("sent", strings.Join(g.phone.Done(), "; "), "send once")
	answer := g.Answer(t.Context(), Call{Tool: agenttools.SendMessages, Arguments: json.RawMessage(
		`{"messages": [{"requestID": "` + id.String() + `", "text": "a"}, {"requestID": "` + id.String() + `", "text": "b"}]}`)})
	if !answer.IsError {
		t.Errorf("one ID for two messages got %s", answer.Text)
	}
}

func TestAgentIsToldHowASendEnded(t *testing.T) {
	g := openGate(t)
	for sendErr, want := range map[error]string{errRefused: "failed The Pixel refused.", messaging.ErrOutcomeUnknown: "unknown Something went wrong."} {
		g.phone.sendErr = sendErr
		id := uuid.New()
		for range 2 {
			batch := call[testBatch](g, agenttools.SendMessages, outgoing(id, `"conversationID": "1", "text": "hello"`))
			g.checkText("results", batch.outcomes(), id.String()+" "+want)
		}
	}
	g.checkText("sent", strings.Join(g.phone.Done(), "; "), "send hello; send hello")
}

func TestRefusedCalls(t *testing.T) {
	g := openGate(t)
	batchID := uuid.New()
	g.check(g.store.AddAgentBatch(t.Context(), batchID.String(), []string{"1"}))
	batchFrom := func(position int) string {
		return `{"batchID": "` + batchID.String() + `", "cursor": "` + encodeCursor(position) + `"}`
	}
	readFrom := func(place readCursor) string {
		return `{"conversationIDs": ["1"], "messagesPerConversation": 5, "cursor": "` + encodeCursor(place) + `"}`
	}
	for name, test := range map[string]struct {
		tool            agenttools.Name
		arguments, want string
	}{
		"a tool of a later Maxwell": {"mute_everyone", `{}`, "update Maxwell"},
		"arguments of another tool": {agenttools.ListContacts, `{"batchID": "1"}`, "don't match its schema"},
		"nothing to change":         {agenttools.UpdateConversations, `{"conversationIDs": ["1"]}`, "Say what to change"},
		"IDs and a filter":          {agenttools.ReadConversations, `{"conversationIDs": ["1"], "filter": {}}`, "either conversationIDs or a filter"},
		"another tool's cursor":     {agenttools.ListConversations, `{"cursor": "abc"}`, "nextCursor"},
		"a place before the first":  {agenttools.ReadConversations, readFrom(readCursor{Position: -1}), "nextCursor"},
		"more read than asked for":  {agenttools.ReadConversations, readFrom(readCursor{ConversationID: "1", ReadCount: 6}), "nextCursor"},
		"less than none read":       {agenttools.ReadConversations, readFrom(readCursor{ConversationID: "1", ReadCount: -1}), "nextCursor"},
		"past a batch's end":        {agenttools.GetBatch, batchFrom(2), "nextCursor"},
		"before a batch's start":    {agenttools.GetBatch, batchFrom(-1), "nextCursor"},
		"an unknown batch":          {agenttools.GetBatch, `{"batchID": "` + uuid.New().String() + `"}`, "no such batch"},
		"kinds before contacts":     {agenttools.ListConversations, `{"filter": {"senderKinds": ["contact"]}}`, "still copying"},
	} {
		answer := g.Answer(t.Context(), Call{Tool: test.tool, Arguments: json.RawMessage(test.arguments)})
		if !answer.IsError || !strings.Contains(answer.Text, test.want) {
			t.Errorf("%s: got %+v", name, answer)
		}
	}
}

// eventually waits for a condition that stays true once it is.
func eventually(t *testing.T, isTrue func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if isTrue() {
			return
		}
	}
	t.Error("it never was so")
}
