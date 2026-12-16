package messengerbridge

import (
	"context"
	"strings"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestUnreadMetadataDoesNotCountAsDeliveredContent(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	thread := &table.LSDeleteThenInsertThread{ThreadKey: 999, ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, LastActivityTimestampMs: 1700000000123, LastReadWatermarkTimestampMs: 1699999900000}
	s.threads[999] = thread
	if !s.needsCatchup(thread) {
		t.Fatal("unread metadata treated as readable content")
	}
	if err := s.catchup(context.Background(), thread); err == nil || !strings.Contains(err.Error(), "MESSENGER_KEYS_REQUIRED") {
		t.Fatal("missing keys must not produce a successful empty result")
	}
	s.messages[999] = map[string]messageDTO{"old": {RemoteID: "old", Body: "previous", Timestamp: 1699999950}}
	if !s.needsCatchup(thread) {
		t.Fatal("older cached message hid missed unread message")
	}
	s.messages[999]["latest"] = messageDTO{RemoteID: "latest", Body: "latest", Timestamp: 1700000000}
	if s.needsCatchup(thread) {
		t.Fatal("received latest message should not require archive keys")
	}
	if err := s.catchup(context.Background(), thread); err != nil {
		t.Fatal("live delivery should work without archive keys")
	}
}

func TestReadChatDoesNotImportOldHistory(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	thread := &table.LSDeleteThenInsertThread{ThreadKey: 999, LastActivityTimestampMs: 1700000000000, LastReadWatermarkTimestampMs: 1700000000000}
	if s.needsCatchup(thread) {
		t.Fatal("read chat should not request old history")
	}
}
