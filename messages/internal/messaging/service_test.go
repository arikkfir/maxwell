package messaging

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const testPageCount = 3

// fakePhone is a phone in memory, which answers pages of testPageCount.
type fakePhone struct {
	mutex         sync.Mutex
	conversations []store.Conversation
	messages      map[string][]store.Message
	contacts      []store.Contact
	contactsErr   error
	sendErr       error
	changeErr     error
	// changeInterval is how long a change to a conversation takes.
	changeInterval time.Duration
	// failingIDs are of the conversations whose messages it won't list.
	failingIDs map[string]bool
	// interruptions are what happens on the Mac while the phone answers a request, by the request's name.
	interruptions map[string]func()
	// requests names every request, in order.
	requests []string
}

func (p *fakePhone) begin(format string, arguments ...any) func() {
	request := fmt.Sprintf(format, arguments...)
	if interrupt := p.interruptions[request]; interrupt != nil {
		delete(p.interruptions, request)
		interrupt()
	}
	p.mutex.Lock()
	p.requests = append(p.requests, request)
	return p.mutex.Unlock
}

func (p *fakePhone) requestCount(request string) int {
	p.mutex.Lock()
	defer p.mutex.Unlock()
	count := 0
	for _, made := range p.requests {
		if made == request {
			count++
		}
	}
	return count
}

func (p *fakePhone) ListConversations(_ context.Context, folder store.Folder, pageToken string) ([]store.Conversation, string, error) {
	defer p.begin("listConversations %s", folder)()
	var inFolder []store.Conversation
	for _, conversation := range p.conversations {
		if conversation.Folder == folder {
			inFolder = append(inFolder, conversation)
		}
	}
	slices.SortFunc(inFolder, func(a, b store.Conversation) int { return b.LastMessage.Time.Compare(a.LastMessage.Time.Time) })
	start, _ := strconv.Atoi(pageToken) // An empty token is the start.
	end := min(start+testPageCount, len(inFolder))
	if end == len(inFolder) {
		return inFolder[start:end], "", nil
	}
	return inFolder[start:end], strconv.Itoa(end), nil
}

func (p *fakePhone) GetConversation(_ context.Context, conversationID string) (store.Conversation, error) {
	defer p.begin("getConversation %s", conversationID)()
	for _, conversation := range p.conversations {
		if conversation.ID == conversationID {
			return conversation, nil
		}
	}
	return store.Conversation{}, store.ErrNotFound
}

func (p *fakePhone) StartConversation(_ context.Context, numbers []string) (store.Conversation, error) {
	defer p.begin("startConversation %v", numbers)()
	return testConversation("new", 0), nil
}

func (p *fakePhone) ChangeConversation(_ context.Context, conversation store.Conversation, change Change) error {
	time.Sleep(p.changeInterval)
	defer p.begin("%s %s", change, conversation.ID)()
	return p.changeErr
}

func (p *fakePhone) ListMessages(
	_ context.Context, conversationID string, before store.HistoryPosition,
) ([]store.Message, store.HistoryPosition, error) {
	defer p.begin("listMessages %s", conversationID)()
	if p.failingIDs[conversationID] {
		return nil, store.HistoryPosition{}, errors.New("no answer")
	}
	newestFirst := slices.Clone(p.messages[conversationID])
	slices.Reverse(newestFirst)
	start := 0
	if before.MessageID != "" {
		start = 1 + slices.IndexFunc(newestFirst, func(m store.Message) bool { return m.ID == before.MessageID })
	}
	page := newestFirst[start:min(start+testPageCount, len(newestFirst))]
	if len(page) == 0 {
		return nil, store.HistoryPosition{IsComplete: true}, nil
	}
	oldest := page[len(page)-1]
	isComplete := start+len(page) == len(newestFirst)
	return page, store.HistoryPosition{MessageID: oldest.ID, Time: oldest.SentTime.Time, IsComplete: isComplete}, nil
}

func (p *fakePhone) SendMessage(_ context.Context, message OutgoingMessage) error {
	defer p.begin("sendMessage %s", message.Text)()
	return p.sendErr
}

func (p *fakePhone) DeleteMessage(_ context.Context, messageID string) error {
	defer p.begin("deleteMessage %s", messageID)()
	return nil
}

func (p *fakePhone) FetchAttachment(_ context.Context, attachment store.Attachment) ([]byte, error) {
	defer p.begin("fetchAttachment %s", attachment.PartID)()
	return []byte("content of " + attachment.MediaID + attachment.ThumbnailID), nil
}

func (p *fakePhone) RequestAttachment(_ context.Context, messageID, partID string) error {
	defer p.begin("requestAttachment %s %s", messageID, partID)()
	return nil
}

func (p *fakePhone) Explain(err error) string { return "explained: " + err.Error() }

func (p *fakePhone) ListContacts(context.Context) ([]store.Contact, error) {
	defer p.begin("listContacts")()
	return p.contacts, p.contactsErr
}

