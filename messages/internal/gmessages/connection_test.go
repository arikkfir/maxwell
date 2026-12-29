package gmessages

import (
	"context"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/google/uuid"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/crypto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// fakeReceiver counts what it is told of.
type fakeReceiver struct {
	mutex            sync.Mutex
	copyRequestCount int
	messageIDs       []string
	removedIDs       []string
	phoneID          string
	connectionCount  int
	// conversationConnectionNumbers are of the connections that told of a conversation.
	conversationConnectionNumbers []any
	// messageDelay is how long handling a message takes.
	messageDelay time.Duration
	// store, if there is one, takes the messages.
	store *store.Store
}

type connectionNumberKey struct{}

func (r *fakeReceiver) ForPhone(ctx context.Context) context.Context {
	r.connectionCount++
	if r.store != nil {
		return r.store.ForPhone(ctx)
	}
	return context.WithValue(ctx, connectionNumberKey{}, r.connectionCount)
}

func (r *fakeReceiver) HandlePhone(_ context.Context, phoneID string) error {
	r.phoneID = phoneID
	return nil
}

func (r *fakeReceiver) HandleConversation(ctx context.Context, _ store.Conversation) error {
	r.conversationConnectionNumbers = append(r.conversationConnectionNumbers, ctx.Value(connectionNumberKey{}))
	return nil
}

func (r *fakeReceiver) HandleConversationRemoved(_ context.Context, conversationID string) error {
	r.removedIDs = append(r.removedIDs, conversationID)
	return nil
}

func (r *fakeReceiver) HandleMessage(ctx context.Context, message store.Message, _ bool) error {
	time.Sleep(r.messageDelay)
	r.messageIDs = append(r.messageIDs, message.ID)
	if r.store == nil {
		return nil
	}
	_, err := r.store.SaveMessage(ctx, message)
	return err
}

func (r *fakeReceiver) HandleMessageRemoved(_ context.Context, _, messageID string) error {
	r.removedIDs = append(r.removedIDs, messageID)
	return nil
}

func (r *fakeReceiver) RequestCopy() { r.copyRequestCount++ }

// startTestRun runs a phone whose client never connects, and answers how to tell it of an event and see what follows.
func startTestRun(t *testing.T) (*fakeReceiver, func(event any) ConnectionState) {
	t.Helper()
	receiver, _, tell := startTestPhone(t)
	return receiver, tell
}

func startTestPhone(t *testing.T) (*fakeReceiver, *Phone, func(event any) ConnectionState) {
	t.Helper()
	receiver := &fakeReceiver{}
	connection := Connection{State: ConnectionStateUnpaired}
	phone := NewPhone(func(context.Context, []byte) {}, func(_ context.Context, changed Connection) { connection = changed })
	phone.client = newClient(libgm.NewAuthData())
	phone.details = map[string]conversationDetails{}
	client := phone.client
	ctx, cancel := context.WithCancel(t.Context())
	go phone.Run(ctx, receiver)
	t.Cleanup(func() {
		cancel()
		synctest.Wait()
	})
	return receiver, phone, func(event any) ConnectionState {
		phone.enqueue(client, event)
		synctest.Wait()
		return connection.State
	}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func alert(alertType gmproto.AlertType) *gmproto.UserAlertEvent {
	return &gmproto.UserAlertEvent{AlertType: alertType}
}

func TestConnectionIsToldAsItChanges(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		receiver, tell := startTestRun(t)
		for _, step := range []struct {
			event any
			want  ConnectionState
		}{
			{connectionStarted{}, ConnectionStateConnecting},
			{alert(gmproto.AlertType_BROWSER_ACTIVE), ConnectionStateConnected},
			{&events.PhoneNotResponding{}, ConnectionStatePhoneOffline},
			{&events.PhoneRespondingAgain{}, ConnectionStateConnected},
			{&events.ListenTemporaryError{}, ConnectionStateOffline},
			{&events.ListenRecovered{}, ConnectionStateConnected},
			{alert(gmproto.AlertType_BROWSER_INACTIVE), ConnectionStateElsewhere},
			{alert(gmproto.AlertType_BROWSER_ACTIVE), ConnectionStateConnected},
			{&events.GaiaLoggedOut{}, ConnectionStateUnpaired},
			{alert(gmproto.AlertType_BROWSER_ACTIVE), ConnectionStateUnpaired},
		} {
			if got := tell(step.event); got != step.want {
				t.Errorf("after %T %v: got %s, want %s", step.event, step.event, got, step.want)
			}
		}
		if receiver.copyRequestCount != 4 {
			t.Errorf("a copy was asked for %d times", receiver.copyRequestCount)
		}
	})
}

func TestASessionThatCannotBeReadLeavesNoPhonePaired(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		_, phone, tell := startTestPhone(t)
		if state := tell(connectionStarted{}); state != ConnectionStateConnecting {
			t.Fatalf("got %s before", state)
		}
		if err := phone.Connect(t.Context(), []byte("no JSON")); err == nil {
			t.Error("got no error")
		}
		if state := tell(nil); state != ConnectionStateUnpaired {
			t.Errorf("got %s", state)
		}
	})
}

func TestWhatIsToldIsTiedToItsConnection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		receiver, tell := startTestRun(t)
		conversation := &gmproto.Conversation{ConversationID: "7", Status: gmproto.ConversationStatus_ACTIVE}
		for _, event := range []any{connectionStarted{}, conversation, conversation, connectionStarted{}, conversation} {
			tell(event)
		}
		if got := receiver.conversationConnectionNumbers; !slices.Equal(got, []any{1, 1, 2}) {
			t.Errorf("got %v", got)
		}
	})
}

