package telegrambridge

import (
	"context"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/auth/qrlogin"
	"github.com/gotd/td/telegram/downloader"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
)

// TelegramEventHandler receives asynchronous Telegram MTProto events in Swift.
type TelegramEventHandler interface {
	OnQRCode(accountID string, loginURL string)
	OnNeedPassword(accountID string, hint string)
	OnConnected(accountID string, identifier string, displayName string)
	OnDisconnected(accountID string, reason string)
	OnConversationJSON(accountID string, jsonPayload string)
	OnMessagesJSON(accountID string, jsonPayload string)
	OnOutboxRead(accountID string, chatRemoteID string, maxMessageID int)
	OnInboxRead(accountID string, chatRemoteID string, unreadCount int)
	OnMessageReactionsJSON(accountID string, chatRemoteID string, messageRemoteID string, jsonPayload string)
	OnArchiveState(accountID string, chatRemoteID string, archived bool)
	OnPresence(accountID string, chatRemoteID string, presence string)
	OnIncomingCall(accountID string, chatRemoteID string, peerName string, callID string, isVideo bool)
	OnCallReadyJSON(accountID string, callID string, jsonPayload string)
	OnCallSignalingData(accountID string, callID string, dataBase64 string)
	OnCallEnded(accountID string, callID string, reason string)
}

type callConnectionDTO struct {
	ID            int64  `json:"id"`
	IP            string `json:"ip"`
	IPv6          string `json:"ipv6"`
	Port          int    `json:"port"`
	PeerTagBase64 string `json:"peerTagBase64,omitempty"`
	Turn          bool   `json:"turn,omitempty"`
	Stun          bool   `json:"stun,omitempty"`
	Username      string `json:"username,omitempty"`
	Password      string `json:"password,omitempty"`
	TCP           bool   `json:"tcp,omitempty"`
}

type callReadyDTO struct {
	CallID          string              `json:"callID"`
	AuthKeyBase64   string              `json:"authKeyBase64"`
	KeyFingerprint  int64               `json:"keyFingerprint"`
	IsOutgoing      bool                `json:"isOutgoing"`
	IsVideo         bool                `json:"isVideo"`
	P2PAllowed      bool                `json:"p2pAllowed"`
	MaxLayer        int                 `json:"maxLayer"`
	LibraryVersions []string            `json:"libraryVersions"`
	Connections     []callConnectionDTO `json:"connections"`
}

type activeCallState struct {
	id            int64
	accessHash    int64
	isOutgoing    bool
	isVideo       bool
	received      bool
	connected     bool
	timeoutCancel context.CancelFunc
	secretA       *big.Int
	gA            []byte
	primeP        *big.Int
	dhG           int
}

type conversationDTO struct {
	ParticipantCount     *int   `json:"participantCount,omitempty"`
	RemoteID             string `json:"remoteID"`
	Title                string `json:"title"`
	IsGroup              bool   `json:"isGroup"`
	UnreadCount          int    `json:"unreadCount"`
	LastMessageTimestamp int64  `json:"lastMessageTimestamp"`
	LastMessagePreview   string `json:"lastMessagePreview"`
	IsArchived           *bool  `json:"isArchived,omitempty"`
	IsPinned             *bool  `json:"isPinned,omitempty"`
	AvatarURL            string `json:"avatarURL,omitempty"`
	ParentRemoteID       string `json:"parentRemoteID,omitempty"`
	HasSubchats          bool   `json:"hasSubchats,omitempty"`
	Presence             string `json:"presence,omitempty"`
}

func parseTopicRemoteID(remoteID string) (string, int) {
	if idx := strings.Index(remoteID, "#topic:"); idx >= 0 {
		base := remoteID[:idx]
		topicID, err := strconv.Atoi(strings.TrimSpace(remoteID[idx+len("#topic:"):]))
		if err == nil && topicID > 0 {
			return base, topicID
		}
		return base, 0
	}
	return remoteID, 0
}

type attachmentDTO struct {
	Filename      string `json:"filename"`
	MimeType      string `json:"mimeType"`
	ByteSize      int64  `json:"byteSize"`
	LocalPath     string `json:"localPath"`
	ThumbnailPath string `json:"thumbnailPath"`
	RemotePayload string `json:"remotePayload"`
	IsRoundVideo  bool   `json:"isRoundVideo,omitempty"`
}

type tgMediaDescriptor struct {
	ChatRemoteID string `json:"chatRemoteID"`
	MsgID        int    `json:"msgID"`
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

type buttonDTO struct {
	ID       string `json:"id"`
	Text     string `json:"text"`
	Kind     string `json:"kind"`
	Data     string `json:"data,omitempty"`
	URL      string `json:"url,omitempty"`
	IsInline bool   `json:"isInline"`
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
	Attachments          []attachmentDTO `json:"attachments"`
	Reactions            []reactionDTO   `json:"reactions"`
	IsPinned             bool            `json:"isPinned"`
	Buttons              [][]buttonDTO   `json:"buttons,omitempty"`
}

// TelegramClient wraps a single isolated native MTProto account session via gotd/td.
type TelegramClient struct {
	accountID   string
	apiID       int
	apiHash     string
	sessionPath string
	mediaDir    string
	handler     TelegramEventHandler

	client     *telegram.Client
	dispatcher tg.UpdateDispatcher
	passwordCh chan string

	mu               sync.RWMutex
	started          bool
	connected        bool
	selfID           int64
	cancel           context.CancelFunc
	runCtx           context.Context
	peers            map[string]tg.InputPeerClass
	chatTitles       map[string]string
	userNames        map[int64]string
	userStatuses     map[int64]tg.UserStatusClass
	emittedPresence  map[int64]string
	readOutboxMaxID  map[string]int
	peerPhotoIDs     map[string]int64
	activeCallHashes map[int64]int64
	activeCalls      map[int64]*activeCallState
	avatarAttempted  map[string]bool
	avatarSem        chan struct{}
}

var safeFileRegex = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// NewClient prepares an isolated gotd/td MTProto client for one account.
func NewClient(accountID string, apiID int, apiHash, sessionPath, mediaDir string, handler TelegramEventHandler) (*TelegramClient, error) {
	if handler == nil {
		return nil, errors.New("event handler is required")
	}
	if apiID <= 0 || strings.TrimSpace(apiHash) == "" {
		return nil, errors.New("valid Telegram API ID and API Hash are required")
	}
	if err := os.MkdirAll(filepath.Dir(sessionPath), 0o755); err != nil {
		return nil, fmt.Errorf("create session dir: %w", err)
	}
	if mediaDir != "" {
		if err := os.MkdirAll(mediaDir, 0o755); err != nil {
			return nil, fmt.Errorf("create media dir: %w", err)
		}
	}

	dispatcher := tg.NewUpdateDispatcher()
	t := &TelegramClient{
		accountID:       accountID,
		apiID:           apiID,
		apiHash:         strings.TrimSpace(apiHash),
		sessionPath:     sessionPath,
		mediaDir:        mediaDir,
		handler:         handler,
		dispatcher:      dispatcher,
		passwordCh:      make(chan string, 1),
		peers:           make(map[string]tg.InputPeerClass),
		chatTitles:      make(map[string]string),
		userNames:       make(map[int64]string),
		userStatuses:    make(map[int64]tg.UserStatusClass),
		emittedPresence: make(map[int64]string),
		readOutboxMaxID: make(map[string]int),
	}

	dispatcher.OnUserStatus(func(ctx context.Context, e tg.Entities, update *tg.UpdateUserStatus) error {
		if update != nil {
			t.updateUserPresence(update.UserID, update.Status, true)
		}
		return nil
	})

	dispatcher.OnNewMessage(func(ctx context.Context, e tg.Entities, update *tg.UpdateNewMessage) error {
		t.handleLiveMessage(ctx, e, update.GetMessage())
		return nil
	})
	dispatcher.OnNewChannelMessage(func(ctx context.Context, e tg.Entities, update *tg.UpdateNewChannelMessage) error {
		t.handleLiveMessage(ctx, e, update.GetMessage())
		return nil
	})
	dispatcher.OnReadHistoryOutbox(func(ctx context.Context, e tg.Entities, update *tg.UpdateReadHistoryOutbox) error {
		remoteID := peerRemoteID(update.GetPeer())
		maxID := update.GetMaxID()
		if remoteID != "" && maxID > 0 {
			t.mu.Lock()
			if maxID > t.readOutboxMaxID[remoteID] {
				t.readOutboxMaxID[remoteID] = maxID
			}
			t.mu.Unlock()
			t.handler.OnOutboxRead(t.accountID, remoteID, maxID)
		}
		return nil
	})
	dispatcher.OnReadChannelOutbox(func(ctx context.Context, e tg.Entities, update *tg.UpdateReadChannelOutbox) error {
		remoteID := fmt.Sprintf("tg-peer:-100%d", update.GetChannelID())
		maxID := update.GetMaxID()
		if maxID > 0 {
			t.mu.Lock()
			if maxID > t.readOutboxMaxID[remoteID] {
				t.readOutboxMaxID[remoteID] = maxID
			}
			t.mu.Unlock()
			t.handler.OnOutboxRead(t.accountID, remoteID, maxID)
		}
		return nil
	})
	dispatcher.OnReadHistoryInbox(func(ctx context.Context, e tg.Entities, update *tg.UpdateReadHistoryInbox) error {
		remoteID := peerRemoteID(update.GetPeer())
		if remoteID != "" {
			t.handler.OnInboxRead(t.accountID, remoteID, update.GetStillUnreadCount())
		}
		return nil
	})
	dispatcher.OnReadChannelInbox(func(ctx context.Context, e tg.Entities, update *tg.UpdateReadChannelInbox) error {
		if update.GetChannelID() > 0 {
			remoteID := fmt.Sprintf("tg-peer:-100%d", update.GetChannelID())
			t.handler.OnInboxRead(t.accountID, remoteID, update.GetStillUnreadCount())
		}
		return nil
	})
	dispatcher.OnMessageReactions(func(ctx context.Context, e tg.Entities, update *tg.UpdateMessageReactions) error {
		t.cacheEntities(e)
		chatRemoteID := peerRemoteID(update.GetPeer())
		if chatRemoteID == "" || update.GetMsgID() <= 0 {
			return nil
		}
		msgRemoteID := fmt.Sprintf("tg-%d", update.GetMsgID())
		reactions := t.extractReactions(chatRemoteID, msgRemoteID, update.GetReactions(), e)
		raw, err := json.Marshal(reactions)
		if err != nil {
			return nil
		}
		t.handler.OnMessageReactionsJSON(t.accountID, chatRemoteID, msgRemoteID, string(raw))
		return nil
	})
	dispatcher.OnFolderPeers(func(ctx context.Context, e tg.Entities, update *tg.UpdateFolderPeers) error {
		t.cacheEntities(e)
		for _, fp := range update.GetFolderPeers() {
			remoteID := peerRemoteID(fp.GetPeer())
			if remoteID == "" {
				continue
			}
			t.handler.OnArchiveState(t.accountID, remoteID, fp.GetFolderID() == 1)
		}
		return nil
	})
	dispatcher.OnPhoneCall(func(ctx context.Context, e tg.Entities, update *tg.UpdatePhoneCall) error {
		t.cacheEntities(e)
		switch call := update.GetPhoneCall().(type) {
		case *tg.PhoneCallRequested:
			t.mu.Lock()
			if t.activeCallHashes == nil {
				t.activeCallHashes = make(map[int64]int64)
			}
			if t.activeCalls == nil {
				t.activeCalls = make(map[int64]*activeCallState)
			}
			t.activeCallHashes[call.ID] = call.AccessHash
			t.activeCalls[call.ID] = &activeCallState{
				id:         call.ID,
				accessHash: call.AccessHash,
				isOutgoing: false,
				isVideo:    call.GetVideo(),
				gA:         append([]byte(nil), call.GAHash...),
			}
			t.mu.Unlock()
			_, _ = t.client.API().PhoneReceivedCall(ctx, tg.InputPhoneCall{
				ID:         call.ID,
				AccessHash: call.AccessHash,
			})
			chatRemoteID := fmt.Sprintf("tg-peer:%d", call.AdminID)
			peerName := t.resolvePeerTitle(&tg.PeerUser{UserID: call.AdminID}, e)
			isVideo := call.GetVideo()
			t.handler.OnIncomingCall(t.accountID, chatRemoteID, peerName, fmt.Sprintf("%d", call.ID), isVideo)

		case *tg.PhoneCallWaiting:
			recvDate, hasRecv := call.GetReceiveDate()
			if hasRecv && recvDate > 0 {
				var shouldUpgrade bool
				t.mu.Lock()
				if st := t.activeCalls[call.ID]; st != nil && !st.received && !st.connected {
					st.received = true
					shouldUpgrade = true
				}
				t.mu.Unlock()
				if shouldUpgrade {
					t.startOutgoingCallTimeout(call.ID, true)
				}
			}

		case *tg.PhoneCallAccepted:
			t.mu.RLock()
			st := t.activeCalls[call.ID]
			t.mu.RUnlock()
			if st != nil && st.secretA != nil && st.primeP != nil && len(call.GB) > 0 {
				authKey, fingerprint := computeDHKeyAndFingerprint(call.GB, st.secretA, st.primeP)
				confirmedRes, confirmErr := t.client.API().PhoneConfirmCall(ctx, &tg.PhoneConfirmCallRequest{
					Peer: tg.InputPhoneCall{
						ID:         call.ID,
						AccessHash: call.AccessHash,
					},
					GA:             st.gA,
					KeyFingerprint: fingerprint,
					Protocol:       defaultCallProtocol(),
				})
				if confirmErr == nil && confirmedRes != nil {
					if confirmedCall, ok := confirmedRes.GetPhoneCall().(*tg.PhoneCall); ok {
						t.mu.Lock()
						if s := t.activeCalls[call.ID]; s != nil {
							s.connected = true
							if s.timeoutCancel != nil {
								s.timeoutCancel()
								s.timeoutCancel = nil
							}
						}
						t.mu.Unlock()
						t.emitCallReady(confirmedCall, authKey, fingerprint, true)
					}
				}
			}

		case *tg.PhoneCall:
			t.mu.RLock()
			st := t.activeCalls[call.ID]
			t.mu.RUnlock()
			if st != nil && st.secretA != nil && st.primeP != nil && len(call.GAOrB) > 0 {
				authKey, fingerprint := computeDHKeyAndFingerprint(call.GAOrB, st.secretA, st.primeP)
				if fingerprint == call.KeyFingerprint {
					t.mu.Lock()
					if s := t.activeCalls[call.ID]; s != nil {
						s.connected = true
						if s.timeoutCancel != nil {
							s.timeoutCancel()
							s.timeoutCancel = nil
						}
					}
					t.mu.Unlock()
					t.emitCallReady(call, authKey, fingerprint, st.isOutgoing)
				}
			}

		case *tg.PhoneCallDiscarded:
			reason := "ended"
			if r, ok := call.GetReason(); ok && r != nil {
				switch r.(type) {
				case *tg.PhoneCallDiscardReasonBusy:
					reason = "busy"
				case *tg.PhoneCallDiscardReasonMissed:
					reason = "missed"
				case *tg.PhoneCallDiscardReasonHangup:
					reason = "hangup"
				case *tg.PhoneCallDiscardReasonDisconnect:
					reason = "disconnected"
				}
			}
			t.clearActiveCall(call.ID)
			t.handler.OnCallEnded(t.accountID, fmt.Sprintf("%d", call.ID), reason)
		}
		return nil
	})
	dispatcher.OnPhoneCallSignalingData(func(ctx context.Context, e tg.Entities, update *tg.UpdatePhoneCallSignalingData) error {
		if update == nil || update.PhoneCallID == 0 || len(update.Data) == 0 {
			return nil
		}
		t.handler.OnCallSignalingData(
			t.accountID,
			fmt.Sprintf("%d", update.PhoneCallID),
			base64.StdEncoding.EncodeToString(update.Data),
		)
		return nil
	})

	t.client = telegram.NewClient(apiID, t.apiHash, telegram.Options{
		SessionStorage: &session.FileStorage{Path: sessionPath},
		UpdateHandler:  dispatcher,
	})
	return t, nil
}

// Start connects to Telegram MTProto servers, running QR auth if no session exists yet.
func (t *TelegramClient) Start() error {
	t.mu.Lock()
	if t.started {
		t.mu.Unlock()
		return nil
	}
	t.started = true
	rootCtx, cancel := context.WithCancel(context.Background())
	t.cancel = cancel
	t.mu.Unlock()

	loggedIn := qrlogin.OnLoginToken(t.dispatcher)

	go func() {
		err := t.client.Run(rootCtx, func(ctx context.Context) error {
			t.mu.Lock()
			t.runCtx = ctx
			t.mu.Unlock()

			status, statusErr := t.client.Auth().Status(ctx)
			if statusErr != nil {
				return statusErr
			}

			if !status.Authorized {
				_, authErr := qrlogin.NewQR(
					t.client.API(),
					t.apiID,
					t.apiHash,
					qrlogin.Options{
						Migrate:  t.client.MigrateTo,
						Password: t.waitForPassword,
					},
				).Auth(ctx, loggedIn, func(_ context.Context, token qrlogin.Token) error {
					t.handler.OnQRCode(t.accountID, token.URL())
					return nil
				})
				if authErr != nil {
					return authErr
				}
			}

			selfUser, selfErr := t.client.Self(ctx)
			if selfErr != nil {
				return selfErr
			}

			identifier := fmt.Sprintf("id:%d", selfUser.ID)
			if username, ok := selfUser.GetUsername(); ok && strings.TrimSpace(username) != "" {
				identifier = "@" + strings.TrimSpace(username)
			} else if phone, ok := selfUser.GetPhone(); ok && strings.TrimSpace(phone) != "" {
				digits := strings.TrimPrefix(strings.TrimSpace(phone), "+")
				identifier = "+" + digits
			}
			displayName := strings.TrimSpace(selfUser.FirstName + " " + selfUser.LastName)
			if displayName == "" {
				displayName = identifier
			}

			t.mu.Lock()
			t.selfID = selfUser.ID
			t.connected = true
			t.mu.Unlock()

			t.handler.OnConnected(t.accountID, identifier, displayName)
			_ = t.syncDialogsInternal(ctx, 60)
			go t.presenceTickerLoop(ctx)

			<-ctx.Done()
			return ctx.Err()
		})

		t.mu.Lock()
		wasStarted := t.started
		t.connected = false
		t.started = false
		t.runCtx = nil
		t.mu.Unlock()

		if wasStarted && err != nil && !errors.Is(err, context.Canceled) {
			t.handler.OnDisconnected(t.accountID, err.Error())
		}
	}()

	return nil
}

// SubmitPassword sends the 2FA password requested via OnNeedPassword.
func (t *TelegramClient) SubmitPassword(password string) {
	select {
	case t.passwordCh <- password:
	default:
	}
}

// Stop disconnects cleanly without logging out.
func (t *TelegramClient) Stop() {
	t.mu.Lock()
	cancel := t.cancel
	t.started = false
	t.connected = false
	t.mu.Unlock()

	if cancel != nil {
		cancel()
	}
}

// Logout terminates the authorized Telegram session and stops the client.
func (t *TelegramClient) Logout() error {
	baseCtx := t.currentRunCtx()
	if baseCtx != nil {
		ctx, cancel := context.WithTimeout(baseCtx, 10*time.Second)
		_, _ = t.client.API().AuthLogOut(ctx)
		cancel()
	}
	t.Stop()
	_ = os.Remove(t.sessionPath)
	return nil
}

// IsConnected reports whether the MTProto client is authorized and running.
func (t *TelegramClient) IsConnected() bool {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.connected
}

// SyncDialogs fetches the latest dialogs with server timestamps and emits conversation JSONs.
func (t *TelegramClient) SyncDialogs(limit int) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if limit <= 0 {
		limit = 60
	}
	ctx, cancel := context.WithTimeout(baseCtx, 25*time.Second)
	defer cancel()
	return t.syncDialogsInternal(ctx, limit)
}

