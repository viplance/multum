// Package linkedinbridge embeds linkedingo as a local, per-account Voyager client.
package linkedinbridge

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog"
	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
)

type attachment struct {
	Filename      string `json:"filename"`
	MimeType      string `json:"mimeType"`
	ByteSize      int64  `json:"byteSize"`
	RemotePayload string `json:"remotePayload"`
}
type reaction struct {
	Emoji      string `json:"emoji"`
	SenderID   string `json:"senderID"`
	SenderName string `json:"senderName"`
	IsFromMe   bool   `json:"isFromMe"`
	Timestamp  int64  `json:"timestamp"`
}
type message struct {
	IsEdited             bool         `json:"isEdited"`
	RemoteID             string       `json:"remoteID"`
	ConversationRemoteID string       `json:"conversationRemoteID"`
	SenderID             string       `json:"senderID"`
	SenderName           string       `json:"senderName"`
	Body                 string       `json:"body"`
	Timestamp            float64      `json:"timestamp"`
	IsOutgoing           bool         `json:"isOutgoing"`
	DeliveryStatus       string       `json:"deliveryStatus"`
	ReplyToMessageID     string       `json:"replyToMessageID,omitempty"`
	ReplyToSenderName    string       `json:"replyToSenderName,omitempty"`
	ReplyToPreview       string       `json:"replyToPreview,omitempty"`
	Attachments          []attachment `json:"attachments"`
	Reactions            []reaction   `json:"reactions"`
}
type conversation struct {
	ParticipantCount     *int   `json:"participantCount,omitempty"`
	RemoteID             string `json:"remoteID"`
	Title                string `json:"title"`
	IsGroup              bool   `json:"isGroup"`
	UnreadCount          int    `json:"unreadCount"`
	LastMessageTimestamp int64  `json:"lastMessageTimestamp"`
	LastMessagePreview   string `json:"lastMessagePreview"`
	AvatarURL            string `json:"avatarURL"`
}

type clientAPI interface {
	GetCurrentUserProfile(context.Context) (*li.UserProfile, error)
	GetConversationsPage(context.Context, string) (*li.CollectionResponse[li.ConversationCursorMetadata, li.Conversation], error)
	GetMessagesBefore(context.Context, li.URN, time.Time, int) (*li.CollectionResponse[li.MessageMetadata, li.Message], error)
	GetMessagesWithPrevCursor(context.Context, li.URN, string, int) (*li.CollectionResponse[li.MessageMetadata, li.Message], error)
	SendMessage(context.Context, li.URN, li.SendMessageBody, []li.SendRenderContent, string, li.ConversationState) (*li.MessageSentResponse, error)
	GetConversationsByRecipient(context.Context, li.URN) ([]li.Conversation, error)
	NewChat(context.Context, string, []li.URN, li.SendMessageBody, []li.SendRenderContent, string) (*li.MessageSentResponse, error)
	UploadMedia(context.Context, li.MediaUploadType, string, string, int, io.Reader) (li.URN, error)
	EditMessage(context.Context, li.URN, li.SendMessageBody) error
	RecallMessage(context.Context, li.URN) error
	SendReaction(context.Context, li.URN, string) error
	RemoveReaction(context.Context, li.URN, string) error
	MarkConversationRead(context.Context, ...li.URN) (*li.MarkThreadReadResponse, error)
	DownloadHTTP(context.Context, string) (*http.Response, error)
}

type Session struct {
	directSendMu        sync.Mutex
	stopped             bool
	receiptHTTP         *http.Client
	receiptCancel       context.CancelFunc
	receiptAttempts     map[string]time.Time
	readThrough         map[string]int64
	seenMessageIDs      map[string]map[string]bool
	messageThreads      map[string]string
	pendingSeenReceipts map[string]map[string]li.SeenReceipt
	historyGate         chan struct{}
	historyRetryAt      time.Time
	historyRetry        historyRetryPolicy
	mu                  sync.Mutex
	client              clientAPI
	jar                 *li.StringCookieJar
	accountID           string
	userAgent           string
	self                li.URN
	conversations       map[string]li.Conversation
	messages            map[string]li.Message
	media               map[string]string
	prevCursor          map[string]string
	nextInboxCursor     string
	inboxCursors        map[string]bool
}

