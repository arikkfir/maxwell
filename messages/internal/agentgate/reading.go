package agentgate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// defaultMessageCount is how many messages of each conversation read_conversations answers when it isn't told.
const defaultMessageCount = 20

type listConversationsBody struct {
	Notice        string            `json:"notice"`
	TotalCount    int               `json:"totalCount"`
	Conversations []json.RawMessage `json:"conversations"`
	NextCursor    string            `json:"nextCursor,omitempty"`
}

func (s *Service) listConversations(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.ListConversationsInput](call)
	if err != nil {
		return nil, err
	}
	after, err := decodeCursor[store.PageKey](input.Cursor)
	if err != nil {
		return nil, err
	}
	agents, filter := s.agents(), filterOf(input.Filter)
	totalCount, err := agents.CountConversations(ctx, filter)
	if err != nil {
		return nil, err
	}
	p := newPage()
	nextCursor, err := fillPage(p, after,
		func(after *store.PageKey, limit int) ([]store.AgentConversation, error) {
			return agents.ListConversations(ctx, filter, input.Order, after, limit)
		},
		func(c store.AgentConversation) store.PageKey { return c.Key(input.Order) },
		func(c store.AgentConversation) (any, error) {
			body := conversationBodyOf(c)
			body.LastMessage = lastMessageOf(c)
			return body, nil
		})
	if err != nil {
		return nil, err
	}
	s.record(ctx, call, "", fmt.Sprintf("Listed %d of %s", len(p.items), counted(totalCount, "conversation")), false)
	return listConversationsBody{untrustedNotice, totalCount, p.items, nextCursor}, nil
}

func filterOf(filter *agenttools.ConversationFilter) agenttools.ConversationFilter {
	if filter == nil {
		return agenttools.ConversationFilter{}
	}
	return *filter
}

// counted is a count with its noun.
func counted(count int, noun string) string {
	if count == 1 {
		return "1 " + noun
	}
	return fmt.Sprintf("%d %ss", count, noun)
}

type readConversationsBody struct {
	Notice        string            `json:"notice"`
	Conversations []json.RawMessage `json:"conversations"`
	NextCursor    string            `json:"nextCursor,omitempty"`
}

// readConversationBody is a conversation with its messages, or with why it has none.
type readConversationBody struct {
	conversationBody
	// Messages are newest first.
	Messages []json.RawMessage `json:"messages"`
}

type missingConversationBody struct {
	ID    string `json:"id"`
	Error string `json:"error"`
}

// readCursor is where the next page of read_conversations starts.
type readCursor struct {
	// Position is of the next conversation among the IDs.
	Position int `json:"position,omitempty"`
	// After is the last conversation that a filter found and that was read to its end.
	After *store.PageKey `json:"after,omitempty"`
	// These are of the next conversation, when part of it was read.
	ConversationID string         `json:"conversationID,omitempty"`
	Before         *store.PageKey `json:"before,omitempty"`
	ReadCount      int            `json:"readCount,omitempty"`
}

// reading is a call of read_conversations as it goes through the conversations.
type reading struct {
	agents store.AgentReader
	input  agenttools.ReadConversationsInput
	place  readCursor
	page   *page
	// What the owner reads of the call.
	names        []string
	messageCount int
}

func (s *Service) readConversations(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.ReadConversationsInput](call)
	if err != nil {
		return nil, err
	}
	if (len(input.ConversationIDs) == 0) == (input.Filter == nil) {
		return nil, refusal("Give either conversationIDs or a filter.")
	}
	place, err := decodeCursor[readCursor](input.Cursor)
	if err != nil {
		return nil, err
	}
	input.ConversationIDs = withoutRepeats(input.ConversationIDs)
	if input.MessagesPerConversation == 0 {
		input.MessagesPerConversation = defaultMessageCount
	}
	r := reading{agents: s.agents(), input: input, page: newPage()}
	if place != nil {
		if place.Position < 0 || place.ReadCount < 0 || place.ReadCount > input.MessagesPerConversation {
			return nil, errOtherCursor
		}
		r.place = *place
	}
	for {
		isMore, err := r.readNext(ctx)
		if err != nil {
			return nil, err
		}
		if !isMore {
			break
		}
	}
	body := readConversationsBody{Notice: untrustedNotice, Conversations: r.page.items}
	if r.place != (readCursor{}) {
		body.NextCursor = encodeCursor(r.place)
	}
	s.record(ctx, call, nameSome(r.names, len(r.names)), "Read "+counted(r.messageCount, "message"), false)
	return body, nil
}