// SyncForumTopics fetches forum topics (subchats) for a Telegram supergroup forum and emits them as child conversations.
func (t *TelegramClient) SyncForumTopics(chatRemoteID string, limit int) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if limit <= 0 {
		limit = 100
	}
	ctx, cancel := context.WithTimeout(baseCtx, 25*time.Second)
	defer cancel()

	baseRemoteID, _ := parseTopicRemoteID(chatRemoteID)
	peer, ok := t.lookupPeer(baseRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(baseRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram forum peer %s", baseRemoteID)
	}

	res, err := t.client.API().MessagesGetForumTopics(ctx, &tg.MessagesGetForumTopicsRequest{
		Peer:  peer,
		Limit: limit,
	})
	if err != nil {
		return err
	}

	entities := tg.EntitiesFrom(res.Users, res.Chats)
	t.cacheEntities(entities)

	type topicMsgInfo struct {
		date    int64
		preview string
	}
	msgByID := make(map[int]topicMsgInfo, len(res.Messages))
	for _, msgClass := range res.Messages {
		switch msg := msgClass.(type) {
		case *tg.Message:
			msgByID[msg.ID] = topicMsgInfo{
				date:    int64(msg.GetDate()),
				preview: previewFromTGMessage(msg),
			}
		case *tg.MessageService:
			previewText, _ := formatServiceMessage(msg)
			msgByID[msg.ID] = topicMsgInfo{
				date:    int64(msg.GetDate()),
				preview: previewText,
			}
		}
	}

	for _, topicClass := range res.Topics {
		topic, ok := topicClass.(*tg.ForumTopic)
		if !ok || topic.Hidden {
			continue
		}
		info := msgByID[topic.TopMessage]
		if info.date == 0 && topic.Date > 0 {
			info.date = int64(topic.Date)
		}
		pinnedFlag := topic.Pinned
		t.emitConversation(conversationDTO{
			RemoteID:             fmt.Sprintf("%s#topic:%d", baseRemoteID, topic.ID),
			Title:                topic.Title,
			IsGroup:              true,
			UnreadCount:          topic.UnreadCount,
			LastMessageTimestamp: info.date,
			LastMessagePreview:   info.preview,
			IsPinned:             &pinnedFlag,
			ParentRemoteID:       baseRemoteID,
		})
	}
	return nil
}

type participantDTO struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Username string `json:"username,omitempty"`
	Phone    string `json:"phone,omitempty"`
	Role     string `json:"role,omitempty"`
	IsSelf   bool   `json:"isSelf"`
}

func buildParticipantDTO(u *tg.User, role string, selfID int64) participantDTO {
	name := strings.TrimSpace(strings.TrimSpace(u.FirstName + " " + u.LastName))
	if name == "" {
		if u.Username != "" {
			name = "@" + u.Username
		} else {
			name = fmt.Sprintf("User %d", u.ID)
		}
	}
	return participantDTO{
		ID:       fmt.Sprintf("user:%d", u.ID),
		Name:     name,
		Username: u.Username,
		Phone:    u.Phone,
		Role:     role,
		IsSelf:   u.Self || (selfID != 0 && u.ID == selfID),
	}
}

// GetChatParticipants returns a JSON array of participants for a Telegram group or channel.
func (t *TelegramClient) GetChatParticipants(chatRemoteID string) (string, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "", errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 25*time.Second)
	defer cancel()

	baseRemoteID, _ := parseTopicRemoteID(chatRemoteID)
	peer, ok := t.lookupPeer(baseRemoteID)
	if !ok {
		return "", fmt.Errorf("unknown telegram peer %s", baseRemoteID)
	}

	t.mu.Lock()
	selfID := t.selfID
	t.mu.Unlock()
	if t.client == nil {
		return "", errors.New("telegram API is unavailable")
	}
	api := t.client.API()

	users := map[int64]*tg.User{}
	addUsers := func(list []tg.UserClass) {
		for _, uc := range list {
			if u, ok := uc.(*tg.User); ok {
				users[u.ID] = u
			}
		}
	}

	result := make([]participantDTO, 0)
	switch p := peer.(type) {
	case *tg.InputPeerChat:
		full, err := api.MessagesGetFullChat(ctx, p.ChatID)
		if err != nil {
			return "", err
		}
		addUsers(full.Users)
		if chatFull, ok := full.FullChat.(*tg.ChatFull); ok {
			if parts, ok := chatFull.Participants.(*tg.ChatParticipants); ok {
				for _, part := range parts.Participants {
					var uid int64
					role := ""
					switch mp := part.(type) {
					case *tg.ChatParticipantCreator:
						uid = mp.UserID
						role = "Owner"
					case *tg.ChatParticipantAdmin:
						uid = mp.UserID
						role = "Admin"
					case *tg.ChatParticipant:
						uid = mp.UserID
					}
					if u, ok := users[uid]; ok {
						result = append(result, buildParticipantDTO(u, role, selfID))
					}
				}
			}
		}
	case *tg.InputPeerChannel:
		inputCh := &tg.InputChannel{ChannelID: p.ChannelID, AccessHash: p.AccessHash}
		resp, err := api.ChannelsGetParticipants(ctx, &tg.ChannelsGetParticipantsRequest{
			Channel: inputCh,
			Filter:  &tg.ChannelParticipantsRecent{},
			Offset:  0,
			Limit:   200,
		})
		if err != nil {
			return "", err
		}
		if parts, ok := resp.(*tg.ChannelsChannelParticipants); ok {
			addUsers(parts.Users)
			for _, part := range parts.Participants {
				var uid int64
				role := ""
				switch mp := part.(type) {
				case *tg.ChannelParticipantCreator:
					uid = mp.UserID
					role = "Owner"
				case *tg.ChannelParticipantAdmin:
					uid = mp.UserID
					role = "Admin"
				case *tg.ChannelParticipantSelf:
					uid = mp.UserID
				case *tg.ChannelParticipant:
					uid = mp.UserID
				}
				if u, ok := users[uid]; ok {
					result = append(result, buildParticipantDTO(u, role, selfID))
				}
			}
		}
	default:
		return "[]", nil
	}

	raw, err := json.Marshal(result)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

