package agenttools

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestDecodeReadsWhatTheSchemaTakes(t *testing.T) {
	tool, _ := Find(SendMessages)
	id := uuid.New()
	var input SendMessagesInput
	arguments := `{"messages": [{"requestID": "` + id.String() + `", "numbers": ["+972501234567"], "text": "שלום"}]}`
	if err := tool.Decode(json.RawMessage(arguments), &input); err != nil {
		t.Fatal(err)
	}
	if len(input.Messages) != 1 || input.Messages[0].RequestID != id || input.Messages[0].Text != "שלום" {
		t.Errorf("read %+v", input)
	}
}

func TestDecodeRefusesWhatTheSchemaDoesNotTake(t *testing.T) {
	ids := `"` + strings.Repeat(`1","`, MaxChangeCount) + `1"`
	for name, call := range map[string]struct {
		tool      Name
		arguments string
	}{
		"an unknown field":          {ListConversations, `{"fliter": {}}`},
		"an unknown folder":         {ListConversations, `{"filter": {"folders": ["trash"]}}`},
		"a move to the spam":        {UpdateConversations, `{"conversationIDs": ["1"], "folder": "spam"}`},
		"too many IDs":              {ReportSpam, `{"conversationIDs": [` + ids + `]}`},
		"no ID":                     {DeleteMessages, `{"messageIDs": []}`},
		"a missing list":            {UpdateConversations, `{"readState": "read"}`},
		"too many messages each":    {ReadConversations, `{"messagesPerConversation": 201}`},
		"null":                      {ListConversations, `{"filter": null}`},
		"something that isn't JSON": {GetBatch, `batch`},
	} {
		t.Run(name, func(t *testing.T) {
			tool, _ := Find(call.tool)
			var input map[string]any
			if err := tool.Decode(json.RawMessage(call.arguments), &input); err == nil {
				t.Errorf("took %s", call.arguments)
			}
		})
	}
}

func TestDecodeTakesNoArgumentsWhereAllAreOptional(t *testing.T) {
	tool, _ := Find(ListConversations)
	var input ListConversationsInput
	if err := tool.Decode(nil, &input); err != nil {
		t.Error(err)
	}
}
