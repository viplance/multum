// Package messengerbridge embeds the unofficial Messenger client on the user's device.
// It has no Matrix or Multum server dependency. All secret state is held in memory
// and handed back to the host's per-account Keychain through StateStore.
package messengerbridge

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"
	zerologlog "github.com/rs/zerolog/log"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	metaTypes "go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMediaTransport"
	"go.mau.fi/whatsmeow/store/sqlstore"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

// Suppress upstream parser diagnostics which can contain protocol payloads.
func init() { zerologlog.Logger = zerolog.Nop() }

type StateStore interface{ Save(stateJSON string) error }

type mediaDescriptor struct {
	Transport []byte `json:"transport"`
	Kind      string `json:"kind"`
}

type savedState struct {
	Cookies   map[cookies.MetaCookieName]string `json:"cookies,omitempty"`
	Version   int                               `json:"version"`
	AccountID string                            `json:"accountID"`
	UserID    string                            `json:"userID"`
	DeviceDB  []byte                            `json:"deviceDB"`
	History   *securehistory.Device             `json:"history,omitempty"`
	Media     map[string]mediaDescriptor        `json:"media,omitempty"`
}

type conversationDTO struct {
	ParticipantCount     *int64 `json:"participantCount,omitempty"`
	RemoteID             string `json:"remoteID"`
	Title                string `json:"title"`
	IsGroup              bool   `json:"isGroup"`
	UnreadCount          int    `json:"unreadCount"`
	LastMessageTimestamp int64  `json:"lastMessageTimestamp"`
	LastMessagePreview   string `json:"lastMessagePreview"`
	AvatarURL            string `json:"avatarURL"`
}

type attachmentDTO struct {
	Filename      string `json:"filename"`
	MimeType      string `json:"mimeType"`
	ByteSize      int64  `json:"byteSize"`
	RemotePayload string `json:"remotePayload"`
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
	ReplyToPreview       string          `json:"replyToPreview"`
	Attachments          []attachmentDTO `json:"attachments"`
}

// Session is isolated by both the Multum account UUID and Meta's c_user ID.
type Session struct {
	deferredEncrypted map[deliveryKey]bool
	sinkMu            sync.RWMutex
	deliveryMu        sync.Mutex
	sink              MessageSink
	pendingDelivery   map[deliveryKey]uint64
	deliveryVersion   uint64
	diagnosticMu      sync.RWMutex
	diagnosticLogger  DiagnosticLogger
	opMu              sync.Mutex
	mu                sync.RWMutex
	stateMu           sync.Mutex
	accountID, userID string
	client            *messagix.Client
	e2ee              *whatsmeow.Client
	db                *sql.DB
	container         *sqlstore.Container
	history           *securehistory.Device
	store             StateStore
	ctx               context.Context
	cancel            context.CancelFunc
	started, stopped  bool
	ready             chan struct{}
	readyOnce         sync.Once
	contacts          map[int64]string
	threads           map[int64]*table.LSDeleteThenInsertThread
	messages          map[int64]map[string]messageDTO
	media             map[string]mediaDescriptor
	hybrid            map[int64]int64
}