// FetchHistory loads messages for a conversation starting before offsetMessageID (0 for latest).
func (t *TelegramClient) FetchHistory(chatRemoteID string, offsetMessageID int, limit int) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if limit <= 0 {
		limit = 50
	}

	ctx, cancel := context.WithTimeout(baseCtx, 25*time.Second)
	defer cancel()

	baseRemoteID, topicID := parseTopicRemoteID(chatRemoteID)
	peer, ok := t.lookupPeer(baseRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(baseRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", baseRemoteID)
	}

	var res tg.MessagesMessagesClass
	var err error
	if topicID > 0 {
		res, err = t.client.API().MessagesGetReplies(ctx, &tg.MessagesGetRepliesRequest{
			Peer:     peer,
			MsgID:    topicID,
			OffsetID: offsetMessageID,
			Limit:    limit,
		})
	} else {
		res, err = t.client.API().MessagesGetHistory(ctx, &tg.MessagesGetHistoryRequest{
			Peer:     peer,
			OffsetID: offsetMessageID,
			Limit:    limit,
		})
	}
	if err != nil {
		return err
	}

	mod, ok := res.AsModified()
	if !ok {
		return nil
	}

	entities := tg.EntitiesFrom(mod.GetUsers(), mod.GetChats())
	t.cacheEntities(entities)

	var batch []messageDTO
	rawMsgs := mod.GetMessages()
	// MessagesGetHistory returns newest first; emit chronological oldest -> newest.
	for i := len(rawMsgs) - 1; i >= 0; i-- {
		dto, valid := t.convertMessage(ctx, chatRemoteID, rawMsgs[i], entities, false)
		if valid {
			batch = append(batch, dto)
		}
	}
	t.emitMessages(batch)
	return nil
}

// SendTextMessage sends a text message to a Telegram dialog and returns its assigned message ID.
func (t *TelegramClient) SendTextMessage(chatRemoteID, body string, replyToMessageID int) (int, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return 0, errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return 0, fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	_, topicID := parseTopicRemoteID(chatRemoteID)
	req := &tg.MessagesSendMessageRequest{
		Peer:     peer,
		Message:  body,
		RandomID: randomInt64(),
	}
	if replyToMessageID > 0 {
		replyHeader := &tg.InputReplyToMessage{
			ReplyToMsgID: replyToMessageID,
		}
		if topicID > 0 {
			replyHeader.SetTopMsgID(topicID)
		}
		req.SetReplyTo(replyHeader)
	} else if topicID > 0 {
		req.SetReplyTo(&tg.InputReplyToMessage{
			ReplyToMsgID: topicID,
		})
	}

	updates, err := t.client.API().MessagesSendMessage(ctx, req)
	if err != nil {
		return 0, err
	}
	return extractSentMessageID(updates), nil
}

// SendMediaMessage uploads and sends a photo or document attachment to a Telegram dialog.
func (t *TelegramClient) SendMediaMessage(chatRemoteID, filePath, filename, mimeType, caption string, replyToMessageID int) (int, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return 0, errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 90*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return 0, fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	u := uploader.NewUploader(t.client.API())
	inputFile, err := u.FromPath(ctx, filePath)
	if err != nil {
		return 0, fmt.Errorf("upload Telegram media: %w", err)
	}

	if strings.TrimSpace(filename) == "" {
		filename = filepath.Base(filePath)
	}
	lowerMime := strings.ToLower(strings.TrimSpace(mimeType))
	var media tg.InputMediaClass
	if lowerMime == "image/jpeg" || lowerMime == "image/jpg" || lowerMime == "image/png" {
		media = &tg.InputMediaUploadedPhoto{
			File: inputFile,
		}
	} else {
		if lowerMime == "" {
			lowerMime = "application/octet-stream"
		}
		media = &tg.InputMediaUploadedDocument{
			File:     inputFile,
			MimeType: lowerMime,
			Attributes: []tg.DocumentAttributeClass{
				&tg.DocumentAttributeFilename{FileName: filename},
			},
		}
	}

	_, mediaTopicID := parseTopicRemoteID(chatRemoteID)
	req := &tg.MessagesSendMediaRequest{
		Peer:     peer,
		Media:    media,
		Message:  caption,
		RandomID: randomInt64(),
	}
	if replyToMessageID > 0 {
		replyHeader := &tg.InputReplyToMessage{
			ReplyToMsgID: replyToMessageID,
		}
		if mediaTopicID > 0 {
			replyHeader.SetTopMsgID(mediaTopicID)
		}
		req.SetReplyTo(replyHeader)
	} else if mediaTopicID > 0 {
		req.SetReplyTo(&tg.InputReplyToMessage{
			ReplyToMsgID: mediaTopicID,
		})
	}

	updates, err := t.client.API().MessagesSendMedia(ctx, req)
	if err != nil {
		return 0, err
	}
	return extractSentMessageID(updates), nil
}

// RefreshReactions short-polls visible messages. Telegram does not push every
// reaction change to every session, particularly for incoming messages.
func (t *TelegramClient) RefreshReactions(chatRemoteID string, messageIDsJSON string) error {
	var ids []int
	if err := json.Unmarshal([]byte(messageIDsJSON), &ids); err != nil {
		return fmt.Errorf("invalid Telegram reaction message IDs: %w", err)
	}
	ids = reactionMessageIDs(ids)
	if len(ids) == 0 {
		return nil
	}
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	baseRemoteID, _ := parseTopicRemoteID(chatRemoteID)
	peer, ok := t.lookupPeer(baseRemoteID)
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", baseRemoteID)
	}
	ctx, cancel := context.WithTimeout(baseCtx, 10*time.Second)
	defer cancel()
	updates, err := t.client.API().MessagesGetMessagesReactions(ctx, &tg.MessagesGetMessagesReactionsRequest{
		Peer: peer,
		ID:   ids,
	})
	if err != nil {
		return err
	}
	// RPC results are not automatically delivered to the update handler by gotd.
	return t.dispatcher.Handle(ctx, updates)
}

func reactionMessageIDs(ids []int) []int {
	out := make([]int, 0, min(len(ids), 100))
	seen := make(map[int]bool)
	for _, id := range ids {
		if id <= 0 || seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, id)
		if len(out) == 100 {
			break
		}
	}
	return out
}

// SendReaction adds or removes (when emoji is empty) a reaction on a Telegram message.
func (t *TelegramClient) ListRecentStickers() (string, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "", errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	res, err := t.client.API().MessagesGetRecentStickers(ctx, &tg.MessagesGetRecentStickersRequest{})
	if err != nil {
		return "", err
	}
	type stickerDTO struct {
		ID            string `json:"id"`
		AccessHash    string `json:"accessHash"`
		FileReference string `json:"fileReference"`
		Emoji         string `json:"emoji"`
		MimeType      string `json:"mimeType"`
	}
	out := make([]stickerDTO, 0)
	if recent, ok := res.(*tg.MessagesRecentStickers); ok {
		for _, docClass := range recent.Stickers {
			doc, ok := docClass.(*tg.Document)
			if !ok {
				continue
			}
			emoji := ""
			for _, attr := range doc.Attributes {
				if st, ok := attr.(*tg.DocumentAttributeSticker); ok && st.Alt != "" {
					emoji = st.Alt
					break
				}
			}
			out = append(out, stickerDTO{
				ID:            strconv.FormatInt(doc.ID, 10),
				AccessHash:    strconv.FormatInt(doc.AccessHash, 10),
				FileReference: base64.StdEncoding.EncodeToString(doc.FileReference),
				Emoji:         emoji,
				MimeType:      doc.MimeType,
			})
		}
	}
	b, err := json.Marshal(out)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// SendSticker sends an existing Telegram sticker document to a chat.
func (t *TelegramClient) SendSticker(chatRemoteID, docIDStr, accessHashStr, fileRefB64 string, replyToMessageID int) (int, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return 0, errors.New("telegram client is not running")
	}
	docID, err := strconv.ParseInt(docIDStr, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid sticker doc id: %w", err)
	}
	accessHash, err := strconv.ParseInt(accessHashStr, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid sticker access hash: %w", err)
	}
	fileRef, err := base64.StdEncoding.DecodeString(fileRefB64)
	if err != nil {
		return 0, fmt.Errorf("invalid sticker file reference: %w", err)
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return 0, fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	req := &tg.MessagesSendMediaRequest{
		Peer: peer,
		Media: &tg.InputMediaDocument{
			ID: &tg.InputDocument{
				ID:            docID,
				AccessHash:    accessHash,
				FileReference: fileRef,
			},
		},
		RandomID: time.Now().UnixNano(),
	}
	if replyToMessageID > 0 {
		req.ReplyTo = &tg.InputReplyToMessage{ReplyToMsgID: replyToMessageID}
	}
	updates, err := t.client.API().MessagesSendMedia(ctx, req)
	if err != nil {
		return 0, err
	}
	return extractSentMessageID(updates), nil
}

// DownloadSticker downloads a Telegram sticker document to a local cache directory and returns its path.
func (t *TelegramClient) DownloadSticker(docIDStr, accessHashStr, fileRefB64, mimeType string) (string, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "", errors.New("telegram client is not running")
	}
	ext := ".webp"
	switch strings.ToLower(mimeType) {
	case "application/x-tgsticker":
		ext = ".tgs"
	case "video/webm":
		ext = ".webm"
	}
	cacheDir, err := os.UserCacheDir()
	if err != nil {
		cacheDir = os.TempDir()
	}
	dir := filepath.Join(cacheDir, "MultumChat", "stickers")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	outPath := filepath.Join(dir, docIDStr+ext)
	if st, err := os.Stat(outPath); err == nil && st.Size() > 0 {
		return outPath, nil
	}

	docID, err := strconv.ParseInt(docIDStr, 10, 64)
	if err != nil {
		return "", fmt.Errorf("invalid sticker doc id: %w", err)
	}
	accessHash, err := strconv.ParseInt(accessHashStr, 10, 64)
	if err != nil {
		return "", fmt.Errorf("invalid sticker access hash: %w", err)
	}
	fileRef, err := base64.StdEncoding.DecodeString(fileRefB64)
	if err != nil {
		return "", fmt.Errorf("invalid sticker file reference: %w", err)
	}

	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	loc := &tg.InputDocumentFileLocation{
		ID:            docID,
		AccessHash:    accessHash,
		FileReference: fileRef,
	}
	if _, err := downloader.NewDownloader().Download(t.client.API(), loc).ToPath(ctx, outPath); err != nil {
		_ = os.Remove(outPath)
		return "", err
	}
	return outPath, nil
}

// SendReaction adds or removes (when emoji is empty) a reaction on a Telegram message.
func (t *TelegramClient) SendReaction(chatRemoteID string, messageID int, emoji string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if messageID <= 0 {
		return errors.New("invalid Telegram message ID")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	var rxns []tg.ReactionClass
	trimmed := normalizeTelegramReactionEmoji(emoji)
	if trimmed != "" {
		rxns = []tg.ReactionClass{&tg.ReactionEmoji{Emoticon: trimmed}}
	}

	req := &tg.MessagesSendReactionRequest{
		Peer:        peer,
		MsgID:       messageID,
		Reaction:    rxns,
		AddToRecent: len(rxns) > 0,
	}
	_, err := t.client.API().MessagesSendReaction(ctx, req)
	if err != nil && strings.Contains(err.Error(), "REACTION_INVALID") && strings.Contains(trimmed, "\uFE0F") {
		stripped := strings.ReplaceAll(trimmed, "\uFE0F", "")
		if stripped != "" && stripped != trimmed {
			req.Reaction = []tg.ReactionClass{&tg.ReactionEmoji{Emoticon: stripped}}
			_, err = t.client.API().MessagesSendReaction(ctx, req)
		}
	}
	if err != nil && strings.Contains(err.Error(), "MESSAGE_NOT_MODIFIED") {
		return nil
	}
	return err
}

func normalizeTelegramReactionEmoji(raw string) string {
	trimmed := strings.TrimSpace(raw)
	switch trimmed {
	case "❤️":
		return "❤"
	case "❤️‍🔥":
		return "❤\u200d🔥"
	case "⚡️":
		return "⚡"
	case "✍️":
		return "✍"
	case "☃️":
		return "☃"
	default:
		return trimmed
	}
}

// SetArchived moves a Telegram dialog between Main (folder 0) and Archived (folder 1).
func (t *TelegramClient) SetArchived(chatRemoteID string, archived bool) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	folderID := 0
	if archived {
		folderID = 1
	}
	_, err := t.client.API().FoldersEditPeerFolders(ctx, []tg.InputFolderPeer{
		{
			Peer:     peer,
			FolderID: folderID,
		},
	})
	return err
}