func TestWhatIsToldIsAsOfWhenItCame(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		receiver, phone, tell := startTestPhone(t)
		messageStore, err := store.Open(t.Context(), t.TempDir())
		check(t, err)
		defer func() { check(t, messageStore.Close()) }()
		check(t, messageStore.SaveConversations(t.Context(), []store.Conversation{
			{ID: "7", Protocol: store.ProtocolSMS, Folder: store.FolderInbox},
		}))
		receiver.store, receiver.messageDelay = messageStore, time.Second
		tell(connectionStarted{})
		phone.details["7"] = conversationDetails{}
		tellAndDelete := func(messageID string) {
			for _, id := range []string{"slow", messageID} {
				tell(&libgm.WrappedMessage{Message: testMessage(id, gmproto.MessageStatusType_INCOMING_COMPLETE, testTime, "Hi")})
			}
			check(t, messageStore.RemoveMessages(messageStore.ForPhone(t.Context()), []string{messageID}))
			time.Sleep(3 * time.Second)
		}
		tellAndDelete("deleted")
		tellAndDelete("back")
		tell(&libgm.WrappedMessage{Message: testMessage("back", gmproto.MessageStatusType_INCOMING_COMPLETE, testTime, "Hi")})
		time.Sleep(3 * time.Second)
		messages, err := messageStore.ListMessages(t.Context(), "7", 10, "")
		check(t, err)
		if len(receiver.messageIDs) != 5 || len(messages) != 2 || messages[0].ID != "slow" || messages[1].ID != "back" {
			t.Errorf("handled %v, and the store holds %+v", receiver.messageIDs, messages)
		}
	})
}

func TestNothingIsHandledAfterUnpairing(t *testing.T) {
	for name, isPhoneTold := range map[string]bool{"the phone was told": true, "the phone could not be told": false} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				receiver, phone, tell := startTestPhone(t)
				client := phone.client
				client.AuthData.DestRegID = uuid.New()
				client.AuthData.SetCookies(map[string]string{"SID": "s"})
				if !isPhoneTold {
					client.AuthData.PairingID = uuid.New()
					client.AuthData.RequestCrypto = &crypto.AESCTRHelper{}
				}
				tell(connectionStarted{})
				phone.details["7"] = conversationDetails{}
				receiver.messageDelay = time.Second
				message := &libgm.WrappedMessage{Message: testMessage("m", gmproto.MessageStatusType_INCOMING_COMPLETE, testTime, "Hi")}
				phone.enqueue(client, message)
				synctest.Wait()
				if err := phone.Unpair(t.Context()); (err == nil) != isPhoneTold {
					t.Errorf("got error %v", err)
				}
				if len(receiver.messageIDs) != 1 {
					t.Errorf("handled %v by the end of the unpairing", receiver.messageIDs)
				}
				if state := tell(message); state != ConnectionStateUnpaired {
					t.Errorf("the state is %s", state)
				}
				time.Sleep(time.Minute)
				if len(receiver.messageIDs) != 1 {
					t.Errorf("handled %v after it", receiver.messageIDs)
				}
			})
		})
	}
}

func TestAnotherBrowserIsGivenWayForLonger(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		tracker := &connectionTracker{}
		tracker.start()
		tracker.activate()
		time.Sleep(time.Hour)
		waitForActivation := func() time.Duration {
			start := time.Now()
			<-tracker.activationTimes
			return time.Since(start)
		}
		for _, want := range []time.Duration{5 * time.Second, 10 * time.Second, 20 * time.Second} {
			tracker.deactivate()
			if got := waitForActivation(); got != want {
				t.Errorf("waited %s, want %s", got, want)
			}
			tracker.activate()
		}
		time.Sleep(time.Hour)
		tracker.deactivate()
		if got := waitForActivation(); got != minActivationDelay {
			t.Errorf("after a quiet hour, waited %s", got)
		}
	})
}

func TestDeletionsDuringThePhonesSyncAreIgnored(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		receiver, tell := startTestRun(t)
		deleted := &libgm.WrappedMessage{Message: testMessage("m", gmproto.MessageStatusType_MESSAGE_DELETED, testTime)}
		tell(connectionStarted{})
		tell(alert(gmproto.AlertType_MOBILE_DATABASE_SYNC_STARTED))
		tell(deleted)
		if len(receiver.removedIDs) != 0 {
			t.Errorf("removed %v during the sync", receiver.removedIDs)
		}
		tell(alert(gmproto.AlertType_MOBILE_DATABASE_SYNC_COMPLETE))
		tell(deleted)
		if len(receiver.removedIDs) != 1 {
			t.Errorf("removed %v after the sync", receiver.removedIDs)
		}
	})
}

func TestMessageOfAKnownConversationIsHandedOn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		receiver, tell := startTestRun(t)
		tell(connectionStarted{})
		tell(&gmproto.Conversation{ConversationID: "7", Status: gmproto.ConversationStatus_ACTIVE})
		tell(&libgm.WrappedMessage{Message: testMessage("m", gmproto.MessageStatusType_INCOMING_COMPLETE, testTime, "hi")})
		tell(&gmproto.Settings{RCSSettings: &gmproto.RCSSettings{UnknownUUID1: "pixel"}})
		if len(receiver.messageIDs) != 1 || receiver.phoneID != "pixel" {
			t.Errorf("got messages %v, phone %q", receiver.messageIDs, receiver.phoneID)
		}
	})
}