func NewClient(accountID, cookiesJSON, stateJSON string, store StateStore) (*Session, error) {
	if accountID == "" || store == nil {
		return nil, errors.New("Messenger account and Keychain state store are required")
	}
	c := &cookies.Cookies{Platform: metaTypes.Facebook}
	if err := json.Unmarshal([]byte(cookiesJSON), c); err != nil {
		return nil, errors.New("invalid Messenger cookies")
	}
	if !c.IsLoggedIn() {
		return nil, errors.New("Messenger sign-in required in Settings")
	}
	var values map[string]string
	_ = json.Unmarshal([]byte(cookiesJSON), &values)
	userID := values["c_user"]
	if _, err := strconv.ParseInt(userID, 10, 64); err != nil {
		return nil, errors.New("invalid Messenger account ID")
	}
	state := savedState{}
	if stateJSON != "" {
		if err := json.Unmarshal([]byte(stateJSON), &state); err != nil {
			return nil, errors.New("invalid Messenger Keychain state")
		}
		if state.Version != 1 || state.AccountID != accountID || state.UserID != userID {
			return nil, errors.New("Messenger Keychain state belongs to another account")
		}
	}
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	ctx, cancel := context.WithCancel(context.Background())
	if len(state.DeviceDB) > 0 {
		conn, e := db.Conn(ctx)
		if e != nil {
			cancel()
			db.Close()
			return nil, e
		}
		err = conn.Raw(func(raw any) error { return raw.(interface{ Deserialize([]byte) error }).Deserialize(state.DeviceDB) })
		_ = conn.Close()
		if err != nil {
			cancel()
			db.Close()
			return nil, fmt.Errorf("restore Messenger device keys: %w", err)
		}
	}
	if _, err = db.ExecContext(ctx, "PRAGMA foreign_keys=ON"); err != nil {
		cancel()
		db.Close()
		return nil, err
	}
	container := sqlstore.NewWithDB(db, "sqlite", waLog.Noop)
	if err = container.Upgrade(ctx); err != nil {
		cancel()
		db.Close()
		return nil, err
	}
	s := &Session{accountID: accountID, userID: userID, client: messagix.NewClient(c, zerolog.Nop(), &messagix.Config{NativeMailbox: true}), db: db, container: container, history: state.History, store: store, ctx: ctx, cancel: cancel, ready: make(chan struct{}), contacts: map[int64]string{}, threads: map[int64]*table.LSDeleteThenInsertThread{}, messages: map[int64]map[string]messageDTO{}}
	s.hybrid = map[int64]int64{}
	s.media = state.Media
	if s.media == nil {
		s.media = map[string]mediaDescriptor{}
	}
	s.client.SetEventHandler(s.handleEvent)
	return s, nil
}

func (s *Session) persist() error {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	var data []byte
	err = conn.Raw(func(raw any) error {
		var e error
		data, e = raw.(interface{ Serialize() ([]byte, error) }).Serialize()
		return e
	})
	_ = conn.Close()
	if err != nil {
		return err
	}
	s.mu.RLock()
	state, err := json.Marshal(savedState{Cookies: s.client.GetCookies().GetAll(), Version: 1, AccountID: s.accountID, UserID: s.userID, DeviceDB: data, History: s.history, Media: s.media})
	s.mu.RUnlock()
	if err != nil {
		return err
	}
	return s.store.Save(string(state))
}

func (s *Session) start() error {
	defer s.deliverPending()
	if s.stopped {
		return errors.New("Messenger session is closed")
	}
	if s.started {
		return s.ensureE2EE()
	}
	s.diagnostic("inbox_connect_started", 0, "", nil)
	ctx, cancel := context.WithTimeout(s.ctx, 45*time.Second)
	defer cancel()
	_, tbl, err := s.client.LoadMessagesPage(ctx)
	if err != nil {
		return fmt.Errorf("Messenger native login: %w", err)
	}
	s.ingest(tbl)
	if err = s.client.Connect(s.ctx); err != nil {
		return err
	}
	select {
	case <-s.ready:
	case <-ctx.Done():
		s.client.Disconnect()
		return errors.New("Messenger native connection timed out")
	}
	s.started = true
	s.diagnostic("inbox_connected", 0, "", map[string]any{"encrypted_transport_initialized": s.e2ee != nil})
	return s.ensureE2EE()
}

func (s *Session) handleEvent(_ context.Context, evt any) {
	switch e := evt.(type) {
	case *table.LSTable:
		s.ingest(e)
	case *messagix.ConnectedEvent, *messagix.ReconnectedEvent:
		s.readyOnce.Do(func() { close(s.ready) })
	}
}

