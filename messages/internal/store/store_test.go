package store

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

var testTime = time.UnixMicro(1_798_000_000_123_456)

func openTestStore(t *testing.T) *Store {
	t.Helper()
	store, err := Open(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := store.Close(); err != nil {
			t.Error(err)
		}
	})
	return store
}

func testConversation(id, name string, folder Folder, minutes int) Conversation {
	return Conversation{
		ID: id, Name: name, Protocol: ProtocolSMS, Folder: folder,
		LastMessage: LastMessage{ID: id + "-last", Time: after(minutes), Text: "last of " + name},
		Participants: []Participant{
			{ID: id + "-other", Name: name, Number: "+97250000" + id, FormattedNumber: "050-0000" + id},
			{ID: "1", Name: "Me", Number: "+972509999999", IsSelf: true},
		},
	}
}

func testMessage(id, conversationID, text string, minutes int) Message {
	return Message{
		ID: id, ConversationID: conversationID, SenderID: conversationID + "-other", State: MessageStateReceived,
		SentTime: after(minutes), Text: text,
	}
}

func after(minutes int) Timestamp {
	return Timestamp{testTime.Add(time.Duration(minutes) * time.Minute)}
}

func messageIDs(messages []Message) []string {
	ids := []string{}
	for _, message := range messages {
		ids = append(ids, message.ID)
	}
	return ids
}

func saveTestMessages(t *testing.T, store *Store, messages ...Message) {
	t.Helper()
	for _, message := range messages {
		_, err := store.SaveMessage(t.Context(), message)
		check(t, err)
	}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func checkEqual[T comparable](t *testing.T, what string, got, want []T) {
	t.Helper()
	if !slices.Equal(got, want) {
		t.Errorf("%s: got %v, want %v", what, got, want)
	}
}

func TestStoreIsOnlyItsOwnersToRead(t *testing.T) {
	directoryPath := filepath.Join(t.TempDir(), "Maxwell")
	store, err := Open(t.Context(), directoryPath)
	check(t, err)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	for _, name := range []string{databaseFileName, databaseFileName + "-wal", attachmentDirectoryName} {
		info, err := os.Stat(filepath.Join(directoryPath, name))
		check(t, err)
		if info.Mode().Perm()&0o077 != 0 {
			t.Errorf("%s has permissions %v", name, info.Mode().Perm())
		}
	}
	check(t, store.Close())

	reopened, err := Open(t.Context(), directoryPath)
	check(t, err)
	conversation, err := reopened.GetConversation(t.Context(), "10")
	check(t, err)
	if conversation.Name != "Dana" {
		t.Errorf("the reopened store holds %+v", conversation)
	}
	check(t, reopened.Close())
}

func TestListConversations(t *testing.T) {
	store := openTestStore(t)
	pinned := testConversation("11", "Bank", FolderInbox, 1)
	pinned.IsPinned, pinned.IsUnread = true, true
	check(t, store.SaveConversations(t.Context(), []Conversation{
		testConversation("10", "Dana", FolderInbox, 5), pinned, testConversation("12", "דנה כהן", FolderInbox, 9),
		testConversation("13", "Win 100% now", FolderSpam, 8),
	}))

	tests := map[string]struct {
		filter ConversationFilter
		limit  int
		want   []string
		total  int
	}{
		"pinned first, then the latest":  {ConversationFilter{Folder: FolderInbox}, 10, []string{"11", "12", "10"}, 3},
		"a limit still counts them all":  {ConversationFilter{Folder: FolderInbox}, 1, []string{"11"}, 3},
		"part of a name":                 {ConversationFilter{Text: "dan"}, 10, []string{"10"}, 1},
		"part of a Hebrew name":          {ConversationFilter{Text: "כהן"}, 10, []string{"12"}, 1},
		"part of a formatted number":     {ConversationFilter{Text: "050-000010"}, 10, []string{"10"}, 1},
		"the owner's number is nobody's": {ConversationFilter{Text: "9999999"}, 10, []string{}, 0},
		"a percent sign is a character":  {ConversationFilter{Text: "100%"}, 10, []string{"13"}, 1},
		"an underscore is one too":       {ConversationFilter{Text: "D_na"}, 10, []string{}, 0},
		"no limit only counts":           {ConversationFilter{Folder: FolderInbox, OnlyUnread: true}, 0, []string{}, 1},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			conversations, totalCount, err := store.ListConversations(t.Context(), test.filter, test.limit)
			check(t, err)
			ids := []string{}
			for _, conversation := range conversations {
				ids = append(ids, conversation.ID)
			}
			checkEqual(t, "conversations", ids, test.want)
			if totalCount != test.total {
				t.Errorf("got a total of %d, want %d", totalCount, test.total)
			}
		})
	}
}

