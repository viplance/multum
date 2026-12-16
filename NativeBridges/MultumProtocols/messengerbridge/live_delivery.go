package messengerbridge

import (
	"encoding/json"
	"reflect"
	"strconv"
)

// MessageSink commits incoming plaintext to the host's local message database.
// Plaintext is never included in the device-key snapshot or diagnostic journal.
type MessageSink interface {
	StoreMessage(conversationJSON, messageJSON string) error
}

type deliveryKey struct {
	thread  int64
	message string
}

func (s *Session) SetMessageSink(sink MessageSink) {
	s.sinkMu.Lock()
	s.sink = sink
	s.sinkMu.Unlock()
	s.deliverPending()
}

func (s *Session) Start() error {
	s.opMu.Lock()
	defer s.opMu.Unlock()
	return s.start()
}

// Call with mu held. A metadata-only update must not erase decrypted content.
func (s *Session) mergeMessageLocked(m messageDTO) {
	id, err := parseThread(m.ConversationRemoteID)
	if err != nil || m.RemoteID == "" {
		return
	}
	if s.messages[id] == nil {
		s.messages[id] = map[string]messageDTO{}
	}
	previous, exists := s.messages[id][m.RemoteID]
	if exists {
		if (previous.Body != "" || len(previous.Attachments) > 0) && m.Body == "" && len(m.Attachments) == 0 {
			s.diagnostic("empty_update_preserved_readable_message", id, m.RemoteID, nil)
		}
		if m.Body == "" {
			m.Body = previous.Body
		}
		if len(m.Attachments) == 0 {
			m.Attachments = previous.Attachments
		}
		if m.SenderName == "" {
			m.SenderName = previous.SenderName
		}
		if m.SenderID == "" {
			m.SenderID = previous.SenderID
		}
		if m.ReplyToMessageID == "" {
			m.ReplyToMessageID = previous.ReplyToMessageID
			m.ReplyToPreview = previous.ReplyToPreview
		}
		if reflect.DeepEqual(m, previous) {
			return
		}
	}
	s.messages[id][m.RemoteID] = m
	if m.Body != "" || len(m.Attachments) > 0 {
		if s.pendingDelivery == nil {
			s.pendingDelivery = map[deliveryKey]uint64{}
		}
		s.deliveryVersion++
		s.pendingDelivery[deliveryKey{id, m.RemoteID}] = s.deliveryVersion
	}
}

// An encrypted message may arrive before Lightspeed supplies its UI thread ID.
func (s *Session) bindHybridLocked(thread, transport int64) {
	s.hybrid[thread] = transport
	if thread == transport {
		for key := range s.deferredEncrypted {
			if key.thread == thread {
				delete(s.deferredEncrypted, key)
			}
		}
		return
	}
	for _, m := range s.messages[transport] {
		m.ConversationRemoteID = threadID(thread)
		s.mergeMessageLocked(m)
		delete(s.pendingDelivery, deliveryKey{transport, m.RemoteID})
		delete(s.deferredEncrypted, deliveryKey{transport, m.RemoteID})
		delete(s.deferredEncrypted, deliveryKey{thread, m.RemoteID})
	}
	delete(s.messages, transport)
}

func (s *Session) conversationForDeliveryLocked(id int64) conversationDTO {
	t := s.threads[id]
	title := t.ThreadName
	if title == "" {
		title = s.contacts[id]
	}
	if title == "" {
		title = s.contacts[s.hybrid[id]]
	}
	if title == "" {
		title = threadID(id)
	}
	latest, preview := t.LastActivityTimestampMs/1000, t.Snippet
	for _, m := range s.messages[id] {
		if m.Timestamp >= latest && (m.Body != "" || len(m.Attachments) > 0) {
			latest = m.Timestamp
			preview = m.Body
		}
	}
	unread := 0
	if latest*1000 > t.LastReadWatermarkTimestampMs {
		unread = 1
	}
	return conversationDTO{RemoteID: threadID(id), Title: title, IsGroup: !t.ThreadType.IsOneToOne(), UnreadCount: unread, LastMessageTimestamp: latest, LastMessagePreview: preview, AvatarURL: t.ThreadPictureUrl}
}

// Network callbacks persist outside the session mutex. Serialize commits and keep
// failures pending so a later sync retries instead of silently dropping a message.
func (s *Session) deliverPending() {
	s.deliveryMu.Lock()
	defer s.deliveryMu.Unlock()
	s.sinkMu.RLock()
	sink := s.sink
	s.sinkMu.RUnlock()
	if sink == nil {
		return
	}
	for {
		s.mu.RLock()
		var key deliveryKey
		var version uint64
		var conversation, message []byte
		for candidate, v := range s.pendingDelivery {
			if s.threads[candidate.thread] == nil || s.deferredEncrypted[candidate] {
				continue
			}
			m, ok := s.messages[candidate.thread][candidate.message]
			if !ok {
				continue
			}
			key, version = candidate, v
			conversation, _ = json.Marshal(s.conversationForDeliveryLocked(key.thread))
			message, _ = json.Marshal([]messageDTO{m})
			break
		}
		s.mu.RUnlock()
		if version == 0 {
			return
		}
		if err := sink.StoreMessage(string(conversation), string(message)); err != nil {
			s.diagnostic("live_message_persist_failed", key.thread, key.message, nil)
			return
		}
		s.mu.Lock()
		if s.pendingDelivery[key] == version {
			delete(s.pendingDelivery, key)
		}
		s.mu.Unlock()
		s.diagnostic("live_message_persisted", key.thread, key.message, map[string]any{"pending_version": strconv.FormatUint(version, 10)})
	}
}
