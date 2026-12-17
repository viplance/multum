package whatsmeowbridge

import (
	"encoding/json"
	"go.mau.fi/whatsmeow/types"
	"testing"
)

func TestGroupMetadataPrefersAuthoritativeCount(t *testing.T) {
	handler := &identityHandler{}
	w := &WhatsMeowClient{handler: handler}
	info := &types.GroupInfo{JID: types.NewJID("group", types.GroupServer), GroupName: types.GroupName{Name: "Team"}, ParticipantCount: 7, Participants: make([]types.GroupParticipant, 2)}
	w.emitGroupMetadata(info)
	var result conversationDTO
	if err := json.Unmarshal([]byte(handler.conversation), &result); err != nil {
		t.Fatal(err)
	}
	if !result.IsGroup || result.ParticipantCount == nil || *result.ParticipantCount != 7 {
		t.Fatalf("wrong metadata: %+v", result)
	}
	info.ParticipantCount = 5
	w.emitGroupMetadata(info)
	if w.groupMemberCounts[info.JID.String()] != 5 {
		t.Fatal("membership decrease was lost")
	}
}