func TestMessagesKeepAllTheyHold(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	message := testMessage("m1", "10", "look", 1)
	message.Subject = "Trip"
	message.ReplyToID = "m0"
	message.Link = &Link{URL: "https://example.com", Title: "Example"}
	message.Attachments = []Attachment{
		{PartID: "a", Name: "one.jpg", MediaType: "image/jpeg", ByteCount: 5, Width: 3, Height: 4, MediaID: "media-1", MediaKey: []byte{1}},
		{PartID: "b", Name: "two.jpg", MediaType: "image/jpeg", ThumbnailID: "thumbnail-2", ThumbnailKey: []byte{2}},
	}
	message.Reactions = []Reaction{{SenderID: "1", Emoji: "👍"}}
	saveTestMessages(t, store, message)

	got, err := store.GetMessage(t.Context(), "m1")
	check(t, err)
	if got.Subject != "Trip" || got.ReplyToID != "m0" || got.Link == nil || *got.Link != *message.Link || !got.SentTime.Equal(message.SentTime.Time) {
		t.Errorf("got %+v", got)
	}
	if len(got.Attachments) != 2 || got.Attachments[0].MediaID != "media-1" || got.Attachments[1].ThumbnailKey[0] != 2 {
		t.Errorf("got attachments %+v", got.Attachments)
	}
	if !got.Attachments[0].IsUploaded || got.Attachments[1].IsUploaded {
		t.Errorf("a thumbnail and a whole file look the same: %+v", got.Attachments)
	}
	checkEqual(t, "reactions", got.Reactions, message.Reactions)

	message.Attachments, message.Reactions = message.Attachments[:1], nil
	saveTestMessages(t, store, message)
	got, err = store.GetMessage(t.Context(), "m1")
	check(t, err)
	if len(got.Attachments) != 1 || len(got.Reactions) != 0 {
		t.Errorf("the second copy left %+v", got)
	}
}

func TestAMessageArrivesOnce(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	for _, step := range []struct {
		state      MessageState
		hasArrived bool
	}{{MessageStateDownloading, true}, {MessageStateReceived, true}, {MessageStateReceived, false}} {
		message := testMessage("m1", "10", "a picture", 1)
		message.State = step.state
		hasArrived, err := store.SaveMessage(t.Context(), message)
		check(t, err)
		if hasArrived != step.hasArrived {
			t.Errorf("as %s, the message has arrived: %v, want %v", step.state, hasArrived, step.hasArrived)
		}
	}
}

func TestListMessages(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	saveTestMessages(t, store,
		testMessage("m3", "10", "three", 3), testMessage("m1", "10", "one", 1),
		testMessage("m4", "10", "four", 4), testMessage("m2", "10", "two", 2))

	newest, err := store.ListMessages(t.Context(), "10", 2, "")
	check(t, err)
	checkEqual(t, "the newest two", messageIDs(newest), []string{"m3", "m4"})
	through, err := store.ListMessages(t.Context(), "10", 2, "m2")
	check(t, err)
	checkEqual(t, "through m2", messageIDs(through), []string{"m2", "m3", "m4"})

	conversation, err := store.GetConversation(t.Context(), "10")
	check(t, err)
	if conversation.LastMessage.ID != "m4" || conversation.LastMessage.Text != "four" {
		t.Errorf("the conversation's last message is %+v", conversation.LastMessage)
	}
}

