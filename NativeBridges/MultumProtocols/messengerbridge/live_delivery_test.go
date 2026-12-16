package messengerbridge

import (
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

type committedMessage struct {
	conversation conversationDTO
	messages     []messageDTO
}
type recordingMessageSink struct {
	mu      sync.Mutex
	fail    bool
	commits []committedMessage
}

func (r *recordingMessageSink) StoreMessage(conversationJSON, messageJSON string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.fail {
		return errors.New("temporary local store failure")
	}
	var value committedMessage
	if err := json.Unmarshal([]byte(conversationJSON), &value.conversation); err != nil {
		return err
	}
	if err := json.Unmarshal([]byte(messageJSON), &value.messages); err != nil {
		return err
	}
	r.commits = append(r.commits, value)
	return nil
}
func newLiveMessage(id, body string) *events.FBMessage {
	msg := &waConsumerApplication.ConsumerApplication{Payload: &waConsumerApplication.ConsumerApplication_Payload{Payload: &waConsumerApplication.ConsumerApplication_Payload_Content{Content: &waConsumerApplication.ConsumerApplication_Content{Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &waCommon.MessageText{Text: proto.String(body)}}}}}}
	return &events.FBMessage{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: types.NewJID("456", types.MessengerServer), Sender: types.NewJID("456", types.MessengerServer)}, ID: id, Timestamp: time.Unix(1700000000, 0)}, Message: msg}
}
func mapLiveThread(s *Session) {
	s.ingest(&table.LSTable{LSVerifyContactRowExists: []*table.LSVerifyContactRowExists{{ContactId: 456, Name: "Peer"}}, LSVerifyHybridThreadExists: []*table.LSVerifyHybridThreadExists{{ThreadKey: 999, ThreadJID: 456, ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE}}})
}
func TestNewMessageIsCommittedWithoutChatSelectionOrHistoryKeys(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	sink := &recordingMessageSink{}
	s.SetMessageSink(sink)
	mapLiveThread(s)
	s.ingestFB(newLiveMessage("live-id", "New content"))
	if len(sink.commits) != 1 {
		t.Fatalf("live message was not committed before the receive callback completed: %d", len(sink.commits))
	}
	commit := sink.commits[0]
	if commit.conversation.RemoteID != "fb:999" || commit.messages[0].Body != "New content" || commit.messages[0].ConversationRemoteID != "fb:999" {
		t.Fatalf("wrong persisted message: %+v", commit)
	}
	if s.history != nil {
		t.Fatal("live delivery unexpectedly required archive keys")
	}
	if len(s.pendingDelivery) != 0 {
		t.Fatal("successful commit was not acknowledged")
	}
}
func TestMessageBeforeMappingIsMovedAndDeliveredOnce(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	sink := &recordingMessageSink{}
	s.SetMessageSink(sink)
	s.ingestFB(newLiveMessage("early-id", "Arrived before mapping"))
	if len(sink.commits) != 0 {
		t.Fatal("unmapped message was saved under an unverified thread ID")
	}
	mapLiveThread(s)
	mapLiveThread(s)
	if len(sink.commits) != 1 || s.messages[999]["early-id"].Body != "Arrived before mapping" || len(s.messages[456]) != 0 {
		t.Fatal("late mapping lost or duplicated a live message")
	}
}
func TestEmptyMetadataCannotEraseDecryptedContent(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	sink := &recordingMessageSink{}
	s.SetMessageSink(sink)
	mapLiveThread(s)
	s.ingestFB(newLiveMessage("stable-id", "Readable content"))
	s.ingest(&table.LSTable{LSInsertMessage: []*table.LSInsertMessage{{MessageId: "stable-id", ThreadKey: 999, SenderId: 456, TimestampMs: 1700000000000}}})
	if s.messages[999]["stable-id"].Body != "Readable content" {
		t.Fatal("metadata erased a decrypted message")
	}
	for _, commit := range sink.commits {
		if commit.messages[0].Body != "Readable content" {
			t.Fatal("metadata erased persisted content")
		}
	}
}
func TestLocalCommitFailureIsRetried(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	sink := &recordingMessageSink{fail: true}
	s.SetMessageSink(sink)
	mapLiveThread(s)
	s.ingestFB(newLiveMessage("retry-id", "Keep pending"))
	if len(s.pendingDelivery) != 1 || len(sink.commits) != 0 {
		t.Fatal("failed commit lost its pending message")
	}
	sink.fail = false
	s.deliverPending()
	if len(sink.commits) != 1 || len(s.pendingDelivery) != 0 {
		t.Fatal("retry did not commit the pending message")
	}
}
func TestConcurrentLiveDeliveryAndLateSink(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	mapLiveThread(s)
	var workers sync.WaitGroup
	for i := 0; i < 20; i++ {
		workers.Go(func() { s.ingestFB(newLiveMessage(fmt.Sprint(i), "Concurrent message")) })
	}
	workers.Wait()
	sink := &recordingMessageSink{}
	s.SetMessageSink(sink)
	if len(sink.commits) != 20 || len(s.pendingDelivery) != 0 {
		t.Fatalf("late sink lost messages: commits=%d pending=%d", len(sink.commits), len(s.pendingDelivery))
	}
}

func TestEncryptedMessageDoesNotLeakIntoLegacyThreadBeforeMapping(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	sink := &recordingMessageSink{}
	s.SetMessageSink(sink)
	s.ingest(&table.LSTable{LSVerifyThreadExists: []*table.LSVerifyThreadExists{{ThreadKey: 456}}})
	s.ingestFB(newLiveMessage("encrypted-id", "Encrypted content"))
	if len(sink.commits) != 0 {
		t.Fatal("encrypted message was persisted in a legacy chat before mapping")
	}
	mapLiveThread(s)
	if len(sink.commits) != 1 || sink.commits[0].conversation.RemoteID != "fb:999" {
		t.Fatal("encrypted message was not committed to its canonical chat")
	}
}