// SetPinned pins or unpins a Telegram dialog across devices.
func (t *TelegramClient) SetPinned(chatRemoteID string, pinned bool) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	_, err := t.client.API().MessagesToggleDialogPin(ctx, &tg.MessagesToggleDialogPinRequest{
		Peer:   &tg.InputDialogPeer{Peer: peer},
		Pinned: pinned,
	})
	return err
}

// MarkRead marks incoming messages up to maxMessageID as read on Telegram servers so all devices sync.
func (t *TelegramClient) MarkRead(chatRemoteID string, maxMessageID int) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 15*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	if ch, isChannel := peer.(*tg.InputPeerChannel); isChannel {
		_, err := t.client.API().ChannelsReadHistory(ctx, &tg.ChannelsReadHistoryRequest{
			Channel: &tg.InputChannel{
				ChannelID:  ch.ChannelID,
				AccessHash: ch.AccessHash,
			},
			MaxID: maxMessageID,
		})
		_, _ = t.client.API().MessagesReadReactions(ctx, &tg.MessagesReadReactionsRequest{
			Peer: peer,
		})
		return err
	}
	_, err := t.client.API().MessagesReadHistory(ctx, &tg.MessagesReadHistoryRequest{
		Peer:  peer,
		MaxID: maxMessageID,
	})
	_, _ = t.client.API().MessagesReadReactions(ctx, &tg.MessagesReadReactionsRequest{
		Peer: peer,
	})
	return err
}

// EditMessage edits an existing text message in a chat via Telegram MTProto.
func (t *TelegramClient) EditMessage(chatRemoteID string, messageID int, newBody string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if messageID <= 0 {
		return fmt.Errorf("invalid Telegram message id %d", messageID)
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	_, err := t.client.API().MessagesEditMessage(ctx, &tg.MessagesEditMessageRequest{
		Peer:    peer,
		ID:      messageID,
		Message: newBody,
	})
	return err
}

// DeleteMessages deletes one or more messages in a chat for everyone (when revoke is true) via Telegram MTProto.
func (t *TelegramClient) DeleteMessages(chatRemoteID string, messageIDsCSV string, revoke bool) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}

	var ids []int
	for _, rawPart := range strings.Split(messageIDsCSV, ",") {
		part := strings.TrimSpace(rawPart)
		part = strings.TrimPrefix(part, "tg-")
		if part == "" {
			continue
		}
		if msgID, err := strconv.Atoi(part); err == nil && msgID > 0 {
			ids = append(ids, msgID)
		}
	}
	if len(ids) == 0 {
		return nil
	}

	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	if ch, isChannel := peer.(*tg.InputPeerChannel); isChannel {
		_, err := t.client.API().ChannelsDeleteMessages(ctx, &tg.ChannelsDeleteMessagesRequest{
			Channel: &tg.InputChannel{
				ChannelID:  ch.ChannelID,
				AccessHash: ch.AccessHash,
			},
			ID: ids,
		})
		return err
	}

	_, err := t.client.API().MessagesDeleteMessages(ctx, &tg.MessagesDeleteMessagesRequest{
		Revoke: revoke,
		ID:     ids,
	})
	return err
}

// ForwardMessages forwards one or more messages inside Telegram via MTProto without re-uploading media.
func (t *TelegramClient) ForwardMessages(fromChatRemoteID, toChatRemoteID, messageIDsCSV string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}

	var ids []int
	var randomIDs []int64
	for idx, rawPart := range strings.Split(messageIDsCSV, ",") {
		part := strings.TrimSpace(rawPart)
		part = strings.TrimPrefix(part, "tg-")
		if part == "" {
			continue
		}
		if msgID, err := strconv.Atoi(part); err == nil && msgID > 0 {
			ids = append(ids, msgID)
			randomIDs = append(randomIDs, time.Now().UnixNano()+int64(idx))
		}
	}
	if len(ids) == 0 {
		return nil
	}

	ctx, cancel := context.WithTimeout(baseCtx, 25*time.Second)
	defer cancel()

	fromPeer, ok := t.lookupPeer(fromChatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		fromPeer, ok = t.lookupPeer(fromChatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown source Telegram peer %s", fromChatRemoteID)
	}

	toPeer, ok := t.lookupPeer(toChatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		toPeer, ok = t.lookupPeer(toChatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown destination Telegram peer %s", toChatRemoteID)
	}

	_, err := t.client.API().MessagesForwardMessages(ctx, &tg.MessagesForwardMessagesRequest{
		FromPeer: fromPeer,
		ToPeer:   toPeer,
		ID:       ids,
		RandomID: randomIDs,
	})
	return err
}

// GetPeerProfile returns JSON metadata (username, phone, bio, participantsCount) for a Telegram peer.
func (t *TelegramClient) GetPeerProfile(chatRemoteID string) (string, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "{}", errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 15*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return "{}", fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	out := map[string]any{}
	switch p := peer.(type) {
	case *tg.InputPeerUser:
		full, err := t.client.API().UsersGetFullUser(ctx, &tg.InputUser{
			UserID:     p.UserID,
			AccessHash: p.AccessHash,
		})
		if err != nil {
			return "{}", err
		}
		if full.FullUser.About != "" {
			out["bio"] = full.FullUser.About
		}
		for _, u := range full.Users {
			if user, ok := u.(*tg.User); ok && user.ID == p.UserID {
				if user.Username != "" {
					out["username"] = "@" + user.Username
				}
				if user.Phone != "" {
					out["phone"] = "+" + strings.TrimPrefix(user.Phone, "+")
				}
				if user.FirstName != "" {
					out["firstName"] = user.FirstName
				}
				if user.LastName != "" {
					out["lastName"] = user.LastName
				}
				break
			}
		}
	case *tg.InputPeerChat:
		full, err := t.client.API().MessagesGetFullChat(ctx, p.ChatID)
		if err != nil {
			return "{}", err
		}
		if cf, ok := full.FullChat.(*tg.ChatFull); ok {
			if cf.About != "" {
				out["bio"] = cf.About
			}
		}
	case *tg.InputPeerChannel:
		full, err := t.client.API().ChannelsGetFullChannel(ctx, &tg.InputChannel{
			ChannelID:  p.ChannelID,
			AccessHash: p.AccessHash,
		})
		if err != nil {
			return "{}", err
		}
		if cf, ok := full.FullChat.(*tg.ChannelFull); ok {
			if cf.About != "" {
				out["bio"] = cf.About
			}
			if cf.ParticipantsCount > 0 {
				out["participantsCount"] = cf.ParticipantsCount
			}
		}
	}

	data, err := json.Marshal(out)
	if err != nil {
		return "{}", err
	}
	return string(data), nil
}

// PinMessage pins or unpins a message in a Telegram chat via MTProto.
func (t *TelegramClient) PinMessage(chatRemoteID string, messageID int, unpin bool) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	if messageID <= 0 {
		return errors.New("invalid Telegram message ID for pin")
	}

	ctx, cancel := context.WithTimeout(baseCtx, 15*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}

	_, err := t.client.API().MessagesUpdatePinnedMessage(ctx, &tg.MessagesUpdatePinnedMessageRequest{
		Peer:      peer,
		ID:        messageID,
		Unpin:     unpin,
		Silent:    false,
		PmOneside: false,
	})
	return err
}

// StartCall initiates an outgoing Telegram VoIP call signal (PhoneRequestCall) and returns the server call ID.
func (t *TelegramClient) StartCall(chatRemoteID string, isVideo bool) (string, error) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "", errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(chatRemoteID)
	}
	if !ok {
		return "", fmt.Errorf("unknown Telegram peer %s", chatRemoteID)
	}
	userPeer, isUser := peer.(*tg.InputPeerUser)
	if !isUser {
		return "", errors.New("Telegram 1-on-1 calls are only supported for user chats")
	}

	dhCfg, err := t.client.API().MessagesGetDhConfig(ctx, &tg.MessagesGetDhConfigRequest{
		Version:      0,
		RandomLength: 256,
	})
	if err != nil {
		return "", fmt.Errorf("dh config: %w", err)
	}
	dhMod, ok := dhCfg.(*tg.MessagesDhConfig)
	if !ok || len(dhMod.P) == 0 || dhMod.G == 0 {
		return "", errors.New("invalid DH configuration from Telegram")
	}
	secretA, gA, primeP := generateDHKeyPair(dhMod.G, dhMod.P, dhMod.Random)
	gaHash := sha256.Sum256(gA)

	res, err := t.client.API().PhoneRequestCall(ctx, &tg.PhoneRequestCallRequest{
		UserID: &tg.InputUser{
			UserID:     userPeer.UserID,
			AccessHash: userPeer.AccessHash,
		},
		RandomID: int(randomInt64() & 0x7fffffff),
		GAHash:   gaHash[:],
		Protocol: defaultCallProtocol(),
		Video:    isVideo,
	})
	if err != nil {
		return "", err
	}

	var callID, accessHash int64
	alreadyReceived := false
	switch c := res.GetPhoneCall().(type) {
	case *tg.PhoneCallWaiting:
		callID, accessHash = c.ID, c.AccessHash
		if recvDate, ok := c.GetReceiveDate(); ok && recvDate > 0 {
			alreadyReceived = true
		}
	case *tg.PhoneCallRequested:
		callID, accessHash = c.ID, c.AccessHash
	case *tg.PhoneCallAccepted:
		callID, accessHash = c.ID, c.AccessHash
		alreadyReceived = true
	case *tg.PhoneCallDiscarded:
		return "", errors.New("call was immediately discarded by Telegram")
	}
	if callID != 0 {
		t.mu.Lock()
		if t.activeCallHashes == nil {
			t.activeCallHashes = make(map[int64]int64)
		}
		if t.activeCalls == nil {
			t.activeCalls = make(map[int64]*activeCallState)
		}
		t.activeCallHashes[callID] = accessHash
		t.activeCalls[callID] = &activeCallState{
			id:         callID,
			accessHash: accessHash,
			isOutgoing: true,
			isVideo:    isVideo,
			received:   alreadyReceived,
			secretA:    secretA,
			gA:         gA,
			primeP:     primeP,
			dhG:        dhMod.G,
		}
		t.mu.Unlock()
		t.startOutgoingCallTimeout(callID, alreadyReceived)
		return fmt.Sprintf("%d", callID), nil
	}
	return "", nil
}

// AcceptCall answers an incoming Telegram VoIP call by generating DH g_b and calling PhoneAcceptCall.
func (t *TelegramClient) AcceptCall(callIDStr string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	callID, err := strconv.ParseInt(strings.TrimSpace(callIDStr), 10, 64)
	if err != nil || callID == 0 {
		return errors.New("invalid Telegram call ID")
	}
	t.mu.RLock()
	accessHash := t.activeCallHashes[callID]
	st := t.activeCalls[callID]
	t.mu.RUnlock()

	ctx, cancel := context.WithTimeout(baseCtx, 20*time.Second)
	defer cancel()
	dhCfg, err := t.client.API().MessagesGetDhConfig(ctx, &tg.MessagesGetDhConfigRequest{
		Version:      0,
		RandomLength: 256,
	})
	if err != nil {
		return fmt.Errorf("dh config: %w", err)
	}
	dhMod, ok := dhCfg.(*tg.MessagesDhConfig)
	if !ok || len(dhMod.P) == 0 || dhMod.G == 0 {
		return errors.New("invalid DH configuration")
	}
	secretB, gB, primeP := generateDHKeyPair(dhMod.G, dhMod.P, dhMod.Random)
	t.mu.Lock()
	if st == nil {
		st = &activeCallState{id: callID, accessHash: accessHash}
		if t.activeCalls == nil {
			t.activeCalls = make(map[int64]*activeCallState)
		}
		t.activeCalls[callID] = st
	}
	st.secretA = secretB
	st.gA = gB
	st.primeP = primeP
	st.dhG = dhMod.G
	t.mu.Unlock()

	_, err = t.client.API().PhoneAcceptCall(ctx, &tg.PhoneAcceptCallRequest{
		Peer: tg.InputPhoneCall{
			ID:         callID,
			AccessHash: accessHash,
		},
		GB:       gB,
		Protocol: defaultCallProtocol(),
	})
	return err
}

// SendSignalingData relays opaque WebRTC signaling payloads to the peer over MTProto.
func (t *TelegramClient) SendSignalingData(callIDStr string, dataBase64 string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	callID, err := strconv.ParseInt(strings.TrimSpace(callIDStr), 10, 64)
	if err != nil || callID == 0 {
		return nil
	}
	rawData, err := base64.StdEncoding.DecodeString(strings.TrimSpace(dataBase64))
	if err != nil || len(rawData) == 0 {
		return nil
	}
	t.mu.RLock()
	accessHash := t.activeCallHashes[callID]
	t.mu.RUnlock()

	ctx, cancel := context.WithTimeout(baseCtx, 10*time.Second)
	defer cancel()
	_, err = t.client.API().PhoneSendSignalingData(ctx, &tg.PhoneSendSignalingDataRequest{
		Peer: tg.InputPhoneCall{
			ID:         callID,
			AccessHash: accessHash,
		},
		Data: rawData,
	})
	return err
}

