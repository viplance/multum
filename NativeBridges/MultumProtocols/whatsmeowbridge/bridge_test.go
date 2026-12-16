package whatsmeowbridge

import (
	"testing"

	"go.mau.fi/whatsmeow/types"
)

func TestResolveChatTitlePrefersPrimaryThenFallbackThenPhone(t *testing.T) {
	w := &WhatsMeowClient{}
	peer := types.NewJID("15551234567", types.DefaultUserServer)

	if got := w.resolveChatTitle(peer, "Saved Group", "Fallback"); got != "Saved Group" {
		t.Fatalf("expected primary title, got %q", got)
	}
	if got := w.resolveChatTitle(peer, "", "Peer PushName"); got != "Peer PushName" {
		t.Fatalf("expected fallback title when contacts store unavailable, got %q", got)
	}
	if got := w.resolveChatTitle(peer, "", ""); got != "+15551234567" {
		t.Fatalf("expected formatted phone fallback, got %q", got)
	}
}