func TestSearchMessages(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{
		testConversation("10", "Dana", FolderInbox, 0), testConversation("13", "Prizes", FolderSpam, 0),
	}))
	notice := testMessage("n1", "10", "Dana changed the package", 9)
	notice.State = MessageStateNotice
	saveTestMessages(t, store,
		testMessage("m1", "10", "Your package is on its way", 1), testMessage("m2", "10", "החבילה בדרך אליך", 2),
		testMessage("m3", "10", `He said "on time" at 5`, 3), testMessage("s1", "13", "A free package", 4), notice)

	tests := map[string]struct {
		text   string
		folder Folder
		want   []string
	}{
		"a word":                            {"package", "", []string{"m1"}},
		"every word, in any order and case": {"WAY pack", "", []string{"m1"}},
		"a Hebrew word behind its prefix":   {"חבילה", "", []string{"m2"}},
		"a short word":                      {"at", "", []string{"m3"}},
		"a short word and a long one":       {"on time", "", []string{"m3"}},
		"quotation marks":                   {`"on`, "", []string{"m3"}},
		"the search language's own words":   {"NOT OR", "", []string{}},
		"spam, when asked":                  {"package", FolderSpam, []string{"s1"}},
		"nothing":                           {"  ", "", []string{}},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			messages, err := store.SearchMessages(t.Context(), test.text, test.folder, 10)
			check(t, err)
			checkEqual(t, "messages", messageIDs(messages), test.want)
		})
	}

	saveTestMessages(t, store, testMessage("m1", "10", "Never mind", 1))
	messages, err := store.SearchMessages(t.Context(), "package", "", 10)
	check(t, err)
	checkEqual(t, "messages after the text changed", messageIDs(messages), []string{})
}

func TestPhonesCopyTakesThePendingMessagesPlace(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	for _, requestID := range []string{"r1", "r2", "r3"} {
		_, err := store.SavePendingMessage(t.Context(), Message{ConversationID: "10", RequestID: requestID, Text: "hi " + requestID, SentTime: after(1)})
		check(t, err)
	}
	check(t, store.EndPendingMessage(t.Context(), "r2", MessageStateFailed, "no signal"))
	copyOfFirst := testMessage("m1", "10", "hi r1", 1)
	copyOfFirst.RequestID, copyOfFirst.IsOutgoing, copyOfFirst.State = "r1", true, MessageStateSent
	saveTestMessages(t, store, copyOfFirst)
	check(t, store.EndPendingMessage(t.Context(), "r1", MessageStateFailed, "too late to matter"))
	check(t, store.EndInterruptedMessages(t.Context()))

	messages, err := store.ListMessages(t.Context(), "10", 10, "")
	check(t, err)
	states := map[string]MessageState{}
	for _, message := range messages {
		states[message.ID] = message.State
	}
	want := map[string]MessageState{"m1": MessageStateSent, "pending-r2": MessageStateFailed, "pending-r3": MessageStateUnknown}
	if len(states) != len(want) {
		t.Errorf("got %v, want %v", states, want)
	}
	for id, state := range want {
		if states[id] != state {
			t.Errorf("message %s is %q, want %q", id, states[id], state)
		}
	}
}

func TestConversationNamesItsNewestMessage(t *testing.T) {
	store := openTestStore(t)
	checkLast := func(what, wantID, wantText string, wantMinutes int) {
		t.Helper()
		conversation, err := store.GetConversation(t.Context(), "10")
		check(t, err)
		want := LastMessage{ID: wantID, Time: after(wantMinutes), Text: wantText}
		if got := conversation.LastMessage; got.ID != want.ID || got.Text != want.Text || !got.Time.Equal(want.Time.Time) {
			t.Errorf("%s: the last message is %+v, want %+v", what, got, want)
		}
	}
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	saveTestMessages(t, store, testMessage("m1", "10", "one", 1), testMessage("m2", "10", "two", 2))
	notice := testMessage("n", "10", "Dana left", 3)
	notice.State = MessageStateNotice
	saveTestMessages(t, store, notice)
	checkLast("after two messages and a notice", "m2", "two", 2)

	pending, err := store.SavePendingMessage(t.Context(), Message{ConversationID: "10", RequestID: "r1", Text: "sent", SentTime: after(9)})
	check(t, err)
	checkLast("while a message is sent", pending.ID, "sent", 9)
	copied := testMessage("m3", "10", "sent", 4)
	copied.RequestID, copied.IsOutgoing, copied.State = "r1", true, MessageStateSent
	saveTestMessages(t, store, copied)
	checkLast("after the copy of a phone whose clock is behind", "m3", "sent", 4)
	saveTestMessages(t, store, testMessage("m4", "10", "answer", 5))
	checkLast("after an answer by that clock", "m4", "answer", 5)

	check(t, store.RemoveMessages(t.Context(), []string{"m1"}))
	checkLast("after an earlier message is deleted", "m4", "answer", 5)
	check(t, store.RemoveMessages(t.Context(), []string{"m4", "m3"}))
	checkLast("after the last two are deleted", "m2", "two", 2)
	check(t, store.RemoveMessages(t.Context(), []string{"m2"}))
	checkLast("after every message is deleted", "", "", 2)
}

