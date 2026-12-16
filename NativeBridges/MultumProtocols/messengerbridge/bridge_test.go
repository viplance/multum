package messengerbridge

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

type memoryState struct{ data string }

func (m *memoryState) Save(data string) error { m.data = data; return nil }
func newTestSession(t *testing.T, state string, store *memoryState) *Session {
	t.Helper()
	s, err := NewClient("account-a", `{"c_user":"123","xs":"test","datr":"test"}`, state, store)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Stop() })
	return s
}
func TestDeviceStateRoundTripAndIsolation(t *testing.T) {
	store := &memoryState{}
	s := newTestSession(t, "", store)
	_, err := s.db.Exec("CREATE TABLE secret_test (key BLOB); INSERT INTO secret_test VALUES (X'01020304')")
	if err != nil {
		t.Fatal(err)
	}
	s.history = &securehistory.Device{ID: "device", BackupID: "backup", MailboxRootKey: []byte{1, 2, 3}, Epochs: map[string]securehistory.Epoch{"epoch": {ID: "epoch", RootKey: []byte{4, 5, 6}}}}
	if err = s.persist(); err != nil {
		t.Fatal(err)
	}
	restored := newTestSession(t, store.data, &memoryState{})
	var key []byte
	if err = restored.db.QueryRow("SELECT key FROM secret_test").Scan(&key); err != nil {
		t.Fatal(err)
	}
	if len(key) != 4 || key[3] != 4 || restored.history.ID != "device" {
		t.Fatal("Keychain state did not round-trip")
	}
	if err = restored.requireHistory(); err != nil {
		t.Fatalf("saved history device was not available: %v", err)
	}
	if _, err = NewClient("account-b", `{"c_user":"123","xs":"test","datr":"test"}`, store.data, &memoryState{}); err == nil {
		t.Fatal("cross-account state accepted")
	}
	if _, err = NewClient("account-a", `{"c_user":"456","xs":"test","datr":"test"}`, store.data, &memoryState{}); err == nil {
		t.Fatal("state from another Meta identity accepted")
	}
}
func TestHybridThreadAndNativeMessages(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	s.ingest(&table.LSTable{LSVerifyContactRowExists: []*table.LSVerifyContactRowExists{{ContactId: 456, Name: "Peer"}}, LSVerifyHybridThreadExists: []*table.LSVerifyHybridThreadExists{{ThreadKey: 999, ThreadJID: 456, ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, LastActivityTimestampMS: 1700000000000}}})
	if s.jidForThread(999, table.ENCRYPTED_OVER_WA_ONE_TO_ONE).User != "456" {
		t.Fatal("hybrid thread was not mapped to encrypted transport")
	}
	msg := &waConsumerApplication.ConsumerApplication{Payload: &waConsumerApplication.ConsumerApplication_Payload{Payload: &waConsumerApplication.ConsumerApplication_Payload_Content{Content: &waConsumerApplication.ConsumerApplication_Content{Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &waCommon.MessageText{Text: proto.String("Native decrypted text")}}}}}}
	s.ingestFB(&events.FBMessage{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: types.NewJID("456", types.MessengerServer), Sender: types.NewJID("456", types.MessengerServer)}, ID: "stable-id", Timestamp: time.Unix(1700000000, 0)}, Message: msg})
	m := s.messages[999]["stable-id"]
	if m.ConversationRemoteID != "fb:999" || m.Body != "Native decrypted text" || m.SenderName != "Peer" || m.IsOutgoing {
		t.Fatalf("incorrect decrypted message mapping: %+v", m)
	}
}
func TestMissingHistoryAndMalformedInputs(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	if err := s.requireHistory(); err == nil || !strings.Contains(err.Error(), "Facebook recovery") {
		t.Fatal("missing encrypted history was not explained")
	}
	if _, err := parseThread("fb:not-a-number"); err == nil {
		t.Fatal("invalid thread accepted")
	}
	if _, err := NewClient("account-a", "{}", "", &memoryState{}); err == nil {
		t.Fatal("anonymous session accepted")
	}
	if _, err := NewClient("account-a", `{"c_user":"123","xs":"x","datr":"x"}`, "broken", &memoryState{}); err == nil {
		t.Fatal("invalid secret state silently discarded")
	}
}
func TestNativeTableDropsDeletedMessagesAndKeepsMedia(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	s.ingest(&table.LSTable{LSInsertMessage: []*table.LSInsertMessage{{MessageId: "ok", ThreadKey: 99, SenderId: 123, Text: "Hello", TimestampMs: 1700000000000}, {MessageId: "deleted", ThreadKey: 99, IsUnsent: true, Text: "Deleted"}, {MessageId: "media", ThreadKey: 99, SenderId: 456, TimestampMs: 1700000001000}}, LSInsertBlobAttachment: []*table.LSInsertBlobAttachment{{MessageId: "media", ThreadKey: 99, Filename: "photo.png", PlayableUrlMimeType: "image/png", PlayableUrl: "https://example.fbcdn.net/photo", Filesize: 512}}})
	if _, ok := s.messages[99]["deleted"]; ok {
		t.Fatal("deleted message imported")
	}
	if !s.messages[99]["ok"].IsOutgoing {
		t.Fatal("outgoing message lost its direction")
	}
	media := s.messages[99]["media"]
	if len(media.Attachments) != 1 || media.Attachments[0].MimeType != "image/png" {
		t.Fatal("native photo attachment was lost")
	}
	encoded, _ := json.Marshal(media)
	if strings.Contains(string(encoded), "mediaKey") {
		t.Fatal("media keys leaked into the message payload")
	}
}

func TestWebHistoryDeviceValidation(t *testing.T) {
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	device := &securehistory.Device{ID: "device", BackupID: "backup", StoragePrivateKey: key.Bytes(), StoragePublicKey: key.PublicKey().Bytes(), MailboxRootKey: make([]byte, 32), OCMFClientState: make([]byte, 32), Epochs: map[string]securehistory.Epoch{"1": {ID: "1", AnonID: []byte("123"), RootKey: make([]byte, 32)}}}
	if err = validateWebHistoryDevice(device); err != nil {
		t.Fatal(err)
	}
	bad := *device
	bad.StoragePublicKey = make([]byte, 32)
	if validateWebHistoryDevice(&bad) == nil {
		t.Fatal("mismatched storage key pair was accepted")
	}
	bad = *device
	bad.Epochs = nil
	if validateWebHistoryDevice(&bad) == nil {
		t.Fatal("missing epoch keys were accepted")
	}
	s := newTestSession(t, "", &memoryState{})
	data, _ := json.Marshal(device)
	if _, err = s.ImportWebHistoryDevice("456", string(data), "fb:999"); err == nil {
		t.Fatal("cross-account web recovery accepted")
	}
	if s.history != nil {
		t.Fatal("unverified web keys replaced native history keys")
	}
	if _, err = s.ImportWebHistoryDevice("123", `{"id":"device"}`, "fb:999"); err == nil {
		t.Fatal("incomplete web keys accepted")
	}
}

func TestSnapshotPersistsRotatedCookies(t *testing.T) {
	store := &memoryState{}
	s := newTestSession(t, "", store)
	s.client.GetCookies().Set("xs", "rotated-xs")
	if err := s.persist(); err != nil {
		t.Fatal(err)
	}
	var state savedState
	if err := json.Unmarshal([]byte(store.data), &state); err != nil {
		t.Fatal(err)
	}
	if state.Cookies["xs"] != "rotated-xs" || state.Cookies["c_user"] != "123" || len(state.DeviceDB) == 0 {
		t.Fatal("rotated cookies or device keys missing from snapshot")
	}
}