func NewClient(accountID, cookiesJSON string) (*Session, error) {
	if accountID == "" {
		return nil, errors.New("LinkedIn account identifier is missing")
	}
	var cookies map[string]string
	if json.Unmarshal([]byte(cookiesJSON), &cookies) != nil || strings.TrimSpace(cookies["li_at"]) == "" || strings.Trim(cookies["JSESSIONID"], "\"") == "" {
		return nil, errors.New("Finish LinkedIn sign-in in Settings before connecting the local client")
	}
	jar := li.NewEmptyStringCookieJar()
	list := make([]*http.Cookie, 0, len(cookies))
	for name, value := range cookies {
		if strings.HasPrefix(name, "_") {
			continue
		}
		value = strings.Trim(value, "\"")
		if strings.ContainsAny(value, "\";\r\n") {
			if name == "li_at" || name == "JSESSIONID" {
				return nil, errors.New("Invalid LinkedIn session cookies; sign in again")
			}
			continue
		}
		list = append(list, &http.Cookie{Name: name, Value: value, Path: "/", Secure: true})
	}
	jar.SetCookies(li.CookieBaseURL, list)
	s := &Session{
		jar:           jar,
		accountID:     accountID,
		conversations: map[string]li.Conversation{},
		messages:      map[string]li.Message{},
		media:         map[string]string{},
		prevCursor:    map[string]string{},
		inboxCursors:  map[string]bool{},
	}
	s.userAgent = cookies["_linkedin_user_agent"]
	if s.userAgent == "" {
		s.userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
	}
	s.receiptHTTP = &http.Client{Jar: jar, Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	s.client = s.newAPIClient(li.URN{})
	return s, nil
}
func (s *Session) newAPIClient(user li.URN) *li.Client {
	client := li.NewClient(s.context(), user, s.jar, "", "", "", li.Handlers{DecoratedEvent: s.handleReceiptEvent})
	client.SetBrowserHeaders(http.Header{"User-Agent": {s.userAgent}})
	return client
}
func (s *Session) Validate() error {
	ctx, cancel := context.WithTimeout(s.context(), 25*time.Second)
	defer cancel()
	_, _, err := s.ensureStarted(ctx)
	return err
}
func (s *Session) context() context.Context {
	log := zerolog.Nop()
	return log.WithContext(context.Background())
}
func apiError(err error) error {
	if err == nil {
		return nil
	}
	var exhausted *historyRetryExhausted
	if errors.As(err, &exhausted) {
		return errors.New(exhausted.Error())
	}
	var response *li.ResponseError
	if errors.As(err, &response) {
		if response.StatusCode == http.StatusUnauthorized {
			return errors.New("LinkedIn session was rejected (401). Complete Sign In in Settings; the account is connected only after the API confirms access")
		}
		return fmt.Errorf("LinkedIn API returned HTTP %d; reconnect the account if authorization expired", response.StatusCode)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return errors.New("LinkedIn request timed out; retry synchronization")
	}
	if errors.Is(err, li.ErrTokenInvalidated) {
		return errors.New("LinkedIn session expired. Sign in again in Settings")
	}
	if errors.Is(err, li.ErrMissingGraphQLData) {
		return errors.New("LinkedIn returned no expected API data; try synchronizing again later")
	}
	var syntax *json.SyntaxError
	if errors.As(err, &syntax) {
		return errors.New("LinkedIn returned a sign-in page or an unsupported response. Sign in again in Settings")
	}
	var mismatch *json.UnmarshalTypeError
	if errors.As(err, &mismatch) {
		return fmt.Errorf("Unsupported LinkedIn field format: %s", mismatch.Field)
	}
	var requestError *url.Error
	if errors.As(err, &requestError) && strings.Contains(strings.ToLower(requestError.Error()), "redirect") {
		return errors.New("LinkedIn session redirected to sign-in. Reconnect the account in Settings")
	}
	return errors.New("LinkedIn API request failed; retry or reconnect the account")
}
func (s *Session) ensureStarted(ctx context.Context) (clientAPI, li.URN, error) {
	s.mu.Lock()
	if s.stopped {
		s.mu.Unlock()
		return nil, li.URN{}, errors.New("LinkedIn session is closed")
	}
	if !s.self.IsEmpty() {
		client, self := s.client, s.self
		s.mu.Unlock()
		return client, self, nil
	}
	client := s.client
	s.mu.Unlock()

	profile, err := client.GetCurrentUserProfile(ctx)
	if err != nil {
		return nil, li.URN{}, apiError(err)
	}
	if profile == nil || profile.MiniProfile.EntityURN.IsEmpty() {
		return nil, li.URN{}, errors.New("LinkedIn did not return an authenticated profile")
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped {
		return nil, li.URN{}, errors.New("LinkedIn session is closed")
	}
	if s.self.IsEmpty() {
		s.self = profile.MiniProfile.EntityURN
		s.client = s.newAPIClient(s.self)
		realtimeCtx, cancel := context.WithCancel(s.context())
		s.receiptCancel = cancel
		if realtime, ok := s.client.(interface{ RealtimeConnect(context.Context) error }); ok {
			_ = realtime.RealtimeConnect(realtimeCtx)
		}
	}
	return s.client, s.self, nil
}
func (s *Session) start(ctx context.Context) error {
	_, _, err := s.ensureStarted(ctx)
	return err
}
func threadID(urn li.URN) string {
	id := urn.ID()
	if i := strings.LastIndex(id, ","); i >= 0 {
		id = strings.TrimSuffix(id[i+1:], ")")
	}
	return "li:" + id
}
func (s *Session) threadURN(remoteID string) (li.URN, li.ConversationState, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c, ok := s.conversations[remoteID]; ok && !c.EntityURN.IsEmpty() {
		return c.EntityURN, c.State, nil
	}
	if strings.HasPrefix(remoteID, "li:") && !s.self.IsEmpty() {
		id := strings.TrimSpace(strings.TrimPrefix(remoteID, "li:"))
		if id != "" {
			selfURN := s.self.String()
			if selfID := s.self.ID(); selfID != "" {
				selfURN = "urn:li:fsd_profile:" + selfID
			}
			return li.NewURN(fmt.Sprintf("urn:li:msg_conversation:(%s,%s)", selfURN, id)), "", nil
		}
	}
	return li.URN{}, "", errors.New("LinkedIn conversation is absent from the native inbox; sync the account first")
}

// OpenDirectConversation resolves a recipient without sending a placeholder
// message. LinkedIn creates a previously nonexistent thread on the first send.
func (s *Session) OpenDirectConversation(participantID string) (string, error) {
	peer := li.NewURN(participantID).AsFsdProfile()
	if peer.ID() == "" || strings.ContainsAny(peer.ID(), "(),/ ") {
		return "", errors.New("invalid LinkedIn participant")
	}
	ctx, cancel := context.WithTimeout(s.context(), 30*time.Second)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	pending := "li-dm:" + peer.String()
	s.mu.Lock()
	cached, ok := s.conversations[pending]
	s.mu.Unlock()
	if ok && !cached.EntityURN.IsEmpty() {
		return threadID(cached.EntityURN), nil
	}
	conversations, err := client.GetConversationsByRecipient(ctx, peer)
	if err != nil {
		return "", apiError(err)
	}
	for _, conversation := range conversations {
		if conversation.GroupChat || conversation.EntityURN.IsEmpty() {
			continue
		}
		id := threadID(conversation.EntityURN)
		s.mu.Lock()
		s.conversations[id] = conversation
		s.conversations[pending] = conversation
		s.mu.Unlock()
		return id, nil
	}
	return pending, nil
}

func (s *Session) prepareDirectHistory(remoteID string) (bool, error) {
	if !strings.HasPrefix(remoteID, "li-dm:") {
		return true, nil
	}
	id, err := s.OpenDirectConversation(strings.TrimPrefix(remoteID, "li-dm:"))
	return id != remoteID, err
}
func participant(p li.MessagingParticipant) (name, photo string) {
	t := p.ParticipantType
	switch {
	case t.Member != nil:
		name = strings.TrimSpace(t.Member.FirstName.Text + " " + t.Member.LastName.Text)
		if t.Member.ProfilePicture != nil {
			photo = t.Member.ProfilePicture.GetLargestArtifactURL()
		}
	case t.Organization != nil:
		name = t.Organization.Name.Text
		if t.Organization.Logo != nil {
			photo = t.Organization.Logo.GetLargestArtifactURL()
		}
	case t.Custom != nil:
		name = t.Custom.Name.Text
		if t.Custom.Image != nil {
			photo = t.Custom.Image.GetLargestArtifactURL()
		}
	case t.Agent != nil:
		name = t.Agent.Name.Text
		if t.Agent.ProfilePicture != nil {
			photo = t.Agent.ProfilePicture.GetLargestArtifactURL()
		}
	}
	if name == "" {
		name = "LinkedIn member"
	}
	return
}
func (s *Session) SyncConversationsJSON() (string, error) {
	ctx, cancel := context.WithTimeout(s.context(), 45*time.Second)
	defer cancel()
	client, self, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}

	page1, err := client.GetConversationsPage(ctx, "")
	if err != nil {
		return "", apiError(err)
	}
	if page1 == nil {
		return "", errors.New("LinkedIn returned an unsupported inbox response")
	}

	pages := []*li.CollectionResponse[li.ConversationCursorMetadata, li.Conversation]{page1}

	s.mu.Lock()
	if s.inboxCursors == nil {
		s.inboxCursors = map[string]bool{}
	}
	if s.nextInboxCursor == "" && page1.Metadata.NextCursor != "" && !s.inboxCursors[page1.Metadata.NextCursor] {
		s.nextInboxCursor = page1.Metadata.NextCursor
	}
	backfillCursor := s.nextInboxCursor
	s.mu.Unlock()

	if backfillCursor != "" {
		if olderPage, olderErr := client.GetConversationsPage(ctx, backfillCursor); olderErr == nil && olderPage != nil {
			pages = append(pages, olderPage)
			s.mu.Lock()
			s.inboxCursors[backfillCursor] = true
			next := olderPage.Metadata.NextCursor
			if next != "" && !s.inboxCursors[next] {
				s.nextInboxCursor = next
			} else {
				s.nextInboxCursor = ""
			}
			s.mu.Unlock()
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	result := []conversation{}
	seen := map[string]bool{}
	for _, page := range pages {
		for _, c := range page.Elements {
			if c.EntityURN.IsEmpty() {
				return "", errors.New("LinkedIn conversation identifier is missing")
			}
			id := threadID(c.EntityURN)
			s.conversations[id] = c
			if seen[id] {
				continue
			}
			seen[id] = true
			title := c.Title
			names := []string{}
			photo := ""
			for _, p := range c.ConversationParticipants {
				if p.EntityURN.ID() != self.ID() {
					name, image := participant(p)
					names = append(names, name)
					if photo == "" {
						photo = image
					}
				}
			}
			if title == "" {
				title = strings.Join(names, ", ")
			}
			if title == "" {
				title = "LinkedIn conversation"
			}
			preview := ""
			var latest time.Time
			for _, m := range c.Messages.Elements {
				if m.DeliveredAt.Time.After(latest) {
					preview = s.convert(m, id).Body
					latest = m.DeliveredAt.Time
				}
			}
			unread := 0
			if !c.Read {
				unread = 1
			}
			var count *int
			if c.GroupChat && len(c.ConversationParticipants) > 0 {
				value := len(c.ConversationParticipants)
				count = &value
			}
			result = append(result, conversation{ParticipantCount: count, RemoteID: id, Title: title, IsGroup: c.GroupChat, UnreadCount: unread, LastMessageTimestamp: c.LastActivityAt.Unix(), LastMessagePreview: preview, AvatarURL: photo})
		}
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].LastMessageTimestamp > result[j].LastMessageTimestamp })
	data, err := json.Marshal(result)
	return string(data), err
}
func (s *Session) SyncLatestMessagesJSON(remoteID string) (string, error) {
	if exists, err := s.prepareDirectHistory(remoteID); err != nil {
		return "", err
	} else if !exists {
		return "[]", nil
	}
	ctx, cancel := context.WithTimeout(s.context(), historyTimeout)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	urn, _, err := s.threadURN(remoteID)
	if err != nil {
		return "", err
	}
	page, err := s.fetchHistoryPage(ctx, func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
		return client.GetMessagesBefore(ctx, urn, time.Now().Add(time.Second), 50)
	})
	if err != nil {
		return "", apiError(err)
	}
	if page == nil {
		return "", errors.New("LinkedIn returned an unsupported history response")
	}

	s.refreshSeenReceipts(ctx, remoteID, urn)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.prevCursor == nil {
		s.prevCursor = map[string]string{}
	}
	s.prevCursor[remoteID] = page.Metadata.PrevCursor
	return s.encodeMessagesLocked(remoteID, page.Elements)
}
func (s *Session) SyncOlderMessagesJSON(remoteID string, beforeTimestamp float64) (string, error) {
	ctx, cancel := context.WithTimeout(s.context(), historyTimeout)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	urn, _, err := s.threadURN(remoteID)
	if err != nil {
		return "", err
	}

	s.mu.Lock()
	cursor := s.prevCursor[remoteID]
	s.mu.Unlock()

	var page *li.CollectionResponse[li.MessageMetadata, li.Message]
	if cursor != "" {
		page, err = s.fetchHistoryPage(ctx, func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
			return client.GetMessagesWithPrevCursor(ctx, urn, cursor, 50)
		})
	} else if beforeTimestamp > 0 {
		page, err = s.fetchHistoryPage(ctx, func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
			return client.GetMessagesBefore(ctx, urn, time.UnixMilli(int64(beforeTimestamp*1000)), 50)
		})
	} else {
		return "[]", nil
	}
	if err != nil {
		return "", apiError(err)
	}
	if page == nil {
		return "", errors.New("LinkedIn returned an unsupported history response")
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.prevCursor == nil {
		s.prevCursor = map[string]string{}
	}
	nextCursor := page.Metadata.PrevCursor
	if nextCursor != "" && nextCursor == cursor {
		s.prevCursor[remoteID] = ""
	} else {
		s.prevCursor[remoteID] = nextCursor
	}
	return s.encodeMessagesLocked(remoteID, page.Elements)
}
func (s *Session) encodeMessagesLocked(remoteID string, elements []li.Message) (string, error) {
	if s.messageThreads == nil {
		s.messageThreads = map[string]string{}
	}
	for _, m := range elements {
		if !m.EntityURN.IsEmpty() {
			id := m.EntityURN.String()
			s.messages[id] = m
			s.messageThreads[id] = remoteID
			for _, receipt := range s.pendingSeenReceipts[id] {
				s.applySeenReceiptLocked(remoteID, receipt)
			}
			delete(s.pendingSeenReceipts, id)
		}
	}
	result := []message{}
	seen := map[string]bool{}
	for _, m := range elements {
		if m.EntityURN.IsEmpty() {
			return "", errors.New("LinkedIn message identifier is missing")
		}
		id := m.EntityURN.String()
		s.messages[id] = m
		if seen[id] {
			continue
		}
		seen[id] = true
		result = append(result, s.convert(m, remoteID))
	}
	sort.SliceStable(result, func(i, j int) bool {
		if result[i].Timestamp == result[j].Timestamp {
			return result[i].RemoteID < result[j].RemoteID
		}
		return result[i].Timestamp < result[j].Timestamp
	})
	data, err := json.Marshal(result)
	return string(data), err
}
func (s *Session) SyncMessagesJSON(remoteID string) (string, error) {
	if exists, err := s.prepareDirectHistory(remoteID); err != nil {
		return "", err
	} else if !exists {
		return "[]", nil
	}
	ctx, cancel := context.WithTimeout(s.context(), historyTimeout)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	urn, _, err := s.threadURN(remoteID)
	if err != nil {
		return "", err
	}
	page, err := s.fetchHistoryPage(ctx, func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
		return client.GetMessagesBefore(ctx, urn, time.Now().Add(time.Second), 100)
	})
	if err != nil {
		return "", apiError(err)
	}
	all := []li.Message{}
	cursors := map[string]bool{}
	for {
		if page == nil {
			return "", errors.New("LinkedIn returned an unsupported history response")
		}
		all = append(all, page.Elements...)
		cursor := page.Metadata.PrevCursor
		if cursor == "" {
			break
		}
		if cursors[cursor] {
			return "", errors.New("LinkedIn repeated a history cursor; history was not truncated silently")
		}
		cursors[cursor] = true
		page, err = s.fetchHistoryPage(ctx, func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
			return client.GetMessagesWithPrevCursor(ctx, urn, cursor, 100)
		})
		if err != nil {
			return "", apiError(err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.encodeMessagesLocked(remoteID, all)
}
func validURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil
}
func (s *Session) convert(m li.Message, remoteID string) message {
	name, _ := participant(m.Sender)
	mine := m.Sender.EntityURN.ID() == s.self.ID()
	out := message{RemoteID: m.EntityURN.String(), ConversationRemoteID: remoteID, SenderID: m.Sender.EntityURN.String(), SenderName: name, Body: m.Body.Text, Timestamp: float64(m.DeliveredAt.UnixMilli()) / 1000, IsOutgoing: mine, DeliveryStatus: "sent", IsEdited: m.MessageBodyRenderFormat == li.MessageBodyRenderFormatEdited, Attachments: []attachment{}, Reactions: []reaction{}}
	if !mine || s.seenMessageIDs[remoteID][m.EntityURN.String()] || (s.readThrough[remoteID] > 0 && !m.DeliveredAt.IsZero() && m.DeliveredAt.UnixMilli() <= s.readThrough[remoteID]) {
		out.DeliveryStatus = "read"
	}
	add := func(name, mime string, size int64, raw string) {
		if validURL(raw) {
			reference, _ := json.Marshal([]string{remoteID, m.EntityURN.String(), fmt.Sprint(len(out.Attachments))})
			payload := "limedia:" + base64.RawURLEncoding.EncodeToString(reference)
			s.media[payload] = raw
			out.Attachments = append(out.Attachments, attachment{name, mime, size, payload})
		}
	}
	notices := []string{}
	for _, r := range m.RenderContent {
		switch {
		case r.File != nil:
			add(r.File.Name, r.File.MediaType, int64(r.File.ByteSize), r.File.URL)
		case r.VectorImage != nil:
			add("Image.jpg", "image/jpeg", 0, r.VectorImage.GetLargestArtifactURL())
		case r.Audio != nil:
			add("Voice message.m4a", "audio/mp4", 0, r.Audio.URL)
		case r.ExternalMedia != nil:
			add("Animation.gif", "image/gif", 0, r.ExternalMedia.Media.URL)
		case r.Video != nil:
			var best *li.ProgressiveDownloadMetadata
			for i := range r.Video.ProgressiveStreams {
				v := &r.Video.ProgressiveStreams[i]
				if len(v.StreamingLocations) > 0 && (best == nil || v.Height > best.Height) {
					best = v
				}
			}
			if best != nil {
				mime := best.MediaType
				if mime == "" {
					mime = "video/mp4"
				}
				add("Video.mp4", mime, int64(best.Size), best.StreamingLocations[0].URL)
			} else {
				notices = append(notices, "[Video unavailable]")
			}
		case r.RepliedMessageContent != nil:
			original := r.RepliedMessageContent.OriginalMessage
			out.ReplyToMessageID = original.EntityURN.String()
			out.ReplyToSenderName, _ = participant(original.Sender)
			out.ReplyToPreview = original.Body.Text
		case r.ForwardedMessage != nil:
			notices = append(notices, r.ForwardedMessage.ForwardedBody.Text)
		case r.AwayMessage != nil:
			notices = append(notices, r.AwayMessage.Text.Text)
		case r.UnavailableContent != nil:
			notices = append(notices, r.UnavailableContent.UnavailableReason.Text)
		case r.CallMessageContent != nil:
			notices = append(notices, "[Call: "+string(r.CallMessageContent.CallStatus)+"]")
		case r.VideoMeeting != nil:
			notices = append(notices, "[Video meeting]")
		case r.HostURNData != nil:
			notices = append(notices, "[Shared LinkedIn post]")
		}
	}
	if m.Subject != "" && !strings.Contains(out.Body, m.Subject) {
		out.Body = m.Subject + "\n" + out.Body
	}
	for _, text := range notices {
		if text != "" && !strings.Contains(out.Body, text) {
			if out.Body != "" {
				out.Body += "\n"
			}
			out.Body += text
		}
	}
	if m.MessageBodyRenderFormat == li.MessageBodyRenderFormatRecalled {
		out.Body = "[Message deleted]"
		out.Attachments = []attachment{}
	}
	if out.Body == "" && len(out.Attachments) == 0 {
		out.Body = m.RenderContentFallback
		if out.Body == "" {
			out.Body = "[Unsupported LinkedIn message]"
		}
	}
	for _, r := range m.ReactionSummaries {
		count := r.Count
		if r.ViewerReacted && count < 1 {
			count = 1
		}
		for i := 0; i < count; i++ {
			own := r.ViewerReacted && i == 0
			id := fmt.Sprintf("summary:%s:%d", r.Emoji, i)
			label := "LinkedIn member"
			if own {
				id = s.self.String()
				label = "You"
			}
			out.Reactions = append(out.Reactions, reaction{r.Emoji, id, label, own, r.FirstReactedAt / 1000})
		}
	}
	return out
}
func (s *Session) send(ctx context.Context, remoteID, body, replyID string, render []li.SendRenderContent) (string, error) {
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	if strings.HasPrefix(remoteID, "li-dm:") {
		s.directSendMu.Lock()
		defer s.directSendMu.Unlock()
		resolved, err := s.OpenDirectConversation(strings.TrimPrefix(remoteID, "li-dm:"))
		if err != nil {
			return "", err
		}
		if resolved == remoteID {
			peer := li.NewURN(strings.TrimPrefix(remoteID, "li-dm:")).AsFsdProfile()
			response, err := client.NewChat(ctx, "", []li.URN{peer}, li.SendMessageBody{Text: body}, render, uuid.NewString())
			if err != nil {
				return "", apiError(err)
			}
			if response == nil || response.Data.EntityURN.IsEmpty() || response.Data.ConversationURN.IsEmpty() {
				return "", errors.New("LinkedIn did not confirm the new conversation")
			}
			conversation := li.Conversation{EntityURN: response.Data.ConversationURN}
			s.mu.Lock()
			s.conversations[remoteID] = conversation
			s.conversations[threadID(conversation.EntityURN)] = conversation
			s.messages[response.Data.EntityURN.String()] = response.Data
			s.mu.Unlock()
			return response.Data.EntityURN.String(), nil
		}
	}
	urn, state, err := s.threadURN(remoteID)
	if err != nil {
		return "", err
	}
	if replyID != "" {
		s.mu.Lock()
		original, ok := s.messages[replyID]
		s.mu.Unlock()
		if !ok {
			return "", errors.New("Sync the original LinkedIn message before replying")
		}
		render = append(render, li.SendRenderContent{RepliedMessageContent: &li.SendRepliedMessage{OriginalSenderURN: original.Sender.EntityURN, OriginalSendAt: original.DeliveredAt, OriginalMessageURN: original.EntityURN, MessageBody: original.Body}})
	}
	response, err := client.SendMessage(ctx, urn, li.SendMessageBody{Text: body}, render, uuid.NewString(), state)
	if err != nil {
		return "", apiError(err)
	}
	if response == nil || response.Data.EntityURN.IsEmpty() {
		return "", errors.New("LinkedIn did not confirm the sent message identifier")
	}
	s.mu.Lock()
	s.messages[response.Data.EntityURN.String()] = response.Data
	s.mu.Unlock()
	return response.Data.EntityURN.String(), nil
}

