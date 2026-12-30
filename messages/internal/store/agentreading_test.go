package store

import (
	"database/sql"
	"errors"
	"path/filepath"
	"slices"
	"strconv"
	"testing"
	"time"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
)

// agentTestStore holds a conversation of every kind of sender, a group, and one that the owner hid.
func agentTestStore(t *testing.T) *Store {
	t.Helper()
	s := openTestStore(t)
	conversationOf := func(id, name, number string, folder Folder, minutes int) Conversation {
		c := testConversation(id, name, folder, minutes)
		c.LastMessage = LastMessage{Time: after(minutes)}
		c.Participants[0].Number, c.Participants[0].FormattedNumber = number, number
		return c
	}
	dana := conversationOf("dana", "Dana", "+972501234567", FolderInbox, 50)
	dana.Participants[0].ContactID, dana.Protocol, dana.IsUnread = "c1", ProtocolRCS, true
	stranger := conversationOf("stranger", "+972529876543", "+972529876543", FolderInbox, 40)
	shop := conversationOf("shop", "2700", "2700", FolderArchive, 30)
	bank := conversationOf("bank", "Leumi", "Leumi", FolderInbox, 20)
	family := conversationOf("family", "Family", "+972501234567", FolderInbox, 10)
	family.IsGroup = true
	family.Participants[0].Name, family.Participants[0].ContactID = "Dana", "c1"
	hidden := conversationOf("hidden", "Doctor", "+972541111111", FolderInbox, 60)
	check(t, s.SaveConversations(t.Context(), []Conversation{dana, stranger, shop, bank, family, hidden}))
	check(t, s.SetHiddenFromAgents(t.Context(), []string{"hidden"}, true))
	check(t, s.ReplaceContacts(t.Context(), []Contact{
		{ID: "c1", Name: "Dana", Number: "+972501234567"}, {ID: "c1", Name: "Dana", Number: "+97231234567"},
		{ID: "c2", Name: "avi", Number: "+972541111111"},
	}, testTime))

	answer := Message{ID: "d2", ConversationID: "dana", SenderID: "1", IsOutgoing: true, State: MessageStateDelivered, SentTime: after(50), Text: "On my way"}
	failed := Message{ID: "s2", ConversationID: "stranger", SenderID: "1", IsOutgoing: true, State: MessageStateFailed, SentTime: after(40), Text: "Who is this?"}
	picture := testMessage("f1", "family", "", 10)
	picture.Attachments = []Attachment{{PartID: "1", MediaType: "image/jpeg"}}
	joined := testMessage("f0", "family", "Dana joined", 5)
	joined.State = MessageStateNotice
	saveTestMessages(t, s,
		testMessage("d1", "dana", "Where are you? See www.map.example", 49), answer,
		testMessage("s1", "stranger", "You won! Claim at bit.ly/3xYz", 39), failed,
		testMessage("p1", "shop", "Sale at https://shop.example", 30),
		testMessage("b1", "bank", "Your login code is 483920", 20),
		joined, picture, testMessage("h1", "hidden", "Your results are at https://doctor.example", 60))
	return s
}

func ptr[T any](value T) *T { return &value }

