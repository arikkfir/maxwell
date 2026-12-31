package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"

	"cobranch.app/kfirs/maxwell/messages/internal/gmessages"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// handler answers one kind of request.
type handler struct {
	handle func(ctx context.Context, parameters json.RawMessage) (any, error)
	// isInOrder makes the requests that follow wait for this one.
	isInOrder bool
}

func handle[P any](do func(ctx context.Context, parameters P) (any, error)) handler {
	return handler{handle: func(ctx context.Context, raw json.RawMessage) (any, error) {
		var parameters P
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &parameters); err != nil {
				return nil, fmt.Errorf("read the parameters: %w", err)
			}
		}
		return do(ctx, parameters)
	}}
}

func inOrder(h handler) handler {
	h.isInOrder = true
	return h
}

func (s *Server) requestHandlers() map[string]handler {
	return map[string]handler{
		"pair":                handle(s.pair),
		"cancelPairing":       handle(s.stopPairing),
		"connect":             handle(s.connect),
		"unpair":              handle(s.unpair),
		"listConversations":   handle(s.listConversations),
		"getConversation":     handle(s.getConversation),
		"listMessages":        handle(s.listMessages),
		"copyConversation":    handle(s.copyConversation),
		"searchMessages":      handle(s.searchMessages),
		"listContacts":        handle(s.listContacts),
		"startConversation":   handle(s.startConversation),
		"sendMessage":         inOrder(handle(s.sendMessage)),
		"changeConversations": handle(s.changeConversations),
		"deleteMessages":      handle(s.deleteMessages),
		"fetchAttachment":     handle(s.fetchAttachment),
		"muteConversations":   handle(s.muteConversations),

		"startConnectingAgents":  handle(s.startConnectingAgents),
		"finishConnectingAgents": handle(s.finishConnectingAgents),
		"connectAgents":          inOrder(handle(s.connectAgents)),
		"pauseAgents":            inOrder(handle(s.pauseAgents)),
		"disconnectAgents":       handle(s.disconnectAgents),
		"listAgents":             handle(s.listAgents),
		"signOutAgent":           handle(s.signOutAgent),
		"listAgentActivity":      handle(s.listAgentActivity),
		"hideFromAgents":         handle(s.hideFromAgents),
		"showCodesToAgents":      inOrder(handle(s.showCodesToAgents)),
	}
}

type pairParameters struct {
	Cookies map[string]string `json:"cookies"`
	// BotGuardToken is what the script of a browser check answered, on the second try.
	BotGuardToken string `json:"botGuardToken"`
}

// pairResult holds either the script of the browser check that Google asks for, or the session.
type pairResult struct {
	BrowserCheckScript string `json:"browserCheckScript,omitempty"`
	Session            string `json:"session,omitempty"`
}

func (s *Server) pair(ctx context.Context, parameters pairParameters) (any, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	s.pairingLock.Lock()
	s.cancelPairing()
	s.cancelPairing = cancel
	s.pairingLock.Unlock()
	session, err := s.Phone.Pair(ctx, parameters.Cookies, parameters.BotGuardToken, func(emoji string) {
		s.writeEvent(ctx, event{Event: messaging.Event{Kind: eventPairingEmoji}, Emoji: emoji})
	})
	var checkErr *gmessages.BrowserCheckError
	if errors.As(err, &checkErr) {
		return pairResult{BrowserCheckScript: checkErr.Script}, nil
	}
	if err != nil {
		return nil, err
	}
	return pairResult{Session: string(session)}, nil
}

func (s *Server) stopPairing(context.Context, struct{}) (any, error) {
	s.pairingLock.Lock()
	defer s.pairingLock.Unlock()
	s.cancelPairing()
	return nil, nil
}

type connectParameters struct {
	Session string `json:"session"`
}

func (s *Server) connect(ctx context.Context, parameters connectParameters) (any, error) {
	return nil, s.Phone.Connect(ctx, []byte(parameters.Session))
}

// unpairResult holds why the phone couldn't be told, if it couldn't.
type unpairResult struct {
	PhoneProblem string `json:"phoneProblem,omitempty"`
}

// unpair fails only if messages may be left on this Mac.
func (s *Server) unpair(ctx context.Context, _ struct{}) (any, error) {
	var result unpairResult
	if err := s.Phone.Unpair(ctx); err != nil && !errors.Is(err, gmessages.ErrNotPaired) {
		slog.ErrorContext(ctx, "The phone wasn't told that the pairing ended", "err", err)
		result.PhoneProblem = s.explain(err)
	}
	// Whether or not the phone could be told, the owner wants the messages off this Mac.
	return result, s.Service.Forget(ctx)
}

type listConversationsParameters struct {
	Folder     store.Folder `json:"folder"`
	Text       string       `json:"text"`
	OnlyUnread bool         `json:"onlyUnread"`
	Limit      int          `json:"limit"`
}

type listConversationsResult struct {
	Conversations []store.Conversation `json:"conversations"`
	TotalCount    int                  `json:"totalCount"`
}

