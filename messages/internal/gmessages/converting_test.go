package gmessages

import (
	"fmt"
	"reflect"
	"slices"
	"testing"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

var testTime = time.UnixMicro(1_798_000_000_123_456)

func testParticipant(id, number, name string, isMe, isVisible bool) *gmproto.Participant {
	return &gmproto.Participant{
		ID: &gmproto.SmallInfo{ParticipantID: id, Number: number}, FullName: name, FormattedNumber: "formatted " + number,
		IsMe: isMe, IsVisible: isVisible,
	}
}

func testMessage(id string, status gmproto.MessageStatusType, sentTime time.Time, texts ...string) *gmproto.Message {
	message := &gmproto.Message{
		MessageID: id, ConversationID: "7", ParticipantID: "2", Timestamp: sentTime.UnixMicro(),
		MessageStatus: &gmproto.MessageStatus{Status: status},
	}
	for _, text := range texts {
		message.MessageInfo = append(message.MessageInfo, &gmproto.MessageInfo{
			Data: &gmproto.MessageInfo_MessageContent{MessageContent: &gmproto.MessageContent{Content: text}},
		})
	}
	return message
}

func TestConversationIsReadAsThePhoneShowsIt(t *testing.T) {
	listed := &gmproto.Conversation{
		ConversationID: "7", Name: "Dana", Type: gmproto.ConversationType_RCS, Unread: true, Pinned: true,
		Status: gmproto.ConversationStatus_KEEP_ARCHIVED, LatestMessageID: "m", LastMessageTimestamp: testTime.UnixMicro(),
		LatestMessage: &gmproto.LatestMessage{DisplayContent: "see you", FromMe: 1}, DefaultOutgoingID: "1",
		Participants: []*gmproto.Participant{
			testParticipant("1", "+972500000001", "Me", true, true),
			testParticipant("2", "+972500000002", "Dana", false, true),
			testParticipant("3", "+972500000002", "", false, false),
		},
	}
	got, exists := convertConversation(listed)
	want := store.Conversation{
		ID: "7", Name: "Dana", Protocol: store.ProtocolRCS, Folder: store.FolderArchive, IsUnread: true, IsPinned: true,
		LastMessage: store.LastMessage{ID: "m", Time: store.Timestamp{Time: testTime}, Text: "see you", IsOutgoing: true},
		Participants: []store.Participant{
			{ID: "1", Name: "Me", Number: "+972500000001", FormattedNumber: "formatted +972500000001", IsSelf: true},
			{ID: "2", Name: "Dana", Number: "+972500000002", FormattedNumber: "formatted +972500000002"},
		},
	}
	if !exists || !reflect.DeepEqual(got, want) {
		t.Errorf("got  %+v\nwant %+v", got, want)
	}
	details := convertDetails(listed)
	if details.number != "+972500000002" || details.outgoingID != "1" || details.visibleID("3") != "2" || details.visibleID("2") != "2" {
		t.Errorf("got details %+v", details)
	}
}

func TestFolders(t *testing.T) {
	for status, want := range map[gmproto.ConversationStatus]store.Folder{
		gmproto.ConversationStatus_ACTIVE:         store.FolderInbox,
		gmproto.ConversationStatus_ARCHIVED:       store.FolderArchive,
		gmproto.ConversationStatus_SPAM_FOLDER:    store.FolderSpam,
		gmproto.ConversationStatus_BLOCKED_FOLDER: store.FolderBlocked,
		gmproto.ConversationStatus_DELETED:        "",
		gmproto.ConversationStatus_TRASH_FOLDER:   "",
	} {
		got, exists := convertConversation(&gmproto.Conversation{ConversationID: "7", Status: status})
		if got.Folder != want || exists != (want != "") {
			t.Errorf("%s: got folder %q, exists %t", status, got.Folder, exists)
		}
	}
}

func TestMessageIsReadWhole(t *testing.T) {
	listed := testMessage("m", gmproto.MessageStatusType_INCOMING_COMPLETE, testTime, "first", "second")
	listed.ParticipantID = "3"
	listed.TmpID = "request"
	subject := "a subject"
	listed.Subject = &subject
	listed.ReplyMessage = &gmproto.ReplyMessage{MessageID: "earlier"}
	listed.LinkPreview = &gmproto.LinkPreview{URL: "https://example.com", Title: "Example"}
	partID := "part"
	listed.MessageInfo = append(listed.MessageInfo, &gmproto.MessageInfo{
		ActionMessageID: &partID,
		Data: &gmproto.MessageInfo_MediaContent{MediaContent: &gmproto.MediaContent{
			Format: gmproto.MediaFormats_IMAGE_JPEG, MediaName: "cat.jpg", Size: 9, ThumbnailMediaID: "small",
			ThumbnailDecryptionKey: []byte("key"), Dimensions: &gmproto.Dimensions{Width: 4, Height: 3},
		}},
	})
	listed.Reactions = []*gmproto.ReactionEntry{
		{Data: &gmproto.ReactionData{Type: gmproto.EmojiType_LIKE}, ParticipantIDs: []string{"3", "1"}},
		{Data: &gmproto.ReactionData{Type: gmproto.EmojiType_EMOTIFY}, ParticipantIDs: []string{"1"}},
	}
	got, isShown := convertMessage(listed, conversationDetails{visibleIDs: map[string]string{"3": "2"}})
	want := store.Message{
		ID: "m", ConversationID: "7", SenderID: "2", State: store.MessageStateReceived, SentTime: store.Timestamp{Time: testTime},
		Subject: "a subject", Text: "first\nsecond", ReplyToID: "earlier", RequestID: "request",
		Link: &store.Link{URL: "https://example.com", Title: "Example"},
		Attachments: []store.Attachment{{
			PartID: "part", Name: "cat.jpg", MediaType: "image/jpeg", ByteCount: 9, Width: 4, Height: 3,
			ThumbnailID: "small", ThumbnailKey: []byte("key"),
		}},
		Reactions: []store.Reaction{{SenderID: "2", Emoji: "👍"}, {SenderID: "1", Emoji: "👍"}},
	}
	if !isShown || !reflect.DeepEqual(got, want) {
		t.Errorf("got  %+v\nwant %+v", got, want)
	}
}

func TestStatuses(t *testing.T) {
	for status, want := range map[gmproto.MessageStatusType]store.MessageState{
		gmproto.MessageStatusType_OUTGOING_SENDING:                 store.MessageStateSending,
		gmproto.MessageStatusType_OUTGOING_COMPLETE:                store.MessageStateSent,
		gmproto.MessageStatusType_OUTGOING_DELIVERED:               store.MessageStateDelivered,
		gmproto.MessageStatusType_OUTGOING_DISPLAYED:               store.MessageStateRead,
		gmproto.MessageStatusType_OUTGOING_FAILED_GENERIC:          store.MessageStateFailed,
		gmproto.MessageStatusType_INCOMING_COMPLETE:                store.MessageStateReceived,
		gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING:        store.MessageStateDownloading,
		gmproto.MessageStatusType_INCOMING_YET_TO_MANUAL_DOWNLOAD:  store.MessageStateUndownloaded,
		gmproto.MessageStatusType_TOMBSTONE_PARTICIPANT_LEFT:       store.MessageStateNotice,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_RCS: "",
		gmproto.MessageStatusType_OUTGOING_DRAFT:                   "",
		gmproto.MessageStatusType_MESSAGE_DELETED:                  "",
	} {
		got, isShown := convertMessage(testMessage("m", status, testTime), conversationDetails{})
		if got.State != want || isShown != (want != "") {
			t.Errorf("%s: got %q, shown %t", status, got.State, isShown)
		}
		if isShown && got.IsOutgoing != (status < firstIncomingStatus) {
			t.Errorf("%s: outgoing %t", status, got.IsOutgoing)
		}
	}
	// Every status the protocol names has to fit the store.
	states := []store.MessageState{
		store.MessageStateSending, store.MessageStateFailed, store.MessageStateSent, store.MessageStateDelivered,
		store.MessageStateRead, store.MessageStateDownloading, store.MessageStateUndownloaded, store.MessageStateReceived,
		store.MessageStateNotice,
	}
	for number, name := range gmproto.MessageStatusType_name {
		if state, _ := convertStatus(gmproto.MessageStatusType(number)); !slices.Contains(states, state) {
			t.Errorf("%s: got %q", name, state)
		}
	}
}

func TestPagesGoBackToTheFirstMessage(t *testing.T) {
	const received = gmproto.MessageStatusType_INCOMING_COMPLETE
	at := func(seconds int) time.Time { return testTime.Add(time.Duration(seconds) * time.Second) }
	for _, test := range []struct {
		name     string
		page     *gmproto.ListMessagesResponse
		before   store.HistoryPosition
		wantIDs  string
		wantNext store.HistoryPosition
	}{
		{
			name:     "the newest, without a cursor",
			page:     &gmproto.ListMessagesResponse{Messages: []*gmproto.Message{testMessage("3", received, at(3)), testMessage("2", received, at(2))}},
			wantIDs:  "[3 2]",
			wantNext: store.HistoryPosition{MessageID: "2", Time: at(2)},
		},
		{
			name: "with a cursor",
			page: &gmproto.ListMessagesResponse{
				Messages: []*gmproto.Message{testMessage("3", received, at(3))},
				Cursor:   &gmproto.Cursor{LastItemID: "1", LastItemTimestamp: at(1).UnixMilli()},
			},
			wantIDs:  "[3]",
			wantNext: store.HistoryPosition{MessageID: "1", Time: time.UnixMilli(at(1).UnixMilli())},
		},
		{
			name: "nothing to show on it",
			page: &gmproto.ListMessagesResponse{Messages: []*gmproto.Message{
				testMessage("1", gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_RCS, at(1)),
			}},
			before:   store.HistoryPosition{MessageID: "2", Time: at(2)},
			wantIDs:  "[]",
			wantNext: store.HistoryPosition{MessageID: "1", Time: at(1)},
		},
		{
			name: "the phone repeats what came before",
			page: &gmproto.ListMessagesResponse{Messages: []*gmproto.Message{
				testMessage("3", received, at(3)), testMessage("2", received, at(2)),
			}},
			before:   store.HistoryPosition{MessageID: "2", Time: at(2)},
			wantIDs:  "[]",
			wantNext: store.HistoryPosition{MessageID: "2", Time: at(2), IsComplete: true},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			messages, next := convertPage(test.page, test.before, conversationDetails{})
			ids := []string{}
			for _, message := range messages {
				ids = append(ids, message.ID)
			}
			if fmt.Sprint(ids) != test.wantIDs {
				t.Errorf("got messages %v, want %s", ids, test.wantIDs)
			}
			if next != test.wantNext {
				t.Errorf("got next %+v, want %+v", next, test.wantNext)
			}
		})
	}
}

