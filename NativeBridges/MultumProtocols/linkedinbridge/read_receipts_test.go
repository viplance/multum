package linkedinbridge

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
	"go.mau.fi/util/jsontime"
)

func outgoingReceiptMessage(id string, seconds int64) li.Message {
	return li.Message{EntityURN: li.NewURN("urn:li:msg_message:" + id), Sender: li.MessagingParticipant{EntityURN: li.NewURN("urn:li:fsd_profile:self")}, DeliveredAt: jsontime.UM(time.Unix(seconds, 0)), Body: li.AttributedText{Text: "Sent"}}
}
func seenBy(id string, message li.Message) li.SeenReceipt {
	return li.SeenReceipt{SeenByParticipant: li.MessagingParticipant{EntityURN: li.NewURN("urn:li:messagingParticipant:" + id)}, Message: message, SeenAt: jsontime.UM(time.Unix(1800000000, 0))}
}
func TestPeerReceiptMarksOnlyAcknowledgedMessageAndEarlierOnes(t *testing.T) {
	s := session()
	early, target, later := outgoingReceiptMessage("early", 1700000000), outgoingReceiptMessage("target", 1700000010), outgoingReceiptMessage("later", 1700000020)
	_, _ = s.encodeMessagesLocked("li:thread", []li.Message{early, target, later})
	s.applySeenReceiptLocked("li:thread", seenBy("peer", target))
	if s.convert(early, "li:thread").DeliveryStatus != "read" || s.convert(target, "li:thread").DeliveryStatus != "read" || s.convert(later, "li:thread").DeliveryStatus != "sent" {
		t.Fatal("receipt used seenAt rather than the last acknowledged message")
	}
	if s.convert(early, "li:other").DeliveryStatus != "sent" {
		t.Fatal("receipt leaked to another thread")
	}
}
func TestOwnReceiptAndOwnConversationReadStateDoNotAcknowledgeOutgoingMessages(t *testing.T) {
	s := session()
	target := outgoingReceiptMessage("target", 1700000000)
	s.conversations["li:thread"] = li.Conversation{Read: true, LastReadAt: jsontime.UM(time.Unix(1800000000, 0))}
	s.applySeenReceiptLocked("li:thread", seenBy("self", target))
	if s.convert(target, "li:thread").DeliveryStatus != "sent" {
		t.Fatal("own inbox state incorrectly marked message as read")
	}
}
func TestReceiptBeforeMessageIsResolvedWhenItsTimestampArrives(t *testing.T) {
	s := session()
	message := outgoingReceiptMessage("target", 1700000010)
	receipt := seenBy("peer", li.Message{EntityURN: message.EntityURN})
	s.handleReceiptEvent(context.Background(), &li.DecoratedEvent{Payload: li.DecoratedEventPayload{Data: li.DecoratedEventData{DecoratedSeenReceipt: &li.DecoratedSeenReceipt{Result: receipt}}}})
	raw, err := s.encodeMessagesLocked("li:thread", []li.Message{outgoingReceiptMessage("early", 1700000000), message})
	if err != nil {
		t.Fatal(err)
	}
	var result []struct {
		DeliveryStatus string `json:"deliveryStatus"`
	}
	if json.Unmarshal([]byte(raw), &result) != nil || len(result) != 2 || result[0].DeliveryStatus != "read" || result[1].DeliveryStatus != "read" {
		t.Fatal("pending realtime receipt was lost")
	}
}
func TestSeenReceiptSnapshotParsing(t *testing.T) {
	raw := []byte(`{"data":{"messengerSeenReceiptsByConversation":{"elements":[{"seenAt":1700001000000,"message":{"entityUrn":"urn:li:msg_message:target","deliveredAt":1700000000000},"seenByParticipant":{"entityUrn":"urn:li:messagingParticipant:peer"}}]}}}`)
	receipts, err := parseSeenReceipts(raw)
	if err != nil || len(receipts) != 1 || receipts[0].SeenByParticipant.EntityURN.ID() != "peer" {
		t.Fatalf("snapshot receipts not parsed: %v", err)
	}
}

func TestStoppedSessionCannotRestartReceiptStream(t *testing.T) {
	s := session()
	s.Stop()
	if _, _, err := s.ensureStarted(context.Background()); err == nil {
		t.Fatal("closed account session was reused")
	}
	s.Stop()
}
