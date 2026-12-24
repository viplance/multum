package whatsmeowbridge

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

func init() {
	store.SetOSInfo("macOS", [3]uint32{15, 3, 0})
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_DESKTOP.Enum()
	store.DeviceProps.RequireFullSync = proto.Bool(true)
}

// EventHandler receives asynchronous WhatsApp Multi-Device protocol events in Swift.
type EventHandler interface {
	OnQRCode(accountID string, qrCode string)
	OnConnected(accountID string, phone string, pushName string)
	OnDisconnected(accountID string, reason string)
	OnConversationJSON(accountID string, jsonPayload string)
	OnMessagesJSON(accountID string, jsonPayload string)
	OnReactionJSON(accountID string, jsonPayload string)
	OnMessageDeleted(accountID string, chatRemoteID string, messageRemoteID string)
	OnReceiptJSON(accountID string, jsonPayload string)
	OnArchiveState(accountID string, chatRemoteID string, archived bool)
	OnPinState(accountID string, chatRemoteID string, pinned bool)
	OnPresence(accountID string, chatRemoteID string, presence string)
	OnIncomingCall(accountID string, chatRemoteID string, peerName string, callID string, isVideo bool)
	OnCallEnded(accountID string, callID string)
}

type receiptDTO struct {
	ConversationRemoteID string   `json:"conversationRemoteID"`
	MessageRemoteIDs     []string `json:"messageRemoteIDs"`
	Status               string   `json:"status"`
}

type reactionDTO struct {
	ConversationRemoteID  string `json:"conversationRemoteID"`
	TargetMessageRemoteID string `json:"targetMessageRemoteID"`
	Emoji                 string `json:"emoji"`
	SenderID              string `json:"senderID"`
	SenderName            string `json:"senderName"`
	IsFromMe              bool   `json:"isFromMe"`
	Timestamp             int64  `json:"timestamp"`
}

type conversationDTO struct {
	ParticipantCount     *int     `json:"participantCount,omitempty"`
	AliasRemoteIDs       []string `json:"aliasRemoteIDs,omitempty"`
	IdentityOnly         bool     `json:"identityOnly,omitempty"`
	RemoteID             string   `json:"remoteID"`
	Title                string   `json:"title"`
	IsGroup              bool     `json:"isGroup"`
	UnreadCount          int      `json:"unreadCount"`
	LastMessageTimestamp int64    `json:"lastMessageTimestamp"`
	LastMessagePreview   string   `json:"lastMessagePreview"`
	IsArchived           *bool    `json:"isArchived,omitempty"`
	IsPinned             *bool    `json:"isPinned,omitempty"`
	AvatarURL            string   `json:"avatarURL,omitempty"`
}

type attachmentDTO struct {
	Filename      string `json:"filename"`
	MimeType      string `json:"mimeType"`
	ByteSize      int64  `json:"byteSize"`
	LocalPath     string `json:"localPath"`
	ThumbnailPath string `json:"thumbnailPath"`
	RemotePayload string `json:"remotePayload"`
}

type waMediaDescriptor struct {
	DirectPath    string `json:"directPath"`
	MediaKey      string `json:"mediaKey"`
	FileEncSHA256 string `json:"fileEncSHA256"`
	FileSHA256    string `json:"fileSHA256"`
	MediaType     string `json:"mediaType"`
}

type messageDTO struct {
	RemoteID             string          `json:"remoteID"`
	ConversationRemoteID string          `json:"conversationRemoteID"`
	SenderID             string          `json:"senderID"`
	SenderName           string          `json:"senderName"`
	Body                 string          `json:"body"`
	Timestamp            int64           `json:"timestamp"`
	IsOutgoing           bool            `json:"isOutgoing"`
	DeliveryStatus       string          `json:"deliveryStatus"`
	ReplyToMessageID     string          `json:"replyToMessageID"`
	ReplyToSenderName    string          `json:"replyToSenderName"`
	ReplyToPreview       string          `json:"replyToPreview"`
	Attachments          []attachmentDTO `json:"attachments"`
	Reactions            []reactionDTO   `json:"reactions"`
}

// WhatsMeowClient wraps a single isolated WhatsApp Multi-Device account session.
type WhatsMeowClient struct {
	groupMetadataMu   sync.RWMutex
	groupMemberCounts map[string]int
	accountID         string
	mediaDir          string
	handler           EventHandler
	container         *sqlstore.Container
	client            *whatsmeow.Client

	mu                 sync.Mutex
	started            bool
	ctx                context.Context
	cancel             context.CancelFunc
	avatarMu           sync.Mutex
	avatarAttempted    map[string]bool
	avatarSem          chan struct{}
	presenceMu         sync.Mutex
	lastSeenByJID      map[string]time.Time
	emittedPresence    map[string]string
	presenceSubscribed map[string]bool
}

var safeFileRegex = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// NewClient opens (or creates) the pure-Go SQLite device store for one account.
func NewClient(accountID, dbPath, mediaDir string, handler EventHandler) (*WhatsMeowClient, error) {
	if handler == nil {
		return nil, errors.New("event handler is required")
	}
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, fmt.Errorf("create db dir: %w", err)
	}
	if mediaDir != "" {
		if err := os.MkdirAll(mediaDir, 0o755); err != nil {
			return nil, fmt.Errorf("create media dir: %w", err)
		}
	}

	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)", dbPath)
	container, err := sqlstore.New(context.Background(), "sqlite", dsn, waLog.Noop)
	if err != nil {
		return nil, fmt.Errorf("open whatsmeow sqlite store: %w", err)
	}

	deviceStore, err := container.GetFirstDevice(context.Background())
	if err != nil {
		_ = container.Close()
		return nil, fmt.Errorf("load device store: %w", err)
	}

	cli := whatsmeow.NewClient(deviceStore, waLog.Noop)
	cli.EmitAppStateEventsOnFullSync = true
	w := &WhatsMeowClient{
		accountID:          accountID,
		mediaDir:           mediaDir,
		handler:            handler,
		container:          container,
		client:             cli,
		lastSeenByJID:      make(map[string]time.Time),
		emittedPresence:    make(map[string]string),
		presenceSubscribed: make(map[string]bool),
	}
	cli.AddEventHandler(w.handleEvent)
	return w, nil
}

// Start connects to WhatsApp servers, emitting QR codes if the device is not yet paired.
func (w *WhatsMeowClient) Start() error {
	w.mu.Lock()
	if w.started {
		w.mu.Unlock()
		return nil
	}
	w.started = true
	w.ctx, w.cancel = context.WithCancel(context.Background())
	ctx := w.ctx
	w.mu.Unlock()

	if w.client.Store.ID == nil {
		qrChan, err := w.client.GetQRChannel(ctx)
		if err != nil {
			return fmt.Errorf("get QR channel: %w", err)
		}
		if err := w.client.Connect(); err != nil {
			return fmt.Errorf("connect for QR: %w", err)
		}
		go func() {
			for item := range qrChan {
				if item.Event == "code" {
					w.handler.OnQRCode(w.accountID, item.Code)
				} else if item.Event != "success" {
					w.handler.OnDisconnected(w.accountID, "QR "+item.Event)
				}
			}
		}()
		return nil
	}

	if err := w.client.Connect(); err != nil {
		return fmt.Errorf("connect existing session: %w", err)
	}
	return nil
}

// Stop disconnects the active WebSocket session cleanly without logging out.
func (w *WhatsMeowClient) Stop() {
	w.mu.Lock()
	cancel := w.cancel
	w.started = false
	w.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	w.client.Disconnect()
}

// Logout unlinks this companion device from WhatsApp and closes the store.
func (w *WhatsMeowClient) Logout() error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	err := w.client.Logout(ctx)
	w.Stop()
	_ = w.container.Close()
	return err
}