// addMessages puts messages into a conversation of the phone, a second apart, the last one that many minutes ago.
func (p *fakePhone) addMessages(conversationID string, count, minutesAgo int) {
	p.mutex.Lock()
	defer p.mutex.Unlock()
	last := testTime(minutesAgo)
	for i := range count {
		message := testMessage(fmt.Sprintf("%s-%d", conversationID, len(p.messages[conversationID])+1), conversationID, minutesAgo)
		message.SentTime = store.Timestamp{Time: last.Add(time.Duration(i-count+1) * time.Second)}
		p.messages[conversationID] = append(p.messages[conversationID], message)
	}
	conversation := testConversation(conversationID, minutesAgo)
	p.conversations = slices.DeleteFunc(p.conversations, func(c store.Conversation) bool { return c.ID == conversationID })
	p.conversations = append(p.conversations, conversation)
}

func testTime(minutesAgo int) store.Timestamp {
	return store.Timestamp{Time: time.Now().Add(-time.Duration(minutesAgo) * time.Minute).Truncate(time.Microsecond)}
}

func testRequestID(number int) string {
	return fmt.Sprintf("00000000-0000-4000-8000-%012d", number)
}

func testConversation(id string, minutesAgo int) store.Conversation {
	return store.Conversation{
		ID: id, Name: "Person " + id, Protocol: store.ProtocolSMS, Folder: store.FolderInbox,
		LastMessage: store.LastMessage{Time: testTime(minutesAgo)},
	}
}

func testMessage(id, conversationID string, minutesAgo int) store.Message {
	return store.Message{
		ID: id, ConversationID: conversationID, State: store.MessageStateReceived, SentTime: testTime(minutesAgo), Text: "text of " + id,
	}
}

// bench is a Service between a fake phone and a store of its own, and the events it told of.
type bench struct {
	*Service
	phone  *fakePhone
	mutex  sync.Mutex
	events []Event
}

func newBench(t *testing.T) *bench {
	t.Helper()
	messageStore, err := store.Open(t.Context(), t.TempDir())
	check(t, err)
	t.Cleanup(func() { check(t, messageStore.Close()) })
	b := &bench{phone: &fakePhone{messages: map[string][]store.Message{}, failingIDs: map[string]bool{}}}
	b.Service, err = NewService(t.Context(), messageStore, b.phone, func(_ context.Context, event Event) {
		b.mutex.Lock()
		defer b.mutex.Unlock()
		b.events = append(b.events, event)
	})
	check(t, err)
	return b
}

func (b *bench) arrivedIDs() []string {
	b.mutex.Lock()
	defer b.mutex.Unlock()
	ids := []string{}
	for _, event := range b.events {
		if event.Kind == EventMessageArrived {
			ids = append(ids, event.Message.ID)
		}
	}
	return ids
}

func (b *bench) checkMessageCount(t *testing.T, conversationID string, want int) {
	t.Helper()
	messages, err := b.ListMessages(t.Context(), conversationID, 1000, "")
	check(t, err)
	if len(messages) != want {
		t.Errorf("conversation %s: got %d messages, want %d", conversationID, len(messages), want)
	}
}

// sendAll sends messages, and returns once the phone was asked for each.
func (b *bench) sendAll(t *testing.T, messages ...OutgoingMessage) {
	t.Helper()
	for _, message := range messages {
		check(t, b.SendMessage(t.Context(), message))
	}
	ctx, cancel := context.WithCancel(t.Context())
	var run sync.WaitGroup
	run.Go(func() { b.runSending(ctx) })
	for _, message := range messages {
		for b.phone.requestCount("sendMessage "+message.Text) == 0 {
			time.Sleep(time.Millisecond)
		}
	}
	cancel()
	run.Wait()
}

func checkNoFailures(t *testing.T, failures []Failure) {
	t.Helper()
	if len(failures) > 0 {
		t.Errorf("failed: %v", failures)
	}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestCopyBringsEverythingTheFirstTime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		for i, count := range []int{10, 1, 3, 4, 7} {
			b.phone.addMessages(strconv.Itoa(i), count, 60+i)
		}
		b.phone.contacts = []store.Contact{{ID: "c", Name: "Dana", Number: "+972500000000"}}
		check(t, b.copyAll(t.Context()))
		for i, count := range []int{10, 1, 3, 4, 7} {
			b.checkMessageCount(t, strconv.Itoa(i), count)
		}
		contacts, err := b.ListContacts(t.Context(), "dan", 10)
		check(t, err)
		if len(contacts) != 1 {
			t.Errorf("got contacts %v", contacts)
		}
		last := b.events[len(b.events)-1]
		if last.Kind != EventCopyChanged || *last.Copy != (Copy{ConversationCount: 5, CompleteCount: 5}) {
			t.Errorf("the last event is %+v", last)
		}
		if ids := b.arrivedIDs(); len(ids) != 0 {
			t.Errorf("copied messages were told of as new: %v", ids)
		}
	})
}

func TestCopyFillsTheGapOfATimeAway(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.addMessages("quiet", 5, 90)
		b.phone.addMessages("busy", 5, 80)
		check(t, b.copyAll(t.Context()))
		quietRequestCount := b.phone.requestCount("listMessages quiet")
		time.Sleep(time.Hour)
		b.phone.addMessages("busy", 8, 5)
		check(t, b.copyAll(t.Context()))
		b.checkMessageCount(t, "busy", 13)
		if count := b.phone.requestCount("listMessages quiet"); count != quietRequestCount {
			t.Errorf("the conversation without news was listed %d times more", count-quietRequestCount)
		}
		if count := b.phone.requestCount("listContacts"); count != 1 {
			t.Errorf("the contacts were listed %d times", count)
		}
	})
}

