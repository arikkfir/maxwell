package gmessages

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// runner is one Run: what it knows of the connection, and who gets its news.
type runner struct {
	*Phone
	receiver Receiver
	tracker  connectionTracker
	// While the phone rebuilds its database, it tells of messages as deleted that aren't.
	isPhoneSyncing bool
}

// sessionChanged is a session as it was right after libgm renewed it.
type sessionChanged struct {
	session []byte
	err     error
}

// enqueue takes an event of libgm, which waits for it to return.
func (p *Phone) enqueue(client *libgm.Client, event any) {
	if _, isRefreshed := event.(*events.AuthTokenRefreshed); isRefreshed {
		// Only now does nobody else write to it.
		session, err := json.Marshal(client.AuthData)
		event = sessionChanged{session, err}
	}
	p.events.add(client, event)
}

// Run hands the receiver what happens on the phone, and keeps the phone serving this Mac, until its context ends.
func (p *Phone) Run(ctx context.Context, receiver Receiver) {
	r := &runner{Phone: p, receiver: receiver}
	phoneCtx := ctx
	for {
		connection := r.tracker.connection()
		select {
		case <-ctx.Done():
			return
		case <-p.events.ready:
			for _, event := range p.events.takeAll() {
				if _, isStart := event.event.(connectionStarted); isStart {
					phoneCtx = receiver.ForPhone(ctx)
				}
				r.handle(store.AsOf(phoneCtx, event.moment), event)
			}
		case <-r.tracker.activationTimes:
			r.activate(ctx)
		}
		if changed := r.tracker.connection(); changed != connection {
			slog.InfoContext(ctx, "The connection to the phone changed", "state", changed.State, "reason", changed.Reason)
			p.notify(ctx, changed)
		}
	}
}

// activate asks the phone to serve this Mac rather than another browser. The phone answers with an alert.
func (r *runner) activate(ctx context.Context) {
	r.tracker.scheduleActivation()
	client, err := r.connectedClient()
	if err == nil {
		err = client.SetActiveSession(ctx)
	}
	if err != nil {
		slog.WarnContext(ctx, "Could not ask the phone to serve this Mac", "err", err)
	}
}

func (r *runner) handle(ctx context.Context, queued clientEvent) {
	if ended, isEnd := queued.event.(connectionEnded); isEnd && ended.handled != nil {
		defer close(ended.handled)
	}
	client, err := r.connectedClient()
	if err != nil || client != queued.client {
		return
	}
	switch event := queued.event.(type) {
	case connectionStarted:
		r.isPhoneSyncing = false
		r.tracker.start()
	case connectionEnded:
		r.end(event.reason)
	case sessionChanged:
		if event.err != nil {
			slog.ErrorContext(ctx, "Could not write the session", "err", event.err)
			return
		}
		r.saveSession(ctx, event.session)
	case *events.GaiaLoggedOut, *gmproto.RevokePairData:
		r.end("The Pixel ended the pairing.")
	case *events.ListenFatalError:
		slog.ErrorContext(ctx, "The connection to Google ended", "err", event.Error)
		r.end(endReason(event.Error))
	case *events.PingFailed:
		if errors.Is(event.Error, events.ErrRequestedEntityNotFound) {
			r.end(endReason(event.Error))
		}
	case *events.ListenTemporaryError:
		r.tracker.isOffline = true
	case *events.PhoneNotResponding:
		r.tracker.isPhoneOffline = true
	case *events.ListenRecovered, *events.PhoneRespondingAgain:
		r.tracker.recover()
		r.receiver.RequestCopy()
	case *events.NoDataReceived:
		r.receiver.RequestCopy()
	default:
		r.handleData(ctx, queued.event)
	}
}

// handleData handles what the phone itself tells of. What fails, the copy that is then due makes up for.
func (r *runner) handleData(ctx context.Context, event any) {
	var err error
	switch event := event.(type) {
	case *gmproto.UserAlertEvent:
		r.handleAlert(event.GetAlertType())
	case *gmproto.Settings:
		err = r.handleSettings(ctx, event)
	case *gmproto.Conversation:
		r.keepDetails(event)
		if conversation, exists := convertConversation(event); exists {
			err = r.receiver.HandleConversation(ctx, conversation)
		} else {
			err = r.receiver.HandleConversationRemoved(ctx, event.GetConversationID())
		}
	case *libgm.WrappedMessage:
		err = r.handleMessage(ctx, event)
	}
	if errors.Is(err, store.ErrPhoneChanged) {
		return
	}
	if err != nil {
		slog.ErrorContext(ctx, "Could not handle what the phone told of", "err", err)
		r.receiver.RequestCopy()
	}
}

func (r *runner) handleAlert(alert gmproto.AlertType) {
	switch alert {
	case gmproto.AlertType_BROWSER_ACTIVE:
		r.tracker.activate()
		r.receiver.RequestCopy()
	case gmproto.AlertType_BROWSER_INACTIVE, gmproto.AlertType_BROWSER_INACTIVE_FROM_TIMEOUT,
		gmproto.AlertType_BROWSER_INACTIVE_FROM_INACTIVITY:
		r.tracker.deactivate()
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_STARTED:
		r.isPhoneSyncing = true
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_COMPLETE:
		r.isPhoneSyncing = false
		r.receiver.RequestCopy()
	}
}

func (r *runner) handleSettings(ctx context.Context, settings *gmproto.Settings) error {
	if len(settings.GetSIMCards()) > 0 {
		payloads := map[string]*gmproto.SIMPayload{}
		for _, sim := range settings.GetSIMCards() {
			payloads[sim.GetSIMParticipant().GetID()] = sim.GetSIMData().GetSIMPayload()
		}
		r.mutex.Lock()
		r.simPayloads = payloads
		r.mutex.Unlock()
	}
	if phoneID := settings.GetRCSSettings().GetUnknownUUID1(); phoneID != "" {
		return r.receiver.HandlePhone(ctx, phoneID)
	}
	return nil
}

func (r *runner) handleMessage(ctx context.Context, event *libgm.WrappedMessage) error {
	if isDeleted(event.GetMessageStatus().GetStatus()) {
		if r.isPhoneSyncing {
			return nil
		}
		return r.receiver.HandleMessageRemoved(ctx, event.GetConversationID(), event.GetMessageID())
	}
	details, err := r.detailsOf(ctx, event.GetConversationID())
	if err != nil {
		return err
	}
	message, isShown := convertMessage(event.Message, details)
	if !isShown {
		return nil
	}
	return r.receiver.HandleMessage(ctx, message, event.IsOld)
}

func (r *runner) end(reason string) {
	r.Disconnect()
	r.tracker.end(reason)
}
