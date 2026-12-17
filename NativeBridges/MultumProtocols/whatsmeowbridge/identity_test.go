package whatsmeowbridge

import (
	"context"
	"encoding/json"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"testing"
)

type testLIDStore struct {
	store.LIDStore
	lid, pn types.JID
}

func (s testLIDStore) GetPNForLID(_ context.Context, lid types.JID) (types.JID, error) {
	if lid == s.lid {
		return s.pn, nil
	}
	return types.EmptyJID, nil
}
func (s testLIDStore) GetLIDForPN(_ context.Context, pn types.JID) (types.JID, error) {
	if pn == s.pn {
		return s.lid, nil
	}
	return types.EmptyJID, nil
}
func TestCanonicalContactIdentity(t *testing.T) {
	lid := types.NewJID("456", types.HiddenUserServer)
	pn := types.NewJID("123", types.DefaultUserServer)
	w := &WhatsMeowClient{client: whatsmeow.NewClient(&store.Device{LIDs: testLIDStore{lid: lid, pn: pn}}, nil)}
	for raw, want := range map[string]string{
		lid.String(): pn.String(), pn.String(): pn.String(),
		"999@lid": "999@lid", "123@g.us": "123@g.us",
	} {
		if got := w.canonicalRemoteID(raw); got != want {
			t.Errorf("canonical(%q) = %q; want %q", raw, got, want)
		}
	}
	if w.pairedLID(pn) != lid {
		t.Fatal("missing reverse alias")
	}
	other := &WhatsMeowClient{}
	if other.canonicalRemoteID(lid.String()) != lid.String() {
		t.Fatal("unmapped account must retain LID")
	}
}

type identityHandler struct {
	EventHandler
	conversation, messages string
}

func (h *identityHandler) OnConversationJSON(_, raw string) { h.conversation = raw }
func (h *identityHandler) OnMessagesJSON(_, raw string)     { h.messages = raw }

func TestIdentityEmissionUsesSameChatForHistoryAndLiveMessages(t *testing.T) {
	lid := types.NewJID("456", types.HiddenUserServer)
	pn := types.NewJID("123", types.DefaultUserServer)
	handler := &identityHandler{}
	w := &WhatsMeowClient{handler: handler, client: whatsmeow.NewClient(&store.Device{LIDs: testLIDStore{lid: lid, pn: pn}}, nil)}
	w.emitConversation(conversationDTO{RemoteID: lid.String(), Title: "Business", IdentityOnly: true})
	var conversation conversationDTO
	if err := json.Unmarshal([]byte(handler.conversation), &conversation); err != nil {
		t.Fatal(err)
	}
	if conversation.RemoteID != pn.String() || len(conversation.AliasRemoteIDs) != 1 || conversation.AliasRemoteIDs[0] != lid.String() {
		t.Fatalf("incorrect alias update: %+v", conversation)
	}
	w.emitMessages([]messageDTO{{RemoteID: "message", ConversationRemoteID: lid.String()}})
	var messages []messageDTO
	if err := json.Unmarshal([]byte(handler.messages), &messages); err != nil {
		t.Fatal(err)
	}
	if messages[0].ConversationRemoteID != conversation.RemoteID {
		t.Fatal("live/history identity mismatch")
	}
}
