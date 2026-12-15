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
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	metaTypes "go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMediaTransport"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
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
	Version   int                        `json:"version"`
	AccountID string                     `json:"accountID"`
	UserID    string                     `json:"userID"`
	DeviceDB  []byte                     `json:"deviceDB"`
	History   *securehistory.Device      `json:"history,omitempty"`
	Media     map[string]mediaDescriptor `json:"media,omitempty"`
}

type conversationDTO struct {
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
	pinAttempt        string
	pinError          error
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
	state, err := json.Marshal(savedState{Version: 1, AccountID: s.accountID, UserID: s.userID, DeviceDB: data, History: s.history, Media: s.media})
	s.mu.RUnlock()
	if err != nil {
		return err
	}
	return s.store.Save(string(state))
}

func (s *Session) start() error {
	if s.stopped {
		return errors.New("Messenger session is closed")
	}
	if s.started {
		return nil
	}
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
	return nil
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
	defer s.mu.Unlock()
	for _, c := range tbl.LSDeleteThenInsertContact {
		s.contacts[c.Id] = c.Name
	}
	for _, c := range tbl.LSVerifyContactRowExists {
		s.contacts[c.ContactId] = c.Name
	}
	for _, t := range tbl.LSDeleteThenInsertThread {
		s.threads[t.ThreadKey] = t
	}
	for _, t := range tbl.LSUpdateOrInsertThread {
		s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{ThreadKey: t.ThreadKey, ThreadName: t.ThreadName, ThreadType: t.ThreadType, ThreadPictureUrl: t.ThreadPictureUrl, Snippet: t.Snippet, LastActivityTimestampMs: t.LastActivityTimestampMs, LastReadWatermarkTimestampMs: t.LastReadWatermarkTimestampMs}
	}
	for _, t := range tbl.LSVerifyThreadExists {
		if s.threads[t.ThreadKey] == nil {
			s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{ThreadKey: t.ThreadKey, ThreadType: t.ThreadType}
		}
	}
	for _, t := range tbl.LSVerifyHybridThreadExists {
		s.hybrid[t.ThreadKey] = t.ThreadJID
		if s.threads[t.ThreadKey] == nil {
			s.threads[t.ThreadKey] = &table.LSDeleteThenInsertThread{ThreadKey: t.ThreadKey, ThreadType: t.ThreadType, ThreadName: s.contacts[t.ThreadJID], LastActivityTimestampMs: t.LastActivityTimestampMS, LastReadWatermarkTimestampMs: t.LastReadWatermarkTimestampMS}
		}
	}
	for _, t := range tbl.LSUpdateThreadAuthorityAndMappingWithOTIDFromJID {
		s.hybrid[t.ThreadKey] = t.ThreadJID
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
	id, _ := parseThread(m.ConversationRemoteID)
	if s.messages[id] == nil {
		s.messages[id] = map[string]messageDTO{}
	}
	s.messages[id][m.RemoteID] = m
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
			title = "Messenger"
		}
		unread := 0
		if t.LastActivityTimestampMs > t.LastReadWatermarkTimestampMs {
			unread = 1
		}
		result = append(result, conversationDTO{RemoteID: threadID(t.ThreadKey), Title: title, IsGroup: !t.ThreadType.IsOneToOne(), UnreadCount: unread, LastMessageTimestamp: t.LastActivityTimestampMs / 1000, LastMessagePreview: t.Snippet, AvatarURL: t.ThreadPictureUrl})
	}
	sort.Slice(result, func(i, j int) bool { return result[i].LastMessageTimestamp > result[j].LastMessageTimestamp })
	data, err := json.Marshal(result)
	return string(data), err
}

func (s *Session) ensureE2EE() error {
	if s.e2ee != nil {
		return nil
	}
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
		if m, ok := evt.(*events.FBMessage); ok {
			s.ingestFB(m)
			go func() {
				s.opMu.Lock()
				defer s.opMu.Unlock()
				if !s.stopped {
					_ = s.persist()
				}
			}()
		}
	})
	if err = e2ee.Connect(); err != nil {
		return fmt.Errorf("connect Messenger encrypted transport: %w", err)
	}
	s.e2ee = e2ee
	return s.persist()
}