// EditText updates the existing message. A failed request must not change the local cache.
func (s *Session) DeleteMessage(messageID string) error {
	urn := li.NewURN(messageID)
	if urn.IsEmpty() || !strings.HasPrefix(messageID, "urn:li:") {
		return errors.New("LinkedIn message identifier is invalid")
	}
	ctx, cancel := context.WithTimeout(s.context(), 30*time.Second)
	defer cancel()
	client, self, err := s.ensureStarted(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	original, cached := s.messages[messageID]
	s.mu.Unlock()
	if cached && original.Sender.EntityURN.ID() != self.ID() {
		return errors.New("Only your own LinkedIn messages can be deleted")
	}
	if err = s.recallMessageHTTP(ctx, messageID); err != nil {
		if err = client.RecallMessage(ctx, urn); err != nil {
			return apiError(err)
		}
	}
	s.mu.Lock()
	delete(s.messages, messageID)
	s.mu.Unlock()
	return nil
}

func (s *Session) recallMessageHTTP(ctx context.Context, messageID string) error {
	s.mu.Lock()
	jar := s.jar
	ua := s.userAgent
	s.mu.Unlock()
	if jar == nil {
		return errors.New("missing LinkedIn cookie jar")
	}
	u, _ := url.Parse("https://www.linkedin.com")
	cookies := jar.Cookies(u)
	csrf := ""
	for _, c := range cookies {
		if c.Name == "JSESSIONID" {
			csrf = strings.Trim(c.Value, `"`)
			break
		}
	}
	if csrf == "" {
		return errors.New("missing LinkedIn JSESSIONID")
	}
	payload, err := json.Marshal(map[string]string{"messageUrn": messageID})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		"https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerMessages?action=recall",
		strings.NewReader(string(payload)),
	)
	if err != nil {
		return err
	}
	req.Header.Set("accept", "application/json")
	req.Header.Set("content-type", "text/plain;charset=UTF-8")
	req.Header.Set("csrf-token", csrf)
	req.Header.Set("origin", "https://www.linkedin.com")
	req.Header.Set("x-li-lang", "en_US")
	req.Header.Set("x-li-page-instance", "urn:li:page:d_flagship3_messaging_conversation_detail;"+uuid.NewString())
	req.Header.Set("x-restli-protocol-version", "2.0.0")
	if ua != "" {
		req.Header.Set("user-agent", ua)
	}
	for _, c := range cookies {
		req.AddCookie(c)
	}
	httpClient := s.receiptHTTP
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 30 * time.Second}
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("LinkedIn recall failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

func (s *Session) EditText(messageID, body string) error {
	body = strings.TrimSpace(body)
	if body == "" {
		return errors.New("LinkedIn edited message cannot be empty")
	}
	urn := li.NewURN(messageID)
	if urn.IsEmpty() || !strings.HasPrefix(messageID, "urn:li:") {
		return errors.New("LinkedIn message identifier is invalid")
	}
	ctx, cancel := context.WithTimeout(s.context(), 30*time.Second)
	defer cancel()
	client, self, err := s.ensureStarted(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	original, cached := s.messages[messageID]
	s.mu.Unlock()
	if cached && original.Sender.EntityURN.ID() != self.ID() {
		return errors.New("Only your own LinkedIn messages can be edited")
	}
	if err = client.EditMessage(ctx, urn, li.SendMessageBody{Text: body}); err != nil {
		return apiError(err)
	}
	s.mu.Lock()
	if current, ok := s.messages[messageID]; ok {
		current.Body = li.AttributedText{Text: body}
		current.MessageBodyRenderFormat = li.MessageBodyRenderFormatEdited
		s.messages[messageID] = current
	}
	s.mu.Unlock()
	return nil
}

func (s *Session) SendText(remoteID, body, replyID string) (string, error) {
	ctx, cancel := context.WithTimeout(s.context(), 45*time.Second)
	defer cancel()
	return s.send(ctx, remoteID, body, replyID, nil)
}
func (s *Session) SendAttachment(remoteID, path, mime, body, replyID string) (string, error) {
	ctx, cancel := context.WithTimeout(s.context(), 2*time.Minute)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	file, err := os.Open(path)
	if err != nil {
		return "", errors.New("LinkedIn attachment is not readable")
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Size() > 20_000_000 {
		return "", errors.New("LinkedIn attachment exceeds 20 MB or is not readable")
	}
	urn, err := client.UploadMedia(ctx, li.MediaUploadTypeFileAttachment, filepath.Base(path), mime, int(info.Size()), file)
	if err != nil {
		return "", apiError(err)
	}
	render := []li.SendRenderContent{{File: &li.SendFile{AssetURN: urn, ByteSize: int(info.Size()), MediaType: mime, Name: filepath.Base(path)}}}
	return s.send(ctx, remoteID, body, replyID, render)
}
func (s *Session) React(messageID, emoji, previous string) error {
	ctx, cancel := context.WithTimeout(s.context(), 45*time.Second)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return err
	}
	urn := li.NewURN(messageID)
	if urn.IsEmpty() {
		return errors.New("LinkedIn message identifier is missing")
	}
	if emoji == "" {
		if previous == "" {
			return nil
		}
		return apiError(client.RemoveReaction(ctx, urn, previous))
	}
	return apiError(client.SendReaction(ctx, urn, emoji))
}
func (s *Session) MarkRead(remoteID string) error {
	if exists, err := s.prepareDirectHistory(remoteID); err != nil || !exists {
		return err
	}
	ctx, cancel := context.WithTimeout(s.context(), 30*time.Second)
	defer cancel()
	client, _, err := s.ensureStarted(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	_, hasCached := s.conversations[remoteID]
	s.mu.Unlock()
	if !hasCached {
		_, _ = s.SyncConversationsJSON()
	}
	urn, _, err := s.threadURN(remoteID)
	if err != nil {
		return err
	}
	_, err = client.MarkConversationRead(ctx, urn)
	if err != nil {
		return apiError(err)
	}
	return nil
}
func (s *Session) DownloadMedia(payload string) ([]byte, error) {
	s.mu.Lock()
	raw := s.media[payload]
	s.mu.Unlock()
	if raw == "" {
		encoded := strings.TrimPrefix(payload, "limedia:")
		data, err := base64.RawURLEncoding.DecodeString(encoded)
		var reference []string
		if !strings.HasPrefix(payload, "limedia:") || err != nil || json.Unmarshal(data, &reference) != nil || len(reference) != 3 {
			return nil, errors.New("Invalid LinkedIn media reference")
		}
		if _, err = s.SyncConversationsJSON(); err != nil {
			return nil, err
		}
		if _, err = s.SyncMessagesJSON(reference[0]); err != nil {
			return nil, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	raw = s.media[payload]
	if !validURL(raw) {
		return nil, errors.New("LinkedIn attachment is no longer available")
	}
	ctx, cancel := context.WithTimeout(s.context(), 2*time.Minute)
	defer cancel()
	resp, err := s.client.DownloadHTTP(ctx, raw)
	if err != nil {
		return nil, apiError(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 100_000_001))
	if err != nil || len(data) > 100_000_000 {
		return nil, errors.New("LinkedIn attachment exceeds download limit or could not be read")
	}
	return data, nil
}

func (s *Session) CookiesJSON() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cookies := map[string]string{}
	for _, c := range s.jar.Cookies(li.CookieBaseURL) {
		cookies[c.Name] = c.Value
	}
	data, err := json.Marshal(cookies)
	return string(data), err
}