func TestAgentFiltersConversations(t *testing.T) {
	s := agentTestStore(t)
	everyFolder := []agenttools.Folder{agenttools.FolderInbox, agenttools.FolderArchive, agenttools.FolderSpam, agenttools.FolderBlocked}
	for name, test := range map[string]struct {
		filter agenttools.ConversationFilter
		want   []string
	}{
		"none: the inbox":        {agenttools.ConversationFilter{}, []string{"dana", "stranger", "bank", "family"}},
		"every folder":           {agenttools.ConversationFilter{Folders: everyFolder}, []string{"dana", "stranger", "shop", "bank", "family"}},
		"unread":                 {agenttools.ConversationFilter{IsUnread: ptr(true)}, []string{"dana"}},
		"not a group":            {agenttools.ConversationFilter{IsGroup: ptr(false)}, []string{"dana", "stranger", "bank"}},
		"RCS":                    {agenttools.ConversationFilter{Protocol: agenttools.ProtocolRCS}, []string{"dana"}},
		"a part of a name":       {agenttools.ConversationFilter{Participants: []string{"dan"}}, []string{"dana", "family"}},
		"a contact's ID":         {agenttools.ConversationFilter{Participants: []string{"c1"}}, []string{"dana", "family"}},
		"a number as dialled":    {agenttools.ConversationFilter{Participants: []string{"052-987-6543"}}, []string{"stranger"}},
		"a group's name":         {agenttools.ConversationFilter{Participants: []string{"famil", "leumi"}}, []string{"bank", "family"}},
		"nobody":                 {agenttools.ConversationFilter{Participants: []string{"Doctor", "054-1111111"}}, nil},
		"contacts":               {agenttools.ConversationFilter{SenderKinds: []agenttools.SenderKind{agenttools.SenderKindContact}}, []string{"dana", "family"}},
		"unknown numbers":        {agenttools.ConversationFilter{SenderKinds: []agenttools.SenderKind{agenttools.SenderKindNumber}}, []string{"stranger"}},
		"names and short codes":  {agenttools.ConversationFilter{Folders: everyFolder, SenderKinds: []agenttools.SenderKind{agenttools.SenderKindName, agenttools.SenderKindShortCode}}, []string{"shop", "bank"}},
		"answered":               {agenttools.ConversationFilter{IsAnswered: ptr(true)}, []string{"dana"}},
		"never answered":         {agenttools.ConversationFilter{IsAnswered: ptr(false)}, []string{"stranger", "bank", "family"}},
		"between two times":      {agenttools.ConversationFilter{LastMessageAfter: ptr(after(10).Time), LastMessageBefore: ptr(after(50).Time)}, []string{"stranger", "bank"}},
		"two messages and more":  {agenttools.ConversationFilter{MinMessageCount: ptr(2)}, []string{"dana", "stranger"}},
		"one message at most":    {agenttools.ConversationFilter{MaxMessageCount: ptr(1)}, []string{"bank", "family"}},
		"a link in any message":  {agenttools.ConversationFilter{AnyMessage: &agenttools.MessageFilter{HasLink: ptr(true)}}, []string{"dana", "stranger"}},
		"spam, as an agent asks": {agenttools.ConversationFilter{IsAnswered: ptr(false), SenderKinds: []agenttools.SenderKind{agenttools.SenderKindNumber}, AnyMessage: &agenttools.MessageFilter{HasLink: ptr(true)}}, []string{"stranger"}},
	} {
		t.Run(name, func(t *testing.T) {
			conversations, err := s.ForAgents(false).ListConversations(t.Context(), test.filter, agenttools.OrderNewest, nil, 10)
			check(t, err)
			checkEqual(t, "conversations", agentConversationIDs(conversations), test.want)
			count, err := s.ForAgents(false).CountConversations(t.Context(), test.filter)
			check(t, err)
			if count != len(test.want) {
				t.Errorf("counted %d", count)
			}
		})
	}
}

func agentConversationIDs(conversations []AgentConversation) []string {
	var ids []string
	for _, conversation := range conversations {
		ids = append(ids, conversation.ID)
	}
	return ids
}

func TestAgentPagesThroughConversations(t *testing.T) {
	s := agentTestStore(t)
	// Two that a sort can't tell apart by its column.
	twin := testConversation("twin", "Twin", FolderInbox, 40)
	check(t, s.SaveConversations(t.Context(), []Conversation{twin}))
	for order, want := range map[agenttools.Order][]string{
		"":                           {"dana", "twin", "stranger", "bank", "family"},
		agenttools.OrderOldest:       {"family", "bank", "stranger", "twin", "dana"},
		agenttools.OrderMostMessages: {"stranger", "dana", "family", "bank", "twin"},
	} {
		var ids []string
		var after *PageKey
		for {
			page, err := s.ForAgents(false).ListConversations(t.Context(), agenttools.ConversationFilter{}, order, after, 2)
			check(t, err)
			if len(page) == 0 {
				break
			}
			ids = append(ids, agentConversationIDs(page)...)
			after = ptr(page[len(page)-1].Key(order))
		}
		checkEqual(t, "order "+string(order), ids, want)
	}
}

