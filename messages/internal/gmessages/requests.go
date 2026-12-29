package gmessages

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

var _ messaging.Phone = (*Phone)(nil)

const (
	conversationPageCount = 100
	messagePageCount      = 50
	readCheckInterval     = 500 * time.Millisecond
	readTimeout           = 15 * time.Second
	// Google Messages itself takes no file above 100 MB.
	maxAttachmentByteCount = 105 << 20
)

// The phone refuses a message now and then that it takes a little later.
var sendRetryIntervals = []time.Duration{3 * time.Second, 8 * time.Second, 20 * time.Second}

var (
	errRefused      = errors.New("the Pixel refused")
	errStillUnread  = errors.New("the Pixel still shows it as unread")
	errFileTooLarge = fmt.Errorf("the file to send is larger than %d bytes", maxAttachmentByteCount)
)

// ListConversations implements messaging.Phone. The spam folder's list holds the blocked conversations too.
func (p *Phone) ListConversations(
	ctx context.Context, folder store.Folder, pageToken string,
) ([]store.Conversation, string, error) {
	client, err := p.connectedClient()
	if err != nil {
		return nil, "", err
	}
	request := &gmproto.ListConversationsRequest{Count: conversationPageCount}
	switch folder {
	case store.FolderInbox:
		request.Folder = gmproto.ListConversationsRequest_INBOX
	case store.FolderArchive:
		request.Folder = gmproto.ListConversationsRequest_ARCHIVE
	default:
		request.Folder = gmproto.ListConversationsRequest_SPAM_BLOCKED
	}
	if request.Cursor, err = parsePageToken(pageToken); err != nil {
		return nil, "", err
	}
	page, err := client.ListConversations(ctx, request)
	if err != nil {
		return nil, "", err
	}
	conversations := make([]store.Conversation, 0, len(page.GetConversations()))
	for _, listed := range page.GetConversations() {
		p.keepDetails(listed)
		if conversation, exists := convertConversation(listed); exists {
			conversations = append(conversations, conversation)
		}
	}
	if len(page.GetConversations()) == 0 {
		return conversations, "", nil
	}
	return conversations, pageTokenOf(page.GetCursor()), nil
}

func parsePageToken(token string) (*gmproto.Cursor, error) {
	if token == "" {
		return nil, nil
	}
	timeText, id, _ := strings.Cut(token, ":")
	timeMS, err := strconv.ParseInt(timeText, 10, 64)
	if err != nil {
		return nil, fmt.Errorf("read page token %q: %w", token, err)
	}
	return &gmproto.Cursor{LastItemID: id, LastItemTimestamp: timeMS}, nil
}

func pageTokenOf(cursor *gmproto.Cursor) string {
	if cursor == nil {
		return ""
	}
	return fmt.Sprintf("%d:%s", cursor.GetLastItemTimestamp(), cursor.GetLastItemID())
}

// GetConversation implements messaging.Phone.
func (p *Phone) GetConversation(ctx context.Context, conversationID string) (store.Conversation, error) {
	client, err := p.connectedClient()
	if err != nil {
		return store.Conversation{}, err
	}
	answered, err := client.GetConversation(ctx, conversationID)
	if err != nil {
		return store.Conversation{}, err
	}
	conversation, exists := convertConversation(answered)
	if conversation.ID == "" || !exists {
		return store.Conversation{}, fmt.Errorf("conversation %s: %w", conversationID, store.ErrNotFound)
	}
	p.keepDetails(answered)
	return conversation, nil
}

func (p *Phone) keepDetails(conversation *gmproto.Conversation) {
	p.mutex.Lock()
	defer p.mutex.Unlock()
	p.details[conversation.GetConversationID()] = convertDetails(conversation)
}

// detailsOf answers a conversation's details, and asks the phone for them if it hasn't told of the conversation yet.
func (p *Phone) detailsOf(ctx context.Context, conversationID string) (conversationDetails, error) {
	for range 2 {
		p.mutex.Lock()
		details, isKnown := p.details[conversationID]
		p.mutex.Unlock()
		if isKnown {
			return details, nil
		}
		if _, err := p.GetConversation(ctx, conversationID); err != nil {
			return conversationDetails{}, fmt.Errorf("get the details of conversation %s: %w", conversationID, err)
		}
	}
	return conversationDetails{}, fmt.Errorf("the details of conversation %s: %w", conversationID, store.ErrNotFound)
}