func (s *Session) ingest(tbl *table.LSTable) {
	if tbl == nil {
		return
	}
	s.mu.Lock()
	defer func() { s.mu.Unlock(); s.deliverPending() }()
	for _, c := range tbl.LSDeleteThenInsertContact {
		s.contacts[c.Id] = c.Name
	}
	for _, c := range tbl.LSVerifyContactRowExists {
		s.contacts[c.ContactId] = c.Name
	}
	for _, t := range tbl.LSDeleteThenInsertThread {
		s.diagnostic("chat_metadata_updated", t.ThreadKey, "", map[string]any{"encrypted": t.ThreadType.IsWhatsApp(), "unread": t.LastActivityTimestampMs > t.LastReadWatermarkTimestampMs})
		s.threads[t.ThreadKey] = t
	}
	for _, t := range tbl.LSUpdateOrInsertThread {
		var count int64
		if old := s.threads[t.ThreadKey]; old != nil {
			count = old.MemberCount
		}
		s.diagnostic("chat_metadata_updated", t.ThreadKey, "", map[string]any{"encrypted": t.ThreadType.IsWhatsApp(), "unread": t.LastActivityTimestampMs > t.LastReadWatermarkTimestampMs})
		s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{MemberCount: count, ThreadKey: t.ThreadKey, ThreadName: t.ThreadName, ThreadType: t.ThreadType, ThreadPictureUrl: t.ThreadPictureUrl, Snippet: t.Snippet, LastActivityTimestampMs: t.LastActivityTimestampMs, LastReadWatermarkTimestampMs: t.LastReadWatermarkTimestampMs}
	}
	for _, change := range tbl.LSAddToMemberCount {
		if thread := s.threads[change.ThreadKey]; thread != nil && thread.MemberCount > 0 {
			thread.MemberCount += change.IncrementCount
		}
	}
	for _, t := range tbl.LSVerifyThreadExists {
		if s.threads[t.ThreadKey] == nil {
			s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{ThreadKey: t.ThreadKey, ThreadType: t.ThreadType}
		}
	}
	for _, t := range tbl.LSVerifyHybridThreadExists {
		s.diagnostic("thread_mapping_received", t.ThreadKey, "", map[string]any{"messages_under_transport_id": len(s.messages[t.ThreadJID])})
		s.bindHybridLocked(t.ThreadKey, t.ThreadJID)
		if s.threads[t.ThreadKey] == nil {
			s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{ThreadKey: t.ThreadKey, ThreadType: t.ThreadType, ThreadName: s.contacts[t.ThreadJID], LastActivityTimestampMs: t.LastActivityTimestampMS, LastReadWatermarkTimestampMs: t.LastReadWatermarkTimestampMS}
		}
	}
	for _, t := range tbl.LSUpdateThreadAuthorityAndMappingWithOTIDFromJID {
		s.diagnostic("thread_mapping_updated", t.ThreadKey, "", map[string]any{"messages_under_transport_id": len(s.messages[t.ThreadJID])})
		s.bindHybridLocked(t.ThreadKey, t.ThreadJID)
	}

	for _, m := range tbl.LSInsertMessage {
		s.addLS(m)
	}
	for _, m := range tbl.LSUpsertMessage {
		s.addLS(m.ToInsert())
	}
	for _, a := range tbl.LSInsertBlobAttachment {
		s.addAttachment(a.ThreadKey, a.MessageId, attachmentDTO{Filename: a.Filename, MimeType: a.PlayableUrlMimeType, ByteSize: a.Filesize, RemotePayload: a.PlayableUrl})
	}
	for _, a := range tbl.LSInsertAttachment {
		s.addAttachment(a.ThreadKey, a.MessageId, attachmentDTO{Filename: a.Filename, MimeType: a.AttachmentMimeType, ByteSize: a.Filesize, RemotePayload: a.PlayableUrl})
	}

}

func (s *Session) addLS(m *table.LSInsertMessage) {
	if m == nil || m.IsUnsent || m.MessageId == "" || m.SubscriptErrorMessage != "" {
		return
	}
	s.put(messageDTO{RemoteID: m.MessageId, ConversationRemoteID: threadID(m.ThreadKey), SenderID: strconv.FormatInt(m.SenderId, 10), SenderName: s.contacts[m.SenderId], Body: m.Text, Timestamp: m.TimestampMs / 1000, IsOutgoing: strconv.FormatInt(m.SenderId, 10) == s.userID, DeliveryStatus: "sent", ReplyToMessageID: m.ReplySourceId, ReplyToPreview: m.ReplySnippet})
}