// readNext adds the next conversation to the page. It answers false once the page is full, with the place where the next
// one starts, or once there is no conversation left, with no place.
func (r *reading) readNext(ctx context.Context) (isMore bool, err error) {
	conversation, following, err := r.find(ctx)
	if errors.Is(err, store.ErrNotFound) {
		if following == nil {
			r.place = readCursor{}
			return false, nil
		}
		isAdded, err := r.page.add(missingConversationBody{r.input.ConversationIDs[r.place.Position], string(errNoConversation)})
		if err != nil || !isAdded {
			return false, err
		}
		r.place = *following
		return true, nil
	}
	if err != nil {
		return false, err
	}
	if r.place.ConversationID != conversation.ID {
		// The conversation that was cut off has moved, because a message came.
		r.place.ConversationID, r.place.Before, r.place.ReadCount = "", nil, 0
	}
	isWhole, err := r.addConversation(ctx, conversation)
	if err != nil || !isWhole {
		return false, err
	}
	r.place = *following
	return true, nil
}

// find answers the conversation at the place, and the place after it. With store.ErrNotFound, no place after it means
// that the last conversation was read.
func (r *reading) find(ctx context.Context) (store.AgentConversation, *readCursor, error) {
	if r.input.Filter == nil {
		if r.place.Position >= len(r.input.ConversationIDs) {
			return store.AgentConversation{}, nil, store.ErrNotFound
		}
		conversation, err := r.agents.GetConversation(ctx, r.input.ConversationIDs[r.place.Position])
		return conversation, &readCursor{Position: r.place.Position + 1}, err
	}
	conversations, err := r.agents.ListConversations(ctx, *r.input.Filter, agenttools.OrderNewest, r.place.After, 1)
	if err != nil {
		return store.AgentConversation{}, nil, err
	}
	if len(conversations) == 0 {
		return store.AgentConversation{}, nil, store.ErrNotFound
	}
	key := conversations[0].Key(agenttools.OrderNewest)
	return conversations[0], &readCursor{After: &key}, nil
}

// addConversation adds a conversation with as many of its messages as the page has room for. When that isn't all of them,
// it answers false, and the place names the last one.
func (r *reading) addConversation(ctx context.Context, conversation store.AgentConversation) (isWhole bool, err error) {
	messages, err := r.agents.ListMessages(ctx, conversation.ID, r.input.After, r.input.Before, r.place.Before,
		r.input.MessagesPerConversation-r.place.ReadCount)
	if err != nil {
		return false, err
	}
	body := readConversationBody{conversationBodyOf(conversation), []json.RawMessage{}}
	header, err := encode(body)
	if err != nil {
		return false, err
	}
	byteCount := len(header)
	isWhole = true
	for _, message := range messages {
		content, err := encode(messageBodyOf(message, conversation.Participants))
		if err != nil {
			return false, err
		}
		isFirst := len(r.page.items) == 0 && len(body.Messages) == 0
		if !isFirst && r.page.byteCount+byteCount+len(content) > maxPageByteCount {
			isWhole = false
			break
		}
		body.Messages, byteCount = append(body.Messages, content), byteCount+len(content)+len(",")
		key := store.MessageKey(message)
		r.place.ConversationID, r.place.Before, r.place.ReadCount = conversation.ID, &key, r.place.ReadCount+1
	}
	if !isWhole && len(body.Messages) == 0 {
		return false, nil
	}
	isAdded, err := r.page.add(body)
	if err != nil || !isAdded {
		return false, err
	}
	r.names, r.messageCount = append(r.names, conversation.Name), r.messageCount+len(body.Messages)
	return isWhole, nil
}