func defaultCallProtocol() tg.PhoneCallProtocol {
	return tg.PhoneCallProtocol{
		UDPP2P:       true,
		UDPReflector: true,
		MinLayer:     65,
		MaxLayer:     92,
		LibraryVersions: []string{
			"11.0.0", "10.0.0", "9.0.0", "8.0.0", "7.0.0",
			"6.0.0", "5.0.0", "4.1.2", "4.0.2", "4.0.1", "4.0.0",
			"3.0.0", "2.7.7", "2.4.4",
		},
	}
}

func generateDHKeyPair(g int, pBytes, randomSeed []byte) (*big.Int, []byte, *big.Int) {
	primeP := new(big.Int).SetBytes(pBytes)
	randBuf := make([]byte, 256)
	_, _ = rand.Read(randBuf)
	for i := 0; i < len(randBuf) && i < len(randomSeed); i++ {
		randBuf[i] ^= randomSeed[i]
	}
	secret := new(big.Int).SetBytes(randBuf)
	pub := new(big.Int).Exp(big.NewInt(int64(g)), secret, primeP)
	pubBytes := make([]byte, 256)
	pub.FillBytes(pubBytes)
	return secret, pubBytes, primeP
}

func computeDHKeyAndFingerprint(peerPubBytes []byte, secret *big.Int, primeP *big.Int) ([]byte, int64) {
	peerPub := new(big.Int).SetBytes(peerPubBytes)
	shared := new(big.Int).Exp(peerPub, secret, primeP)
	keyBytes := make([]byte, 256)
	shared.FillBytes(keyBytes)
	sum := sha1.Sum(keyBytes)
	fingerprint := int64(binary.LittleEndian.Uint64(sum[12:20]))
	return keyBytes, fingerprint
}

func (t *TelegramClient) emitCallReady(call *tg.PhoneCall, authKey []byte, fingerprint int64, isOutgoing bool) {
	if call == nil {
		return
	}
	conns := make([]callConnectionDTO, 0, len(call.Connections))
	for _, connClass := range call.Connections {
		switch c := connClass.(type) {
		case *tg.PhoneConnection:
			conns = append(conns, callConnectionDTO{
				ID:            c.ID,
				IP:            c.IP,
				IPv6:          c.Ipv6,
				Port:          c.Port,
				PeerTagBase64: base64.StdEncoding.EncodeToString(c.PeerTag),
				TCP:           c.GetTCP(),
			})
		case *tg.PhoneConnectionWebrtc:
			conns = append(conns, callConnectionDTO{
				ID:       c.ID,
				IP:       c.IP,
				IPv6:     c.Ipv6,
				Port:     c.Port,
				Turn:     c.GetTurn(),
				Stun:     c.GetStun(),
				Username: c.Username,
				Password: c.Password,
			})
		}
	}
	payload := callReadyDTO{
		CallID:          fmt.Sprintf("%d", call.ID),
		AuthKeyBase64:   base64.StdEncoding.EncodeToString(authKey),
		KeyFingerprint:  fingerprint,
		IsOutgoing:      isOutgoing,
		IsVideo:         call.GetVideo(),
		P2PAllowed:      call.GetP2PAllowed(),
		MaxLayer:        call.Protocol.MaxLayer,
		LibraryVersions: call.Protocol.LibraryVersions,
		Connections:     conns,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	t.handler.OnCallReadyJSON(t.accountID, fmt.Sprintf("%d", call.ID), string(raw))
}

func (t *TelegramClient) clearActiveCall(callID int64) {
	t.mu.Lock()
	if st := t.activeCalls[callID]; st != nil && st.timeoutCancel != nil {
		st.timeoutCancel()
		st.timeoutCancel = nil
	}
	delete(t.activeCalls, callID)
	delete(t.activeCallHashes, callID)
	t.mu.Unlock()
}

func (t *TelegramClient) startOutgoingCallTimeout(callID int64, alreadyReceived bool) {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return
	}
	waitDuration := 20 * time.Second
	reason := "offline"
	if alreadyReceived {
		waitDuration = 60 * time.Second
		reason = "missed"
	}

	ctx, cancel := context.WithCancel(baseCtx)
	t.mu.Lock()
	st := t.activeCalls[callID]
	if st == nil || st.connected {
		t.mu.Unlock()
		cancel()
		return
	}
	if st.timeoutCancel != nil {
		st.timeoutCancel()
	}
	st.timeoutCancel = cancel
	t.mu.Unlock()

	go func() {
		timer := time.NewTimer(waitDuration)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}

		t.mu.RLock()
		cur := t.activeCalls[callID]
		if cur == nil || cur.connected || (!alreadyReceived && cur.received) {
			t.mu.RUnlock()
			return
		}
		accessHash := cur.accessHash
		t.mu.RUnlock()

		t.clearActiveCall(callID)
		if runCtx := t.currentRunCtx(); runCtx != nil {
			discardCtx, discardCancel := context.WithTimeout(runCtx, 10*time.Second)
			_, _ = t.client.API().PhoneDiscardCall(discardCtx, &tg.PhoneDiscardCallRequest{
				Peer: tg.InputPhoneCall{
					ID:         callID,
					AccessHash: accessHash,
				},
				Duration: 0,
				Reason:   &tg.PhoneCallDiscardReasonMissed{},
			})
			discardCancel()
		}
		t.handler.OnCallEnded(t.accountID, fmt.Sprintf("%d", callID), reason)
	}()
}

// DiscardCall hangs up or declines an active Telegram call by ID.
func (t *TelegramClient) DiscardCall(callIDStr string) error {
	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return errors.New("telegram client is not running")
	}
	callID, err := strconv.ParseInt(strings.TrimSpace(callIDStr), 10, 64)
	if err != nil || callID == 0 {
		return nil
	}
	t.mu.RLock()
	accessHash := t.activeCallHashes[callID]
	t.mu.RUnlock()
	t.clearActiveCall(callID)

	ctx, cancel := context.WithTimeout(baseCtx, 15*time.Second)
	defer cancel()
	_, err = t.client.API().PhoneDiscardCall(ctx, &tg.PhoneDiscardCallRequest{
		Peer: tg.InputPhoneCall{
			ID:         callID,
			AccessHash: accessHash,
		},
		Duration: 0,
		Reason:   &tg.PhoneCallDiscardReasonHangup{},
	})
	return err
}

// DownloadMedia downloads a Telegram attachment on demand using its chat and message descriptor.
func (t *TelegramClient) DownloadMedia(msgID, filename, remotePayloadJSON string) (string, error) {
	if t.mediaDir == "" {
		return "", errors.New("media cache directory is not configured")
	}
	rawName := fmt.Sprintf("tg-%s-%s", msgID, filename)
	clean := safeFileRegex.ReplaceAllString(rawName, "_")
	target := filepath.Join(t.mediaDir, clean)
	if info, err := os.Stat(target); err == nil && info.Size() > 0 {
		return target, nil
	}

	if strings.TrimSpace(remotePayloadJSON) == "" {
		return "", errors.New("missing Telegram media descriptor")
	}
	var desc tgMediaDescriptor
	if err := json.Unmarshal([]byte(remotePayloadJSON), &desc); err != nil {
		return "", fmt.Errorf("invalid Telegram media descriptor: %w", err)
	}
	if desc.ChatRemoteID == "" || desc.MsgID <= 0 {
		return "", errors.New("invalid Telegram chat/message ID in descriptor")
	}

	baseCtx := t.currentRunCtx()
	if baseCtx == nil {
		return "", errors.New("telegram client is not running")
	}
	ctx, cancel := context.WithTimeout(baseCtx, 45*time.Second)
	defer cancel()

	peer, ok := t.lookupPeer(desc.ChatRemoteID)
	if !ok {
		_ = t.syncDialogsInternal(ctx, 80)
		peer, ok = t.lookupPeer(desc.ChatRemoteID)
	}
	if !ok {
		return "", fmt.Errorf("unknown Telegram peer %s", desc.ChatRemoteID)
	}

	idSlice := []tg.InputMessageClass{&tg.InputMessageID{ID: desc.MsgID}}
	var res tg.MessagesMessagesClass
	var err error
	if chPeer, isCh := peer.(*tg.InputPeerChannel); isCh {
		res, err = t.client.API().ChannelsGetMessages(ctx, &tg.ChannelsGetMessagesRequest{
			Channel: &tg.InputChannel{
				ChannelID:  chPeer.ChannelID,
				AccessHash: chPeer.AccessHash,
			},
			ID: idSlice,
		})
	} else {
		res, err = t.client.API().MessagesGetMessages(ctx, idSlice)
	}
	if err != nil {
		return "", err
	}

	mod, ok := res.AsModified()
	if !ok {
		return "", errors.New("Telegram message not available for media download")
	}
	for _, msgClass := range mod.GetMessages() {
		msg, isMsg := msgClass.(*tg.Message)
		if !isMsg || msg.ID != desc.MsgID {
			continue
		}
		media, hasMedia := msg.GetMedia()
		if !hasMedia || media == nil {
			continue
		}
		var loc tg.InputFileLocationClass
		var dlName string
		switch m := media.(type) {
		case *tg.MessageMediaPhoto:
			if photoClass, ok := m.GetPhoto(); ok {
				if photo, isPhoto := photoClass.(*tg.Photo); isPhoto {
					if thumbSize := largestPhotoSizeType(photo.GetSizes()); thumbSize != "" {
						loc = photo.AsInputPhotoFileLocation(thumbSize)
						dlName = fmt.Sprintf("tg-%d-photo.jpg", desc.MsgID)
					}
				}
			}
		case *tg.MessageMediaDocument:
			if docClass, ok := m.GetDocument(); ok {
				if doc, isDoc := docClass.(*tg.Document); isDoc {
					loc = doc.AsInputDocumentFileLocation("")
					dlName = fmt.Sprintf("tg-%d-%s", desc.MsgID, documentFilename(doc, m.GetVoice(), m.GetVideo() || m.GetRound()))
				}
			}
		}
		if loc == nil {
			continue
		}
		if dlName == "" {
			dlName = rawName
		}
		dlTarget := filepath.Join(t.mediaDir, safeFileRegex.ReplaceAllString(dlName, "_"))
		if info, statErr := os.Stat(dlTarget); statErr == nil && info.Size() > 0 {
			return dlTarget, nil
		}
		if _, dlErr := downloader.NewDownloader().Download(t.client.API(), loc).ToPath(ctx, dlTarget); dlErr != nil {
			_ = os.Remove(dlTarget)
			return "", dlErr
		}
		return dlTarget, nil
	}
	return "", errors.New("media not found in Telegram message")
}