func TestCopyRemovesWhatThePhoneNoLongerHas(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.addMessages("kept", 1, 10)
		b.phone.addMessages("deleted", 1, 20)
		check(t, b.copyAll(t.Context()))
		b.phone.conversations = b.phone.conversations[:1]
		time.Sleep(fullCopyInterval + time.Minute)
		check(t, b.copyAll(t.Context()))
		conversations, _, err := b.ListConversations(t.Context(), store.ConversationFilter{}, 10)
		check(t, err)
		if len(conversations) != 1 || conversations[0].ID != "kept" {
			t.Errorf("got conversations %+v", conversations)
		}
	})
}

func TestRunGoesOnPastAConversationThatFails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.addMessages("bad", 5, 10)
		b.phone.addMessages("good", 5, 20)
		b.phone.failingIDs["bad"] = true
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		go b.Run(ctx)
		b.RequestCopy()
		time.Sleep(30 * time.Second)
		if progress, err := b.store.GetCopyProgress(ctx, "good"); err != nil || progress.FilledTime.IsZero() {
			t.Errorf("got the good conversation's progress %+v, %v", progress, err)
		}
		b.phone.mutex.Lock()
		delete(b.phone.failingIDs, "bad")
		b.phone.mutex.Unlock()
		time.Sleep(2 * minCopyRetryInterval)
		b.checkMessageCount(t, "bad", 5)
		b.checkMessageCount(t, "good", 5)
		cancel()
		synctest.Wait()
	})
}

func TestOnlyNewsIsToldOf(t *testing.T) {
	b := newBench(t)
	spam := testConversation("spam", 0)
	spam.Folder = store.FolderSpam
	b.phone.conversations = []store.Conversation{testConversation("a", 0), spam}
	outgoing := testMessage("outgoing", "a", 0)
	outgoing.State, outgoing.IsOutgoing = store.MessageStateSent, true
	downloading := testMessage("picture", "a", 0)
	downloading.State = store.MessageStateDownloading
	for _, handled := range []struct {
		message store.Message
		isOld   bool
	}{
		{testMessage("news", "a", 0), false},
		{testMessage("news", "a", 0), false},
		{testMessage("repeated", "a", 0), true},
		{testMessage("late", "a", 60), false},
		{testMessage("clock behind", "a", 9), false},
		{testMessage("spam", "spam", 0), false},
		{outgoing, false},
		{downloading, false},
		{testMessage("picture", "a", 0), false},
	} {
		check(t, b.HandleMessage(t.Context(), handled.message, handled.isOld))
	}
	if ids := b.arrivedIDs(); !slices.Equal(ids, []string{"news", "clock behind", "picture"}) {
		t.Errorf("told of %v", ids)
	}
	b.checkMessageCount(t, "a", 6)
}

func TestSendingEndsAsThePhoneSays(t *testing.T) {
	for _, test := range []struct {
		name    string
		sendErr error
		want    store.MessageState
	}{
		{"taken", nil, store.MessageStateSending},
		{"refused", errors.New("no SIM"), store.MessageStateFailed},
		{"cut short", fmt.Errorf("no answer: %w", ErrOutcomeUnknown), store.MessageStateUnknown},
	} {
		t.Run(test.name, func(t *testing.T) {
			b := newBench(t)
			b.phone.sendErr = test.sendErr
			check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
			b.sendAll(t, OutgoingMessage{RequestID: testRequestID(1), ConversationID: "a", Text: "hi"})
			messages, err := b.ListMessages(t.Context(), "a", 10, "")
			check(t, err)
			if len(messages) != 1 || messages[0].State != test.want || messages[0].Text != "hi" {
				t.Fatalf("got messages %+v, want one that is %s", messages, test.want)
			}
			echo := testMessage("from-phone", "a", 0)
			echo.State, echo.IsOutgoing, echo.RequestID = store.MessageStateSent, true, testRequestID(1)
			check(t, b.HandleMessage(t.Context(), echo, false))
			messages, err = b.ListMessages(t.Context(), "a", 10, "")
			check(t, err)
			if len(messages) != 1 || messages[0].ID != "from-phone" {
				t.Errorf("after the phone's copy got messages %+v", messages)
			}
		})
	}
}

func TestMessagesGoOutInOrder(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	var outgoing []OutgoingMessage
	var want []string
	for i := range 20 {
		text := strconv.Itoa(i)
		outgoing = append(outgoing, OutgoingMessage{RequestID: testRequestID(i), ConversationID: "a", Text: text})
		want = append(want, "sendMessage "+text)
	}
	b.sendAll(t, outgoing...)
	if !slices.Equal(b.phone.requests, want) {
		t.Errorf("the phone was asked %v", b.phone.requests)
	}
}