func TestAgentSearchesMessages(t *testing.T) {
	s := agentTestStore(t)
	inbox := &agenttools.ConversationFilter{}
	for name, test := range map[string]struct {
		filter        agenttools.MessageFilter
		conversations *agenttools.ConversationFilter
		want          []string
	}{
		"no filter":                {agenttools.MessageFilter{}, nil, []string{"d2", "d1", "s2", "s1", "p1", "b1", "f1"}},
		"words in any order":       {agenttools.MessageFilter{Text: "you are"}, nil, []string{"d1"}},
		"a short word":             {agenttools.MessageFilter{Text: "my"}, nil, []string{"d2"}},
		"links":                    {agenttools.MessageFilter{HasLink: ptr(true)}, nil, []string{"d1", "s1", "p1"}},
		"links in the inbox":       {agenttools.MessageFilter{HasLink: ptr(true)}, inbox, []string{"d1", "s1"}},
		"no links":                 {agenttools.MessageFilter{HasLink: ptr(false), Direction: agenttools.DirectionReceived}, nil, []string{"b1", "f1"}},
		"attachments":              {agenttools.MessageFilter{HasAttachment: ptr(true)}, nil, []string{"f1"}},
		"sent":                     {agenttools.MessageFilter{Direction: agenttools.DirectionSent}, nil, []string{"d2", "s2"}},
		"from Dana, anywhere":      {agenttools.MessageFilter{Senders: []string{"Dana"}}, nil, []string{"d1", "f1"}},
		"between two times":        {agenttools.MessageFilter{After: ptr(after(20).Time), Before: ptr(after(40).Time)}, nil, []string{"s1", "p1"}},
		"what the owner hid":       {agenttools.MessageFilter{Text: "results"}, nil, []string{}},
		"a word beside the code":   {agenttools.MessageFilter{Text: "login"}, nil, []string{"b1"}},
		"the code":                 {agenttools.MessageFilter{Text: "483920"}, nil, []string{}},
		"a part of the code":       {agenttools.MessageFilter{Text: "4839 login"}, nil, []string{}},
		"a short part of it":       {agenttools.MessageFilter{Text: "48"}, nil, []string{}},
		"what the code's place is": {agenttools.MessageFilter{Text: "hidden"}, nil, []string{}},
	} {
		t.Run(name, func(t *testing.T) {
			messages, err := s.ForAgents(false).SearchMessages(t.Context(), test.filter, test.conversations, nil, 10)
			check(t, err)
			checkEqual(t, "messages", messageIDs(messages), test.want)
		})
	}
	messages, err := s.ForAgents(true).SearchMessages(t.Context(), agenttools.MessageFilter{Text: "4839"}, nil, nil, 10)
	check(t, err)
	checkEqual(t, "the code, once the owner lets agents read codes", messageIDs(messages), []string{"b1"})
}

func TestAgentReadsAConversationInPages(t *testing.T) {
	s := agentTestStore(t)
	for i := range 5 {
		// Two of them came at one time.
		saveTestMessages(t, s, testMessage("m"+strconv.Itoa(i), "family", "message", 100+i/2))
	}
	agents := s.ForAgents(false)
	var ids []string
	var before *PageKey
	for {
		page, err := agents.ListMessages(t.Context(), "family", ptr(after(5).Time), nil, before, 2)
		check(t, err)
		if len(page) == 0 {
			break
		}
		ids = append(ids, messageIDs(page)...)
		before = ptr(MessageKey(page[len(page)-1]))
	}
	checkEqual(t, "messages", ids, []string{"m4", "m3", "m2", "m1", "m0", "f1"})
	middle, err := agents.GetMessage(t.Context(), "m1")
	check(t, err)
	earlier, later, err := agents.ListSurroundingMessages(t.Context(), middle, 2)
	check(t, err)
	checkEqual(t, "messages before", messageIDs(earlier), []string{"m0", "f1"})
	checkEqual(t, "messages after", messageIDs(later), []string{"m3", "m2"})
}