// StartConversation implements messaging.Phone. Google Messages chooses between SMS and RCS, for a group too.
func (p *Phone) StartConversation(ctx context.Context, numbers []string) (store.Conversation, error) {
	client, err := p.connectedClient()
	if err != nil {
		return store.Conversation{}, err
	}
	request := &gmproto.GetOrCreateConversationRequest{}
	for _, number := range numbers {
		// What Google's web client sends for a number from the contacts.
		request.Numbers = append(request.Numbers, &gmproto.ContactNumber{MysteriousInt: 2, Number: number, Number2: number})
	}
	answer, err := client.GetOrCreateConversation(ctx, request)
	if err == nil && answer.GetStatus() == gmproto.GetOrCreateConversationResponse_CREATE_RCS {
		// The phone asks for a group of RCS to be created by name.
		name, isCreated := "", true
		request.RCSGroupName, request.CreateRCSGroup = &name, &isCreated
		answer, err = client.GetOrCreateConversation(ctx, request)
	}
	if err != nil {
		return store.Conversation{}, err
	}
	conversation, exists := convertConversation(answer.GetConversation())
	if conversation.ID == "" || !exists {
		return store.Conversation{}, fmt.Errorf("%w to start it (%s)", errRefused, answer.GetStatus())
	}
	p.keepDetails(answer.GetConversation())
	return conversation, nil
}

// ChangeConversation implements messaging.Phone.
func (p *Phone) ChangeConversation(ctx context.Context, conversation store.Conversation, change messaging.Change) error {
	client, err := p.connectedClient()
	if err != nil {
		return err
	}
	details, err := p.detailsOf(ctx, conversation.ID)
	if err != nil {
		return err
	}
	if change == messaging.ChangeMarkRead {
		if err := client.MarkRead(ctx, conversation.ID, details.latestMessageID); err != nil {
			return err
		}
		return waitUntilRead(ctx, func(ctx context.Context) (bool, error) {
			current, err := p.GetConversation(ctx, conversation.ID)
			return !current.IsUnread, err
		})
	}
	answer, err := client.UpdateConversation(ctx, updateRequest(conversation, details, change))
	if err != nil {
		return err
	}
	if !answer.GetSuccess() {
		return errRefused
	}
	return nil
}

// waitUntilRead asks until a conversation is read, since the phone gives no answer to marking one. On the owner's Pixel
// it took up to four seconds.
func waitUntilRead(ctx context.Context, isRead func(ctx context.Context) (bool, error)) error {
	timeouts := time.After(readTimeout)
	for {
		if read, err := isRead(ctx); err != nil || read {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timeouts:
			return errStillUnread
		case <-time.After(readCheckInterval):
		}
	}
}

// updateRequest is what Google's web client sends for a change.
func updateRequest(
	conversation store.Conversation, details conversationDetails, change messaging.Change,
) *gmproto.UpdateConversationRequest {
	request := &gmproto.UpdateConversationRequest{ConversationID: conversation.ID}
	isBlocked := conversation.Folder == store.FolderSpam || conversation.Folder == store.FolderBlocked
	switch change {
	case messaging.ChangeMarkUnread:
		request.Action = gmproto.ConversationActionStatus_MARK_UNREAD
	case messaging.ChangeBlock:
		request.Action = gmproto.ConversationActionStatus_BLOCK
	case messaging.ChangeReportSpam:
		request.Action = gmproto.ConversationActionStatus_BLOCK_AND_REPORT
	case messaging.ChangeDelete:
		request.Action = gmproto.ConversationActionStatus_DELETE
	case messaging.ChangeRestore:
		if !isBlocked {
			return moveRequest(conversation.ID, gmproto.ConversationStatus_ACTIVE)
		}
		request.Action = gmproto.ConversationActionStatus_UNBLOCK
	case messaging.ChangeArchive:
		return moveRequest(conversation.ID, gmproto.ConversationStatus_ARCHIVED)
	}
	if change == messaging.ChangeBlock || change == messaging.ChangeReportSpam {
		request.Action5 = &gmproto.ConversationAction5{Field2: true}
	}
	// The field for a deletion, sent with every action.
	data := &gmproto.DeleteConversationData{ConversationID: conversation.ID}
	if details.number != "" && change != messaging.ChangeMarkUnread {
		data.Phone = &details.number
	}
	request.Data = &gmproto.UpdateConversationRequest_DeleteData{DeleteData: data}
	return request
}