func threadID(id int64) string { return "fb:" + strconv.FormatInt(id, 10) }
func parseThread(raw string) (int64, error) {
	id, err := strconv.ParseInt(strings.TrimPrefix(raw, "fb:"), 10, 64)
	if err != nil || id <= 0 {
		return 0, errors.New("invalid Messenger thread ID")
	}
	return id, nil
}
func (s *Session) put(m messageDTO) {
	s.mergeMessageLocked(m)
}

func (s *Session) SyncConversationsJSON() (string, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	if err := s.start(); err != nil {
		return "", err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	result := []conversationDTO{}
	for _, t := range s.threads {
		if t.ThreadKey <= 0 {
			continue
		}
		title := t.ThreadName
		if title == "" {
			title = s.contacts[t.ThreadKey]
			if title == "" {
				title = s.contacts[s.hybrid[t.ThreadKey]]
			}
		}
		if title == "" {
			title = threadID(t.ThreadKey)
		}
		unread := 0
		if t.LastActivityTimestampMs > t.LastReadWatermarkTimestampMs {
			unread = 1
		}
		var count *int64
		if t.MemberCount > 0 {
			value := t.MemberCount
			count = &value
		}
		result = append(result, conversationDTO{ParticipantCount: count, RemoteID: threadID(t.ThreadKey), Title: title, IsGroup: !t.ThreadType.IsOneToOne(), UnreadCount: unread, LastMessageTimestamp: t.LastActivityTimestampMs / 1000, LastMessagePreview: t.Snippet, AvatarURL: t.ThreadPictureUrl})
	}
	sort.Slice(result, func(i, j int) bool { return result[i].LastMessageTimestamp > result[j].LastMessageTimestamp })
	data, err := json.Marshal(result)
	return string(data), err
}

func (s *Session) ensureE2EE() error {
	if s.e2ee != nil {
		s.diagnostic("encrypted_transport_reused", 0, "", map[string]any{"connected": s.e2ee.IsConnected()})
		return nil
	}
	s.diagnostic("encrypted_transport_starting", 0, "", nil)
	ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
	defer cancel()
	device, err := s.container.GetFirstDevice(ctx)
	if err != nil {
		return err
	}
	if device == nil {
		device = s.container.NewDevice()
	}
	s.client.SetDevice(device)
	if device.ID == nil {
		s.diagnostic("encrypted_device_registration_started", 0, "", nil)
		uid, _ := strconv.ParseInt(s.userID, 10, 64)
		if err = s.client.RegisterE2EE(ctx, uid); err != nil {
			return fmt.Errorf("register Messenger encrypted device: %w", err)
		}
		if err = device.Save(ctx); err != nil {
			return err
		}
		if err = s.persist(); err != nil {
			return err
		}
	}
	e2ee, err := s.client.PrepareE2EEClient()
	if err != nil {
		return err
	}
	e2ee.AddEventHandler(func(evt any) {
		switch evt.(type) {
		case *events.Connected:
			s.diagnostic("encrypted_transport_connected", 0, "", nil)
		case *events.Disconnected:
			s.diagnostic("encrypted_transport_disconnected", 0, "", nil)
		case *events.LoggedOut:
			s.diagnostic("encrypted_transport_logged_out", 0, "", nil)
		case *events.UndecryptableMessage:
			s.diagnostic("message_decryption_failed", 0, "", nil)
		}
		if m, ok := evt.(*events.FBMessage); ok {
			s.ingestFB(m)
			if err := s.persist(); err != nil {
				s.diagnostic("device_state_save_failed", 0, "", nil)
			}
		}
	})
	if err = e2ee.Connect(); err != nil {
		s.diagnostic("encrypted_transport_connect_failed", 0, "", nil)
		return fmt.Errorf("connect Messenger encrypted transport: %w", err)
	}
	s.e2ee = e2ee
	s.diagnostic("encrypted_transport_connect_requested", 0, "", nil)
	return s.persist()
}

func (s *Session) requireHistory() error {
	if s.history != nil && s.history.ID != "" {
		return nil
	}
	return errors.New("Encrypted history is unavailable. Open Settings → Facebook → Restore encrypted message history to try Facebook recovery.")
}

func validateWebHistoryDevice(device *securehistory.Device) error {
	if device == nil || device.ID == "" || device.BackupID == "" || len(device.StoragePrivateKey) != 32 || len(device.StoragePublicKey) != 32 || len(device.MailboxRootKey) != 32 || len(device.OCMFClientState) != 32 || len(device.Epochs) == 0 {
		return errors.New("Messenger web history keys are incomplete")
	}
	key, err := ecdh.X25519().NewPrivateKey(device.StoragePrivateKey)
	if err != nil || !bytes.Equal(key.PublicKey().Bytes(), device.StoragePublicKey) {
		return errors.New("Messenger web storage key pair is invalid")
	}
	for id, epoch := range device.Epochs {
		if id == "" || epoch.ID != id || len(epoch.RootKey) != 32 || len(epoch.AnonID) == 0 || len(epoch.AnonID) > 11 {
			return errors.New("Messenger web epoch keys are invalid")
		}
		for _, c := range epoch.AnonID {
			if c < '0' || c > '9' {
				return errors.New("Messenger web epoch identifier is invalid")
			}
		}
	}
	return nil
}

// ImportWebHistoryDevice transfers only confirmed, decrypted Meta key records.
// Verify an archive response before making them the native session's recovery state.
func (s *Session) ImportWebHistoryDevice(userID, deviceJSON, verificationThread string) (int, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	if userID != s.userID {
		return 0, errors.New("Messenger web recovery belongs to another account")
	}
	if len(deviceJSON) > 2*1024*1024 {
		return 0, errors.New("Messenger web recovery result is too large")
	}
	var device securehistory.Device
	if err := json.Unmarshal([]byte(deviceJSON), &device); err != nil {
		return 0, errors.New("invalid Messenger web history result")
	}
	if err := validateWebHistoryDevice(&device); err != nil {
		return 0, err
	}
	if err := s.start(); err != nil {
		return 0, err
	}
	id, err := parseThread(verificationThread)
	s.mu.RLock()
	if verificationThread == "" {
		var latest int64
		for _, t := range s.threads {
			if t.ThreadType.IsWhatsApp() && t.LastActivityTimestampMs > latest {
				id = t.ThreadKey
				latest = t.LastActivityTimestampMs
			}
		}
		err = nil
	}
	thread := s.threads[id]
	s.mu.RUnlock()
	if err != nil || thread == nil || !thread.ThreadType.IsWhatsApp() {
		return 0, errors.New("Select an encrypted Messenger chat to verify restored history")
	}
	ctx, cancel := context.WithTimeout(s.ctx, 45*time.Second)
	defer cancel()
	jid := s.jidForThread(id, thread.ThreadType)
	page, err := s.client.GetSecureHistoryClient().FetchMessages(ctx, &device, jid.User, true, time.Now().UnixMilli()+1, 5)
	if err != nil {
		return 0, fmt.Errorf("Messenger restored-key verification: %w", err)
	}
	uid, _ := strconv.ParseInt(s.userID, 10, 64)
	if len(page.Messages) == 0 {
		return 0, errors.New("No archived messages available to verify restored keys; choose a chat with older messages")
	}
	messages := page.Decrypt(ctx, &device, jid.User, uid, !thread.ThreadType.IsOneToOne())
	if len(messages) == 0 {
		return 0, errors.New("Messenger web keys could not decrypt native history")
	}
	s.mu.Lock()
	s.history = &device
	s.mu.Unlock()
	if err := s.persist(); err != nil {
		return 0, err
	}
	return len(messages), nil
}

func (s *Session) SyncMessagesJSON(remoteID string) (resultJSON string, syncErr error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	defer func() {
		if syncErr != nil {
			thread, _ := parseThread(remoteID)
			s.diagnostic("message_sync_failed", thread, "", nil)
		}
	}()
	if err := s.start(); err != nil {
		return "", err
	}
	id, err := parseThread(remoteID)
	if err != nil {
		return "", err
	}
	s.mu.RLock()
	thread := s.threads[id]
	s.mu.RUnlock()
	if thread == nil {
		return "", errors.New("Messenger thread is absent from the native inbox; sync the account first")
	}
	s.diagnostic("message_sync_started", id, "", map[string]any{"encrypted": thread.ThreadType.IsWhatsApp(), "history_keys_present": s.history != nil && s.history.ID != ""})
	ctx, cancel := context.WithTimeout(s.ctx, 45*time.Second)
	defer cancel()
	if thread.ThreadType.IsWhatsApp() {
		if err = s.ensureE2EE(); err != nil {
			return "", err
		}
		if err = s.catchup(ctx, thread); err != nil {
			return "", err
		}
	} else {
		tbl, e := s.client.ExecuteTasks(ctx, &socket.FetchMessagesTask{ThreadKey: id, Direction: 0, ReferenceTimestampMs: time.Now().UnixMilli() + 1, SyncGroup: 1})
		if e != nil {
			return "", fmt.Errorf("Messenger history: %w", e)
		}
		s.ingest(tbl)
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	result := []messageDTO{}
	for _, m := range s.messages[id] {
		if m.Body == "" && len(m.Attachments) == 0 {
			continue
		}
		result = append(result, m)
	}
	sort.Slice(result, func(i, j int) bool {
		if result[i].Timestamp == result[j].Timestamp {
			return result[i].RemoteID < result[j].RemoteID
		}
		return result[i].Timestamp < result[j].Timestamp
	})
	s.diagnostic("message_sync_completed", id, "", map[string]any{"messages": len(result)})
	data, err := json.Marshal(result)
	return string(data), err
}
func (s *Session) jidForThread(id int64, kind table.ThreadType) waTypes.JID {
	s.mu.RLock()
	mapped := s.hybrid[id]
	s.mu.RUnlock()
	if mapped > 0 {
		id = mapped
	}
	return chatJID(id, kind)
}

func chatJID(id int64, kind table.ThreadType) waTypes.JID {
	server := waTypes.MessengerServer
	if !kind.IsOneToOne() {
		server = waTypes.GroupServer
	}
	return waTypes.NewJID(strconv.FormatInt(id, 10), server)
}

func (s *Session) ingestFB(evt *events.FBMessage) {
	app := evt.GetConsumerApplication()
	if app == nil {
		s.diagnostic("message_application_unsupported", 0, evt.Info.ID, nil)
		return
	}
	content := app.GetPayload().GetContent()
	body := content.GetMessageText().GetText()
	if body == "" {
		body = content.GetExtendedTextMessage().GetText().GetText()
	}
	id, err := strconv.ParseInt(evt.Info.Chat.User, 10, 64)
	if err != nil {
		return
	}
	sender := evt.Info.Sender.User
	s.mu.Lock()
	defer func() { s.mu.Unlock(); s.deliverPending() }()
	mapped := false
	for key, jid := range s.hybrid {
		if jid == id {
			id = key
			mapped = true
			break
		}
	}
	s.diagnostic("decrypted_message_received", id, evt.Info.ID, map[string]any{"mapped_to_inbox": mapped})
	attachments := []attachmentDTO{}
	add := func(t *waMediaTransport.WAMediaTransport, kind, filename string) {
		if t == nil || t.GetIntegral() == nil {
			return
		}
		data, e := proto.Marshal(t.GetIntegral())
		if e != nil {
			return
		}
		key := fmt.Sprintf("fbmedia:%x", sha256.Sum256([]byte(s.accountID+":"+evt.Info.Chat.User+":"+evt.Info.ID+":"+kind)))
		s.media[key] = mediaDescriptor{Transport: data, Kind: kind}
		mime := t.GetAncillary().GetMimetype()
		attachments = append(attachments, attachmentDTO{Filename: filename, MimeType: mime, ByteSize: int64(t.GetAncillary().GetFileLength()), RemotePayload: key})
	}
	if m := content.GetImageMessage(); m != nil {
		if t, e := m.Decode(); e == nil {
			add(t.GetIntegral().GetTransport(), string(whatsmeow.MediaImage), "Photo.jpg")
		}
	}
	if m := content.GetVideoMessage(); m != nil {
		if t, e := m.Decode(); e == nil {
			add(t.GetIntegral().GetTransport(), string(whatsmeow.MediaVideo), "Video.mp4")
			if body == "" {
				body = t.GetAncillary().GetCaption().GetText()
			}
		}
	}
	if m := content.GetAudioMessage(); m != nil {
		if t, e := m.Decode(); e == nil {
			add(t.GetIntegral().GetTransport(), string(whatsmeow.MediaAudio), "Audio.ogg")
		}
	}
	if m := content.GetDocumentMessage(); m != nil {
		if t, e := m.Decode(); e == nil {
			add(t.GetIntegral().GetTransport(), string(whatsmeow.MediaDocument), "Document")
		}
	}
	if body == "" && len(attachments) == 0 {
		s.diagnostic("message_content_unsupported", id, evt.Info.ID, nil)
		return
	}
	s.diagnostic("message_cached", id, evt.Info.ID, map[string]any{"has_text": body != "", "attachments": len(attachments)})
	uid, _ := strconv.ParseInt(sender, 10, 64)
	if !mapped {
		thread := s.threads[id]
		if thread == nil || thread.ThreadType.IsOneToOne() || !thread.ThreadType.IsWhatsApp() {
			if s.deferredEncrypted == nil {
				s.deferredEncrypted = map[deliveryKey]bool{}
			}
			s.deferredEncrypted[deliveryKey{id, evt.Info.ID}] = true
		}
	}
	s.put(messageDTO{RemoteID: evt.Info.ID, ConversationRemoteID: threadID(id), SenderID: sender, SenderName: s.contacts[uid], Body: body, Timestamp: evt.Info.Timestamp.Unix(), IsOutgoing: evt.Info.IsFromMe, DeliveryStatus: "sent", Attachments: attachments})
}

func (s *Session) addAttachment(thread int64, messageID string, a attachmentDTO) {
	if a.RemotePayload == "" {
		return
	}
	messages := s.messages[thread]
	if messages == nil {
		return
	}
	m, ok := messages[messageID]
	if !ok {
		return
	}
	if a.Filename == "" {
		a.Filename = "Attachment"
	}
	for _, existing := range m.Attachments {
		if existing.RemotePayload == a.RemotePayload {
			return
		}
	}
	m.Attachments = append(m.Attachments, a)
	s.put(m)
}

// DownloadMedia resolves encrypted media keys from Keychain-backed state, never from SQLite message payloads.
func (s *Session) DownloadMedia(payload string) ([]byte, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	if err := s.start(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(s.ctx, 60*time.Second)
	defer cancel()
	if strings.HasPrefix(payload, "fbmedia:") {
		if err := s.ensureE2EE(); err != nil {
			return nil, err
		}
		s.mu.RLock()
		media, ok := s.media[payload]
		s.mu.RUnlock()
		if !ok {
			return nil, errors.New("Messenger media keys are missing; reload the conversation")
		}
		var transport waMediaTransport.WAMediaTransport_Integral
		if err := proto.Unmarshal(media.Transport, &transport); err != nil {
			return nil, err
		}
		return s.e2ee.DownloadFB(ctx, &transport, whatsmeow.MediaType(media.Kind))
	}
	u, err := url.Parse(payload)
	if err != nil || u.Scheme != "https" {
		return nil, errors.New("invalid Messenger media URL")
	}
	host := strings.ToLower(u.Hostname())
	if !strings.HasSuffix(host, ".fbcdn.net") && !strings.HasSuffix(host, ".facebook.com") && !strings.HasSuffix(host, ".fbsbx.com") {
		return nil, errors.New("unsupported Messenger media host")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, payload, nil)
	if err != nil {
		return nil, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("Messenger media HTTP %d", resp.StatusCode)
	}
	const maxBytes = 100 * 1024 * 1024
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxBytes {
		return nil, errors.New("Messenger media exceeds 100 MB")
	}
	return data, nil
}

// OpenDirectConversation opens an encrypted one-to-one thread without sending.
func (s *Session) OpenDirectConversation(participantID string) (string, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	id, err := parseThread(participantID)
	if err != nil {
		return "", err
	}
	if err = s.start(); err != nil {
		return "", err
	}
	s.mu.RLock()
	existing := s.threads[id]
	s.mu.RUnlock()
	if existing != nil && existing.ThreadType.IsOneToOne() {
		return threadID(id), nil
	}
	ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
	defer cancel()
	response, err := s.client.ExecuteTasks(ctx, &socket.CreateThreadTask{ThreadFBID: id, SyncGroup: 1})
	if err != nil {
		return "", err
	}
	s.ingest(response)
	response, err = s.client.ExecuteTasks(ctx, &socket.CreateWhatsAppThreadTask{
		WAJID: id, OfflineThreadKey: methods.GenerateEpochID(), ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE,
		FolderType: table.INBOX, BumpTimestampMS: time.Now().UnixMilli(),
	})
	if err != nil {
		return "", err
	}
	s.ingest(response)
	if len(response.LSIssueNewError) > 0 {
		return "", errors.New("Messenger rejected the personal chat")
	}
	if len(response.LSIssueNewTask) > 0 {
		tasks := make([]socket.Task, len(response.LSIssueNewTask))
		for i, task := range response.LSIssueNewTask {
			if task.GetLabel() == socket.TaskLabels["CreateThreadTask"] {
				var value struct {
					ThreadFBID int64 `json:"thread_fbid"`
				}
				if json.Unmarshal([]byte(task.TaskValue), &value) == nil && value.ThreadFBID > 0 {
					id = value.ThreadFBID
				}
			}
			tasks[i] = task
		}
		response, err = s.client.ExecuteTasks(ctx, tasks...)
		if err != nil {
			return "", err
		}
		s.ingest(response)
		if len(response.LSIssueNewError) > 0 {
			return "", errors.New("Messenger rejected the personal chat")
		}
	}
	s.mu.RLock()
	thread := s.threads[id]
	s.mu.RUnlock()
	if thread == nil || !thread.ThreadType.IsOneToOne() {
		return "", errors.New("Messenger did not confirm the personal chat")
	}
	return threadID(id), nil
}

func (s *Session) SendText(remoteID, body, replyID string) (string, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	if strings.TrimSpace(body) == "" {
		return "", errors.New("empty Messenger message")
	}
	if err := s.start(); err != nil {
		return "", err
	}
	id, err := parseThread(remoteID)
	if err != nil {
		return "", err
	}
	s.mu.RLock()
	thread := s.threads[id]
	s.mu.RUnlock()
	if thread == nil {
		return "", errors.New("unknown Messenger thread")
	}
	ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
	defer cancel()
	var messageID string
	if thread.ThreadType.IsWhatsApp() {
		if err = s.ensureE2EE(); err != nil {
			return "", err
		}
		if replyID != "" {
			return "", errors.New("Encrypted Messenger replies are not yet supported")
		}
		msg := &waConsumerApplication.ConsumerApplication{Payload: &waConsumerApplication.ConsumerApplication_Payload{Payload: &waConsumerApplication.ConsumerApplication_Payload_Content{Content: &waConsumerApplication.ConsumerApplication_Content{Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &waCommon.MessageText{Text: proto.String(body)}}}}}}
		resp, e := s.e2ee.SendFBMessage(ctx, s.jidForThread(id, thread.ThreadType), msg, nil)
		if e != nil {
			return "", e
		}
		messageID = resp.ID
	} else {
		otid := time.Now().UnixMilli() << 22
		task := &socket.SendMessageTask{ThreadId: id, Otid: otid, Text: body, SendType: 1, Source: table.MESSENGER_INBOX_IN_THREAD, SyncGroup: 1}
		if replyID != "" {
			task.ReplyMetaData = &socket.ReplyMetaData{ReplyMessageId: replyID, ReplySourceType: 1}
		}
		tbl, e := s.client.ExecuteTasks(ctx, task)
		if e != nil {
			return "", e
		}
		s.ingest(tbl)
		for _, r := range tbl.LSReplaceOptimsiticMessage {
			if r.OfflineThreadingId == strconv.FormatInt(otid, 10) {
				messageID = r.MessageId
			}
		}
		if messageID == "" {
			return "", errors.New("Messenger did not acknowledge the sent message")
		}
	}
	if err = s.persist(); err != nil {
		return "", err
	}
	return messageID, nil
}

func (s *Session) Stop() error {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	if s.stopped {
		return nil
	}
	s.stopped = true
	s.cancel()
	s.client.Disconnect()
	if s.e2ee != nil {
		s.e2ee.Disconnect()
	}
	err := s.persist()
	_ = s.container.Close()
	return err
}