func TestSendingAFileShowsItAtOnce(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	directoryPath := t.TempDir()
	for index, file := range []struct{ name, content, mediaType string }{
		{"cat.png", "meow", "image/png"},
		{"cat", "\x89PNG\r\n\x1a\n", "image/png"},
		{"notes", "meow", "text/plain"},
		{"empty", "", "text/plain"},
	} {
		path := filepath.Join(directoryPath, file.name)
		check(t, os.WriteFile(path, []byte(file.content), 0o600))
		check(t, b.SendMessage(t.Context(), OutgoingMessage{RequestID: testRequestID(index), ConversationID: "a", FilePath: path}))
		messages, err := b.ListMessages(t.Context(), "a", 10, "")
		check(t, err)
		if len(messages) != index+1 || len(messages[index].Attachments) != 1 {
			t.Fatalf("got messages %+v", messages)
		}
		got := messages[index].Attachments[0]
		if got.Name != file.name || got.MediaType != file.mediaType || got.ByteCount != int64(len(file.content)) {
			t.Errorf("got attachment %+v, want %+v", got, file)
		}
	}
}

func TestChangesShowAtOnce(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	for _, test := range []struct {
		change   Change
		isUnread bool
		folder   store.Folder
	}{
		{ChangeMarkUnread, true, store.FolderInbox},
		{ChangeMarkRead, false, store.FolderInbox},
		{ChangeArchive, false, store.FolderArchive},
		{ChangeReportSpam, false, store.FolderSpam},
		{ChangeRestore, false, store.FolderInbox},
		{ChangeBlock, false, store.FolderBlocked},
	} {
		checkNoFailures(t, b.ChangeConversations(t.Context(), []string{"a"}, test.change))
		got, err := b.store.GetConversation(t.Context(), "a")
		check(t, err)
		if got.IsUnread != test.isUnread || got.Folder != test.folder {
			t.Errorf("after %s the conversation is %+v", test.change, got)
		}
		if b.phone.requestCount(string(test.change)+" a") != 1 {
			t.Errorf("the phone wasn't asked to %s", test.change)
		}
	}
	checkNoFailures(t, b.ChangeConversations(t.Context(), []string{"a"}, ChangeDelete))
	if _, err := b.store.GetConversation(t.Context(), "a"); !errors.Is(err, store.ErrNotFound) {
		t.Errorf("after the deletion got error %v", err)
	}
}

func TestDeletingAPendingMessageLeavesThePhoneAlone(t *testing.T) {
	b := newBench(t)
	b.phone.sendErr = errors.New("no SIM")
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	b.sendAll(t, OutgoingMessage{RequestID: testRequestID(1), ConversationID: "a", Text: "hi"})
	check(t, b.HandleMessage(t.Context(), testMessage("m", "a", 0), false))
	messages, err := b.ListMessages(t.Context(), "a", 10, "")
	check(t, err)
	for _, message := range messages {
		checkNoFailures(t, b.DeleteMessages(t.Context(), []string{message.ID}))
	}
	b.checkMessageCount(t, "a", 0)
	if got := b.phone.requests; !slices.Equal(got, []string{"sendMessage hi", "deleteMessage m"}) {
		t.Errorf("the phone was asked %v", got)
	}
}

func TestAMessageDeletedWhileItWaitsIsNotSent(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	check(t, b.SendMessage(t.Context(), OutgoingMessage{RequestID: testRequestID(1), ConversationID: "a", Text: "oops"}))
	messages, err := b.ListMessages(t.Context(), "a", 10, "")
	check(t, err)
	checkNoFailures(t, b.DeleteMessages(t.Context(), []string{messages[0].ID}))
	b.sendAll(t, OutgoingMessage{RequestID: testRequestID(2), ConversationID: "a", Text: "hi"})
	if got := b.phone.requests; !slices.Equal(got, []string{"sendMessage hi"}) {
		t.Errorf("the phone was asked %v", got)
	}
}

func TestADeletedMessageDoesNotComeBack(t *testing.T) {
	echo := testMessage("from-phone", "a", 0)
	echo.State, echo.IsOutgoing, echo.RequestID = store.MessageStateSent, true, testRequestID(1)
	for name, comeBack := range map[string]func(t *testing.T, b *bench){
		"live": func(t *testing.T, b *bench) {
			check(t, b.HandleMessage(t.Context(), echo, false))
		},
		"in a copy": func(t *testing.T, b *bench) {
			b.phone.addMessages("a", 1, 2)
			b.phone.messages["a"] = append(b.phone.messages["a"], echo)
			b.phone.conversations[0].LastMessage.Time = echo.SentTime
			check(t, b.copyAll(t.Context()))
		},
	} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			b.phone.sendErr = fmt.Errorf("no answer: %w", ErrOutcomeUnknown)
			check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
			b.sendAll(t, OutgoingMessage{RequestID: testRequestID(1), ConversationID: "a", Text: "oops"})
			messages, err := b.ListMessages(t.Context(), "a", 10, "")
			check(t, err)
			checkNoFailures(t, b.DeleteMessages(t.Context(), []string{messages[0].ID}))
			comeBack(t, b)
			if _, err := b.store.GetMessage(t.Context(), "from-phone"); !errors.Is(err, store.ErrNotFound) {
				t.Errorf("the deleted message: %v", err)
			}
			if b.phone.requestCount("deleteMessage from-phone") != 1 {
				t.Errorf("the phone wasn't asked to delete it: %v", b.phone.requests)
			}
		})
	}
}

func TestAMessageNeedsAnIDOfItsOwn(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	for _, requestID := range []string{"", "1"} {
		if err := b.SendMessage(t.Context(), OutgoingMessage{RequestID: requestID, ConversationID: "a", Text: "hi"}); err == nil {
			t.Errorf("request ID %q was taken", requestID)
		}
	}
	b.checkMessageCount(t, "a", 0)
}