func TestAgentIsToldNothingOfAHiddenConversation(t *testing.T) {
	s := agentTestStore(t)
	agents := s.ForAgents(true)
	_, conversationErr := agents.GetConversation(t.Context(), "hidden")
	_, messageErr := agents.GetMessage(t.Context(), "h1")
	for what, err := range map[string]error{"the conversation": conversationErr, "its message": messageErr} {
		if !errors.Is(err, ErrNotFound) {
			t.Errorf("%s: got %v", what, err)
		}
	}
	messages, err := agents.ListMessages(t.Context(), "hidden", nil, nil, nil, 10)
	check(t, err)
	checkEqual(t, "its messages", messageIDs(messages), []string{})
	contacts, err := agents.ListContacts(t.Context(), []string{"avi"}, nil, 10)
	check(t, err)
	if len(contacts) != 1 || len(contacts[0].ConversationIDs) != 0 {
		t.Errorf("the contact in it: %+v", contacts)
	}

	// The phone telling of it again doesn't show it.
	again := testConversation("hidden", "Doctor", FolderInbox, 70)
	check(t, s.SaveConversations(t.Context(), []Conversation{again}))
	if _, err := agents.GetConversation(t.Context(), "hidden"); !errors.Is(err, ErrNotFound) {
		t.Errorf("after the phone told of it: %v", err)
	}
	// Nor does its return from the phone's trash.
	check(t, s.SetMuted(t.Context(), []string{"hidden"}, true))
	check(t, s.RemoveConversations(t.Context(), []string{"hidden"}))
	check(t, s.SaveConversations(t.Context(), []Conversation{again}))
	if _, err := agents.GetConversation(t.Context(), "hidden"); !errors.Is(err, ErrNotFound) {
		t.Errorf("after the phone brought it back: %v", err)
	}
	if returned, err := s.GetConversation(t.Context(), "hidden"); err != nil || !returned.IsHiddenFromAgents || !returned.IsMuted {
		t.Errorf("the owner sees %+v, %v", returned, err)
	}
	check(t, s.SetHiddenFromAgents(t.Context(), []string{"hidden"}, false))
	_, err = agents.GetConversation(t.Context(), "hidden")
	check(t, err)
}

func TestAgentMayNotWriteToAHiddenNumber(t *testing.T) {
	s := agentTestStore(t)
	again := testConversation("again", "Doctor", FolderInbox, 80)
	again.Participants[0].Number = "+972541111111"
	group := testConversation("group", "Clinic", FolderInbox, 81)
	group.IsGroup, group.Participants[0].Number = true, "+972541111111"
	agents := s.ForAgents(false)
	checkRecipients := func(when string, wants map[string]error) {
		for conversationID, want := range wants {
			if err := agents.CheckRecipient(t.Context(), conversationID); !errors.Is(err, want) {
				t.Errorf("%s, conversation %s: got %v", when, conversationID, err)
			}
		}
	}
	checkNumbers := func(when string, want error, numbers ...string) {
		for _, number := range numbers {
			if err := agents.CheckNumbers(t.Context(), []string{"+972501234567", number}); !errors.Is(err, want) {
				t.Errorf("%s, number %s: got %v", when, number, err)
			}
		}
	}
	number := "+972541111111"
	checkNumbers("hidden", ErrNumberHidden, number, "972 54-111-1111", "054-1111111")
	checkNumbers("hidden", nil, "+972541111112", "1111", "Doctor")

	// The owner deletes the conversation on the phone, and the person writes again.
	check(t, s.RemoveConversations(t.Context(), []string{"hidden"}))
	checkNumbers("deleted", ErrNumberHidden, number)
	check(t, s.SaveConversations(t.Context(), []Conversation{again, group}))
	checkRecipients("deleted", map[string]error{"again": ErrNumberHidden, "group": nil, "dana": nil})
	if _, err := agents.GetConversation(t.Context(), "again"); !errors.Is(err, ErrNotFound) {
		t.Errorf("the person's new conversation: %v", err)
	}
	hidden := testConversation("hidden", "Doctor", FolderInbox, 60)
	hidden.Participants[0].Number = number
	check(t, s.SaveConversations(t.Context(), []Conversation{hidden}))
	checkRecipients("back from the trash", map[string]error{"hidden": ErrNumberHidden, "again": ErrNumberHidden})

	check(t, s.RemoveConversations(t.Context(), []string{"hidden"}))
	check(t, s.SetHiddenFromAgents(t.Context(), []string{"again"}, false))
	check(t, s.SaveConversations(t.Context(), []Conversation{hidden}))
	checkRecipients("shown", map[string]error{"hidden": nil, "again": nil})
	checkNumbers("shown", nil, number)
}