type searchMessagesBody struct {
	Notice     string            `json:"notice"`
	Matches    []json.RawMessage `json:"matches"`
	NextCursor string            `json:"nextCursor,omitempty"`
}

// matchBody is a message that a search found. The messages around it are newest first.
type matchBody struct {
	ConversationID   string        `json:"conversationID"`
	ConversationName string        `json:"conversationName"`
	Folder           store.Folder  `json:"folder"`
	Message          messageBody   `json:"message"`
	Before           []messageBody `json:"before,omitempty"`
	After            []messageBody `json:"after,omitempty"`
}

func (s *Service) searchMessages(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.SearchMessagesInput](call)
	if err != nil {
		return nil, err
	}
	before, err := decodeCursor[store.PageKey](input.Cursor)
	if err != nil {
		return nil, err
	}
	agents := s.agents()
	conversations := map[string]store.AgentConversation{}
	p := newPage()
	nextCursor, err := fillPage(p, before,
		func(before *store.PageKey, limit int) ([]store.Message, error) {
			return agents.SearchMessages(ctx, input.Messages, input.Conversations, before, limit)
		},
		store.MessageKey,
		func(message store.Message) (any, error) {
			conversation, isKnown := conversations[message.ConversationID]
			if !isKnown {
				var err error
				if conversation, err = agents.GetConversation(ctx, message.ConversationID); err != nil {
					return nil, err
				}
				conversations[message.ConversationID] = conversation
			}
			return matchBodyOf(ctx, agents, message, conversation, input.SurroundingCount)
		})
	if err != nil {
		return nil, err
	}
	s.record(ctx, call, input.Messages.Text, "Found "+counted(len(p.items), "message"), false)
	return searchMessagesBody{untrustedNotice, p.items, nextCursor}, nil
}

func matchBodyOf(
	ctx context.Context, agents store.AgentReader, message store.Message, conversation store.AgentConversation, surroundingCount int,
) (matchBody, error) {
	body := matchBody{
		ConversationID: conversation.ID, ConversationName: conversation.Name, Folder: conversation.Folder,
		Message: messageBodyOf(message, conversation.Participants),
	}
	if surroundingCount == 0 {
		return body, nil
	}
	before, after, err := agents.ListSurroundingMessages(ctx, message, surroundingCount)
	if err != nil {
		return body, err
	}
	for _, earlier := range before {
		body.Before = append(body.Before, messageBodyOf(earlier, conversation.Participants))
	}
	for _, later := range after {
		body.After = append(body.After, messageBodyOf(later, conversation.Participants))
	}
	return body, nil
}

type listContactsBody struct {
	Notice     string            `json:"notice"`
	Contacts   []json.RawMessage `json:"contacts"`
	NextCursor string            `json:"nextCursor,omitempty"`
}

type contactBody struct {
	ID              string   `json:"id"`
	Name            string   `json:"name"`
	Numbers         []string `json:"numbers"`
	ConversationIDs []string `json:"conversationIDs"`
}

func (s *Service) listContacts(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.ListContactsInput](call)
	if err != nil {
		return nil, err
	}
	after, err := decodeCursor[store.ContactKey](input.Cursor)
	if err != nil {
		return nil, err
	}
	agents := s.agents()
	p := newPage()
	nextCursor, err := fillPage(p, after,
		func(after *store.ContactKey, limit int) ([]store.AgentContact, error) {
			return agents.ListContacts(ctx, input.Queries, after, limit)
		},
		func(c store.AgentContact) store.ContactKey { return store.ContactKey{Name: c.Name, ID: c.ID} },
		func(c store.AgentContact) (any, error) { return contactBody(c), nil })
	if err != nil {
		return nil, err
	}
	s.record(ctx, call, nameSome(input.Queries, len(input.Queries)), "Listed "+counted(len(p.items), "contact"), false)
	return listContactsBody{untrustedNotice, p.items, nextCursor}, nil
}

// withoutRepeats answers the IDs in their order, each once.
func withoutRepeats(ids []string) []string {
	var unique []string
	for _, id := range ids {
		if !slices.Contains(unique, id) {
			unique = append(unique, id)
		}
	}
	return unique
}