func TestContactsDoNotHoldUpTheMessages(t *testing.T) {
	b := newBench(t)
	b.phone.contactsErr = errors.New("no answer")
	b.phone.addMessages("a", 5, 5)
	if err := b.copyAll(t.Context()); !errors.Is(err, b.phone.contactsErr) {
		t.Errorf("got error %v", err)
	}
	b.checkMessageCount(t, "a", 5)
}

func TestAttachmentIsFetchedOnce(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	message := testMessage("m", "a", 0)
	message.Attachments = []store.Attachment{{PartID: "p", ThumbnailID: "small", MediaType: "image/jpeg"}}
	checkContent := func(want string) {
		t.Helper()
		path, err := b.FetchAttachment(t.Context(), "m", "p")
		check(t, err)
		content, err := os.ReadFile(path)
		check(t, err)
		if string(content) != want {
			t.Errorf("got %q, want %q", content, want)
		}
	}
	check(t, b.HandleMessage(t.Context(), message, false))
	checkContent("content of small")
	checkContent("content of small")
	if b.phone.requestCount("requestAttachment m p") != 1 {
		t.Error("the phone wasn't asked once for the whole picture")
	}
	message.Attachments[0].MediaID = "large"
	check(t, b.HandleMessage(t.Context(), message, false))
	checkContent("content of largesmall")
	checkContent("content of largesmall")
	if count := b.phone.requestCount("fetchAttachment p"); count != 2 {
		t.Errorf("the phone was asked for the content %d times, want 2", count)
	}
}

func TestAnAttachmentIsNoProblemBeforeThePhoneUploadsIt(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	message := testMessage("m", "a", 0)
	message.Attachments = []store.Attachment{{PartID: "p", MediaType: "image/jpeg"}}
	check(t, b.HandleMessage(t.Context(), message, false))
	path, err := b.FetchAttachment(t.Context(), "m", "p")
	check(t, err)
	if path != "" {
		t.Errorf("got path %q of a picture that isn't there yet", path)
	}
	if b.phone.requestCount("requestAttachment m p") != 1 {
		t.Error("the phone wasn't asked for the picture")
	}
	message.Attachments[0].MediaID = "large"
	check(t, b.HandleMessage(t.Context(), message, false))
	if path, err = b.FetchAttachment(t.Context(), "m", "p"); err != nil || path == "" {
		t.Errorf("got path %q and error %v once the picture is there", path, err)
	}
}

func TestAnotherPhoneBeginsAnew(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.addMessages("old", 2, 10)
		check(t, b.HandlePhone(t.Context(), "pixel"))
		check(t, b.copyAll(t.Context()))
		b.phone.conversations = nil
		b.phone.addMessages("new", 2, 200)
		check(t, b.HandlePhone(t.Context(), "another"))
		if len(b.copyRequests) != 1 {
			t.Error("no copy is due")
		}
		<-b.copyRequests
		check(t, b.copyAll(t.Context()))
		b.checkMessageCount(t, "old", 0)
		b.checkMessageCount(t, "new", 2)
	})
}

func TestAnEmptiedStoreIsToldOfWhateverFailsAfter(t *testing.T) {
	for name, reset := range map[string]func(b *bench) error{
		"unpaired":      func(b *bench) error { return b.Forget(t.Context()) },
		"another phone": func(b *bench) error { return b.HandlePhone(t.Context(), "another") },
	} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			check(t, b.HandlePhone(t.Context(), "pixel"))
			// The open database goes on in a directory that moved, while the attachments' directory can't be made again.
			directoryPath := filepath.Dir(filepath.Dir(b.store.AttachmentPath(store.Attachment{MediaID: "m"})))
			check(t, os.Rename(directoryPath, directoryPath+"-moved"))
			resetErr := reset(b)
			check(t, os.Rename(directoryPath+"-moved", directoryPath))
			if !errors.Is(resetErr, os.ErrNotExist) || len(b.events) != 1 || b.events[0].Kind != EventStoreEmptied {
				t.Errorf("got error %v, and events %v", resetErr, b.events)
			}
		})
	}
}

func TestAConversationThatComesBackStaysMuted(t *testing.T) {
	for name, isHeldWhenMuted := range map[string]bool{"muted before it went": true, "muted while it was gone": false} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			if isHeldWhenMuted {
				check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
			}
			check(t, b.SetMuted(t.Context(), []string{"a"}, true))
			check(t, b.HandleConversationRemoved(t.Context(), "a"))
			b.phone.conversations = []store.Conversation{testConversation("a", 0)}
			check(t, b.HandleMessage(t.Context(), testMessage("m", "a", 0), false))
			last := b.events[len(b.events)-1]
			if last.Kind != EventMessageArrived || !last.Conversation.IsMuted {
				t.Errorf("the last event is %+v", last)
			}
		})
	}
}