func TestAgentSeesNoCode(t *testing.T) {
	s := agentTestStore(t)
	inLink := testMessage("b2", "bank", "Sign in: https://bank.example/v/774201", 21)
	inLink.Link = &Link{URL: "https://bank.example/v/774201", Title: "Leumi"}
	inPreview := testMessage("b3", "bank", "Here it is", 22)
	inPreview.Link = &Link{URL: "https://bank.example", Title: "Your code: 774201", Description: "Password 1234"}
	inText := testMessage("b4", "bank", "5512", 23)
	inText.Subject = "Your verification code"
	inAddress := testMessage("b22", "bank", "Click this link to verify", 22)
	inAddress.Link = &Link{URL: "https://bank.example/v/774201", Title: "Leumi 774201"}
	saveTestMessages(t, s, inLink, inPreview, inAddress, inText)
	messages, err := s.ForAgents(false).ListMessages(t.Context(), "bank", nil, nil, nil, 10)
	check(t, err)
	if m := messages[0]; m.Subject != "Your verification code" || m.Text != "[code hidden]" {
		t.Errorf("a code in the text of a subject: %q, %q", m.Subject, m.Text)
	}
	for index, want := range map[int]Message{
		1: {Text: "Here it is", Link: &Link{"https://bank.example", "Your code: [code hidden]", "Password [code hidden]"}},
		2: {Text: "Click this link to verify", Link: &Link{URL: "https://bank.example/v/[code hidden]", Title: "Leumi [code hidden]"}},
		3: {Text: "Sign in: https://bank.example/v/[code hidden]", Link: &Link{URL: "https://bank.example/v/[code hidden]", Title: "Leumi"}},
	} {
		if got := messages[index]; got.Text != want.Text || got.Link == nil || *got.Link != *want.Link {
			t.Errorf("a code beside a link: got %q, %+v, want %q, %+v", got.Text, got.Link, want.Text, want.Link)
		}
	}
	conversation, err := s.ForAgents(false).GetConversation(t.Context(), "bank")
	check(t, err)
	if conversation.LastMessage.Text != "[code hidden]" {
		t.Errorf("a code in the last message, of a subject: %q", conversation.LastMessage.Text)
	}
	saveTestMessages(t, s, testMessage("b5", "bank", "Code: 990011", 24))
	if conversation, err = s.ForAgents(false).GetConversation(t.Context(), "bank"); err != nil || conversation.LastMessage.Text != "Code: [code hidden]" {
		t.Errorf("a code in the last message: %q, %v", conversation.LastMessage.Text, err)
	}
	// The word that gives this one away is in the link's title alone.
	inTitle := testMessage("b6", "bank", "Use 662841 today", 25)
	inTitle.Link = &Link{URL: "https://bank.example", Title: "Confirm your sign-in"}
	bank := testConversation("bank", "Leumi", FolderInbox, 25)
	bank.LastMessage = LastMessage{ID: "b6", Time: after(25), Text: "Use 662841"}
	check(t, s.SaveConversations(t.Context(), []Conversation{bank}))
	for _, when := range []string{"before the message comes", "once it is there"} {
		if conversation, err = s.ForAgents(false).GetConversation(t.Context(), "bank"); err != nil || conversation.LastMessage.Text != "Use [code hidden]" {
			t.Errorf("a code in the last message, of a link, %s: %q, %v", when, conversation.LastMessage.Text, err)
		}
		saveTestMessages(t, s, inTitle)
	}
	found, err := s.ForAgents(false).SearchMessages(t.Context(), agenttools.MessageFilter{Text: "6628"}, nil, nil, 10)
	check(t, err)
	checkEqual(t, "messages with a part of that code", messageIDs(found), []string{})
	if shown, err := s.ForAgents(true).GetMessage(t.Context(), "b1"); err != nil || shown.Text != "Your login code is 483920" {
		t.Errorf("a code that agents may read: %q, %v", shown.Text, err)
	}
}