func (s *Session) restoreHistory(pin string) error {
	if s.history != nil && s.history.Enrollment != nil && s.history.ID == "" {
		ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
		defer cancel()
		device, err := s.client.GetSecureHistoryClient().AddDevice(ctx, &securehistory.Enrollment{Device: s.history, Info: s.history.Enrollment})
		if err != nil {
			return err
		}
		s.history = device
		return s.persist()
	}
	if s.history != nil && s.history.ID != "" {
		return nil
	}
	if pin == "" {
		return errors.New("Restore history: Settings → Facebook → Edit → Messenger history PIN.")
	}
	if s.pinAttempt == pin && s.pinError != nil {
		return s.pinError
	}
	s.pinAttempt = pin
	s.pinError = s.recoverHistory(pin)
	return s.pinError
}
func (s *Session) recoverHistory(pin string) error {
	ctx, cancel := context.WithTimeout(s.ctx, 45*time.Second)
	defer cancel()
	history := s.client.GetSecureHistoryClient()
	backup, err := history.GetBackup(ctx)
	if err != nil {
		return fmt.Errorf("Messenger secure backup: %w", err)
	}
	recovery, err := history.RecoverPIN(ctx, backup, pin)
	if err != nil {
		return errors.New("Messenger could not unlock encrypted history with this PIN. Check the PIN in Settings before retrying")
	}
	return s.enrollHistory(ctx, backup, recovery.Code)
}

func (s *Session) enrollHistory(ctx context.Context, backup *securehistory.Backup, code []byte) error {
	history := s.client.GetSecureHistoryClient()
	uid, _ := strconv.ParseInt(s.userID, 10, 64)
	virtual, err := history.GetVirtualDevice(ctx, backup, uid, code)
	if err != nil {
		return err
	}
	epochs, err := virtual.DeriveEpochs()
	if err != nil {
		return err
	}
	device, err := s.container.GetFirstDevice(ctx)
	if err != nil {
		return err
	}
	if device == nil {
		return errors.New("Messenger encrypted device is missing")
	}
	enrollment, err := virtual.PrepareDevice(backup.ID, history.RegistrationID, device.IdentityKey, epochs)
	if err != nil {
		return err
	}
	// Persist the prepared enrollment before contacting Meta; a retry can resume it.
	enrollment.Device.Enrollment = enrollment.Info
	s.history = enrollment.Device
	if err = s.persist(); err != nil {
		return err
	}
	enrolled, err := history.AddDevice(ctx, enrollment)
	if err != nil {
		return err
	}
	s.history = enrolled
	return s.persist()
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
	s.history = &device
	if err := s.persist(); err != nil {
		return 0, err
	}
	return len(messages), nil
}

func (s *Session) SyncMessagesJSON(remoteID, pin string) (string, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()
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
	ctx, cancel := context.WithTimeout(s.ctx, 45*time.Second)
	defer cancel()
	if thread.ThreadType.IsWhatsApp() {
		if err = s.ensureE2EE(); err != nil {
			return "", err
		}
		if err = s.restoreHistory(pin); err != nil {
			s.mu.RLock()
			hasMessages := false
			for _, message := range s.messages[id] {
				if message.Body != "" || len(message.Attachments) > 0 {
					hasMessages = true
					break
				}
			}
			s.mu.RUnlock()
			if !hasMessages {
				return "", err
			}
		} else {
			page, e := s.client.GetSecureHistoryClient().FetchMessages(ctx, s.history, s.jidForThread(id, thread.ThreadType).User, true, time.Now().UnixMilli()+1, 50)
			if e != nil {
				return "", fmt.Errorf("Messenger encrypted history: %w", e)
			}
			uid, _ := strconv.ParseInt(s.userID, 10, 64)
			for _, m := range page.Decrypt(ctx, s.history, s.jidForThread(id, thread.ThreadType).User, uid, !thread.ThreadType.IsOneToOne()) {
				if m == nil || m.Message == nil || m.Message.Message == nil {
					continue
				}
				backup := m.Message.Message
				var app waMsgApplication.MessageApplication
				if proto.Unmarshal(backup.GetEncryptedTransportMessage(), &app) != nil {
					continue
				}
				decoded, e := whatsmeow.DecodeFBApplication(&app)
				if e != nil {
					continue
				}
				meta := backup.GetMetadata()
				decoded.Info = waTypes.MessageInfo{MessageSource: waTypes.MessageSource{Chat: s.jidForThread(id, thread.ThreadType), Sender: waTypes.NewJID(meta.GetSenderID(), waTypes.MessengerServer), IsFromMe: meta.GetSenderID() == s.userID}, ID: meta.GetMessageID(), Timestamp: time.UnixMilli(m.Message.TimestampMS)}
				s.ingestFB(&decoded)
			}
			if err = s.persist(); err != nil {
				return "", err
			}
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
	defer s.mu.Unlock()
	for key, jid := range s.hybrid {
		if jid == id {
			id = key
			break
		}
	}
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
		return
	}
	uid, _ := strconv.ParseInt(sender, 10, 64)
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
	messages[messageID] = m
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