func (t *TelegramClient) waitForPassword(ctx context.Context) (string, error) {
	hint := ""
	if pwdInfo, err := t.client.API().AccountGetPassword(ctx); err == nil {
		if h, ok := pwdInfo.GetHint(); ok {
			hint = h
		}
	}
	t.handler.OnNeedPassword(t.accountID, hint)
	select {
	case pw := <-t.passwordCh:
		return pw, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (t *TelegramClient) syncDialogsInternal(ctx context.Context, limit int) error {
	if err := t.syncDialogsFolder(ctx, 0, limit); err != nil {
		return err
	}
	_ = t.syncDialogsFolder(ctx, 1, limit)
	return nil
}

func (t *TelegramClient) syncDialogsFolder(ctx context.Context, folderID int, limit int) error {
	maxTotal := limit
	if maxTotal < 400 {
		maxTotal = 400
	}
	const pageSize = 100

	offsetDate := 0
	offsetID := 0
	var offsetPeer tg.InputPeerClass = &tg.InputPeerEmpty{}
	emitted := make(map[string]bool)

	for page := 0; page < 5 && len(emitted) < maxTotal; page++ {
		req := &tg.MessagesGetDialogsRequest{
			OffsetDate: offsetDate,
			OffsetID:   offsetID,
			OffsetPeer: offsetPeer,
			Limit:      pageSize,
		}
		req.SetFolderID(folderID)
		res, err := t.client.API().MessagesGetDialogs(ctx, req)
		if err != nil {
			if page == 0 {
				return err
			}
			break
		}

		mod, ok := res.AsModified()
		if !ok {
			break
		}

		entities := tg.EntitiesFrom(mod.GetUsers(), mod.GetChats())
		t.cacheEntities(entities)

		type dialogTopInfo struct {
			msgID   int
			date    int
			preview string
		}
		topMessages := make(map[string]dialogTopInfo)
		topRaw := make(map[string]tg.MessageClass)
		for _, msgClass := range mod.GetMessages() {
			switch msg := msgClass.(type) {
			case *tg.Message:
				key := peerRemoteID(msg.GetPeerID())
				if existing, exists := topMessages[key]; !exists || msg.ID > existing.msgID {
					topMessages[key] = dialogTopInfo{
						msgID:   msg.ID,
						date:    msg.GetDate(),
						preview: previewFromTGMessage(msg),
					}
					topRaw[key] = msgClass
				}
			case *tg.MessageService:
				key := peerRemoteID(msg.GetPeerID())
				if existing, exists := topMessages[key]; !exists || msg.ID > existing.msgID {
					previewText, ok := formatServiceMessage(msg)
					if !ok {
						previewText = "Service event"
					}
					topMessages[key] = dialogTopInfo{
						msgID:   msg.ID,
						date:    msg.GetDate(),
						preview: previewText,
					}
					topRaw[key] = msgClass
				}
			}
		}

		dialogs := mod.GetDialogs()
		if len(dialogs) == 0 {
			break
		}

		var lastDlgRemoteID string
		var lastTopMsgID int
		var lastTopDate int

		var topBatch []messageDTO
		for _, dlgClass := range dialogs {
			dlg, isDlg := dlgClass.(*tg.Dialog)
			if !isDlg {
				continue
			}
			remoteID := peerRemoteID(dlg.GetPeer())
			if remoteID == "" {
				continue
			}
			if maxOutID := dlg.GetReadOutboxMaxID(); maxOutID > 0 {
				t.mu.Lock()
				if maxOutID > t.readOutboxMaxID[remoteID] {
					t.readOutboxMaxID[remoteID] = maxOutID
				}
				t.mu.Unlock()
			}
			title := t.resolvePeerTitle(dlg.GetPeer(), entities)
			isGroup := isGroupPeer(dlg.GetPeer(), entities)

			lastTS := int64(0)
			preview := ""
			if topInfo, found := topMessages[remoteID]; found {
				if topInfo.date > 0 {
					lastTS = int64(topInfo.date)
					lastTopDate = topInfo.date
				}
				lastTopMsgID = topInfo.msgID
				preview = topInfo.preview
			} else if dlg.GetTopMessage() > 0 {
				lastTopMsgID = dlg.GetTopMessage()
			}
			lastDlgRemoteID = remoteID

			dlgFolder, hasFolder := dlg.GetFolderID()
			archivedFlag := hasFolder && dlgFolder == 1
			if folderID == 1 && !archivedFlag {
				continue
			}

			if emitted[remoteID] {
				continue
			}
			emitted[remoteID] = true

			pinnedFlag := dlg.GetPinned()
			hasSubchats := false
			presence := ""
			if pu, isUserPeer := dlg.GetPeer().(*tg.PeerUser); isUserPeer {
				if u := entities.Users[pu.UserID]; u != nil {
					presence = t.updateUserPresence(pu.UserID, u.Status, false)
				}
			}
			if pc, isChanPeer := dlg.GetPeer().(*tg.PeerChannel); isChanPeer {
				if ch := entities.Channels[pc.ChannelID]; ch != nil && ch.Forum {
					hasSubchats = true
				}
			}
			t.emitConversation(conversationDTO{
				RemoteID:             remoteID,
				Title:                title,
				ParticipantCount:     peerParticipantCount(dlg.GetPeer(), entities),
				IsGroup:              isGroup,
				UnreadCount:          dlg.GetUnreadCount(),
				LastMessageTimestamp: lastTS,
				LastMessagePreview:   preview,
				IsArchived:           &archivedFlag,
				IsPinned:             &pinnedFlag,
				HasSubchats:          hasSubchats,
				Presence:             presence,
			})
			if rawMsg, hasRaw := topRaw[remoteID]; hasRaw && !hasSubchats && !archivedFlag {
				if dto, valid := t.convertMessage(ctx, remoteID, rawMsg, entities, false); valid {
					topBatch = append(topBatch, dto)
				}
			}
		}
		if len(topBatch) > 0 {
			t.emitMessages(topBatch)
		}

		if len(dialogs) < pageSize || lastDlgRemoteID == "" || lastTopMsgID == 0 || lastTopMsgID == offsetID {
			break
		}
		nextPeer, foundPeer := t.lookupPeer(lastDlgRemoteID)
		if !foundPeer {
			break
		}
		offsetPeer = nextPeer
		offsetID = lastTopMsgID
		if lastTopDate > 0 {
			offsetDate = lastTopDate
		}
	}
	return nil
}

func (t *TelegramClient) handleLiveMessage(ctx context.Context, entities tg.Entities, msgClass tg.MessageClass) {
	t.cacheEntities(entities)
	var peer tg.PeerClass
	switch m := msgClass.(type) {
	case *tg.Message:
		peer = m.GetPeerID()
	case *tg.MessageService:
		peer = m.GetPeerID()
	default:
		return
	}
	remoteID := peerRemoteID(peer)
	if remoteID == "" {
		return
	}
	dto, valid := t.convertMessage(ctx, remoteID, msgClass, entities, false)
	if !valid {
		return
	}

	title := t.resolvePeerTitle(peer, entities)
	isGroup := isGroupPeer(peer, entities)
	unread := 0
	if !dto.IsOutgoing {
		unread = 1
	}
	t.emitConversation(conversationDTO{
		RemoteID:             remoteID,
		Title:                title,
		ParticipantCount:     peerParticipantCount(peer, entities),
		IsGroup:              isGroup,
		UnreadCount:          unread,
		LastMessageTimestamp: dto.Timestamp,
		LastMessagePreview:   previewForDTO(dto),
	})
	t.emitMessages([]messageDTO{dto})
}

func (t *TelegramClient) cacheEntities(entities tg.Entities) {
	t.mu.Lock()
	defer t.mu.Unlock()

	if t.peerPhotoIDs == nil {
		t.peerPhotoIDs = make(map[string]int64)
	}
	for id, u := range entities.Users {
		if u == nil {
			continue
		}
		key := fmt.Sprintf("tg-peer:%d", id)
		t.peers[key] = u.AsInputPeer()
		name := formatUserName(u)
		t.userNames[id] = name
		t.chatTitles[key] = name
		if p, ok := u.Photo.(*tg.UserProfilePhoto); ok && p.PhotoID != 0 {
			t.peerPhotoIDs[key] = p.PhotoID
		}
	}
	for id, c := range entities.Chats {
		if c == nil {
			continue
		}
		key := fmt.Sprintf("tg-peer:-%d", id)
		t.peers[key] = c.AsInputPeer()
		if strings.TrimSpace(c.Title) != "" {
			t.chatTitles[key] = strings.TrimSpace(c.Title)
		}
		if p, ok := c.Photo.(*tg.ChatPhoto); ok && p.PhotoID != 0 {
			t.peerPhotoIDs[key] = p.PhotoID
		}
	}
	for id, ch := range entities.Channels {
		if ch == nil {
			continue
		}
		key := fmt.Sprintf("tg-peer:-100%d", id)
		t.peers[key] = ch.AsInputPeer()
		if strings.TrimSpace(ch.Title) != "" {
			t.chatTitles[key] = strings.TrimSpace(ch.Title)
		}
		if p, ok := ch.Photo.(*tg.ChatPhoto); ok && p.PhotoID != 0 {
			t.peerPhotoIDs[key] = p.PhotoID
		}
	}
}

func (t *TelegramClient) lookupPeer(remoteID string) (tg.InputPeerClass, bool) {
	baseRemoteID, _ := parseTopicRemoteID(remoteID)
	t.mu.RLock()
	defer t.mu.RUnlock()
	p, ok := t.peers[baseRemoteID]
	return p, ok
}

func (t *TelegramClient) currentRunCtx() context.Context {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.runCtx
}

func (t *TelegramClient) resolvePeerTitle(peer tg.PeerClass, entities tg.Entities) string {
	key := peerRemoteID(peer)
	switch p := peer.(type) {
	case *tg.PeerUser:
		if u := entities.Users[p.UserID]; u != nil {
			return formatUserName(u)
		}
		t.mu.RLock()
		cached := t.userNames[p.UserID]
		t.mu.RUnlock()
		if cached != "" {
			return cached
		}
	case *tg.PeerChat:
		if c := entities.Chats[p.ChatID]; c != nil && strings.TrimSpace(c.Title) != "" {
			return strings.TrimSpace(c.Title)
		}
	case *tg.PeerChannel:
		if ch := entities.Channels[p.ChannelID]; ch != nil && strings.TrimSpace(ch.Title) != "" {
			return strings.TrimSpace(ch.Title)
		}
	}
	t.mu.RLock()
	cachedTitle := t.chatTitles[key]
	t.mu.RUnlock()
	if cachedTitle != "" {
		return cachedTitle
	}
	return key
}

func formatServiceMessage(svc *tg.MessageService) (string, bool) {
	if svc == nil {
		return "", false
	}
	switch act := svc.GetAction().(type) {
	case *tg.MessageActionPhoneCall:
		isVideo := act.GetVideo()
		kindIcon := "📞"
		kindLabel := "Voice call"
		if isVideo {
			kindIcon = "📹"
			kindLabel = "Video call"
		}
		isOut := svc.GetOut()
		dur, hasDur := act.GetDuration()
		reason, hasReason := act.GetReason()
		if hasReason {
			switch reason.(type) {
			case *tg.PhoneCallDiscardReasonMissed:
				if isOut {
					return fmt.Sprintf("%s Cancelled %s", kindIcon, strings.ToLower(kindLabel)), true
				}
				return fmt.Sprintf("%s Missed %s", kindIcon, strings.ToLower(kindLabel)), true
			case *tg.PhoneCallDiscardReasonBusy:
				return fmt.Sprintf("%s Declined %s", kindIcon, strings.ToLower(kindLabel)), true
			}
		}
		dir := "Incoming"
		if isOut {
			dir = "Outgoing"
		}
		if hasDur && dur > 0 {
			return fmt.Sprintf("%s %s %s (%d:%02d)", kindIcon, dir, strings.ToLower(kindLabel), dur/60, dur%60), true
		}
		return fmt.Sprintf("%s %s %s", kindIcon, dir, strings.ToLower(kindLabel)), true
	case *tg.MessageActionGroupCall:
		return "📞 Group call", true
	default:
		return "", false
	}
}

func (t *TelegramClient) convertMessage(
	ctx context.Context,
	conversationRemoteID string,
	msgClass tg.MessageClass,
	entities tg.Entities,
	downloadMedia bool,
) (messageDTO, bool) {
	if svc, isSvc := msgClass.(*tg.MessageService); isSvc {
		body, ok := formatServiceMessage(svc)
		if !ok {
			return messageDTO{}, false
		}
		t.mu.RLock()
		selfID := t.selfID
		t.mu.RUnlock()
		isOut := svc.GetOut()
		senderID := conversationRemoteID
		senderName := t.resolvePeerTitle(svc.GetPeerID(), entities)
		if fromID, hasFrom := svc.GetFromID(); hasFrom && fromID != nil {
			senderID = peerRemoteID(fromID)
			if pu, isUser := fromID.(*tg.PeerUser); isUser && selfID != 0 && pu.UserID == selfID {
				isOut = true
			}
			senderName = t.resolvePeerTitle(fromID, entities)
		}
		if isOut {
			senderName = "You"
		}
		ts := int64(svc.GetDate())
		if ts <= 0 {
			ts = time.Now().Unix()
		}
		return messageDTO{
			RemoteID:             fmt.Sprintf("tg-%d", svc.ID),
			ConversationRemoteID: conversationRemoteID,
			SenderID:             senderID,
			SenderName:           senderName,
			Body:                 body,
			Timestamp:            ts,
			IsOutgoing:           isOut,
			DeliveryStatus:       "read",
			Attachments:          []attachmentDTO{},
			Reactions:            []reactionDTO{},
		}, true
	}

	msg, ok := msgClass.(*tg.Message)
	if !ok {
		return messageDTO{}, false
	}

	body := strings.TrimSpace(msg.Message)
	attachments := make([]attachmentDTO, 0)

	if media, hasMedia := msg.GetMedia(); hasMedia && media != nil {
		attachments = t.extractAttachments(ctx, conversationRemoteID, msg.ID, media, downloadMedia)
	}

	if body == "" && len(attachments) == 0 {
		return messageDTO{}, false
	}

	t.mu.RLock()
	selfID := t.selfID
	t.mu.RUnlock()

	isOut := msg.GetOut()
	senderID := conversationRemoteID
	senderName := t.resolvePeerTitle(msg.GetPeerID(), entities)

	if fromID, hasFrom := msg.GetFromID(); hasFrom && fromID != nil {
		senderID = peerRemoteID(fromID)
		if pu, isUser := fromID.(*tg.PeerUser); isUser && selfID != 0 && pu.UserID == selfID {
			isOut = true
		}
		senderName = t.resolvePeerTitle(fromID, entities)
	} else if !isOut {
		if pu, isUser := msg.GetPeerID().(*tg.PeerUser); isUser && selfID != 0 && pu.UserID == selfID {
			isOut = true
		}
	}

	if isOut {
		senderName = "You"
	}

	replyToID := ""
	if replyHdr, hasReply := msg.GetReplyTo(); hasReply {
		if mrh, isMsgReply := replyHdr.(*tg.MessageReplyHeader); isMsgReply {
			if rid, hasRID := mrh.GetReplyToMsgID(); hasRID && rid > 0 {
				replyToID = fmt.Sprintf("tg-%d", rid)
			}
		}
	}

	ts := int64(msg.GetDate())
	if ts <= 0 {
		ts = time.Now().Unix()
	}

	deliveryStatus := "read"
	if isOut {
		t.mu.RLock()
		maxReadID := t.readOutboxMaxID[conversationRemoteID]
		t.mu.RUnlock()
		if maxReadID > 0 && msg.ID <= maxReadID {
			deliveryStatus = "read"
		} else {
			deliveryStatus = "sent"
		}
	}

	msgRemoteID := fmt.Sprintf("tg-%d", msg.ID)
	reactions := make([]reactionDTO, 0)
	if rxns, hasRxns := msg.GetReactions(); hasRxns {
		reactions = t.extractReactions(conversationRemoteID, msgRemoteID, rxns, entities)
	}

	var buttons [][]buttonDTO
	if markup, hasMarkup := msg.GetReplyMarkup(); hasMarkup {
		buttons = extractReplyMarkupButtons(msgRemoteID, markup)
	}

	return messageDTO{
		RemoteID:             msgRemoteID,
		ConversationRemoteID: conversationRemoteID,
		SenderID:             senderID,
		SenderName:           senderName,
		Body:                 body,
		Timestamp:            ts,
		IsOutgoing:           isOut,
		DeliveryStatus:       deliveryStatus,
		ReplyToMessageID:     replyToID,
		Attachments:          attachments,
		Reactions:            reactions,
		IsPinned:             msg.Pinned,
		Buttons:              buttons,
	}, true
}

func extractReplyMarkupButtons(msgRemoteID string, markup tg.ReplyMarkupClass) [][]buttonDTO {
	if markup == nil {
		return nil
	}
	switch m := markup.(type) {
	case *tg.ReplyInlineMarkup:
		if len(m.Rows) == 0 {
			return nil
		}
		var rows [][]buttonDTO
		for rIdx, row := range m.Rows {
			var dtoRow []buttonDTO
			for cIdx, btn := range row.Buttons {
				id := fmt.Sprintf("%s-btn-%d-%d", msgRemoteID, rIdx, cIdx)
				switch b := btn.Type.(type) {
				case *tg.InlineButtonTypeCallback:
					dtoRow = append(dtoRow, buttonDTO{
						ID:       id,
						Text:     btn.Text,
						Kind:     "callback",
						Data:     base64.StdEncoding.EncodeToString(b.Data),
						IsInline: true,
					})
				case *tg.InlineButtonTypeURL:
					dtoRow = append(dtoRow, buttonDTO{
						ID:       id,
						Text:     btn.Text,
						Kind:     "url",
						URL:      b.URL,
						IsInline: true,
					})
				case *tg.InlineButtonTypeWebView:
					dtoRow = append(dtoRow, buttonDTO{
						ID:       id,
						Text:     btn.Text,
						Kind:     "webApp",
						URL:      b.URL,
						IsInline: true,
					})
				case *tg.InlineButtonTypeSwitchInline:
					dtoRow = append(dtoRow, buttonDTO{
						ID:       id,
						Text:     btn.Text,
						Kind:     "switchInline",
						Data:     b.Query,
						IsInline: true,
					})
				default:
					if btn.Text != "" {
						dtoRow = append(dtoRow, buttonDTO{
							ID:       id,
							Text:     btn.Text,
							Kind:     "unsupported",
							IsInline: true,
						})
					}
				}
			}
			if len(dtoRow) > 0 {
				rows = append(rows, dtoRow)
			}
		}
		return rows
	case *tg.ReplyKeyboardMarkup:
		if len(m.Rows) == 0 {
			return nil
		}
		var rows [][]buttonDTO
		for rIdx, row := range m.Rows {
			var dtoRow []buttonDTO
			for cIdx, btn := range row.Buttons {
				id := fmt.Sprintf("%s-btn-%d-%d", msgRemoteID, rIdx, cIdx)
				if btn.Text != "" {
					dtoRow = append(dtoRow, buttonDTO{
						ID:       id,
						Text:     btn.Text,
						Kind:     "reply",
						IsInline: false,
					})
				}
			}
			if len(dtoRow) > 0 {
				rows = append(rows, dtoRow)
			}
		}
		return rows
	default:
		return nil
	}
}

func (t *TelegramClient) botCallContext() (context.Context, tg.InputPeerClass, error) {
	t.mu.RLock()
	ctx := t.runCtx
	connected := t.connected
	t.mu.RUnlock()
	if !connected || ctx == nil {
		return nil, nil, errors.New("Telegram client is not connected")
	}
	return ctx, nil, nil
}

// PressCallbackButton invokes messages.getBotCallbackAnswer for an inline bot button.
func (t *TelegramClient) PressCallbackButton(chatRemoteID string, msgID int, dataBase64 string) (string, error) {
	ctx, _, err := t.botCallContext()
	if err != nil {
		return "", err
	}
	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		return "", fmt.Errorf("unknown Telegram peer: %s", chatRemoteID)
	}
	rawData, err := base64.StdEncoding.DecodeString(strings.TrimSpace(dataBase64))
	if err != nil {
		return "", fmt.Errorf("invalid callback data: %w", err)
	}
	reqCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	ans, err := t.client.API().MessagesGetBotCallbackAnswer(reqCtx, &tg.MessagesGetBotCallbackAnswerRequest{
		Peer:  peer,
		MsgID: msgID,
		Data:  rawData,
	})
	if err != nil {
		return "", err
	}
	payload := struct {
		Message string `json:"message,omitempty"`
		Alert   bool   `json:"alert"`
		URL     string `json:"url,omitempty"`
	}{
		Message: ans.Message,
		Alert:   ans.Alert,
		URL:     ans.URL,
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return string(encoded), nil
}

// RequestWebView opens a Telegram Mini App / WebView session for a bot and returns its authenticated URL.
func (t *TelegramClient) RequestWebView(chatRemoteID string, rawURL string, platform string) (string, error) {
	ctx, _, err := t.botCallContext()
	if err != nil {
		return "", err
	}
	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		return "", fmt.Errorf("unknown Telegram peer: %s", chatRemoteID)
	}
	var botUser tg.InputUserClass
	switch p := peer.(type) {
	case *tg.InputPeerUser:
		botUser = &tg.InputUser{UserID: p.UserID, AccessHash: p.AccessHash}
	default:
		return "", errors.New("Web App is only supported for bot user chats")
	}
	if strings.TrimSpace(platform) == "" {
		platform = "macos"
	}
	reqCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	trimmedURL := strings.TrimSpace(rawURL)
	var resultURL string
	var queryID int64

	if trimmedURL == "" {
		res, err := t.client.API().MessagesRequestWebView(reqCtx, &tg.MessagesRequestWebViewRequest{
			Peer:        peer,
			Bot:         botUser,
			Platform:    platform,
			FromBotMenu: true,
		})
		if err != nil {
			return "", err
		}
		resultURL = res.URL
		queryID = res.QueryID
	} else {
		res, err := t.client.API().MessagesRequestWebView(reqCtx, &tg.MessagesRequestWebViewRequest{
			Peer:     peer,
			Bot:      botUser,
			Platform: platform,
			URL:      trimmedURL,
		})
		if err != nil {
			simpleRes, simpleErr := t.client.API().MessagesRequestSimpleWebView(reqCtx, &tg.MessagesRequestSimpleWebViewRequest{
				Bot:      botUser,
				Platform: platform,
				URL:      trimmedURL,
			})
			if simpleErr != nil {
				return "", err
			}
			resultURL = simpleRes.URL
		} else {
			resultURL = res.URL
			queryID = res.QueryID
		}
	}

	payload := struct {
		URL     string `json:"url"`
		QueryID int64  `json:"queryID,omitempty"`
	}{
		URL:     resultURL,
		QueryID: queryID,
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return string(encoded), nil
}

// GetBotMenuButton fetches the bot's configured Web App menu button, if any.
func (t *TelegramClient) GetBotMenuButton(chatRemoteID string) (string, error) {
	ctx, _, err := t.botCallContext()
	if err != nil {
		return "", err
	}
	peer, ok := t.lookupPeer(chatRemoteID)
	if !ok {
		return "{}", nil
	}
	inputUser, ok := peer.(*tg.InputPeerUser)
	if !ok {
		return "{}", nil
	}
	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	fullUser, err := t.client.API().UsersGetFullUser(reqCtx, &tg.InputUser{
		UserID:     inputUser.UserID,
		AccessHash: inputUser.AccessHash,
	})
	if err != nil {
		return "", err
	}
	if botInfo, ok := fullUser.FullUser.GetBotInfo(); ok {
		if btn, hasBtn := botInfo.GetMenuButton(); hasBtn {
			if webBtn, isWeb := btn.(*tg.BotMenuButton); isWeb {
				payload := struct {
					Text string `json:"text"`
					URL  string `json:"url"`
				}{
					Text: webBtn.Text,
					URL:  webBtn.URL,
				}
				encoded, err := json.Marshal(payload)
				if err != nil {
					return "", err
				}
				return string(encoded), nil
			}
		}
	}
	return "{}", nil
}

func reactionEmojiString(r tg.ReactionClass) string {
	switch rx := r.(type) {
	case *tg.ReactionEmoji:
		return strings.TrimSpace(rx.Emoticon)
	case *tg.ReactionCustomEmoji:
		return "✨"
	case *tg.ReactionPaid:
		return "⭐️"
	default:
		return ""
	}
}

func (t *TelegramClient) extractReactions(
	conversationRemoteID string,
	msgRemoteID string,
	rxns tg.MessageReactions,
	entities tg.Entities,
) []reactionDTO {
	out := make([]reactionDTO, 0)

	t.mu.RLock()
	selfID := t.selfID
	t.mu.RUnlock()

	recentByEmoji := make(map[string][]tg.MessagePeerReaction)
	if recents, ok := rxns.GetRecentReactions(); ok {
		for _, pr := range recents {
			emoji := reactionEmojiString(pr.GetReaction())
			if emoji == "" {
				continue
			}
			recentByEmoji[emoji] = append(recentByEmoji[emoji], pr)
		}
	}

	for _, rc := range rxns.GetResults() {
		emoji := reactionEmojiString(rc.GetReaction())
		count := rc.GetCount()
		if emoji == "" || count <= 0 {
			continue
		}
		if count > 99 {
			count = 99
		}

		_, chosen := rc.GetChosenOrder()
		usedSelf := false
		emitted := 0

		for _, pr := range recentByEmoji[emoji] {
			if emitted >= count {
				break
			}
			senderID := peerRemoteID(pr.GetPeerID())
			senderName := ""
			isMine := pr.GetMy()
			if !isMine && selfID != 0 {
				if pu, isUser := pr.GetPeerID().(*tg.PeerUser); isUser && pu.UserID == selfID {
					isMine = true
				}
			}
			if isMine {
				usedSelf = true
				senderName = "You"
				if senderID == "" {
					senderID = "me"
				}
			} else if pr.GetPeerID() != nil {
				senderName = t.resolvePeerTitle(pr.GetPeerID(), entities)
			}
			if senderID == "" {
				senderID = fmt.Sprintf("tg-react-%s-%d", emoji, emitted)
			}
			ts := int64(pr.GetDate())
			if ts <= 0 {
				ts = time.Now().Unix()
			}
			out = append(out, reactionDTO{
				ConversationRemoteID:  conversationRemoteID,
				TargetMessageRemoteID: msgRemoteID,
				Emoji:                 emoji,
				SenderID:              senderID,
				SenderName:            senderName,
				IsFromMe:              isMine,
				Timestamp:             ts,
			})
			emitted++
		}

		for emitted < count {
			isMine := false
			senderID := fmt.Sprintf("tg-reactor-%s-%s-%d", msgRemoteID, emoji, emitted)
			senderName := "Telegram user"
			if chosen && !usedSelf {
				isMine = true
				usedSelf = true
				senderID = "me"
				senderName = "You"
			}
			out = append(out, reactionDTO{
				ConversationRemoteID:  conversationRemoteID,
				TargetMessageRemoteID: msgRemoteID,
				Emoji:                 emoji,
				SenderID:              senderID,
				SenderName:            senderName,
				IsFromMe:              isMine,
				Timestamp:             time.Now().Unix(),
			})
			emitted++
		}
	}

	return out
}

func (t *TelegramClient) extractAttachments(ctx context.Context, conversationRemoteID string, msgID int, media tg.MessageMediaClass, downloadMedia bool) []attachmentDTO {
	attachments := make([]attachmentDTO, 0)
	descBytes, _ := json.Marshal(tgMediaDescriptor{
		ChatRemoteID: conversationRemoteID,
		MsgID:        msgID,
	})
	remotePayload := string(descBytes)

	switch m := media.(type) {
	case *tg.MessageMediaPhoto:
		att := attachmentDTO{
			Filename:      "Photo.jpg",
			MimeType:      "image/jpeg",
			RemotePayload: remotePayload,
		}
		if photoClass, ok := m.GetPhoto(); ok {
			if photo, isPhoto := photoClass.(*tg.Photo); isPhoto {
				thumbSize := largestPhotoSizeType(photo.GetSizes())
				if downloadMedia && t.mediaDir != "" && thumbSize != "" {
					att.LocalPath = t.downloadIfNeeded(ctx, fmt.Sprintf("tg-%d-photo.jpg", msgID), photo.AsInputPhotoFileLocation(thumbSize))
					if st, statErr := os.Stat(att.LocalPath); statErr == nil {
						att.ByteSize = st.Size()
					}
				}
			}
		}
		attachments = append(attachments, att)

	case *tg.MessageMediaDocument:
		if docClass, ok := m.GetDocument(); ok {
			if doc, isDoc := docClass.(*tg.Document); isDoc {
				filename := documentFilename(doc, m.GetVoice(), m.GetVideo() || m.GetRound())
				mimeType := strings.TrimSpace(doc.GetMimeType())
				if mimeType == "" {
					mimeType = "application/octet-stream"
				}
				att := attachmentDTO{
					Filename:      filename,
					MimeType:      mimeType,
					ByteSize:      doc.GetSize(),
					RemotePayload: remotePayload,
					IsRoundVideo:  isRoundVideoDocument(m.GetRound(), doc),
				}
				// Download image documents and small attachments <= 4 MB directly to local cache.
				isImageDoc := strings.HasPrefix(mimeType, "image/")
				if downloadMedia && t.mediaDir != "" && doc.GetSize() > 0 && doc.GetSize() <= 4*1024*1024 && (isImageDoc || m.GetVoice() || doc.GetSize() <= 1024*1024) {
					att.LocalPath = t.downloadIfNeeded(ctx, fmt.Sprintf("tg-%d-%s", msgID, filename), doc.AsInputDocumentFileLocation(""))
				}
				attachments = append(attachments, att)
			}
		}
	}

	return attachments
}

func isRoundVideoDocument(round bool, doc *tg.Document) bool {
	if round {
		return true
	}
	if doc == nil {
		return false
	}
	for _, attribute := range doc.Attributes {
		if video, ok := attribute.(*tg.DocumentAttributeVideo); ok && video.GetRoundMessage() {
			return true
		}
	}
	return false
}

func (t *TelegramClient) downloadIfNeeded(ctx context.Context, rawName string, loc tg.InputFileLocationClass) string {
	if t.mediaDir == "" || loc == nil {
		return ""
	}
	clean := safeFileRegex.ReplaceAllString(rawName, "_")
	target := filepath.Join(t.mediaDir, clean)
	if info, err := os.Stat(target); err == nil && info.Size() > 0 {
		return target
	}
	dlCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if _, err := downloader.NewDownloader().Download(t.client.API(), loc).ToPath(dlCtx, target); err != nil {
		_ = os.Remove(target)
		return ""
	}
	return target
}

func (t *TelegramClient) avatarCachePath(remoteID string) string {
	if t.mediaDir == "" || remoteID == "" {
		return ""
	}
	dir := filepath.Join(t.mediaDir, "avatars")
	_ = os.MkdirAll(dir, 0o755)
	safe := safeFileRegex.ReplaceAllString(remoteID, "_")
	return filepath.Join(dir, "tg_"+safe+".jpg")
}

func (t *TelegramClient) scheduleAvatarFetch(conv conversationDTO) {
	if t.mediaDir == "" || conv.RemoteID == "" {
		return
	}
	t.mu.Lock()
	if t.avatarAttempted == nil {
		t.avatarAttempted = make(map[string]bool)
	}
	if t.avatarSem == nil {
		t.avatarSem = make(chan struct{}, 3)
	}
	if t.avatarAttempted[conv.RemoteID] {
		t.mu.Unlock()
		return
	}
	peer, hasPeer := t.peers[conv.RemoteID]
	photoID := t.peerPhotoIDs[conv.RemoteID]
	if !hasPeer || photoID == 0 {
		t.mu.Unlock()
		return
	}
	t.avatarAttempted[conv.RemoteID] = true
	sem := t.avatarSem
	t.mu.Unlock()

	go func() {
		sem <- struct{}{}
		defer func() { <-sem }()

		baseCtx := t.currentRunCtx()
		if baseCtx == nil {
			return
		}
		ctx, cancel := context.WithTimeout(baseCtx, 15*time.Second)
		defer cancel()

		loc := &tg.InputPeerPhotoFileLocation{
			Peer:    peer,
			PhotoID: photoID,
			Big:     false,
		}
		target := t.avatarCachePath(conv.RemoteID)
		if target == "" {
			return
		}
		d := downloader.NewDownloader()
		if _, err := d.Download(t.client.API(), loc).ToPath(ctx, target); err != nil {
			_ = os.Remove(target)
			return
		}
		if st, err := os.Stat(target); err != nil || st.Size() == 0 {
			_ = os.Remove(target)
			return
		}
		conv.AvatarURL = target
		raw, err := json.Marshal(conv)
		if err == nil {
			t.handler.OnConversationJSON(t.accountID, string(raw))
		}
	}()
}

func (t *TelegramClient) emitConversation(conv conversationDTO) {
	if conv.AvatarURL == "" {
		if path := t.avatarCachePath(conv.RemoteID); path != "" {
			if st, err := os.Stat(path); err == nil && st.Size() > 0 {
				conv.AvatarURL = path
			} else {
				t.scheduleAvatarFetch(conv)
			}
		}
	}
	raw, err := json.Marshal(conv)
	if err != nil {
		return
	}
	t.handler.OnConversationJSON(t.accountID, string(raw))
}

func (t *TelegramClient) emitMessages(msgs []messageDTO) {
	if len(msgs) == 0 {
		return
	}
	raw, err := json.Marshal(msgs)
	if err != nil {
		return
	}
	t.handler.OnMessagesJSON(t.accountID, string(raw))
}

func telegramPresenceFromStatus(status tg.UserStatusClass, now int64) string {
	switch s := status.(type) {
	case *tg.UserStatusOnline:
		if now < int64(s.Expires) {
			return "online"
		}
		if now-int64(s.Expires) <= 15*60 {
			return "away"
		}
		return "offline"
	case *tg.UserStatusOffline:
		if s.WasOnline > 0 && now-int64(s.WasOnline) <= 15*60 {
			return "away"
		}
		return "offline"
	default:
		return "offline"
	}
}

func (t *TelegramClient) updateUserPresence(userID int64, status tg.UserStatusClass, emit bool) string {
	if userID <= 0 {
		return "offline"
	}
	presence := telegramPresenceFromStatus(status, time.Now().Unix())
	t.mu.Lock()
	if status != nil {
		t.userStatuses[userID] = status
	}
	prev, hadPrev := t.emittedPresence[userID]
	changed := !hadPrev || prev != presence
	t.emittedPresence[userID] = presence
	t.mu.Unlock()

	if emit && changed {
		t.handler.OnPresence(t.accountID, "tg-peer:"+strconv.FormatInt(userID, 10), presence)
	}
	return presence
}

func (t *TelegramClient) presenceTickerLoop(ctx context.Context) {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			now := time.Now().Unix()
			type presenceChange struct {
				remoteID string
				presence string
			}
			var changes []presenceChange

			t.mu.Lock()
			for userID, status := range t.userStatuses {
				next := telegramPresenceFromStatus(status, now)
				if prev, ok := t.emittedPresence[userID]; !ok || prev != next {
					t.emittedPresence[userID] = next
					changes = append(changes, presenceChange{
						remoteID: "tg-peer:" + strconv.FormatInt(userID, 10),
						presence: next,
					})
				}
			}
			t.mu.Unlock()

			for _, ch := range changes {
				t.handler.OnPresence(t.accountID, ch.remoteID, ch.presence)
			}
		}
	}
}

