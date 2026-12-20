package whatsmeowbridge

import (
	"encoding/json"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
	"math"
	"testing"
	"time"
)

func TestLocationMessagePreservesCoordinatesAndReply(t *testing.T) {
	w := &WhatsMeowClient{}
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: types.NewJID("123", types.DefaultUserServer), Sender: types.NewJID("123", types.DefaultUserServer)}, ID: "location", Timestamp: time.Now(), PushName: "Peer"}, Message: &waE2E.Message{LocationMessage: &waE2E.LocationMessage{DegreesLatitude: proto.Float64(36.6), DegreesLongitude: proto.Float64(29.1), Name: proto.String("A & B"), Address: proto.String("Address"), ContextInfo: &waE2E.ContextInfo{StanzaID: proto.String("parent")}}}}
	result, ok := w.convertEventMessage(evt, false)
	if !ok || len(result.Attachments) != 1 || result.ReplyToMessageID != "parent" {
		t.Fatalf("missing location or reply: %#v", result)
	}
	var point struct {
		Geometry struct {
			Coordinates []float64 `json:"coordinates"`
		} `json:"geometry"`
	}
	if err := json.Unmarshal([]byte(result.Attachments[0].RemotePayload), &point); err != nil {
		t.Fatal(err)
	}
	if point.Geometry.Coordinates[0] != 29.1 || point.Geometry.Coordinates[1] != 36.6 {
		t.Fatal("GeoJSON coordinate order incorrect")
	}
	evt.Message.LocationMessage.DegreesLatitude = nil
	result, _ = w.convertEventMessage(evt, false)
	if len(result.Attachments) != 0 {
		t.Fatal("missing coordinates became a map at zero")
	}
}

func TestLocationCoordinateValidation(t *testing.T) {
	w := &WhatsMeowClient{}
	for _, lat := range []float64{91, math.NaN(), math.Inf(1)} {
		if _, ok := w.locationAttachment("id", lat, 0, "", "", nil); ok {
			t.Fatal("invalid coordinate accepted")
		}
	}
	if _, ok := w.locationAttachment("id", 0, 0, "", "", nil); !ok {
		t.Fatal("valid zero coordinate rejected")
	}
}

func TestRestorationRequestsBothKnownChatAliases(t *testing.T) {
	pn := types.NewJID("123", types.DefaultUserServer)
	lid := types.NewJID("456", types.HiddenUserServer)
	w := &WhatsMeowClient{client: whatsmeow.NewClient(&store.Device{LIDs: testLIDStore{lid: lid, pn: pn}}, nil)}
	for _, chat := range []types.JID{pn, lid} {
		request := w.messageRestorationRequest(chat, lid, "message")
		items := request.GetProtocolMessage().GetPeerDataOperationRequestMessage().GetPlaceholderMessageResendRequest()
		if len(items) != 2 || items[0].GetMessageKey().GetRemoteJID() == items[1].GetMessageKey().GetRemoteJID() {
			t.Fatal("missing original chat alias")
		}
		for _, item := range items {
			if item.GetMessageKey().GetID() != "message" || item.GetMessageKey().GetFromMe() {
				t.Fatal("changed message identity")
			}
		}
	}
}