func TestAnEmptiedStoreStaysEmpty(t *testing.T) {
	copyAll := func(ctx context.Context, b *bench) error { return b.copyAll(ctx) }
	resets := map[string]func(ctx context.Context, b *bench) error{
		"unpaired":      func(ctx context.Context, b *bench) error { return b.Forget(ctx) },
		"another phone": func(ctx context.Context, b *bench) error { return b.HandlePhone(ctx, "another") },
	}
	for request, do := range map[string]func(ctx context.Context, b *bench) error{
		"listConversations inbox": copyAll,
		"listContacts":            copyAll,
		"listMessages a":          copyAll,
		"startConversation [1]": func(ctx context.Context, b *bench) error {
			_, err := b.StartConversation(ctx, []string{"1"})
			return err
		},
		"getConversation b": func(ctx context.Context, b *bench) error {
			return b.HandleMessage(b.ForPhone(ctx), testMessage("b-1", "b", 0), false)
		},
		"fetchAttachment p": func(ctx context.Context, b *bench) error {
			_, err := b.FetchAttachment(ctx, "m", "p")
			return err
		},
	} {
		for name, reset := range resets {
			t.Run(request+" "+name, func(t *testing.T) {
				b := newBench(t)
				b.phone.addMessages("a", 2, 5)
				b.phone.addMessages("b", 2, 5)
				b.phone.contacts = []store.Contact{{ID: "c", Name: "Dana", Number: "+972500000000"}}
				check(t, b.HandlePhone(t.Context(), "pixel"))
				check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
				message := testMessage("m", "a", 0)
				message.Attachments = []store.Attachment{{PartID: "p", MediaID: "large"}}
				check(t, b.HandleMessage(t.Context(), message, false))
				b.phone.interruptions = map[string]func(){request: func() { check(t, reset(t.Context(), b)) }}
				if err := do(t.Context(), b); !errors.Is(err, store.ErrPhoneChanged) {
					t.Errorf("got error %v", err)
				}
				_, conversationCount, err := b.ListConversations(t.Context(), store.ConversationFilter{}, 10)
				check(t, err)
				contacts, err := b.ListContacts(t.Context(), "", 10)
				check(t, err)
				if conversationCount+len(contacts) != 0 {
					t.Errorf("the store holds %d conversations and %d contacts", conversationCount, len(contacts))
				}
				if _, err := os.Stat(b.store.AttachmentPath(message.Attachments[0])); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("the attachment's file: %v", err)
				}
			})
		}
	}
}

func TestWhatWasDeletedMeanwhileStaysDeleted(t *testing.T) {
	deleteMessage := func(t *testing.T, b *bench) { checkNoFailures(t, b.DeleteMessages(t.Context(), []string{"a-1"})) }
	deleteConversation := func(t *testing.T, b *bench) {
		checkNoFailures(t, b.ChangeConversations(t.Context(), []string{"a"}, ChangeDelete))
	}
	copyAll := func(t *testing.T, b *bench, request string, remove func(*testing.T, *bench)) {
		b.phone.interruptions = map[string]func(){request: func() { remove(t, b) }}
		check(t, b.copyAll(t.Context()))
	}
	for name, test := range map[string]struct {
		remove            func(t *testing.T, b *bench)
		hear              func(t *testing.T, b *bench, remove func(*testing.T, *bench))
		wantMessageIDs    []string
		wantConversations int
	}{
		"a message in the newest page": {deleteMessage, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			copyAll(t, b, "listMessages a", remove)
		}, []string{"a-2"}, 1},
		"a message in an older page": {deleteMessage, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			b.phone.addMessages("a", testPageCount-1, 1)
			check(t, b.HandleConversation(t.Context(), b.phone.conversations[0]))
			check(t, b.CopyConversation(t.Context(), "a"))
			copyAll(t, b, "listMessages a", remove)
		}, []string{"a-2", "a-3", "a-4"}, 1},
		"a message that waited to be handled": {deleteMessage, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			ctx := b.ForPhone(t.Context())
			remove(t, b)
			check(t, b.HandleMessage(ctx, b.phone.messages["a"][0], false))
		}, []string{}, 1},
		"a conversation in a page": {deleteConversation, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			copyAll(t, b, "listConversations inbox", remove)
		}, []string{}, 0},
		"the messages of a conversation": {deleteConversation, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			copyAll(t, b, "listMessages a", remove)
		}, []string{}, 0},
		"a conversation that waited to be handled": {deleteConversation, func(t *testing.T, b *bench, remove func(*testing.T, *bench)) {
			ctx := b.ForPhone(t.Context())
			remove(t, b)
			check(t, b.HandleConversation(ctx, b.phone.conversations[0]))
			check(t, b.HandleMessage(ctx, b.phone.messages["a"][0], false))
		}, []string{}, 0},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				b := newBench(t)
				b.phone.addMessages("a", 2, 5)
				check(t, b.HandleConversation(t.Context(), b.phone.conversations[0]))
				check(t, b.HandleMessage(t.Context(), b.phone.messages["a"][0], false))
				test.hear(t, b, test.remove)
				_, conversationCount, err := b.ListConversations(t.Context(), store.ConversationFilter{}, 10)
				check(t, err)
				messages, err := b.ListMessages(t.Context(), "a", 10, "")
				check(t, err)
				messageIDs := []string{}
				for _, message := range messages {
					messageIDs = append(messageIDs, message.ID)
				}
				if conversationCount != test.wantConversations || !slices.Equal(messageIDs, test.wantMessageIDs) {
					t.Errorf("the store holds %d conversations, and messages %v", conversationCount, messageIDs)
				}
			})
		})
	}
}

