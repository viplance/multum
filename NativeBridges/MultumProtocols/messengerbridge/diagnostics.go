package messengerbridge

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"strconv"
)

// DiagnosticLogger receives only structured delivery diagnostics, never protocol
// payloads. The host writes them to the platform journal instead of stdout.
type DiagnosticLogger interface{ Log(eventJSON string) }

func (s *Session) SetDiagnosticLogger(logger DiagnosticLogger) {
	s.diagnosticMu.Lock()
	s.diagnosticLogger = logger
	s.diagnosticMu.Unlock()
	s.diagnostic("diagnostics_enabled", 0, "", nil)
}

func diagnosticReference(value string) string {
	hash := sha256.Sum256([]byte(value))
	return fmt.Sprintf("%x", hash[:6])
}

// All callers supply fixed event names and counts/flags only. Identifiers are
// hashed per account so the journal can correlate events without exposing peers.
func (s *Session) diagnostic(event string, thread int64, messageID string, flags map[string]any) {
	s.diagnosticMu.RLock()
	logger := s.diagnosticLogger
	s.diagnosticMu.RUnlock()
	if logger == nil {
		return
	}
	record := struct {
		Event      string         `json:"event"`
		AccountRef string         `json:"account_ref"`
		ThreadRef  string         `json:"thread_ref,omitempty"`
		MessageRef string         `json:"message_ref,omitempty"`
		Flags      map[string]any `json:"flags,omitempty"`
	}{Event: event, AccountRef: diagnosticReference(s.accountID), Flags: flags}
	if thread != 0 {
		record.ThreadRef = diagnosticReference(s.accountID + "\x00" + strconv.FormatInt(thread, 10))
	}
	if messageID != "" {
		record.MessageRef = diagnosticReference(s.accountID + "\x00" + messageID)
	}
	data, err := json.Marshal(record)
	if err == nil {
		logger.Log(string(data))
	}
}

func (s *Session) diagnosticHistoryUnavailable(thread int64) error {
	s.mu.RLock()
	readable, total := 0, len(s.messages[thread])
	for _, message := range s.messages[thread] {
		if message.Body != "" || len(message.Attachments) > 0 {
			readable++
		}
	}
	s.mu.RUnlock()
	s.diagnostic("history_keys_missing", thread, "", map[string]any{"cached_messages": total, "readable_messages": readable})
	if readable > 0 {
		return nil
	}
	s.diagnostic("message_content_unavailable", thread, "", nil)
	return fmt.Errorf("Messenger has updated the chat, but the message content is unavailable on this device. Reopen the chat to retry. Restoring older history is optional")
}