func moveRequest(conversationID string, status gmproto.ConversationStatus) *gmproto.UpdateConversationRequest {
	return &gmproto.UpdateConversationRequest{
		Data: &gmproto.UpdateConversationRequest_UpdateData{UpdateData: &gmproto.UpdateConversationData{
			ConversationID: conversationID, Data: &gmproto.UpdateConversationData_Status{Status: status},
		}},
	}
}

// ListMessages implements messaging.Phone. The history ends where the phone has no older message to answer.
func (p *Phone) ListMessages(
	ctx context.Context, conversationID string, before store.HistoryPosition,
) ([]store.Message, store.HistoryPosition, error) {
	client, err := p.connectedClient()
	if err != nil {
		return nil, before, err
	}
	details, err := p.detailsOf(ctx, conversationID)
	if err != nil {
		return nil, before, err
	}
	var cursor *gmproto.Cursor
	if before.MessageID != "" {
		cursor = &gmproto.Cursor{LastItemID: before.MessageID, LastItemTimestamp: before.Time.UnixMilli()}
	}
	page, err := client.FetchMessages(ctx, conversationID, messagePageCount, cursor)
	if err != nil {
		return nil, before, err
	}
	messages, next := convertPage(page, before, details)
	return messages, next, nil
}

func convertPage(
	page *gmproto.ListMessagesResponse, before store.HistoryPosition, details conversationDetails,
) ([]store.Message, store.HistoryPosition) {
	var messages []store.Message
	var oldest *gmproto.Message
	for _, listed := range page.GetMessages() {
		if before.MessageID != "" && time.UnixMicro(listed.GetTimestamp()).After(before.Time.Add(time.Millisecond)) {
			// The phone may repeat what is newer than the cursor.
			continue
		}
		if listed.GetMessageID() == before.MessageID {
			continue
		}
		if oldest == nil || listed.GetTimestamp() < oldest.GetTimestamp() {
			oldest = listed
		}
		if message, isShown := convertMessage(listed, details); isShown {
			messages = append(messages, message)
		}
	}
	if oldest == nil {
		before.IsComplete = true
		return messages, before
	}
	next := store.HistoryPosition{MessageID: oldest.GetMessageID(), Time: time.UnixMicro(oldest.GetTimestamp())}
	if cursor := page.GetCursor(); cursor.GetLastItemID() != "" {
		next = store.HistoryPosition{MessageID: cursor.GetLastItemID(), Time: time.UnixMilli(cursor.GetLastItemTimestamp())}
	}
	return messages, next
}

// SendMessage implements messaging.Phone.
func (p *Phone) SendMessage(ctx context.Context, message messaging.OutgoingMessage) error {
	client, err := p.connectedClient()
	if err != nil {
		return err
	}
	details, err := p.detailsOf(ctx, message.ConversationID)
	if err != nil {
		return err
	}
	var parts []*gmproto.MessageInfo
	if message.FilePath != "" {
		media, err := uploadFile(ctx, client, message.FilePath)
		if err != nil {
			return err
		}
		parts = append(parts, &gmproto.MessageInfo{Data: &gmproto.MessageInfo_MediaContent{MediaContent: media}})
	}
	if message.Text != "" {
		parts = append(parts, &gmproto.MessageInfo{Data: &gmproto.MessageInfo_MessageContent{
			MessageContent: &gmproto.MessageContent{Content: message.Text},
		}})
	}
	return send(ctx, client, p.sendRequest(message, details, parts))
}

func (p *Phone) sendRequest(
	message messaging.OutgoingMessage, details conversationDetails, parts []*gmproto.MessageInfo,
) *gmproto.SendMessageRequest {
	p.mutex.Lock()
	simPayload := p.simPayloads[details.outgoingID]
	p.mutex.Unlock()
	if simPayload == nil {
		simPayload = details.simPayload
	}
	request := &gmproto.SendMessageRequest{
		ConversationID: message.ConversationID,
		MessagePayload: &gmproto.MessagePayload{
			TmpID: message.RequestID, TmpID2: message.RequestID, ConversationID: message.ConversationID,
			ParticipantID: details.outgoingID, MessageInfo: parts,
		},
		SIMPayload: simPayload,
		TmpID:      message.RequestID,
	}
	// SMS has no replies to a message.
	if message.ReplyToID != "" && details.isRCS {
		request.Reply = &gmproto.ReplyPayload{MessageID: message.ReplyToID}
	}
	return request
}