func TestChangesNameTheOtherSide(t *testing.T) {
	details := conversationDetails{number: "+972500000002"}
	for _, test := range []struct {
		change     messaging.Change
		folder     store.Folder
		wantAction gmproto.ConversationActionStatus
		wantPhone  string
		wantStatus gmproto.ConversationStatus
	}{
		{messaging.ChangeMarkUnread, store.FolderInbox, gmproto.ConversationActionStatus_MARK_UNREAD, "", 0},
		{messaging.ChangeBlock, store.FolderInbox, gmproto.ConversationActionStatus_BLOCK, details.number, 0},
		{messaging.ChangeReportSpam, store.FolderInbox, gmproto.ConversationActionStatus_BLOCK_AND_REPORT, details.number, 0},
		{messaging.ChangeDelete, store.FolderInbox, gmproto.ConversationActionStatus_DELETE, details.number, 0},
		{messaging.ChangeRestore, store.FolderSpam, gmproto.ConversationActionStatus_UNBLOCK, details.number, 0},
		{messaging.ChangeRestore, store.FolderArchive, 0, "", gmproto.ConversationStatus_ACTIVE},
		{messaging.ChangeArchive, store.FolderInbox, 0, "", gmproto.ConversationStatus_ARCHIVED},
	} {
		request := updateRequest(store.Conversation{ID: "7", Folder: test.folder}, details, test.change)
		if request.GetConversationID() != "7" && request.GetUpdateData().GetConversationID() != "7" {
			t.Errorf("%s: the request names no conversation: %v", test.change, request)
		}
		if request.GetAction() != test.wantAction || request.GetDeleteData().GetPhone() != test.wantPhone ||
			request.GetUpdateData().GetStatus() != test.wantStatus {
			t.Errorf("%s: got request %v", test.change, request)
		}
	}
}
