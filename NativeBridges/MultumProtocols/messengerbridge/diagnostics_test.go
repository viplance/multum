package messengerbridge

import (
	"encoding/json"
	"strings"
	"sync"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

type diagnosticJournal struct {
	mu      sync.Mutex
	records []string
}

func (d *diagnosticJournal) Log(record string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.records = append(d.records, record)
}
func (d *diagnosticJournal) snapshot() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return strings.Join(d.records, "\n")
}

func TestUnavailableMessageBannerDoesNotRequireArchiveRecovery(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	journal := &diagnosticJournal{}
	s.SetDiagnosticLogger(journal)
	err := s.diagnosticHistoryUnavailable(999)
	if err == nil || !strings.Contains(err.Error(), "message content is unavailable on this device") || !strings.Contains(err.Error(), "Restoring older history is optional") {
		t.Fatalf("unclear delivery banner: %v", err)
	}
	if strings.Contains(err.Error(), "Open Settings") || strings.Contains(err.Error(), "Encrypted history is unavailable") {
		t.Fatal("new-message banner still requires restoring history")
	}
	s.messages[999] = map[string]messageDTO{"new": {RemoteID: "new", Body: "new content"}}
	if err := s.diagnosticHistoryUnavailable(999); err != nil {
		t.Fatalf("new messages were blocked by unavailable history: %v", err)
	}
	if !strings.Contains(journal.snapshot(), `"readable_messages":1`) {
		t.Fatal("missing message availability diagnosis")
	}
}

func TestDeliveryDiagnosticsContainNoMessageOrAccountSecrets(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	journal := &diagnosticJournal{}
	s.SetDiagnosticLogger(journal)
	s.mu.Lock()
	s.put(messageDTO{RemoteID: "private-message-id", ConversationRemoteID: "fb:9876543210987654", Body: "private-message-body", SenderName: "private-contact-name"})
	s.put(messageDTO{RemoteID: "private-message-id", ConversationRemoteID: "fb:9876543210987654"})
	s.mu.Unlock()
	s.ingest(&table.LSTable{LSVerifyHybridThreadExists: []*table.LSVerifyHybridThreadExists{{ThreadKey: 999, ThreadJID: 9876543210987654, ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE}}})
	_ = s.diagnosticHistoryUnavailable(999)
	_ = s.diagnosticHistoryUnavailable(888)
	raw := journal.snapshot()
	for _, forbidden := range []string{"account-a", "private-message-id", "private-message-body", "private-contact-name", "9876543210987654", "c_user", "xs", "deviceDB", "MailboxRootKey"} {
		if strings.Contains(raw, forbidden) {
			t.Fatalf("diagnostic exposed %s", forbidden)
		}
	}
	for _, required := range []string{"empty_update_preserved_readable_message", "thread_mapping_received", "messages_under_transport_id", "message_content_unavailable"} {
		if !strings.Contains(raw, required) {
			t.Fatalf("missing diagnostic %s", required)
		}
	}
	for _, record := range strings.Split(raw, "\n") {
		var decoded map[string]any
		if json.Unmarshal([]byte(record), &decoded) != nil || decoded["account_ref"] == "" {
			t.Fatal("invalid structured event")
		}
	}
}

func TestConcurrentDiagnosticWrites(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	journal := &diagnosticJournal{}
	s.SetDiagnosticLogger(journal)
	var workers sync.WaitGroup
	for i := 0; i < 10; i++ {
		workers.Go(func() { s.diagnostic("delivery_test", 999, "message-id", nil) })
	}
	workers.Wait()
	if strings.Count(journal.snapshot(), `"event":"delivery_test"`) != 10 {
		t.Fatal("concurrent diagnostic events were lost")
	}
}