func TestAMessageDeletedAsItsCopyComesDoesNotComeBack(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.sendErr = fmt.Errorf("no answer: %w", ErrOutcomeUnknown)
		check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
		b.phone.addMessages("a", 1, 2)
		for number := range 2 {
			b.sendAll(t, OutgoingMessage{RequestID: testRequestID(number), ConversationID: "a", Text: "oops " + strconv.Itoa(number)})
			echo := testMessage("from-phone-"+strconv.Itoa(number), "a", 0)
			echo.State, echo.IsOutgoing, echo.RequestID = store.MessageStateSent, true, testRequestID(number)
			b.phone.messages["a"] = append(b.phone.messages["a"], echo)
			b.phone.conversations[0].LastMessage.Time = echo.SentTime
		}
		messages, err := b.ListMessages(t.Context(), "a", 10, "")
		check(t, err)
		deleteAt := func(index int) { checkNoFailures(t, b.DeleteMessages(t.Context(), []string{messages[index].ID})) }
		deleteAt(0)
		b.phone.interruptions = map[string]func(){"deleteMessage from-phone-0": func() { deleteAt(1) }}
		check(t, b.copyAll(t.Context()))
		b.checkMessageCount(t, "a", 1)
	})
}

func TestAPageDoesNotUndoWhatCameAfterIt(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.addMessages("a", 2, 5)
		check(t, b.HandleConversation(t.Context(), b.phone.conversations[0]))
		edited := b.phone.messages["a"][0]
		edited.Text = "edited"
		b.phone.interruptions = map[string]func(){
			"listConversations inbox": func() { checkNoFailures(t, b.ChangeConversations(t.Context(), []string{"a"}, ChangeArchive)) },
			"listMessages a":          func() { check(t, b.HandleMessage(b.ForPhone(t.Context()), edited, false)) },
		}
		check(t, b.copyAll(t.Context()))
		conversation, err := b.GetConversation(t.Context(), "a")
		check(t, err)
		messages, err := b.ListMessages(t.Context(), "a", 10, "")
		check(t, err)
		if conversation.Folder != store.FolderArchive || len(messages) != 2 || messages[0].Text != "edited" {
			t.Errorf("got folder %s and messages %+v", conversation.Folder, messages)
		}
	})
}

func TestAnEarlierConnectionIsNotHeard(t *testing.T) {
	for name, tell := range map[string]func(ctx context.Context, b *bench) error{
		"a phone": func(ctx context.Context, b *bench) error { return b.HandlePhone(ctx, "pixel") },
		"a conversation": func(ctx context.Context, b *bench) error {
			return b.HandleConversation(ctx, testConversation("b", 0))
		},
		"a removed conversation": func(ctx context.Context, b *bench) error { return b.HandleConversationRemoved(ctx, "a") },
		"a message": func(ctx context.Context, b *bench) error {
			return b.HandleMessage(ctx, testMessage("n", "a", 0), false)
		},
		"a removed message": func(ctx context.Context, b *bench) error { return b.HandleMessageRemoved(ctx, "a", "m") },
	} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			earlier := b.ForPhone(t.Context())
			check(t, b.HandlePhone(earlier, "pixel"))
			check(t, b.Forget(t.Context()))
			later := b.ForPhone(t.Context())
			check(t, b.HandlePhone(later, "another"))
			check(t, b.HandleConversation(later, testConversation("a", 5)))
			check(t, b.HandleMessage(later, testMessage("m", "a", 5), false))
			if err := tell(earlier, b); !errors.Is(err, store.ErrPhoneChanged) {
				t.Errorf("got error %v", err)
			}
			_, conversationCount, err := b.ListConversations(t.Context(), store.ConversationFilter{}, 10)
			check(t, err)
			messages, err := b.ListMessages(t.Context(), "a", 10, "")
			check(t, err)
			if conversationCount != 1 || len(messages) != 1 || messages[0].ID != "m" {
				t.Errorf("the store holds %d conversations, and messages %v of the later phone's", conversationCount, messages)
			}
		})
	}
}

func TestAConnectionGoesOnAfterItNamesAnotherPhone(t *testing.T) {
	b := newBench(t)
	check(t, b.HandlePhone(t.Context(), "pixel"))
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	connection := b.ForPhone(t.Context())
	check(t, b.HandlePhone(connection, "another"))
	check(t, b.HandleConversation(connection, testConversation("b", 5)))
	conversations, _, err := b.ListConversations(t.Context(), store.ConversationFilter{}, 10)
	check(t, err)
	if len(conversations) != 1 || conversations[0].ID != "b" {
		t.Errorf("the store holds %v", conversations)
	}
}

func TestAnAttachmentThatWasReplacedMeanwhileIsNotKept(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	message := testMessage("m", "a", 0)
	message.Attachments = []store.Attachment{{PartID: "p", MediaID: "old"}}
	check(t, b.HandleMessage(t.Context(), message, false))
	replaced := message
	replaced.Attachments = []store.Attachment{{PartID: "p", MediaID: "new"}}
	b.phone.interruptions = map[string]func(){
		"fetchAttachment p": func() { check(t, b.HandleMessage(t.Context(), replaced, false)) },
	}
	if _, err := b.FetchAttachment(t.Context(), "m", "p"); !errors.Is(err, store.ErrNotFound) {
		t.Errorf("got error %v", err)
	}
	files, err := os.ReadDir(filepath.Dir(b.store.AttachmentPath(message.Attachments[0])))
	check(t, err)
	if len(files) != 0 {
		t.Errorf("kept %v", files)
	}
}