func peerRemoteID(peer tg.PeerClass) string {
	switch p := peer.(type) {
	case *tg.PeerUser:
		return "tg-peer:" + strconv.FormatInt(p.UserID, 10)
	case *tg.PeerChat:
		return "tg-peer:-" + strconv.FormatInt(p.ChatID, 10)
	case *tg.PeerChannel:
		return "tg-peer:-100" + strconv.FormatInt(p.ChannelID, 10)
	default:
		return ""
	}
}

func peerParticipantCount(peer tg.PeerClass, entities tg.Entities) *int {
	count := 0
	switch p := peer.(type) {
	case *tg.PeerChat:
		if chat := entities.Chats[p.ChatID]; chat != nil {
			count = chat.ParticipantsCount
		}
	case *tg.PeerChannel:
		if channel := entities.Channels[p.ChannelID]; channel != nil {
			count, _ = channel.GetParticipantsCount()
		}
	}
	if count <= 0 {
		return nil
	}
	return &count
}

func isGroupPeer(peer tg.PeerClass, entities tg.Entities) bool {
	switch p := peer.(type) {
	case *tg.PeerChat:
		return true
	case *tg.PeerChannel:
		if ch := entities.Channels[p.ChannelID]; ch != nil {
			return ch.Megagroup || ch.Gigagroup || ch.Broadcast
		}
		return true
	default:
		return false
	}
}