func (s *Server) listConversations(ctx context.Context, parameters listConversationsParameters) (any, error) {
	filter := store.ConversationFilter{Folder: parameters.Folder, Text: parameters.Text, OnlyUnread: parameters.OnlyUnread}
	conversations, totalCount, err := s.Service.ListConversations(ctx, filter, parameters.Limit)
	return listConversationsResult{conversations, totalCount}, err
}

type getConversationParameters struct {
	ConversationID string `json:"conversationID"`
}

// getConversationResult is empty once the conversation is gone, as when it was deleted on the phone.
type getConversationResult struct {
	Conversation *store.Conversation `json:"conversation,omitempty"`
}

func (s *Server) getConversation(ctx context.Context, parameters getConversationParameters) (any, error) {
	conversation, err := s.Service.GetConversation(ctx, parameters.ConversationID)
	if errors.Is(err, store.ErrNotFound) {
		return getConversationResult{}, nil
	}
	return getConversationResult{&conversation}, err
}

type listMessagesParameters struct {
	ConversationID string `json:"conversationID"`
	Limit          int    `json:"limit"`
	ThroughID      string `json:"throughID"`
}

type listMessagesResult struct {
	Messages []store.Message `json:"messages"`
}

func (s *Server) listMessages(ctx context.Context, parameters listMessagesParameters) (any, error) {
	messages, err := s.Service.ListMessages(ctx, parameters.ConversationID, parameters.Limit, parameters.ThroughID)
	return listMessagesResult{messages}, err
}

type copyConversationParameters struct {
	ConversationID string `json:"conversationID"`
}

func (s *Server) copyConversation(ctx context.Context, parameters copyConversationParameters) (any, error) {
	return nil, s.Service.CopyConversation(ctx, parameters.ConversationID)
}

type searchMessagesParameters struct {
	Text   string       `json:"text"`
	Folder store.Folder `json:"folder"`
	Limit  int          `json:"limit"`
}

type searchMessagesResult struct {
	Messages      []store.Message      `json:"messages"`
	Conversations []store.Conversation `json:"conversations"`
}

func (s *Server) searchMessages(ctx context.Context, parameters searchMessagesParameters) (any, error) {
	messages, conversations, err := s.Service.SearchMessages(ctx, parameters.Text, parameters.Folder, parameters.Limit)
	return searchMessagesResult{messages, conversations}, err
}

type listContactsParameters struct {
	Text  string `json:"text"`
	Limit int    `json:"limit"`
}

type listContactsResult struct {
	Contacts []store.Contact `json:"contacts"`
}

func (s *Server) listContacts(ctx context.Context, parameters listContactsParameters) (any, error) {
	contacts, err := s.Service.ListContacts(ctx, parameters.Text, parameters.Limit)
	return listContactsResult{contacts}, err
}

type startConversationParameters struct {
	Numbers []string `json:"numbers"`
}

func (s *Server) startConversation(ctx context.Context, parameters startConversationParameters) (any, error) {
	return s.Service.StartConversation(ctx, parameters.Numbers)
}

type sendMessageParameters struct {
	RequestID      string `json:"requestID"`
	ConversationID string `json:"conversationID"`
	Text           string `json:"text"`
	ReplyToID      string `json:"replyToID"`
	FilePath       string `json:"filePath"`
}

func (s *Server) sendMessage(ctx context.Context, parameters sendMessageParameters) (any, error) {
	return nil, s.Service.SendMessage(ctx, messaging.OutgoingMessage(parameters))
}

type changeConversationsParameters struct {
	ConversationIDs []string         `json:"conversationIDs"`
	Change          messaging.Change `json:"change"`
}

type batchResult struct {
	Failures []messaging.Failure `json:"failures"`
}

func (s *Server) changeConversations(ctx context.Context, parameters changeConversationsParameters) (any, error) {
	return batchResult{s.Service.ChangeConversations(ctx, parameters.ConversationIDs, parameters.Change)}, nil
}

type deleteMessagesParameters struct {
	MessageIDs []string `json:"messageIDs"`
}

func (s *Server) deleteMessages(ctx context.Context, parameters deleteMessagesParameters) (any, error) {
	return batchResult{s.Service.DeleteMessages(ctx, parameters.MessageIDs)}, nil
}

type fetchAttachmentParameters struct {
	MessageID string `json:"messageID"`
	PartID    string `json:"partID"`
}

type fetchAttachmentResult struct {
	Path string `json:"path"`
}

func (s *Server) fetchAttachment(ctx context.Context, parameters fetchAttachmentParameters) (any, error) {
	path, err := s.Service.FetchAttachment(ctx, parameters.MessageID, parameters.PartID)
	return fetchAttachmentResult{path}, err
}

type muteConversationsParameters struct {
	ConversationIDs []string `json:"conversationIDs"`
	IsMuted         bool     `json:"isMuted"`
}

func (s *Server) muteConversations(ctx context.Context, parameters muteConversationsParameters) (any, error) {
	return nil, s.Service.SetMuted(ctx, parameters.ConversationIDs, parameters.IsMuted)
}
