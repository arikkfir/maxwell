package agentgate

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
)

type testConversations struct {
	Notice        string `json:"notice"`
	TotalCount    int    `json:"totalCount"`
	Conversations []struct {
		conversationBody
		Messages []messageBody `json:"messages"`
		Error    string        `json:"error"`
	} `json:"conversations"`
	NextCursor string `json:"nextCursor"`
}

// readAll reads every page of a call, and answers the messages by conversation.
func (g *testGate) readAll(arguments string) (messageIDs map[string][]string, pageCount int) {
	g.Helper()
	messageIDs = map[string][]string{}
	cursor := ""
	for {
		pageArguments := strings.TrimSuffix(arguments, "}") + `, "cursor": "` + cursor + `"}`
		answer := g.Answer(g.Context(), Call{Tool: agenttools.ReadConversations, Arguments: json.RawMessage(pageArguments)})
		if answer.IsError || len(answer.Text) > maxPageByteCount+1000 {
			g.Fatalf("a page of %d bytes: %.200s", len(answer.Text), answer.Text)
		}
		var body testConversations
		g.check(json.Unmarshal([]byte(answer.Text), &body))
		for _, conversation := range body.Conversations {
			for _, message := range conversation.Messages {
				messageIDs[conversation.ID] = append(messageIDs[conversation.ID], message.ID)
			}
		}
		pageCount++
		if cursor = body.NextCursor; cursor == "" {
			return messageIDs, pageCount
		}
	}
}

func TestLongConversationsAreReadInPages(t *testing.T) {
	g := openGate(t)
	want := map[string][]string{"1": {"m1"}, "2": {"m2"}}
	for i := range 120 {
		id, conversationID := fmt.Sprintf("long-%d", i), []string{"1", "2"}[i%2]
		g.receive(conversationID, id, strings.Repeat("ארוך ", 300))
		want[conversationID] = slices.Insert(want[conversationID], 0, id)
	}
	for _, arguments := range []string{
		`{"conversationIDs": ["1", "2"], "messagesPerConversation": 200}`, `{"filter": {}, "messagesPerConversation": 200}`,
	} {
		got, pageCount := g.readAll(arguments)
		for conversationID := range want {
			if !slices.Equal(got[conversationID], want[conversationID]) {
				t.Errorf("%s: read %d messages of conversation %s: %v", arguments, len(got[conversationID]), conversationID, got[conversationID])
			}
		}
		if len(got) != 2 || pageCount < 4 {
			t.Errorf("%s: read %d conversations in %d pages", arguments, len(got), pageCount)
		}
	}
	got, _ := g.readAll(`{"conversationIDs": ["1"], "messagesPerConversation": 50}`)
	if !slices.Equal(got["1"], want["1"][:50]) {
		t.Errorf("asked for 50, read %v", got["1"])
	}
}

func TestAgentReadsConversations(t *testing.T) {
	g := openGate(t)
	g.receive("1", "code", "Your code is 123456")
	body := call[testConversations](g, agenttools.ReadConversations, `{"conversationIDs": ["1", "hidden", "3"]}`)
	if len(body.Conversations) != 3 || body.Notice != untrustedNotice {
		t.Fatalf("read %+v", body)
	}
	dana := body.Conversations[0]
	if dana.Name != "Dana" || len(dana.People) != 1 || dana.People[0].Number != "+972501111111" || len(dana.Messages) != 2 ||
		dana.Messages[0].Text != "Your code is [code hidden]" || dana.Messages[1].From != "Dana" || dana.Messages[1].Direction != agenttools.DirectionReceived {
		t.Errorf("the first is %+v", dana)
	}
	if hidden := body.Conversations[1]; hidden.ID != "hidden" || hidden.Error != string(errNoConversation) || hidden.Name != "" {
		t.Errorf("the one the owner hid is %+v", hidden)
	}
	g.SetCodesShown(true)
	body = call[testConversations](g, agenttools.ReadConversations, `{"conversationIDs": ["1"], "messagesPerConversation": 1}`)
	if messages := body.Conversations[0].Messages; len(messages) != 1 || messages[0].Text != "Your code is 123456" {
		t.Errorf("once agents may read codes: %+v", messages)
	}
}

func TestAgentListsAndSearches(t *testing.T) {
	g := openGate(t)
	listed := call[testConversations](g, agenttools.ListConversations, `{"filter": {"folders": ["inbox", "spam"]}, "order": "oldest"}`)
	var names []string
	for _, conversation := range listed.Conversations {
		names = append(names, conversation.Name+": "+conversation.LastMessage.Text)
	}
	g.checkText("conversations", strings.Join(names, "; "), "Dana: hello from Dana; Eli: hello from Eli; Noa: hello from Noa")
	if listed.TotalCount != 3 {
		t.Errorf("counted %d", listed.TotalCount)
	}
	g.receive("1", "later", "later")
	found := call[struct {
		Matches []matchBody `json:"matches"`
	}](g, agenttools.SearchMessages, `{"messages": {"text": "hello"}, "surroundingCount": 1}`)
	if len(found.Matches) != 3 || found.Matches[2].ConversationName != "Dana" || len(found.Matches[2].After) != 1 || found.Matches[2].After[0].ID != "later" {
		t.Errorf("found %+v", found.Matches)
	}
}

func TestOwnerReadsTheStartOfALongSearch(t *testing.T) {
	g := openGate(t)
	call[testConversations](g, agenttools.SearchMessages, `{"messages": {"text": "`+strings.Repeat("א", 100_000)+`"}}`)
	activities, err := g.ListActivity(t.Context(), 1)
	g.check(err)
	g.checkText("details", activities[0].Details, strings.Repeat("א", maxDetailsRuneCount)+"…")
}

func TestManyConversationsAreListedInPages(t *testing.T) {
	g := openGate(t)
	for i := range 700 {
		g.save(fmt.Sprintf("n%d", i), fmt.Sprintf("Number %d", i), fmt.Sprintf("+1555%07d", i), "blocked")
	}
	seen := map[string]bool{}
	cursor, pageCount := "", 0
	for isFirst := true; isFirst || cursor != ""; isFirst = false {
		body := call[testConversations](g, agenttools.ListConversations, `{"filter": {"folders": ["blocked"]}, "cursor": "`+cursor+`"}`)
		if body.TotalCount != 700 {
			t.Errorf("counted %d", body.TotalCount)
		}
		for _, conversation := range body.Conversations {
			seen[conversation.ID] = true
		}
		cursor, pageCount = body.NextCursor, pageCount+1
	}
	if len(seen) != 700 || pageCount < 2 {
		t.Errorf("listed %d in %d pages", len(seen), pageCount)
	}
}