// IsLoggedIn reports whether the account has paired credentials.
func (w *WhatsMeowClient) IsLoggedIn() bool {
	return w.client.Store.ID != nil && w.client.IsLoggedIn()
}

// OwnPhone returns the connected phone number formatted with leading +.
func (w *WhatsMeowClient) OwnPhone() string {
	if w.client.Store.ID == nil || w.client.Store.ID.User == "" {
		return ""
	}
	return "+" + w.client.Store.ID.User
}

// SendTextMessage sends a text message (optionally replying to a stanza ID) and returns the server message ID.
func (w *WhatsMeowClient) SendTextMessage(chatJIDStr, body, replyToID string) (string, error) {
	jid, err := types.ParseJID(chatJIDStr)
	if err != nil {
		return "", fmt.Errorf("invalid chat JID %q: %w", chatJIDStr, err)
	}

	var msg *waE2E.Message
	if replyToID != "" {
		msg = &waE2E.Message{
			ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text: proto.String(body),
				ContextInfo: &waE2E.ContextInfo{
					StanzaID: proto.String(replyToID),
				},
			},
		}
	} else {
		msg = &waE2E.Message{
			Conversation: proto.String(body),
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	resp, err := w.client.SendMessage(ctx, jid, msg)
	if err != nil {
		return "", err
	}
	return resp.ID, nil
}

// SendMediaMessage uploads and sends an image, video, audio, or document attachment to a WhatsApp chat.
func (w *WhatsMeowClient) SendMediaMessage(chatJIDStr, filePath, filename, mimeType, caption, replyToID string) (string, error) {
	if w.client == nil || w.client.Store.ID == nil {
		return "", errors.New("WhatsApp client is not connected")
	}
	jid, err := types.ParseJID(chatJIDStr)
	if err != nil {
		return "", fmt.Errorf("invalid chat JID %q: %w", chatJIDStr, err)
	}
	data, err := os.ReadFile(filePath)
	if err != nil {
		return "", fmt.Errorf("read attachment file: %w", err)
	}
	if strings.TrimSpace(mimeType) == "" {
		mimeType = "application/octet-stream"
	}
	if strings.TrimSpace(filename) == "" {
		filename = filepath.Base(filePath)
	}

	var replyCtx *waE2E.ContextInfo
	if strings.TrimSpace(replyToID) != "" {
		replyCtx = &waE2E.ContextInfo{
			StanzaID: proto.String(replyToID),
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	var mediaType whatsmeow.MediaType
	lowerMime := strings.ToLower(mimeType)
	switch {
	case strings.HasPrefix(lowerMime, "image/"):
		mediaType = whatsmeow.MediaImage
	case strings.HasPrefix(lowerMime, "video/"):
		mediaType = whatsmeow.MediaVideo
	case strings.HasPrefix(lowerMime, "audio/"):
		mediaType = whatsmeow.MediaAudio
	default:
		mediaType = whatsmeow.MediaDocument
	}

	uploaded, err := w.client.Upload(ctx, data, mediaType)
	if err != nil {
		return "", fmt.Errorf("upload media: %w", err)
	}

	var msg *waE2E.Message
	switch mediaType {
	case whatsmeow.MediaImage:
		msg = &waE2E.Message{
			ImageMessage: &waE2E.ImageMessage{
				URL:           proto.String(uploaded.URL),
				DirectPath:    proto.String(uploaded.DirectPath),
				MediaKey:      uploaded.MediaKey,
				FileEncSHA256: uploaded.FileEncSHA256,
				FileSHA256:    uploaded.FileSHA256,
				FileLength:    proto.Uint64(uint64(len(data))),
				Mimetype:      proto.String(mimeType),
				Caption:       proto.String(caption),
				ContextInfo:   replyCtx,
			},
		}
	case whatsmeow.MediaVideo:
		msg = &waE2E.Message{
			VideoMessage: &waE2E.VideoMessage{
				URL:           proto.String(uploaded.URL),
				DirectPath:    proto.String(uploaded.DirectPath),
				MediaKey:      uploaded.MediaKey,
				FileEncSHA256: uploaded.FileEncSHA256,
				FileSHA256:    uploaded.FileSHA256,
				FileLength:    proto.Uint64(uint64(len(data))),
				Mimetype:      proto.String(mimeType),
				Caption:       proto.String(caption),
				ContextInfo:   replyCtx,
			},
		}
	case whatsmeow.MediaAudio:
		msg = &waE2E.Message{
			AudioMessage: &waE2E.AudioMessage{
				URL:           proto.String(uploaded.URL),
				DirectPath:    proto.String(uploaded.DirectPath),
				MediaKey:      uploaded.MediaKey,
				FileEncSHA256: uploaded.FileEncSHA256,
				FileSHA256:    uploaded.FileSHA256,
				FileLength:    proto.Uint64(uint64(len(data))),
				Mimetype:      proto.String(mimeType),
				ContextInfo:   replyCtx,
			},
		}
	default:
		msg = &waE2E.Message{
			DocumentMessage: &waE2E.DocumentMessage{
				URL:           proto.String(uploaded.URL),
				DirectPath:    proto.String(uploaded.DirectPath),
				MediaKey:      uploaded.MediaKey,
				FileEncSHA256: uploaded.FileEncSHA256,
				FileSHA256:    uploaded.FileSHA256,
				FileLength:    proto.Uint64(uint64(len(data))),
				Mimetype:      proto.String(mimeType),
				FileName:      proto.String(filename),
				Title:         proto.String(filename),
				Caption:       proto.String(caption),
				ContextInfo:   replyCtx,
			},
		}
	}

	resp, err := w.client.SendMessage(ctx, jid, msg)
	if err != nil {
		return "", err
	}
	return resp.ID, nil
}

// RequestOlderHistory asks the primary phone for on-demand older history before the given message.
func (w *WhatsMeowClient) RequestOlderHistory(
	chatJIDStr string,
	oldestMessageID string,
	oldestSenderID string,
	oldestIsFromMe bool,
	oldestTimestampUnix int64,
	count int,
) error {
	chatJID, err := types.ParseJID(chatJIDStr)
	if err != nil {
		return err
	}
	senderJID := chatJID
	if oldestSenderID != "" {
		if parsed, parseErr := types.ParseJID(oldestSenderID); parseErr == nil {
			senderJID = parsed
		}
	}
	if count <= 0 {
		count = 50
	}
	info := &types.MessageInfo{
		MessageSource: types.MessageSource{
			Chat:     chatJID,
			Sender:   senderJID,
			IsFromMe: oldestIsFromMe,
		},
		ID:        oldestMessageID,
		Timestamp: time.Unix(oldestTimestampUnix, 0),
	}
	reqMsg := w.client.BuildHistorySyncRequest(info, count)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendPeerMessage(ctx, reqMsg)
	return err
}

// DownloadMedia downloads a WhatsApp media attachment on demand using its persisted encrypted descriptor.
func (w *WhatsMeowClient) DownloadMedia(msgID, filename, remotePayloadJSON string) (string, error) {
	if w.client == nil || w.client.Store.ID == nil {
		return "", errors.New("WhatsApp client is not connected")
	}
	if w.mediaDir == "" {
		return "", errors.New("media cache directory is not configured")
	}
	if strings.TrimSpace(remotePayloadJSON) == "" {
		return "", errors.New("missing media download descriptor")
	}

	target := w.cachedMediaPath(msgID + "-" + filename)
	if target != "" {
		if info, err := os.Stat(target); err == nil && info.Size() > 0 {
			return target, nil
		}
	}

	var desc waMediaDescriptor
	if err := json.Unmarshal([]byte(remotePayloadJSON), &desc); err != nil {
		return "", fmt.Errorf("invalid media descriptor: %w", err)
	}
	if strings.TrimSpace(desc.DirectPath) == "" {
		return "", errors.New("media directPath is empty")
	}

	mediaKey, err := base64.StdEncoding.DecodeString(desc.MediaKey)
	if err != nil || len(mediaKey) == 0 {
		return "", errors.New("invalid mediaKey")
	}
	encHash, _ := base64.StdEncoding.DecodeString(desc.FileEncSHA256)
	fileHash, _ := base64.StdEncoding.DecodeString(desc.FileSHA256)

	var waType whatsmeow.MediaType
	switch desc.MediaType {
	case "image", "sticker":
		waType = whatsmeow.MediaImage
	case "document":
		waType = whatsmeow.MediaDocument
	case "audio":
		waType = whatsmeow.MediaAudio
	case "video":
		waType = whatsmeow.MediaVideo
	default:
		return "", fmt.Errorf("unsupported mediaType %q", desc.MediaType)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	data, err := w.client.DownloadMediaWithPath(
		ctx,
		desc.DirectPath,
		encHash,
		fileHash,
		mediaKey,
		waType,
		"",
		true,
	)
	if err != nil {
		return "", err
	}
	if len(data) == 0 {
		return "", errors.New("downloaded empty media payload")
	}
	saved := w.saveBytes(msgID+"-"+filename, data)
	if saved == "" {
		return "", errors.New("failed to save media file to cache")
	}
	return saved, nil
}

// SendReaction sends or removes (empty emoji) a WhatsApp reaction on a target message.
func (w *WhatsMeowClient) SendReaction(chatRemoteID, targetMessageID, targetSenderID string, targetIsFromMe bool, emoji string) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	senderJID := types.EmptyJID
	if !targetIsFromMe {
		senderJID = chatJID
		if strings.TrimSpace(targetSenderID) != "" {
			if parsed, parseErr := types.ParseJID(targetSenderID); parseErr == nil {
				senderJID = parsed
			}
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendMessage(ctx, chatJID, w.client.BuildReaction(chatJID, senderJID, targetMessageID, emoji))
	return err
}

// RevokeMessage revokes a WhatsApp message ("Delete for Everyone") via ProtocolMessage_REVOKE.
func (w *WhatsMeowClient) RevokeMessage(chatRemoteID, targetMessageID, targetSenderID string, targetIsFromMe bool) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	senderJID := types.EmptyJID
	if !targetIsFromMe && strings.TrimSpace(targetSenderID) != "" {
		if parsed, parseErr := types.ParseJID(targetSenderID); parseErr == nil {
			senderJID = parsed
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendMessage(ctx, chatJID, w.client.BuildRevoke(chatJID, senderJID, targetMessageID))
	return err
}

// EditMessage edits a previously sent WhatsApp message via ProtocolMessage_MESSAGE_EDIT.
func (w *WhatsMeowClient) EditMessage(chatRemoteID, targetMessageID, newBody string) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendMessage(ctx, chatJID, w.client.BuildEdit(chatJID, targetMessageID, &waE2E.Message{
		Conversation: proto.String(newBody),
	}))
	return err
}

// PinMessage pins or unpins a message in a WhatsApp chat for all participants via PinInChatMessage.
func (w *WhatsMeowClient) PinMessage(chatRemoteID, targetMessageID, targetSenderID string, targetIsFromMe bool, pinned bool) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	senderJID := types.EmptyJID
	if !targetIsFromMe && strings.TrimSpace(targetSenderID) != "" {
		if parsed, parseErr := types.ParseJID(targetSenderID); parseErr == nil {
			senderJID = parsed
		}
	}
	pinType := waE2E.PinInChatMessage_PIN_FOR_ALL
	if !pinned {
		pinType = waE2E.PinInChatMessage_UNPIN_FOR_ALL
	}
	key := w.client.BuildMessageKey(chatJID, senderJID, targetMessageID)
	msg := &waE2E.Message{
		PinInChatMessage: &waE2E.PinInChatMessage{
			Key:               key,
			Type:              pinType.Enum(),
			SenderTimestampMS: proto.Int64(time.Now().UnixMilli()),
		},
		MessageContextInfo: &waE2E.MessageContextInfo{
			MessageAddOnDurationInSecs: proto.Uint32(2592000),
		},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendMessage(ctx, chatJID, msg)
	return err
}

// SetArchived archives or unarchives a WhatsApp chat via App State sync.
func (w *WhatsMeowClient) SetArchived(chatRemoteID string, archived bool) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return w.client.SendAppState(ctx, appstate.BuildArchive(chatJID, archived, time.Time{}, nil))
}

// SetPinned pins or unpins a WhatsApp chat via App State sync.
func (w *WhatsMeowClient) SetPinned(chatRemoteID string, pinned bool) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return w.client.SendAppState(ctx, appstate.BuildPin(chatJID, pinned))
}

// MarkRead sends a read receipt for the given incoming message IDs so other devices mark the chat as read.
func (w *WhatsMeowClient) MarkRead(chatRemoteID string, messageIDsJSON string, senderID string) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	var rawIDs []string
	if strings.TrimSpace(messageIDsJSON) != "" {
		_ = json.Unmarshal([]byte(messageIDsJSON), &rawIDs)
	}
	msgIDs := make([]types.MessageID, 0, len(rawIDs))
	for _, id := range rawIDs {
		trimmed := strings.TrimSpace(id)
		if trimmed != "" {
			msgIDs = append(msgIDs, types.MessageID(trimmed))
		}
	}
	if len(msgIDs) == 0 {
		return nil
	}
	senderJID := types.EmptyJID
	if strings.TrimSpace(senderID) != "" {
		if parsed, parseErr := types.ParseJID(senderID); parseErr == nil {
			senderJID = parsed
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return w.client.MarkRead(ctx, msgIDs, time.Now(), chatJID, senderJID)
}

// RejectCall rejects an incoming WhatsApp call on behalf of the user.
func (w *WhatsMeowClient) RejectCall(chatRemoteID, callID string) error {
	if w.client == nil || w.client.Store.ID == nil {
		return errors.New("WhatsApp client is not connected")
	}
	chatJID, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return w.client.RejectCall(ctx, chatJID, callID)
}

func (w *WhatsMeowClient) handleEvent(rawEvt any) {
	switch evt := rawEvt.(type) {
	case *events.PairSuccess:
		phone := ""
		if evt.ID.User != "" {
			phone = "+" + evt.ID.User
		}
		w.handler.OnConnected(w.accountID, phone, evt.BusinessName)

	case *events.Connected:
		w.handler.OnConnected(w.accountID, w.OwnPhone(), w.client.Store.PushName)
		go w.presenceTickerLoop()
		go w.emitContactIdentities()
		go w.refreshJoinedGroupMetadata()
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			_ = w.client.FetchAppState(ctx, appstate.WAPatchRegularHigh, true, false)
			_ = w.client.FetchAppState(ctx, appstate.WAPatchRegular, true, false)
			_ = w.client.FetchAppState(ctx, appstate.WAPatchRegularLow, true, false)
			w.emitContactIdentities()
		}()

	case *events.LoggedOut:
		w.handler.OnDisconnected(w.accountID, evt.Reason.String())

	case *events.Disconnected:
		w.handler.OnDisconnected(w.accountID, "Disconnected")

	case *events.Message:
		if evt != nil && !evt.Info.IsGroup && evt.Info.Chat.Server == types.DefaultUserServer {
			w.ensurePresenceSubscribed(evt.Info.Chat)
		}
		w.processIncomingMessage(evt)

	case *events.GroupInfo:
		if evt != nil {
			go w.refreshGroupMetadata(evt.JID)
		}

	case *events.Presence:
		w.handlePresenceEvent(evt)

	case *events.HistorySync:
		w.processHistorySync(evt)

	case *events.Receipt:
		w.processReceipt(evt)

	case *events.DeleteForMe:
		if evt != nil && evt.MessageID != "" {
			w.handler.OnMessageDeleted(w.accountID, w.canonicalRemoteID(evt.ChatJID.String()), evt.MessageID)
		}

	case *events.Archive:
		if evt != nil && evt.Action != nil {
			w.handler.OnArchiveState(w.accountID, w.canonicalRemoteID(evt.JID.String()), evt.Action.GetArchived())
		}

	case *events.Pin:
		if evt != nil && evt.Action != nil {
			w.handler.OnPinState(w.accountID, w.canonicalRemoteID(evt.JID.String()), evt.Action.GetPinned())
		}

	case *events.CallOffer:
		if evt != nil && !evt.From.IsEmpty() {
			chatRemoteID := w.canonicalRemoteID(evt.From.ToNonAD().String())
			peerName := w.resolveChatTitle(evt.From.ToNonAD(), "", chatRemoteID)
			w.handler.OnIncomingCall(w.accountID, chatRemoteID, peerName, evt.CallID, false)
		}

	case *events.CallTerminate:
		if evt != nil && evt.CallID != "" {
			w.handler.OnCallEnded(w.accountID, evt.CallID)
		}
	}
}

func (w *WhatsMeowClient) processReceipt(evt *events.Receipt) {
	if evt == nil || evt.IsFromMe || len(evt.MessageIDs) == 0 {
		return
	}
	var status string
	switch evt.Type {
	case types.ReceiptTypeRead, types.ReceiptTypePlayed:
		status = "read"
	case types.ReceiptTypeDelivered:
		status = "delivered"
	default:
		return
	}
	ids := make([]string, 0, len(evt.MessageIDs))
	for _, id := range evt.MessageIDs {
		if strings.TrimSpace(id) != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return
	}
	raw, err := json.Marshal(receiptDTO{
		ConversationRemoteID: w.canonicalRemoteID(evt.Chat.String()),
		MessageRemoteIDs:     ids,
		Status:               status,
	})
	if err != nil {
		return
	}
	w.handler.OnReceiptJSON(w.accountID, string(raw))
}

func unwrapMessage(msg *waE2E.Message) *waE2E.Message {
	cur := msg
	for i := 0; i < 4 && cur != nil; i++ {
		if dsm := cur.GetDeviceSentMessage(); dsm != nil && dsm.GetMessage() != nil {
			cur = dsm.GetMessage()
			continue
		}
		if eph := cur.GetEphemeralMessage(); eph != nil && eph.GetMessage() != nil {
			cur = eph.GetMessage()
			continue
		}
		if vo := cur.GetViewOnceMessage(); vo != nil && vo.GetMessage() != nil {
			cur = vo.GetMessage()
			continue
		}
		if vo2 := cur.GetViewOnceMessageV2(); vo2 != nil && vo2.GetMessage() != nil {
			cur = vo2.GetMessage()
			continue
		}
		break
	}
	return cur
}

func (w *WhatsMeowClient) processIncomingMessage(evt *events.Message) {
	if evt == nil || evt.Info.Chat.IsEmpty() {
		return
	}
	if !evt.Info.IsGroup && w.client != nil && w.client.Store.LIDs != nil {
		alternate := evt.Info.SenderAlt
		if evt.Info.IsFromMe {
			alternate = evt.Info.RecipientAlt
		}
		chat := evt.Info.Chat.ToNonAD()
		alternate = alternate.ToNonAD()
		ctx := context.Background()
		if chat.Server == types.HiddenUserServer && alternate.Server == types.DefaultUserServer {
			_ = w.client.Store.LIDs.PutLIDMapping(ctx, chat, alternate)
		} else if chat.Server == types.DefaultUserServer && alternate.Server == types.HiddenUserServer {
			_ = w.client.Store.LIDs.PutLIDMapping(ctx, alternate, chat)
		}
	}
	msg := unwrapMessage(evt.Message)
	if msg == nil {
		msg = unwrapMessage(evt.RawMessage)
	}
	if msg != nil {
		if react := msg.GetReactionMessage(); react != nil {
			w.handleReactionMessage(evt, react)
			return
		}
		if msg.GetEncReactionMessage() != nil {
			decCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			decReact, decErr := w.client.DecryptReaction(decCtx, evt)
			cancel()
			if decErr == nil && decReact != nil {
				w.handleReactionMessage(evt, decReact)
			}
			return
		}
		if protoMsg := msg.GetProtocolMessage(); protoMsg != nil && protoMsg.GetType() == waE2E.ProtocolMessage_REVOKE {
			if key := protoMsg.GetKey(); key != nil && key.GetID() != "" {
				w.handler.OnMessageDeleted(w.accountID, w.canonicalRemoteID(evt.Info.Chat.String()), key.GetID())
			}
			return
		}
	}
	if rawUnwrapped := unwrapMessage(evt.RawMessage); rawUnwrapped != nil && rawUnwrapped != msg {
		if protoMsg := rawUnwrapped.GetProtocolMessage(); protoMsg != nil && protoMsg.GetType() == waE2E.ProtocolMessage_REVOKE {
			if key := protoMsg.GetKey(); key != nil && key.GetID() != "" {
				w.handler.OnMessageDeleted(w.accountID, w.canonicalRemoteID(evt.Info.Chat.String()), key.GetID())
			}
			return
		}
	}

	dto, ok := w.convertEventMessage(evt, true)
	if !ok {
		return
	}

	chatJID := evt.Info.Chat
	isGroup := chatJID.Server == types.GroupServer
	fallbackTitle := ""
	if !isGroup && !evt.Info.IsFromMe {
		fallbackTitle = evt.Info.PushName
	}
	title := w.resolveChatTitle(chatJID, "", fallbackTitle)
	conv := conversationDTO{
		RemoteID:             chatJID.String(),
		Title:                title,
		IsGroup:              isGroup,
		UnreadCount:          0,
		LastMessageTimestamp: dto.Timestamp,
		LastMessagePreview:   groupPreviewForDTO(dto, isGroup),
	}
	if !evt.Info.IsFromMe {
		conv.UnreadCount = 1
	}
	w.emitConversation(conv)
	w.emitMessages([]messageDTO{dto})
}

func (w *WhatsMeowClient) processHistorySync(evt *events.HistorySync) {
	if evt == nil || evt.Data == nil {
		return
	}
	for _, conv := range evt.Data.GetConversations() {
		w.processHistoryConversation(conv)
	}
}

func (w *WhatsMeowClient) processHistoryConversation(conv *waHistorySync.Conversation) {
	if conv == nil || conv.GetID() == "" {
		return
	}
	chatJID, err := types.ParseJID(conv.GetID())
	if err != nil {
		return
	}
	if chatJID.Server == types.BroadcastServer {
		return
	}

	title := w.resolveChatTitle(chatJID, conv.GetName(), conv.GetDisplayName())
	var batch []messageDTO
	reactionsByMsgID := make(map[string][]reactionDTO)
	revokedIDs := make(map[string]bool)
	var latestTS int64
	var latestPreview string

	for _, historyMsg := range conv.GetMessages() {
		webMsg := historyMsg.GetMessage()
		if webMsg == nil {
			continue
		}
		parsedEvt, parseErr := w.client.ParseWebMessage(chatJID, webMsg)
		if parseErr != nil || parsedEvt == nil {
			continue
		}
		rawM := unwrapMessage(parsedEvt.Message)
		if rawM == nil {
			rawM = unwrapMessage(parsedEvt.RawMessage)
		}
		if rawM != nil {
			if protoMsg := rawM.GetProtocolMessage(); protoMsg != nil && protoMsg.GetType() == waE2E.ProtocolMessage_REVOKE {
				if key := protoMsg.GetKey(); key != nil && key.GetID() != "" {
					revokedIDs[key.GetID()] = true
				}
				continue
			}
			if react := rawM.GetReactionMessage(); react != nil {
				if dto, ok := w.reactionDTOFromProto(parsedEvt, react); ok {
					reactionsByMsgID[dto.TargetMessageRemoteID] = append(reactionsByMsgID[dto.TargetMessageRemoteID], dto)
				}
				continue
			}
			if rawM.GetEncReactionMessage() != nil {
				decCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				decReact, decErr := w.client.DecryptReaction(decCtx, parsedEvt)
				cancel()
				if decErr == nil && decReact != nil {
					if dto, ok := w.reactionDTOFromProto(parsedEvt, decReact); ok {
						reactionsByMsgID[dto.TargetMessageRemoteID] = append(reactionsByMsgID[dto.TargetMessageRemoteID], dto)
					}
				}
				continue
			}
		}

		dto, ok := w.convertEventMessage(parsedEvt, false)
		if !ok {
			continue
		}
		if dto.IsOutgoing {
			switch int32(webMsg.GetStatus()) {
			case 0:
				dto.DeliveryStatus = "failed"
			case 1:
				dto.DeliveryStatus = "sending"
			case 2:
				dto.DeliveryStatus = "sent"
			case 3:
				dto.DeliveryStatus = "delivered"
			case 4, 5:
				dto.DeliveryStatus = "read"
			default:
				dto.DeliveryStatus = "sent"
			}
		} else {
			dto.DeliveryStatus = "read"
		}
		for _, r := range webMsg.GetReactions() {
			if r == nil || strings.TrimSpace(r.GetText()) == "" {
				continue
			}
			isFromMe := false
			senderID := ""
			senderName := ""
			if key := r.GetKey(); key != nil {
				isFromMe = key.GetFromMe()
				if isFromMe {
					senderName = "You"
					senderID = "me"
				} else {
					pStr := firstNonEmpty(key.GetParticipant(), key.GetRemoteJID(), chatJID.String())
					senderID = pStr
					if pJID, err := types.ParseJID(pStr); err == nil {
						senderName = w.resolveChatTitle(pJID, "", "")
					} else {
						senderName = pStr
					}
				}
			}
			dto.Reactions = append(dto.Reactions, reactionDTO{
				ConversationRemoteID:  chatJID.String(),
				TargetMessageRemoteID: dto.RemoteID,
				Emoji:                 r.GetText(),
				SenderID:              senderID,
				SenderName:            senderName,
				IsFromMe:              isFromMe,
				Timestamp:             normalizeUnixSeconds(r.GetSenderTimestampMS()),
			})
		}

		batch = append(batch, dto)
		if dto.Timestamp >= latestTS {
			latestTS = dto.Timestamp
			latestPreview = groupPreviewForDTO(dto, chatJID.Server == types.GroupServer)
		}
	}

	if len(revokedIDs) > 0 && len(batch) > 0 {
		filtered := batch[:0]
		latestTS = 0
		latestPreview = ""
		for _, item := range batch {
			if revokedIDs[item.RemoteID] {
				continue
			}
			filtered = append(filtered, item)
			if item.Timestamp >= latestTS {
				latestTS = item.Timestamp
				latestPreview = groupPreviewForDTO(item, chatJID.Server == types.GroupServer)
			}
		}
		batch = filtered
	}

	matchedTargets := make(map[string]bool)
	for i := range batch {
		if extra, ok := reactionsByMsgID[batch[i].RemoteID]; ok && len(extra) > 0 {
			for _, r := range extra {
				if strings.TrimSpace(r.Emoji) != "" {
					batch[i].Reactions = append(batch[i].Reactions, r)
				}
			}
			matchedTargets[batch[i].RemoteID] = true
		}
	}

	if convTS := normalizeUnixSeconds(int64(conv.GetLastMsgTimestamp())); convTS > latestTS {
		latestTS = convTS
	}
	if convTS := normalizeUnixSeconds(int64(conv.GetConversationTimestamp())); convTS > latestTS {
		latestTS = convTS
	}
	if len(batch) == 0 && latestTS == 0 && len(reactionsByMsgID) == 0 && len(revokedIDs) == 0 {
		return
	}

	archived := conv.GetArchived()
	pinned := conv.GetPinned() > 0
	convDTO := conversationDTO{
		RemoteID:             chatJID.String(),
		Title:                title,
		IsGroup:              chatJID.Server == types.GroupServer,
		UnreadCount:          int(conv.GetUnreadCount()),
		LastMessageTimestamp: latestTS,
		LastMessagePreview:   latestPreview,
		IsArchived:           &archived,
		IsPinned:             &pinned,
	}
	w.emitConversation(convDTO)
	if len(batch) > 0 {
		w.emitMessages(batch)
	}
	for id := range revokedIDs {
		w.handler.OnMessageDeleted(w.accountID, chatJID.String(), id)
	}
	for targetID, extra := range reactionsByMsgID {
		if matchedTargets[targetID] {
			continue
		}
		for _, r := range extra {
			w.emitReaction(r)
		}
	}
}

func (w *WhatsMeowClient) reactionDTOFromProto(evt *events.Message, react *waE2E.ReactionMessage) (reactionDTO, bool) {
	if evt == nil || react == nil {
		return reactionDTO{}, false
	}
	targetID := ""
	if key := react.GetKey(); key != nil {
		targetID = key.GetID()
	}
	if targetID == "" {
		return reactionDTO{}, false
	}
	ts := normalizeUnixSeconds(react.GetSenderTimestampMS())
	if ts <= 0 {
		ts = evt.Info.Timestamp.Unix()
	}
	if ts <= 0 {
		ts = time.Now().Unix()
	}
	return reactionDTO{
		ConversationRemoteID:  evt.Info.Chat.String(),
		TargetMessageRemoteID: targetID,
		Emoji:                 react.GetText(),
		SenderID:              evt.Info.Sender.String(),
		SenderName:            w.senderDisplayName(evt),
		IsFromMe:              evt.Info.IsFromMe,
		Timestamp:             ts,
	}, true
}

func (w *WhatsMeowClient) handleReactionMessage(evt *events.Message, react *waE2E.ReactionMessage) {
	if dto, ok := w.reactionDTOFromProto(evt, react); ok {
		w.emitReaction(dto)
	}
}

func (w *WhatsMeowClient) resolveChatTitle(chatJID types.JID, primary string, fallback string) string {
	if candidate := strings.TrimSpace(primary); candidate != "" {
		return candidate
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if chatJID.Server == types.GroupServer {
		if w.client != nil {
			if info, err := w.client.GetGroupInfo(ctx, chatJID); err == nil && strings.TrimSpace(info.Name) != "" {
				return strings.TrimSpace(info.Name)
			}
		}
	} else if w.client != nil && w.client.Store != nil && w.client.Store.Contacts != nil {
		if contact, err := w.client.Store.Contacts.GetContact(ctx, chatJID); err == nil && contact.Found {
			for _, name := range []string{contact.FullName, contact.PushName, contact.BusinessName, contact.FirstName} {
				if strings.TrimSpace(name) != "" {
					return strings.TrimSpace(name)
				}
			}
		}
	}
	if candidate := strings.TrimSpace(fallback); candidate != "" {
		return candidate
	}
	if chatJID.User != "" {
		if chatJID.Server == types.DefaultUserServer {
			return "+" + chatJID.User
		}
		return chatJID.User
	}
	return chatJID.String()
}

func (w *WhatsMeowClient) convertEventMessage(evt *events.Message, downloadFullMedia bool) (messageDTO, bool) {
	msg := evt.Message
	if msg == nil {
		msg = evt.RawMessage
	}
	if msg == nil {
		return messageDTO{}, false
	}

	body := ""
	replyToID := ""
	replyToSenderName := ""
	replyToPreview := ""
	attachments := make([]attachmentDTO, 0)
	reactions := make([]reactionDTO, 0)

	applyContext := func(ctxInfo *waE2E.ContextInfo) {
		if replyToID != "" || ctxInfo == nil {
			return
		}
		replyToID, replyToSenderName, replyToPreview = w.extractReplyContext(ctxInfo)
	}

	if txt := msg.GetConversation(); txt != "" {
		body = txt
	} else if ext := msg.GetExtendedTextMessage(); ext != nil {
		body = ext.GetText()
		applyContext(ext.GetContextInfo())
	} else if msg.GetCall() != nil {
		body = "📞 Voice call"
	}

	if img := msg.GetImageMessage(); img != nil {
		if body == "" {
			body = img.GetCaption()
		}
		applyContext(img.GetContextInfo())
		att := attachmentDTO{
			Filename:      "Photo.jpg",
			MimeType:      firstNonEmpty(img.GetMimetype(), "image/jpeg"),
			ByteSize:      int64(img.GetFileLength()),
			ThumbnailPath: w.saveBytes(evt.Info.ID+"-thumb.jpg", img.GetJPEGThumbnail()),
			RemotePayload: encodeWAMediaDescriptor(img.GetDirectPath(), img.GetMediaKey(), img.GetFileEncSHA256(), img.GetFileSHA256(), "image"),
		}
		att.LocalPath = w.resolveOrDownloadMedia(evt.Info.ID, att.Filename, img, downloadFullMedia)
		attachments = append(attachments, att)
	}

	if doc := msg.GetDocumentMessage(); doc != nil {
		if body == "" {
			body = doc.GetCaption()
		}
		applyContext(doc.GetContextInfo())
		fname := firstNonEmpty(doc.GetFileName(), doc.GetTitle(), "Document")
		att := attachmentDTO{
			Filename:      fname,
			MimeType:      firstNonEmpty(doc.GetMimetype(), "application/octet-stream"),
			ByteSize:      int64(doc.GetFileLength()),
			ThumbnailPath: w.saveBytes(evt.Info.ID+"-doc-thumb.jpg", doc.GetJPEGThumbnail()),
			RemotePayload: encodeWAMediaDescriptor(doc.GetDirectPath(), doc.GetMediaKey(), doc.GetFileEncSHA256(), doc.GetFileSHA256(), "document"),
		}
		shouldDL := downloadFullMedia && doc.GetFileLength() <= 20*1024*1024
		att.LocalPath = w.resolveOrDownloadMedia(evt.Info.ID, fname, doc, shouldDL)
		attachments = append(attachments, att)
	}

	if audio := msg.GetAudioMessage(); audio != nil {
		applyContext(audio.GetContextInfo())
		att := attachmentDTO{
			Filename:      "Voice Message.ogg",
			MimeType:      firstNonEmpty(audio.GetMimetype(), "audio/ogg"),
			ByteSize:      int64(audio.GetFileLength()),
			RemotePayload: encodeWAMediaDescriptor(audio.GetDirectPath(), audio.GetMediaKey(), audio.GetFileEncSHA256(), audio.GetFileSHA256(), "audio"),
		}
		shouldDL := downloadFullMedia && audio.GetFileLength() <= 15*1024*1024
		att.LocalPath = w.resolveOrDownloadMedia(evt.Info.ID, att.Filename, audio, shouldDL)
		attachments = append(attachments, att)
	}

	if vid := msg.GetVideoMessage(); vid != nil {
		if body == "" {
			body = vid.GetCaption()
		}
		applyContext(vid.GetContextInfo())
		att := attachmentDTO{
			Filename:      "Video.mp4",
			MimeType:      firstNonEmpty(vid.GetMimetype(), "video/mp4"),
			ByteSize:      int64(vid.GetFileLength()),
			ThumbnailPath: w.saveBytes(evt.Info.ID+"-video-thumb.jpg", vid.GetJPEGThumbnail()),
			RemotePayload: encodeWAMediaDescriptor(vid.GetDirectPath(), vid.GetMediaKey(), vid.GetFileEncSHA256(), vid.GetFileSHA256(), "video"),
		}
		att.LocalPath = w.resolveOrDownloadMedia(evt.Info.ID, att.Filename, vid, false)
		attachments = append(attachments, att)
	}

	if sticker := msg.GetStickerMessage(); sticker != nil {
		applyContext(sticker.GetContextInfo())
		att := attachmentDTO{
			Filename:      "Sticker.webp",
			MimeType:      firstNonEmpty(sticker.GetMimetype(), "image/webp"),
			ByteSize:      int64(sticker.GetFileLength()),
			RemotePayload: encodeWAMediaDescriptor(sticker.GetDirectPath(), sticker.GetMediaKey(), sticker.GetFileEncSHA256(), sticker.GetFileSHA256(), "sticker"),
		}
		att.LocalPath = w.resolveOrDownloadMedia(evt.Info.ID, att.Filename, sticker, downloadFullMedia)
		attachments = append(attachments, att)
	}

	if loc := msg.GetLocationMessage(); loc != nil {
		applyContext(loc.GetContextInfo())
		if body == "" {
			body = "📍 " + firstNonEmpty(strings.TrimSpace(loc.GetName()), "Location")
		}
		if loc.DegreesLatitude != nil && loc.DegreesLongitude != nil {
			if att, ok := w.locationAttachment(evt.Info.ID, loc.GetDegreesLatitude(), loc.GetDegreesLongitude(), loc.GetName(), loc.GetAddress(), loc.GetJPEGThumbnail()); ok {
				attachments = append(attachments, att)
			}
		}
	}
	if loc := msg.GetLiveLocationMessage(); loc != nil {
		applyContext(loc.GetContextInfo())
		if body == "" {
			body = "📍 " + firstNonEmpty(strings.TrimSpace(loc.GetCaption()), "Location")
		}
		if loc.DegreesLatitude != nil && loc.DegreesLongitude != nil {
			if att, ok := w.locationAttachment(evt.Info.ID, loc.GetDegreesLatitude(), loc.GetDegreesLongitude(), loc.GetCaption(), "", loc.GetJPEGThumbnail()); ok {
				attachments = append(attachments, att)
			}
		}
	}

	if contact := msg.GetContactMessage(); contact != nil && body == "" {
		name := strings.TrimSpace(contact.GetDisplayName())
		if name != "" {
			body = "👤 " + name
		} else {
			body = "👤 Contact"
		}
	}

	body = strings.TrimSpace(body)
	if body == "" && len(attachments) == 0 {
		return messageDTO{}, false
	}

	ts := evt.Info.Timestamp.Unix()
	if ts <= 0 {
		ts = time.Now().Unix()
	}

	status := "read"
	if evt.Info.IsFromMe {
		status = "sent"
	}

	return messageDTO{
		RemoteID:             evt.Info.ID,
		ConversationRemoteID: evt.Info.Chat.String(),
		SenderID:             evt.Info.Sender.String(),
		SenderName:           w.senderDisplayName(evt),
		Body:                 body,
		Timestamp:            ts,
		IsOutgoing:           evt.Info.IsFromMe,
		DeliveryStatus:       status,
		ReplyToMessageID:     replyToID,
		ReplyToSenderName:    replyToSenderName,
		ReplyToPreview:       replyToPreview,
		Attachments:          attachments,
		Reactions:            reactions,
	}, true
}

func (w *WhatsMeowClient) senderDisplayName(evt *events.Message) string {
	if evt.Info.IsFromMe {
		return "You"
	}
	if strings.TrimSpace(evt.Info.PushName) != "" {
		return strings.TrimSpace(evt.Info.PushName)
	}
	senderName := evt.Info.Sender.User
	if evt.Info.Sender.Server == types.DefaultUserServer && senderName != "" {
		return "+" + senderName
	}
	return senderName
}

func (w *WhatsMeowClient) extractReplyContext(ctxInfo *waE2E.ContextInfo) (string, string, string) {
	if ctxInfo == nil {
		return "", "", ""
	}
	replyID := ctxInfo.GetStanzaID()
	senderName := ""
	if pStr := strings.TrimSpace(ctxInfo.GetParticipant()); pStr != "" {
		if pJID, err := types.ParseJID(pStr); err == nil {
			if w.client != nil && w.client.Store.ID != nil && pJID.User == w.client.Store.ID.User {
				senderName = "You"
			} else {
				senderName = w.resolveChatTitle(pJID, "", "")
			}
		} else {
			senderName = pStr
		}
	}
	preview := quotedMessageSnippet(ctxInfo.GetQuotedMessage())
	return replyID, senderName, preview
}

func quotedMessageSnippet(q *waE2E.Message) string {
	if q == nil {
		return ""
	}
	if txt := strings.TrimSpace(q.GetConversation()); txt != "" {
		return txt
	}
	if ext := q.GetExtendedTextMessage(); ext != nil {
		if txt := strings.TrimSpace(ext.GetText()); txt != "" {
			return txt
		}
	}
	if img := q.GetImageMessage(); img != nil {
		if cap := strings.TrimSpace(img.GetCaption()); cap != "" {
			return "📷 " + cap
		}
		return "📷 Photo"
	}
	if doc := q.GetDocumentMessage(); doc != nil {
		fname := firstNonEmpty(doc.GetFileName(), doc.GetTitle(), "Document")
		return "📎 " + fname
	}
	if vid := q.GetVideoMessage(); vid != nil {
		if cap := strings.TrimSpace(vid.GetCaption()); cap != "" {
			return "🎬 " + cap
		}
		return "🎬 Video"
	}
	if q.GetAudioMessage() != nil {
		return "🎤 Voice Message"
	}
	if q.GetStickerMessage() != nil {
		return "Sticker"
	}
	return ""
}

func (w *WhatsMeowClient) resolveOrDownloadMedia(
	msgID string,
	filename string,
	downloadable whatsmeow.DownloadableMessage,
	downloadFull bool,
) string {
	target := w.cachedMediaPath(msgID + "-" + filename)
	if target != "" {
		if info, err := os.Stat(target); err == nil && info.Size() > 0 {
			return target
		}
	}
	if downloadFull && w.mediaDir != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		data, err := w.client.Download(ctx, downloadable)
		cancel()
		if err == nil && len(data) > 0 {
			return w.saveBytes(msgID+"-"+filename, data)
		}
	}
	return ""
}

func (w *WhatsMeowClient) cachedMediaPath(rawName string) string {
	if w.mediaDir == "" {
		return ""
	}
	cleanName := safeFileRegex.ReplaceAllString(rawName, "_")
	return filepath.Join(w.mediaDir, cleanName)
}

func encodeWAMediaDescriptor(directPath string, mediaKey, fileEncSHA256, fileSHA256 []byte, mediaType string) string {
	if strings.TrimSpace(directPath) == "" || len(mediaKey) == 0 {
		return ""
	}
	desc := waMediaDescriptor{
		DirectPath:    directPath,
		MediaKey:      base64.StdEncoding.EncodeToString(mediaKey),
		FileEncSHA256: base64.StdEncoding.EncodeToString(fileEncSHA256),
		FileSHA256:    base64.StdEncoding.EncodeToString(fileSHA256),
		MediaType:     mediaType,
	}
	raw, err := json.Marshal(desc)
	if err != nil {
		return ""
	}
	return string(raw)
}

func (w *WhatsMeowClient) saveBytes(rawName string, data []byte) string {
	if w.mediaDir == "" || len(data) == 0 {
		return ""
	}
	cleanName := safeFileRegex.ReplaceAllString(rawName, "_")
	target := filepath.Join(w.mediaDir, cleanName)
	if err := os.WriteFile(target, data, 0o644); err != nil {
		return ""
	}
	return target
}

func (w *WhatsMeowClient) avatarCachePath(remoteID string) string {
	if w.mediaDir == "" || remoteID == "" {
		return ""
	}
	dir := filepath.Join(w.mediaDir, "avatars")
	_ = os.MkdirAll(dir, 0o755)
	safe := safeFileRegex.ReplaceAllString(remoteID, "_")
	return filepath.Join(dir, "wa_"+safe+".jpg")
}

func (w *WhatsMeowClient) scheduleAvatarFetch(conv conversationDTO) {
	if w.mediaDir == "" || conv.RemoteID == "" || w.client == nil {
		return
	}
	w.avatarMu.Lock()
	if w.avatarAttempted == nil {
		w.avatarAttempted = make(map[string]bool)
	}
	if w.avatarSem == nil {
		w.avatarSem = make(chan struct{}, 3)
	}
	if w.avatarAttempted[conv.RemoteID] {
		w.avatarMu.Unlock()
		return
	}
	w.avatarAttempted[conv.RemoteID] = true
	sem := w.avatarSem
	w.avatarMu.Unlock()

	go func() {
		sem <- struct{}{}
		defer func() { <-sem }()

		if w.client == nil || !w.client.IsConnected() {
			return
		}
		jid, err := types.ParseJID(conv.RemoteID)
		if err != nil {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
		defer cancel()
		info, err := w.client.GetProfilePictureInfo(ctx, jid, &whatsmeow.GetProfilePictureParams{Preview: true})
		if err != nil || info == nil || strings.TrimSpace(info.URL) == "" {
			return
		}
		httpClient := &http.Client{Timeout: 12 * time.Second}
		resp, err := httpClient.Get(info.URL)
		if err != nil || resp == nil {
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
		if err != nil || len(data) == 0 {
			return
		}
		target := w.avatarCachePath(conv.RemoteID)
		if target == "" {
			return
		}
		if err := os.WriteFile(target, data, 0o644); err != nil {
			return
		}
		conv.AvatarURL = target
		raw, err := json.Marshal(conv)
		if err == nil {
			w.handler.OnConversationJSON(w.accountID, string(raw))
		}
	}()
}

func (w *WhatsMeowClient) ensurePresenceSubscribed(jid types.JID) {
	if w.client == nil || jid.Server != types.DefaultUserServer {
		return
	}
	nonAD := jid.ToNonAD()
	key := nonAD.String()
	w.presenceMu.Lock()
	if w.presenceSubscribed[key] {
		w.presenceMu.Unlock()
		return
	}
	w.presenceSubscribed[key] = true
	w.presenceMu.Unlock()

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = w.client.SubscribePresence(ctx, nonAD)
	}()
}

func (w *WhatsMeowClient) handlePresenceEvent(evt *events.Presence) {
	if evt == nil || evt.From.Server != types.DefaultUserServer {
		return
	}
	key := evt.From.ToNonAD().String()
	var presence string
	w.presenceMu.Lock()
	if !evt.Unavailable {
		delete(w.lastSeenByJID, key)
		presence = "online"
	} else {
		lastSeen := evt.LastSeen
		if lastSeen.IsZero() {
			if prev, ok := w.lastSeenByJID[key]; ok {
				lastSeen = prev
			} else if w.emittedPresence[key] == "online" {
				lastSeen = time.Now()
			}
		}
		if !lastSeen.IsZero() {
			w.lastSeenByJID[key] = lastSeen
		}
		if !lastSeen.IsZero() && time.Since(lastSeen) <= 15*time.Minute {
			presence = "away"
		} else {
			presence = "offline"
		}
	}
	prev, hadPrev := w.emittedPresence[key]
	changed := !hadPrev || prev != presence
	w.emittedPresence[key] = presence
	w.presenceMu.Unlock()

	if changed {
		w.handler.OnPresence(w.accountID, w.canonicalRemoteID(key), presence)
	}
}

func (w *WhatsMeowClient) presenceTickerLoop() {
	w.mu.Lock()
	ctx := w.ctx
	w.mu.Unlock()
	if ctx == nil {
		ctx = context.Background()
	}
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			type presenceChange struct {
				remoteID string
				presence string
			}
			var changes []presenceChange
			w.presenceMu.Lock()
			for key, lastSeen := range w.lastSeenByJID {
				if w.emittedPresence[key] == "away" && time.Since(lastSeen) > 15*time.Minute {
					w.emittedPresence[key] = "offline"
					changes = append(changes, presenceChange{
						remoteID: key,
						presence: "offline",
					})
				}
			}
			w.presenceMu.Unlock()
			for _, ch := range changes {
				w.handler.OnPresence(w.accountID, w.canonicalRemoteID(ch.remoteID), ch.presence)
			}
		}
	}
}

func (w *WhatsMeowClient) emitConversation(conv conversationDTO) {
	if conv.IsGroup && conv.ParticipantCount == nil {
		w.groupMetadataMu.RLock()
		count := w.groupMemberCounts[conv.RemoteID]
		w.groupMetadataMu.RUnlock()
		if count > 0 {
			conv.ParticipantCount = &count
		}
	}
	original := conv.RemoteID
	conv.RemoteID = w.canonicalRemoteID(original)
	if jid, err := types.ParseJID(conv.RemoteID); err == nil && jid.Server == types.DefaultUserServer {
		if lid := w.pairedLID(jid); !lid.IsEmpty() {
			conv.AliasRemoteIDs = []string{lid.String()}
		}
		if original != conv.RemoteID {
			conv.Title = w.resolveChatTitle(jid, "", conv.Title)
		}
	}
	if !conv.IdentityOnly && conv.AvatarURL == "" {
		if path := w.avatarCachePath(conv.RemoteID); path != "" {
			if st, err := os.Stat(path); err == nil && st.Size() > 0 {
				conv.AvatarURL = path
			} else {
				w.scheduleAvatarFetch(conv)
			}
		}
	}
	raw, err := json.Marshal(conv)
	if err != nil {
		return
	}
	w.handler.OnConversationJSON(w.accountID, string(raw))
}

func (w *WhatsMeowClient) emitMessages(msgs []messageDTO) {
	if len(msgs) == 0 {
		return
	}
	for i := range msgs {
		msgs[i].ConversationRemoteID = w.canonicalRemoteID(msgs[i].ConversationRemoteID)
	}
	raw, err := json.Marshal(msgs)
	if err != nil {
		return
	}
	w.handler.OnMessagesJSON(w.accountID, string(raw))
}

func (w *WhatsMeowClient) emitReaction(reaction reactionDTO) {
	reaction.ConversationRemoteID = w.canonicalRemoteID(reaction.ConversationRemoteID)
	raw, err := json.Marshal(reaction)
	if err != nil {
		return
	}
	w.handler.OnReactionJSON(w.accountID, string(raw))
}

func normalizeUnixSeconds(ts int64) int64 {
	if ts > 1_000_000_000_000 {
		return ts / 1000
	}
	return ts
}

func groupPreviewForDTO(dto messageDTO, isGroup bool) string {
	base := previewForDTO(dto)
	if !isGroup || base == "" {
		return base
	}
	sender := strings.TrimSpace(dto.SenderName)
	if dto.IsOutgoing {
		sender = "You"
	}
	if sender == "" {
		return base
	}
	return sender + ": " + base
}

func previewForDTO(dto messageDTO) string {
	if dto.Body != "" {
		return dto.Body
	}
	if len(dto.Attachments) > 0 {
		return "📎 " + dto.Attachments[0].Filename
	}
	return ""
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

// GetGroupParticipants returns the full participant list of a WhatsApp group as JSON.
func (w *WhatsMeowClient) GetGroupParticipants(chatRemoteID string) (string, error) {
	if w.client == nil || !w.client.IsConnected() {
		return "", errors.New("whatsapp client is not connected")
	}
	groupJID, err := types.ParseJID(strings.TrimSpace(chatRemoteID))
	if err != nil {
		return "", fmt.Errorf("invalid group JID %q: %w", chatRemoteID, err)
	}
	if groupJID.Server != types.GroupServer {
		return "[]", nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	info, err := w.client.GetGroupInfo(ctx, groupJID)
	if err != nil {
		return "", err
	}

	type participantDTO struct {
		ID     string `json:"id"`
		Name   string `json:"name"`
		Role   string `json:"role,omitempty"`
		Phone  string `json:"phone,omitempty"`
		IsSelf bool   `json:"isSelf,omitempty"`
	}

	var selfID, selfLID string
	if w.client.Store != nil {
		if w.client.Store.ID != nil {
			selfID = w.client.Store.ID.ToNonAD().String()
		}
		selfLID = w.client.Store.LID.ToNonAD().String()
	}

	lookupName := func(jid types.JID) string {
		if jid.IsEmpty() || w.client.Store == nil || w.client.Store.Contacts == nil {
			return ""
		}
		contact, err := w.client.Store.Contacts.GetContact(ctx, jid)
		if err != nil || !contact.Found {
			return ""
		}
		return firstNonEmpty(contact.FullName, contact.PushName, contact.BusinessName, contact.FirstName)
	}

	out := make([]participantDTO, 0, len(info.Participants))
	for _, p := range info.Participants {
		jid := p.JID.ToNonAD()
		phoneJID := p.PhoneNumber.ToNonAD()
		if phoneJID.IsEmpty() && jid.Server == types.DefaultUserServer {
			phoneJID = jid
		}

		name := lookupName(jid)
		if name == "" && !phoneJID.IsEmpty() && phoneJID != jid {
			name = lookupName(phoneJID)
		}
		if name == "" && strings.TrimSpace(p.DisplayName) != "" {
			name = strings.TrimSpace(p.DisplayName)
		}

		phone := ""
		if !phoneJID.IsEmpty() && phoneJID.Server == types.DefaultUserServer && phoneJID.User != "" {
			phone = "+" + phoneJID.User
		}
		if name == "" {
			if phone != "" {
				name = phone
			} else if jid.User != "" {
				name = jid.User
			} else {
				name = jid.String()
			}
		}

		role := ""
		if p.IsSuperAdmin {
			role = "Owner"
		} else if p.IsAdmin {
			role = "Admin"
		}

		id := jid.String()
		if !phoneJID.IsEmpty() {
			id = phoneJID.String()
		}
		selfMatch := (selfID != "" && (jid.String() == selfID || (!phoneJID.IsEmpty() && phoneJID.String() == selfID))) ||
			(selfLID != "" && jid.String() == selfLID)

		out = append(out, participantDTO{
			ID:     id,
			Name:   name,
			Role:   role,
			Phone:  phone,
			IsSelf: selfMatch,
		})
	}

	raw, err := json.Marshal(out)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}
