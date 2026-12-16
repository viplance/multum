package messengerbridge

import (
	"context"
	"errors"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waArmadilloBackupMessage"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const keysRequired = "MESSENGER_KEYS_REQUIRED: Unlock Facebook messages to receive messages sent while this device was disconnected."

func (s *Session) needsCatchup(thread *table.LSDeleteThenInsertThread) bool {
	if thread.LastActivityTimestampMs <= thread.LastReadWatermarkTimestampMs {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, m := range s.messages[thread.ThreadKey] {
		if (m.Body != "" || len(m.Attachments) > 0) && m.Timestamp*1000+999 >= thread.LastActivityTimestampMs {
			return false
		}
	}
	return true
}

// Fetch only a small latest page, retaining messages newer than the read watermark.
// An open live transport does not provide messages missed before it connected.
func (s *Session) catchup(ctx context.Context, thread *table.LSDeleteThenInsertThread) error {
	if !s.needsCatchup(thread) {
		return nil
	}
	if s.history == nil || s.history.ID == "" {
		s.diagnostic("catchup_keys_required", thread.ThreadKey, "", nil)
		return errors.New(keysRequired)
	}
	s.diagnostic("catchup_started", thread.ThreadKey, "", nil)
	jid := s.jidForThread(thread.ThreadKey, thread.ThreadType)
	page, err := s.client.GetSecureHistoryClient().FetchMessages(ctx, s.history, jid.User, true, time.Now().UnixMilli()+1, 20)
	if err != nil {
		s.diagnostic("catchup_fetch_failed", thread.ThreadKey, "", nil)
		return errors.New("Messenger could not retrieve missed messages. Retry the chat.")
	}
	uid, _ := strconv.ParseInt(s.userID, 10, 64)
	messages := page.Decrypt(ctx, s.history, jid.User, uid, !thread.ThreadType.IsOneToOne())
	accepted := 0
	for _, m := range messages {
		if m == nil || m.Message == nil || m.Message.TimestampMS <= thread.LastReadWatermarkTimestampMs {
			continue
		}
		evt, err := decodeArchiveMessage(m, jid, s.userID)
		if err != nil {
			s.diagnostic("catchup_decode_failed", thread.ThreadKey, "", nil)
			continue
		}
		if evt != nil {
			s.ingestFB(evt)
			accepted++
		}
	}
	s.diagnostic("catchup_completed", thread.ThreadKey, "", map[string]any{"decrypted": len(messages), "accepted": accepted})
	if s.needsCatchup(thread) {
		return errors.New("MESSENGER_KEYS_REQUIRED: Messenger has unread messages, but their content could not be decrypted. Unlock messages and retry.")
	}
	return s.persist()
}

func decodeArchiveMessage(message *securehistory.DecryptedMessage, chat waTypes.JID, self string) (*events.FBMessage, error) {
	if message == nil || message.Message == nil || message.Message.Message == nil {
		return nil, errors.New("missing archive message")
	}
	backup := message.Message.Message
	payload, ok := backup.GetPayload().(*waArmadilloBackupMessage.BackupMessage_EncryptedTransportMessage)
	if !ok {
		return nil, nil
	} // Administrative events are not chat messages.
	var application waMsgApplication.MessageApplication
	if err := proto.Unmarshal(payload.EncryptedTransportMessage, &application); err != nil {
		return nil, err
	}
	evt, err := whatsmeow.DecodeFBApplication(&application)
	if err != nil {
		return nil, err
	}
	metadata := backup.GetMetadata()
	if metadata.GetMessageID() == "" || metadata.GetSenderID() == "" {
		return nil, errors.New("missing archive metadata")
	}
	evt.Info = waTypes.MessageInfo{MessageSource: waTypes.MessageSource{Chat: chat, Sender: waTypes.NewJID(metadata.GetSenderID(), waTypes.MessengerServer), IsFromMe: metadata.GetSenderID() == self, IsGroup: chat.Server == waTypes.GroupServer}, ID: metadata.GetMessageID(), Timestamp: time.UnixMilli(message.Message.TimestampMS)}
	return &evt, nil
}
