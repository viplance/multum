package whatsmeowbridge

import (
	"context"
	"encoding/json"
	"math"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

func (w *WhatsMeowClient) locationAttachment(id string, latitude, longitude float64, name, address string, thumbnail []byte) (attachmentDTO, bool) {
	if math.IsNaN(latitude) || math.IsNaN(longitude) || math.IsInf(latitude, 0) || math.IsInf(longitude, 0) || latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180 {
		return attachmentDTO{}, false
	}
	feature := struct {
		Type     string `json:"type"`
		Geometry struct {
			Type        string     `json:"type"`
			Coordinates [2]float64 `json:"coordinates"`
		} `json:"geometry"`
		Properties map[string]string `json:"properties"`
	}{Type: "Feature", Properties: map[string]string{"name": strings.TrimSpace(name), "address": strings.TrimSpace(address)}}
	feature.Geometry.Type = "Point"
	feature.Geometry.Coordinates = [2]float64{longitude, latitude}
	payload, err := json.Marshal(feature)
	if err != nil {
		return attachmentDTO{}, false
	}
	return attachmentDTO{Filename: "Location.geojson", MimeType: "application/geo+json", RemotePayload: string(payload), ThumbnailPath: w.saveBytes(id+"-location-thumb.jpg", thumbnail)}, true
}

// RequestMessage restores a previously received message from the primary phone.
// It does not send a chat message to the peer.
func (w *WhatsMeowClient) RequestMessage(chatID, senderID, messageID string) error {
	chat, err := types.ParseJID(chatID)
	if err != nil {
		return err
	}
	sender, err := types.ParseJID(senderID)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	_, err = w.client.SendPeerMessage(ctx, w.messageRestorationRequest(chat, sender, messageID))
	return err
}

// The UI canonicalizes LIDs to phone JIDs; the phone may still index the original
// message under either address. Request both known aliases in a single operation.
func (w *WhatsMeowClient) messageRestorationRequest(chat, sender types.JID, id string) *waE2E.Message {
	request := w.client.BuildUnavailableMessageRequest(chat, sender, id)
	alias := types.EmptyJID
	if chat.Server == types.DefaultUserServer {
		alias = w.pairedLID(chat)
	}
	if chat.Server == types.HiddenUserServer {
		if pn, err := types.ParseJID(w.canonicalRemoteID(chat.String())); err == nil && pn.Server == types.DefaultUserServer {
			alias = pn
		}
	}
	if !alias.IsEmpty() && alias != chat {
		alternate := w.client.BuildUnavailableMessageRequest(alias, sender, id)
		operation := request.ProtocolMessage.PeerDataOperationRequestMessage
		operation.PlaceholderMessageResendRequest = append(operation.PlaceholderMessageResendRequest, alternate.ProtocolMessage.PeerDataOperationRequestMessage.PlaceholderMessageResendRequest...)
	}
	return request
}
