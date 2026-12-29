package server

import (
	"encoding/json"
	"io"
	"strings"
	"testing"

	"cobranch.app/kfirs/maxwell/messages/internal/gmessages"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// line is an answer or an event as the app reads it.
type line struct {
	ID     int64           `json:"id"`
	Result json.RawMessage `json:"result"`
	Error  string          `json:"error"`
	Event  struct {
		Kind           string `json:"kind"`
		ConversationID string `json:"conversationID"`
		Session        string `json:"session"`
	} `json:"event"`
}

// serve sends requests, one a line, to a server whose store holds one conversation and whose phone isn't paired. It
// returns the lines the server wrote until it had answered them all, and once it saved a session.
func serve(t *testing.T, requests string) []line {
	t.Helper()
	messageStore, err := store.Open(t.Context(), t.TempDir())
	check(t, err)
	t.Cleanup(func() { check(t, messageStore.Close()) })
	check(t, messageStore.SaveConversations(t.Context(), []store.Conversation{
		{ID: "7", Name: "Dana", Protocol: store.ProtocolRCS, Folder: store.FolderInbox},
	}))
	requestReader, requestWriter := io.Pipe()
	lineReader, lineWriter := io.Pipe()
	s := New(lineWriter)
	phone := gmessages.NewPhone(s.SaveSession, s.NotifyConnection)
	service, err := messaging.NewService(t.Context(), messageStore, phone, s.NotifyEvent)
	check(t, err)
	served := make(chan error, 1)
	go func() {
		served <- s.Serve(t.Context(), service, phone, requestReader)
		s.SaveSession(t.Context(), []byte(`{"key":"value"}`))
		_ = lineWriter.Close() // It never fails.
	}()
	go func() { _, _ = io.WriteString(requestWriter, requests) }() // A failure leaves requests unanswered.
	var lines []line
	unansweredCount := strings.Count(requests, "\n") + 1
	decoder := json.NewDecoder(lineReader)
	for {
		var l line
		if err := decoder.Decode(&l); err == io.EOF {
			check(t, <-served)
			return lines
		} else {
			check(t, err)
		}
		lines = append(lines, l)
		if l.ID != 0 {
			if unansweredCount--; unansweredCount == 0 {
				check(t, requestWriter.Close())
			}
		}
	}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func answerTo(t *testing.T, lines []line, id int64) line {
	t.Helper()
	for _, l := range lines {
		if l.ID == id {
			return l
		}
	}
	t.Fatalf("request %d got no answer: %+v", id, lines)
	return line{}
}

func TestEachRequestGetsItsAnswer(t *testing.T) {
	lines := serve(t, `{"id":1,"kind":"listConversations","parameters":{"folder":"inbox","limit":10}}
		{"id":2,"kind":"listMessages","parameters":{"conversationID":"7","limit":10}}
		{"id":3,"kind":"dance"}
		{"id":4,"kind":"changeConversations","parameters":{"conversationIDs":["7"],"change":"archive"}}
		{"id":5,"kind":"listContacts","parameters":{"limit":"many"}}
		{"id":6,"kind":"getConversation","parameters":{"conversationID":"7"}}
		{"id":7,"kind":"getConversation","parameters":{"conversationID":"8"}}`)
	var listed struct {
		Conversations []struct {
			Name string `json:"name"`
			// The app reads times as numbers.
			LastMessage struct {
				Time int64 `json:"time"`
			} `json:"lastMessage"`
		} `json:"conversations"`
		TotalCount int `json:"totalCount"`
	}
	check(t, json.Unmarshal(answerTo(t, lines, 1).Result, &listed))
	if listed.TotalCount != 1 || len(listed.Conversations) != 1 || listed.Conversations[0].Name != "Dana" {
		t.Errorf("got conversations %+v", listed)
	}
	if got := string(answerTo(t, lines, 2).Result); got != `{"messages":[]}` {
		t.Errorf("got messages %s", got)
	}
	if got := answerTo(t, lines, 3); got.Error == "" {
		t.Errorf("an unknown request got %+v", got)
	}
	if got := string(answerTo(t, lines, 4).Result); !strings.Contains(got, "Maxwell isn't connected to the Pixel.") {
		t.Errorf("a change without a phone got %s", got)
	}
	if got := answerTo(t, lines, 5); got.Error == "" {
		t.Errorf("wrong parameters got %+v", got)
	}
	if got := string(answerTo(t, lines, 6).Result); !strings.Contains(got, `"name":"Dana"`) {
		t.Errorf("got conversation %s", got)
	}
	if got := string(answerTo(t, lines, 7).Result); got != "{}" {
		t.Errorf("a conversation that is gone got %s", got)
	}
}

func TestUnpairingWithoutAPhoneEmptiesTheStore(t *testing.T) {
	lines := serve(t, `{"id":1,"kind":"unpair"}`)
	if got := answerTo(t, lines, 1); got.Error != "" || string(got.Result) != "{}" {
		t.Errorf("got answer %+v", got)
	}
	if lines[0].Event.Kind != "storeEmptied" {
		t.Errorf("got lines %+v", lines)
	}
}

func TestEventsAreLinesOfTheirOwn(t *testing.T) {
	lines := serve(t, `{"id":1,"kind":"sendMessage","parameters":{"requestID":"00000000-0000-4000-8000-000000000001","conversationID":"7","text":"hi"}}
		{"id":2,"kind":"listMessages","parameters":{"conversationID":"7","limit":10}}`)
	if len(lines) != 5 || lines[0].Event.Kind != "messagesChanged" || lines[0].Event.ConversationID != "7" {
		t.Fatalf("got lines %+v", lines)
	}
	if got := string(answerTo(t, lines, 2).Result); !strings.Contains(got, `"state":"sending"`) {
		t.Errorf("got messages %s", got)
	}
	if last := lines[len(lines)-1].Event; last.Kind != "sessionChanged" || last.Session != `{"key":"value"}` {
		t.Errorf("got event %+v", last)
	}
}