func TestNoFileOutlivesItsMessage(t *testing.T) {
	store := openTestStore(t)
	checkFileCount := func(what string, want int) {
		t.Helper()
		files, err := os.ReadDir(store.attachmentDirectoryPath)
		check(t, err)
		if len(files) != want {
			t.Errorf("%s: %d files, want %d", what, len(files), want)
		}
	}
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	message := testMessage("m1", "10", "look", 1)
	saveAndFetch := func(attachment Attachment) {
		t.Helper()
		message.Attachments = []Attachment{attachment}
		saveTestMessages(t, store, message)
		_, err := store.SaveAttachmentFile(t.Context(), "m1", attachment, []byte("picture"))
		check(t, err)
	}
	saveAndFetch(Attachment{Name: "picture.jpg", ThumbnailID: "small"})
	saveAndFetch(Attachment{Name: "picture.jpg", ThumbnailID: "small", MediaID: "large"})
	checkFileCount("with the thumbnail and the picture", 2)
	saveAndFetch(Attachment{Name: "picture.jpg", ThumbnailID: "small", MediaID: "uploaded again"})
	checkFileCount("after another upload", 2)
	check(t, store.RemoveMessages(t.Context(), []string{"m1"}))
	checkFileCount("after the message is deleted", 0)
	if _, err := store.SaveAttachmentFile(t.Context(), "m1", message.Attachments[0], []byte("late")); !errors.Is(err, ErrNotFound) {
		t.Errorf("a file fetched too late: %v", err)
	}
	checkFileCount("after a file that was fetched too late", 0)
}

func TestRemovingTakesTheFilesToo(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	var paths []string
	for _, id := range []string{"m1", "m2"} {
		message := testMessage(id, "10", "a secret of "+id, 1)
		message.Attachments = []Attachment{{Name: "picture.jpg", MediaID: "media of " + id}, {Name: "not uploaded"}}
		saveTestMessages(t, store, message)
		path, err := store.SaveAttachmentFile(t.Context(), message.ID, message.Attachments[0], []byte("picture"))
		check(t, err)
		paths = append(paths, path)
	}

	check(t, store.RemoveMessages(t.Context(), []string{"m1", "unheard of"}))
	if _, err := store.GetMessage(t.Context(), "m1"); !errors.Is(err, ErrNotFound) {
		t.Errorf("the removed message: %v", err)
	}
	if _, err := os.Stat(paths[0]); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the removed message's file: %v", err)
	}
	if _, err := os.Stat(paths[1]); err != nil {
		t.Errorf("the other message's file: %v", err)
	}

	check(t, store.RemoveConversations(t.Context(), []string{"10"}))
	if _, err := os.Stat(paths[1]); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the removed conversation's file: %v", err)
	}
	messages, err := store.SearchMessages(t.Context(), "secret", "", 10)
	check(t, err)
	checkEqual(t, "messages found after their removal", messageIDs(messages), []string{})
}

func TestNoFileKeepsTheTextOfWhatIsDeleted(t *testing.T) {
	for name, remove := range map[string]func(t *testing.T, store *Store) error{
		"a message":      func(t *testing.T, store *Store) error { return store.RemoveMessages(t.Context(), []string{"m"}) },
		"a conversation": func(t *testing.T, store *Store) error { return store.RemoveConversations(t.Context(), []string{"1"}) },
		"everything":     func(t *testing.T, store *Store) error { return store.Clear(t.Context()) },
		"another phone's": func(t *testing.T, store *Store) error {
			_, err := store.SetPhone(t.Context(), "another")
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			directoryPath := t.TempDir()
			store, err := Open(t.Context(), directoryPath)
			check(t, err)
			defer func() { check(t, store.Close()) }()
			_, err = store.SetPhone(t.Context(), "pixel")
			check(t, err)
			check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("1", "Dana", FolderInbox, 0)}))
			saveTestMessages(t, store, testMessage("m", "1", "The door's code is 4711", 1))
			check(t, remove(t, store))
			paths, err := filepath.Glob(filepath.Join(directoryPath, databaseFileName+"*"))
			check(t, err)
			for _, path := range paths {
				content, err := os.ReadFile(path)
				check(t, err)
				if bytes.Contains(content, []byte("code is 4711")) {
					t.Errorf("%s still holds the text", filepath.Base(path))
				}
			}
		})
	}
}