func TestAgentListsContacts(t *testing.T) {
	s := agentTestStore(t)
	agents := s.ForAgents(false)
	first, err := agents.ListContacts(t.Context(), nil, nil, 1)
	check(t, err)
	second, err := agents.ListContacts(t.Context(), nil, &ContactKey{first[0].Name, first[0].ID}, 5)
	check(t, err)
	if len(first) != 1 || first[0].Name != "avi" || len(second) != 1 || second[0].Name != "Dana" {
		t.Fatalf("the pages are %+v and %+v", first, second)
	}
	checkEqual(t, "numbers", second[0].Numbers, []string{"+97231234567", "+972501234567"})
	checkEqual(t, "conversations", second[0].ConversationIDs, []string{"dana", "family"})
	for _, query := range []string{"dan", "03-123", "c1", "0501234567"} {
		found, err := agents.ListContacts(t.Context(), []string{"nobody", query}, nil, 5)
		check(t, err)
		if len(found) != 1 || found[0].ID != "c1" {
			t.Errorf("%q finds %+v", query, found)
		}
	}
}

func TestAgentWaitsForTheContacts(t *testing.T) {
	s := openTestStore(t)
	_, contactsErr := s.ForAgents(false).ListContacts(t.Context(), nil, nil, 1)
	kinds := agenttools.ConversationFilter{SenderKinds: []agenttools.SenderKind{agenttools.SenderKindNumber}}
	_, kindsErr := s.ForAgents(false).CountConversations(t.Context(), kinds)
	if !errors.Is(contactsErr, ErrNoContacts) || !errors.Is(kindsErr, ErrNoContacts) {
		t.Errorf("got %v and %v", contactsErr, kindsErr)
	}
}

func TestStoreOfAnEarlierMaxwellMovesOn(t *testing.T) {
	directoryPath := t.TempDir()
	database, err := sql.Open("sqlite", databaseURL(filepath.Join(directoryPath, databaseFileName)))
	check(t, err)
	statements, err := schemaFiles.ReadFile("schema/1.sql")
	check(t, err)
	_, err = database.ExecContext(t.Context(), string(statements)+`; PRAGMA user_version = 1;
		INSERT INTO conversation VALUES ('10', 'Dana', 0, 'sms', 'inbox', 0, 0, 0, '', 0, '', 0, 0, '', 0, 0)`)
	check(t, errors.Join(err, database.Close()))
	s, err := Open(t.Context(), directoryPath)
	check(t, err)
	conversation, err := s.GetConversation(t.Context(), "10")
	check(t, errors.Join(err, s.Close()))
	if conversation.Name != "Dana" || conversation.IsHiddenFromAgents || conversation.IsMuted {
		t.Errorf("the conversation is %+v", conversation)
	}
}