func formatUserName(u *tg.User) string {
	full := strings.TrimSpace(u.FirstName + " " + u.LastName)
	if full != "" {
		return full
	}
	if username, ok := u.GetUsername(); ok && strings.TrimSpace(username) != "" {
		return "@" + strings.TrimSpace(username)
	}
	if phone, ok := u.GetPhone(); ok && strings.TrimSpace(phone) != "" {
		return "+" + strings.TrimPrefix(strings.TrimSpace(phone), "+")
	}
	return fmt.Sprintf("User %d", u.ID)
}

func largestPhotoSizeType(sizes []tg.PhotoSizeClass) string {
	best := ""
	for _, s := range sizes {
		switch sz := s.(type) {
		case *tg.PhotoSize:
			if t := sz.GetType(); t != "" {
				best = t
			}
		case *tg.PhotoSizeProgressive:
			if t := sz.GetType(); t != "" {
				best = t
			}
		}
	}
	return best
}

func documentFilename(doc *tg.Document, isVoice bool, isVideo bool) string {
	for _, attr := range doc.GetAttributes() {
		if fn, ok := attr.(*tg.DocumentAttributeFilename); ok && strings.TrimSpace(fn.GetFileName()) != "" {
			return strings.TrimSpace(fn.GetFileName())
		}
	}
	if isVoice {
		return "Voice Message.ogg"
	}
	if isVideo {
		return "Video.mp4"
	}
	return "Document"
}

func previewFromTGMessage(msg *tg.Message) string {
	if text := strings.TrimSpace(msg.Message); text != "" {
		return text
	}
	if media, ok := msg.GetMedia(); ok && media != nil {
		switch m := media.(type) {
		case *tg.MessageMediaPhoto:
			return "📷 Photo"
		case *tg.MessageMediaDocument:
			if m.GetVoice() {
				return "🎤 Voice Message"
			}
			if m.GetVideo() || m.GetRound() {
				return "🎬 Video"
			}
			if docClass, hasDoc := m.GetDocument(); hasDoc {
				if doc, isDoc := docClass.(*tg.Document); isDoc {
					return "📎 " + documentFilename(doc, false, false)
				}
			}
			return "📎 Document"
		}
	}
	return ""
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

func extractSentMessageID(updates tg.UpdatesClass) int {
	switch u := updates.(type) {
	case *tg.UpdateShortSentMessage:
		return u.GetID()
	case *tg.Updates:
		for _, upd := range u.Updates {
			if idUpd, ok := upd.(*tg.UpdateMessageID); ok {
				return idUpd.GetID()
			}
			if newMsg, ok := upd.(*tg.UpdateNewMessage); ok {
				if m, isMsg := newMsg.GetMessage().(*tg.Message); isMsg {
					return m.ID
				}
			}
		}
	case *tg.UpdatesCombined:
		for _, upd := range u.Updates {
			if idUpd, ok := upd.(*tg.UpdateMessageID); ok {
				return idUpd.GetID()
			}
		}
	}
	return 0
}

func randomInt64() int64 {
	var b [8]byte
	_, _ = rand.Read(b[:])
	val := int64(binary.LittleEndian.Uint64(b[:]))
	if val < 0 {
		val = -val
	}
	if val == 0 {
		return time.Now().UnixNano()
	}
	return val
}
