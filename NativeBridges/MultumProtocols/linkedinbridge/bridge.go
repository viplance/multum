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
	UploadMedia(context.Context, li.MediaUploadType, string, string, int, io.Reader) (li.URN, error)
	SendReaction(context.Context, li.URN, string) error
	RemoveReaction(context.Context, li.URN, string) error
	MarkConversationRead(context.Context, ...li.URN) (*li.MarkThreadReadResponse, error)
	DownloadHTTP(context.Context, string) (*http.Response, error)
}

type Session struct {
	mu            sync.Mutex
	client        clientAPI
	jar           *li.StringCookieJar
	accountID     string
	userAgent     string
	self          li.URN
	conversations map[string]li.Conversation
	messages      map[string]li.Message
	media         map[string]string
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
	s := &Session{jar: jar, accountID: accountID, conversations: map[string]li.Conversation{}, messages: map[string]li.Message{}, media: map[string]string{}}
	s.userAgent = cookies["_linkedin_user_agent"]
	if s.userAgent == "" {
		s.userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
	}
	s.client = s.newAPIClient(li.URN{})
	return s, nil
}
func (s *Session) newAPIClient(user li.URN) *li.Client {
	client := li.NewClient(s.context(), user, s.jar, "", "", "", li.Handlers{})
	client.SetBrowserHeaders(http.Header{"User-Agent": {s.userAgent}})
	return client
}
func (s *Session) Validate() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 25*time.Second)
	defer cancel()
	return s.start(ctx)
}
func (s *Session) context() context.Context {
	log := zerolog.Nop()
	return log.WithContext(context.Background())
}
func apiError(err error) error {
	if err == nil {
		return nil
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
		return errors.New("LinkedIn returned an unsupported API response; no history was imported")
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
func (s *Session) start(ctx context.Context) error {
	if !s.self.IsEmpty() {
		return nil
	}
	profile, err := s.client.GetCurrentUserProfile(ctx)
	if err != nil {
		return apiError(err)
	}
	if profile == nil || profile.MiniProfile.EntityURN.IsEmpty() {
		return errors.New("LinkedIn did not return an authenticated profile")
	}
	s.self = profile.MiniProfile.EntityURN
	s.client = s.newAPIClient(s.self)
	return nil
}
func threadID(urn li.URN) string {
	id := urn.ID()
	if i := strings.LastIndex(id, ","); i >= 0 {
		id = strings.TrimSuffix(id[i+1:], ")")
	}
	return "li:" + id
}
func (s *Session) thread(remoteID string) (li.Conversation, error) {
	if c, ok := s.conversations[remoteID]; ok {
		return c, nil
	}
	return li.Conversation{}, errors.New("LinkedIn conversation is absent from the native inbox; sync the account first")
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
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 2*time.Minute)
	defer cancel()
	if err := s.start(ctx); err != nil {
		return "", err
	}
	result := []conversation{}
	seen := map[string]bool{}
	cursor := ""
	cursors := map[string]bool{}
	for {
		page, err := s.client.GetConversationsPage(ctx, cursor)
		if err != nil {
			return "", apiError(err)
		}
		if page == nil {
			return "", errors.New("LinkedIn returned an unsupported inbox response")
		}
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
				if p.EntityURN.ID() != s.self.ID() {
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
			result = append(result, conversation{id, title, c.GroupChat, unread, c.LastActivityAt.Unix(), preview, photo})
		}
		next := page.Metadata.NextCursor
		if next == "" {
			break
		}
		if cursors[next] {
			return "", errors.New("LinkedIn repeated an inbox cursor; history was not truncated silently")
		}
		cursors[next] = true
		cursor = next
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].LastMessageTimestamp > result[j].LastMessageTimestamp })
	data, err := json.Marshal(result)
	return string(data), err
}
func (s *Session) SyncMessagesJSON(remoteID string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 3*time.Minute)
	defer cancel()
	if err := s.start(ctx); err != nil {
		return "", err
	}
	c, err := s.thread(remoteID)
	if err != nil {
		return "", err
	}
	page, err := s.client.GetMessagesBefore(ctx, c.EntityURN, time.Now().Add(time.Second), 100)
	if err != nil {
		return "", apiError(err)
	}
	result := []message{}
	seen := map[string]bool{}
	cursors := map[string]bool{}
	for {
		if page == nil {
			return "", errors.New("LinkedIn returned an unsupported history response")
		}
		for _, m := range page.Elements {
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
		cursor := page.Metadata.PrevCursor
		if cursor == "" {
			break
		}
		if cursors[cursor] {
			return "", errors.New("LinkedIn repeated a history cursor; history was not truncated silently")
		}
		cursors[cursor] = true
		page, err = s.client.GetMessagesWithPrevCursor(ctx, c.EntityURN, cursor, 100)
		if err != nil {
			return "", apiError(err)
		}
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
func validURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil
}
func (s *Session) convert(m li.Message, remoteID string) message {
	name, _ := participant(m.Sender)
	mine := m.Sender.EntityURN.ID() == s.self.ID()
	out := message{RemoteID: m.EntityURN.String(), ConversationRemoteID: remoteID, SenderID: m.Sender.EntityURN.String(), SenderName: name, Body: m.Body.Text, Timestamp: float64(m.DeliveredAt.UnixMilli()) / 1000, IsOutgoing: mine, DeliveryStatus: "sent", Attachments: []attachment{}, Reactions: []reaction{}}
	if !mine {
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
	if err := s.start(ctx); err != nil {
		return "", err
	}
	c, err := s.thread(remoteID)
	if err != nil {
		return "", err
	}
	if replyID != "" {
		original, ok := s.messages[replyID]
		if !ok {
			return "", errors.New("Sync the original LinkedIn message before replying")
		}
		render = append(render, li.SendRenderContent{RepliedMessageContent: &li.SendRepliedMessage{OriginalSenderURN: original.Sender.EntityURN, OriginalSendAt: original.DeliveredAt, OriginalMessageURN: original.EntityURN, MessageBody: original.Body}})
	}
	response, err := s.client.SendMessage(ctx, c.EntityURN, li.SendMessageBody{Text: body}, render, uuid.NewString(), c.State)
	if err != nil {
		return "", apiError(err)
	}
	if response == nil || response.Data.EntityURN.IsEmpty() {
		return "", errors.New("LinkedIn did not confirm the sent message identifier")
	}
	s.messages[response.Data.EntityURN.String()] = response.Data
	return response.Data.EntityURN.String(), nil
}
func (s *Session) SendText(remoteID, body, replyID string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 45*time.Second)
	defer cancel()
	return s.send(ctx, remoteID, body, replyID, nil)
}
func (s *Session) SendAttachment(remoteID, path, mime, body, replyID string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 2*time.Minute)
	defer cancel()
	if err := s.start(ctx); err != nil {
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
	urn, err := s.client.UploadMedia(ctx, li.MediaUploadTypeFileAttachment, filepath.Base(path), mime, int(info.Size()), file)
	if err != nil {
		return "", apiError(err)
	}
	render := []li.SendRenderContent{{File: &li.SendFile{AssetURN: urn, ByteSize: int(info.Size()), MediaType: mime, Name: filepath.Base(path)}}}
	return s.send(ctx, remoteID, body, replyID, render)
}
func (s *Session) React(messageID, emoji, previous string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 45*time.Second)
	defer cancel()
	if err := s.start(ctx); err != nil {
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
		return apiError(s.client.RemoveReaction(ctx, urn, previous))
	}
	return apiError(s.client.SendReaction(ctx, urn, emoji))
}
func (s *Session) MarkRead(remoteID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(s.context(), 30*time.Second)
	defer cancel()
	if err := s.start(ctx); err != nil {
		return err
	}
	c, err := s.thread(remoteID)
	if err != nil {
		return err
	}
	_, err = s.client.MarkConversationRead(ctx, c.EntityURN)
	return apiError(err)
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