func TestABatchMakesSeveralChangesAtATime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		b := newBench(t)
		b.phone.changeInterval = time.Second
		ids := []string{}
		for index := range 2*MaxParallelChangeCount + 1 {
			ids = append(ids, strconv.Itoa(index))
			check(t, b.HandleConversation(t.Context(), testConversation(ids[index], 5)))
		}
		startTime := time.Now()
		checkNoFailures(t, b.ChangeConversations(t.Context(), ids, ChangeArchive))
		if duration := time.Since(startTime); duration != 3*time.Second {
			t.Errorf("took %s", duration)
		}
		_, archivedCount, err := b.ListConversations(t.Context(), store.ConversationFilter{Folder: store.FolderArchive}, 100)
		check(t, err)
		if archivedCount != len(ids) {
			t.Errorf("archived %d of %d", archivedCount, len(ids))
		}
	})
}

func TestReadingShowsBeforeThePhoneConfirmsIt(t *testing.T) {
	for name, test := range map[string]struct {
		changeErr error
		isUnread  bool
	}{
		"confirmed": {nil, false},
		"refused":   {errors.New("still unread"), true},
	} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			unread := testConversation("a", 5)
			unread.IsUnread = true
			check(t, b.HandleConversation(t.Context(), unread))
			b.phone.changeErr = test.changeErr
			b.phone.interruptions = map[string]func(){"markRead a": func() {
				if conversation, err := b.GetConversation(t.Context(), "a"); err != nil || conversation.IsUnread {
					t.Errorf("while the phone is asked: %+v, %v", conversation, err)
				}
			}}
			failures := b.ChangeConversations(t.Context(), []string{"a"}, ChangeMarkRead)
			conversation, err := b.GetConversation(t.Context(), "a")
			check(t, err)
			if (len(failures) > 0) != (test.changeErr != nil) || conversation.IsUnread != test.isUnread {
				t.Errorf("got failures %v, and the conversation %+v", failures, conversation)
			}
		})
	}
}

func TestABatchGoesOnPastAFailure(t *testing.T) {
	b := newBench(t)
	check(t, b.HandleConversation(t.Context(), testConversation("a", 5)))
	failures := b.ChangeConversations(t.Context(), []string{"missing", "a"}, ChangeArchive)
	if len(failures) != 1 || failures[0].ID != "missing" || b.phone.requestCount("archive a") != 1 {
		t.Errorf("got failures %v, and the phone was asked %v", failures, b.phone.requests)
	}
}

func TestSearchAnswersTheConversationsToo(t *testing.T) {
	b := newBench(t)
	b.phone.addMessages("a", 2, 5)
	b.phone.addMessages("b", 1, 6)
	check(t, b.copyAll(t.Context()))
	messages, conversations, err := b.SearchMessages(t.Context(), "text", "", 10)
	check(t, err)
	if len(messages) != 3 || len(conversations) != 2 {
		t.Errorf("got %d messages of %d conversations", len(messages), len(conversations))
	}
}

// The window lists as far as the owner scrolls, so a limit of the helper's own would hide the rest.
func TestAListIsAsLongAsItIsAskedToBe(t *testing.T) {
	const itemCount = 1200
	b := newBench(t)
	savedConversations, savedMessages := []store.Conversation{}, []store.Message{}
	for i := range itemCount {
		savedConversations = append(savedConversations, testConversation(strconv.Itoa(i), i))
		savedMessages = append(savedMessages, testMessage(fmt.Sprintf("m-%d", i), "0", i))
	}
	check(t, b.store.SaveConversations(t.Context(), savedConversations))
	check(t, b.store.SaveOlderMessages(t.Context(), "0", savedMessages, store.HistoryPosition{}))
	conversations, _, err := b.ListConversations(t.Context(), store.ConversationFilter{}, itemCount)
	check(t, err)
	messages, err := b.ListMessages(t.Context(), "0", itemCount, "")
	check(t, err)
	if len(conversations) != itemCount || len(messages) != itemCount {
		t.Errorf("got %d conversations and %d messages", len(conversations), len(messages))
	}
}

func TestANegativeLimitAnswersNothing(t *testing.T) {
	b := newBench(t)
	b.phone.addMessages("a", 2, 5)
	b.phone.contacts = []store.Contact{{ID: "c", Name: "Dana", Number: "+972500000000"}}
	check(t, b.copyAll(t.Context()))
	conversations, _, err := b.ListConversations(t.Context(), store.ConversationFilter{}, -1)
	check(t, err)
	messages, err := b.ListMessages(t.Context(), "a", -1, "")
	check(t, err)
	foundMessages, _, err := b.SearchMessages(t.Context(), "text", "", -1)
	check(t, err)
	contacts, err := b.ListContacts(t.Context(), "", -1)
	check(t, err)
	if count := len(conversations) + len(messages) + len(foundMessages) + len(contacts); count != 0 {
		t.Errorf("got %d items", count)
	}
}