func TestAgentMessageIsTakenOnOnce(t *testing.T) {
	s := openTestStore(t)
	for i, want := range []bool{true, false} {
		if isNew, err := s.AddAgentMessage(t.Context(), "r1", []byte("one")); err != nil || isNew != want {
			t.Errorf("time %d: got %v, %v", i+1, isNew, err)
		}
	}
	if _, err := s.AddAgentMessage(t.Context(), "r1", []byte("two")); !errors.Is(err, ErrOtherMessage) {
		t.Errorf("another message got %v", err)
	}
	if isKnown, err := s.HasAgentMessage(t.Context(), "r2", []byte("one")); err != nil || isKnown {
		t.Errorf("another request got %v, %v", isKnown, err)
	}
}

func TestInterruptedBatchDoesNotGoOn(t *testing.T) {
	s := openTestStore(t)
	check(t, s.AddAgentBatch(t.Context(), "b1", []string{"1", "2", "3"}))
	check(t, s.SaveAgentBatchItem(t.Context(), "b1", 0, AgentBatchItem{Outcome: BatchOutcomeDone}))
	check(t, s.SaveAgentBatchItem(t.Context(), "b1", 1, AgentBatchItem{Outcome: BatchOutcomeStarted, ConversationID: "10"}))
	_, err := s.AddAgentActivity(t.Context(), AgentActivity{Tool: "report_spam", Time: Timestamp{time.Now()}})
	check(t, err)
	check(t, s.EndInterruptedAgentCalls(t.Context()))
	items, err := s.ListAgentBatchItems(t.Context(), "b1")
	check(t, err)
	want := []AgentBatchItem{{ID: "1", Outcome: BatchOutcomeDone}, {ID: "2", Outcome: BatchOutcomeUnknown, ConversationID: "10"}, {ID: "3", Outcome: BatchOutcomeNotDone}}
	if !slices.Equal(items, want) {
		t.Errorf("the items are %+v", items)
	}
	activities, err := s.ListAgentActivity(t.Context(), 5)
	check(t, err)
	if len(activities) != 1 || !activities[0].IsProblem || activities[0].Outcome == "" {
		t.Errorf("the activity is %+v", activities)
	}
	if _, err := s.ListAgentBatchItems(t.Context(), "b2"); !errors.Is(err, ErrNotFound) {
		t.Errorf("an unknown batch got %v", err)
	}
}

func TestOldRecordsOfAgentsGo(t *testing.T) {
	s := openTestStore(t)
	for i := range maxAgentBatchCount + 1 {
		check(t, s.AddAgentBatch(t.Context(), "many"+strconv.Itoa(i), []string{"1"}))
	}
	for batchID, want := range map[string]error{"many0": ErrNotFound, "many1": nil} {
		if _, err := s.ListAgentBatchItems(t.Context(), batchID); !errors.Is(err, want) {
			t.Errorf("batch %s got %v", batchID, err)
		}
	}
	_, err := s.AddAgentMessage(t.Context(), "r1", []byte("one"))
	check(t, err)
	check(t, s.AddAgentBatch(t.Context(), "b1", []string{"1"}))
	_, err = s.database.ExecContext(t.Context(), "UPDATE agent_message SET create_time_us = 1; UPDATE agent_batch SET create_time_us = 1")
	check(t, err)
	if _, err := s.ListAgentBatchItems(t.Context(), "b1"); !errors.Is(err, ErrNotFound) {
		t.Errorf("an old batch got %v", err)
	}
	if isNew, err := s.AddAgentMessage(t.Context(), "r1", []byte("two")); err != nil || !isNew {
		t.Errorf("an old request got %v, %v", isNew, err)
	}
	_, err = s.AddAgentActivity(t.Context(), AgentActivity{Time: Timestamp{time.Now().Add(-31 * 24 * time.Hour)}})
	check(t, err)
	_, err = s.AddAgentActivity(t.Context(), AgentActivity{AgentName: "Claude", Time: Timestamp{time.Now()}})
	check(t, err)
	if activities, err := s.ListAgentActivity(t.Context(), 5); err != nil || len(activities) != 1 || activities[0].AgentName != "Claude" {
		t.Errorf("the activity is %+v, %v", activities, err)
	}
}