func TestCopyProgress(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{
		testConversation("10", "Dana", FolderInbox, 5), testConversation("11", "Bank", FolderInbox, 9),
	}))
	position := HistoryPosition{MessageID: "m1", Time: testTime.Truncate(time.Millisecond)}
	check(t, store.SaveNewestMessages(t.Context(), "10", []Message{testMessage("m1", "10", "one", 1)}, after(5).Time, &position))
	check(t, store.SaveNewestMessages(t.Context(), "10", nil, after(2).Time, nil))

	progresses, err := store.ListCopyProgress(t.Context())
	check(t, err)
	if len(progresses) != 2 || progresses[0].ConversationID != "11" || !progresses[0].FilledTime.IsZero() {
		t.Fatalf("got %+v", progresses)
	}
	if got := progresses[1]; !got.FilledTime.Equal(after(5).Time) || got.History.MessageID != "m1" || !got.History.Time.Equal(position.Time) {
		t.Errorf("got %+v", got)
	}

	check(t, store.SaveOlderMessages(t.Context(), "10", []Message{testMessage("m0", "10", "zero", 0)}, HistoryPosition{IsComplete: true}))
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 20)}))
	progresses, err = store.ListCopyProgress(t.Context())
	check(t, err)
	if got := progresses[0]; got.ConversationID != "10" || !got.History.IsComplete || !got.FilledTime.Equal(after(5).Time) {
		t.Errorf("after the conversation changed, got %+v", got)
	}
}

func TestAnotherPhoneEmptiesTheStore(t *testing.T) {
	store := openTestStore(t)
	setPhone := func(phoneID string, want bool) {
		t.Helper()
		isEmptied, err := store.SetPhone(t.Context(), phoneID)
		check(t, err)
		if isEmptied != want {
			t.Errorf("phone %s: the store answered %t", phoneID, isEmptied)
		}
	}
	setPhone("pixel", false)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	check(t, store.ReplaceContacts(t.Context(), []Contact{{ID: "c1", Name: "Dana", Number: "+97250"}}, testTime))
	setPhone("pixel", false)
	if _, err := store.GetConversation(t.Context(), "10"); err != nil {
		t.Errorf("the same phone again: %v", err)
	}
	if contacts, err := store.ListContacts(t.Context(), "dan", 10); err != nil || len(contacts) != 1 {
		t.Errorf("got contacts %v, %v", contacts, err)
	}

	setPhone("another", true)
	if _, err := store.GetConversation(t.Context(), "10"); !errors.Is(err, ErrNotFound) {
		t.Errorf("another phone: %v", err)
	}
	if contactsTime, err := store.ContactsTime(t.Context()); err != nil || !contactsTime.IsZero() {
		t.Errorf("the contacts were copied at %v, %v", contactsTime, err)
	}
}

func TestClearLeavesNothing(t *testing.T) {
	store := openTestStore(t)
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	check(t, store.SetHiddenFromAgents(t.Context(), []string{"10"}, true))
	message := testMessage("m", "10", "the secret", 0)
	message.Attachments = []Attachment{{PartID: "p", MediaID: "media", MediaType: "image/png"}}
	saveTestMessages(t, store, message)
	path, err := store.SaveAttachmentFile(t.Context(), message.ID, message.Attachments[0], []byte("picture"))
	check(t, err)
	check(t, store.Clear(t.Context()))
	if found, err := store.SearchMessages(t.Context(), "secret", "", 10); err != nil || len(found) != 0 {
		t.Errorf("found %v, %v", found, err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the attachment is still there: %v", err)
	}
	check(t, store.SaveConversations(t.Context(), []Conversation{testConversation("10", "Dana", FolderInbox, 0)}))
	if conversation, err := store.GetConversation(t.Context(), "10"); err != nil || conversation.IsHiddenFromAgents {
		t.Errorf("the conversation of the next copy is %+v, %v", conversation, err)
	}
}