func send(ctx context.Context, client *libgm.Client, request *gmproto.SendMessageRequest) error {
	for attempt := 0; ; attempt++ {
		answer, err := client.SendMessage(ctx, request)
		if err != nil {
			return sendError(err)
		}
		status := answer.GetStatus()
		if status == gmproto.SendMessageResponse_SUCCESS {
			return nil
		}
		isTransient := status == gmproto.SendMessageResponse_FAILURE_2 || status == gmproto.SendMessageResponse_FAILURE_3
		if !isTransient || attempt == len(sendRetryIntervals) {
			return fmt.Errorf("%w (%s)", errRefused, status)
		}
		slog.WarnContext(ctx, "The phone refused a message for now", "status", status.String(), "attempt", attempt+1)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(sendRetryIntervals[attempt]):
		}
	}
}

// sendError marks the errors after which the phone may still send the message.
func sendError(err error) error {
	var httpErr events.HTTPError
	isUncertain := errors.Is(err, libgm.ErrPhoneNotResponding) || errors.Is(err, libgm.ErrConnectionClosed) ||
		errors.Is(err, libgm.ErrNoServerResponse)
	if errors.As(err, &httpErr) {
		isUncertain = httpErr.Resp.StatusCode >= http.StatusInternalServerError
	}
	if isUncertain {
		return fmt.Errorf("%w: %w", messaging.ErrOutcomeUnknown, err)
	}
	return err
}

func uploadFile(ctx context.Context, client *libgm.Client, path string) (*gmproto.MediaContent, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("look at the file to send: %w", err)
	}
	if info.Size() > maxAttachmentByteCount {
		return nil, errFileTooLarge
	}
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read the file to send: %w", err)
	}
	mediaType, _, _ := strings.Cut(mime.TypeByExtension(filepath.Ext(path)), ";")
	if mediaType == "" {
		mediaType, _, _ = strings.Cut(http.DetectContentType(content), ";")
	}
	media, err := client.UploadMedia(ctx, content, info.Name(), mediaType)
	if err != nil {
		return nil, fmt.Errorf("upload the file to send: %w", err)
	}
	return media, nil
}

// DeleteMessage implements messaging.Phone.
func (p *Phone) DeleteMessage(ctx context.Context, messageID string) error {
	client, err := p.connectedClient()
	if err != nil {
		return err
	}
	answer, err := client.DeleteMessage(ctx, messageID)
	if err != nil {
		return err
	}
	if !answer.GetSuccess() {
		return errRefused
	}
	return nil
}

// FetchAttachment implements messaging.Phone.
func (p *Phone) FetchAttachment(ctx context.Context, attachment store.Attachment) ([]byte, error) {
	client, err := p.connectedClient()
	if err != nil {
		return nil, err
	}
	mediaID, key := attachment.MediaID, attachment.MediaKey
	if mediaID == "" {
		mediaID, key = attachment.ThumbnailID, attachment.ThumbnailKey
	}
	media, err := client.DownloadMedia(ctx, mediaID, key)
	if err != nil {
		return nil, err
	}
	content, err := io.ReadAll(io.LimitReader(media, maxAttachmentByteCount+1))
	if err = errors.Join(err, media.Close()); err != nil {
		return nil, fmt.Errorf("download: %w", err)
	}
	if len(content) > maxAttachmentByteCount {
		return nil, fmt.Errorf("it is larger than %d bytes", maxAttachmentByteCount)
	}
	return content, nil
}

// RequestAttachment implements messaging.Phone.
func (p *Phone) RequestAttachment(ctx context.Context, messageID, partID string) error {
	client, err := p.connectedClient()
	if err != nil {
		return err
	}
	_, err = client.GetFullSizeImage(ctx, messageID, partID)
	return err
}

// ListContacts implements messaging.Phone.
func (p *Phone) ListContacts(ctx context.Context) ([]store.Contact, error) {
	client, err := p.connectedClient()
	if err != nil {
		return nil, err
	}
	var contacts []store.Contact
	pageToken := ""
	for {
		page, err := client.ListContacts(ctx, pageToken)
		if err != nil {
			return nil, err
		}
		for _, listed := range page.GetContacts() {
			if contact := convertContact(listed); contact.Number != "" {
				contacts = append(contacts, contact)
			}
		}
		if pageToken = page.GetNextPageToken(); pageToken == "" || len(page.GetContacts()) == 0 {
			return contacts, nil
		}
	}
}
