package whatsmeowbridge

import (
	"context"
	"go.mau.fi/whatsmeow/types"
	"time"
)

func (w *WhatsMeowClient) emitGroupMetadata(info *types.GroupInfo) {
	if info == nil {
		return
	}
	count := info.ParticipantCount
	if count <= 0 {
		count = len(info.Participants)
	}
	if count <= 0 {
		return
	}
	w.groupMetadataMu.Lock()
	if w.groupMemberCounts == nil {
		w.groupMemberCounts = map[string]int{}
	}
	w.groupMemberCounts[info.JID.String()] = count
	w.groupMetadataMu.Unlock()
	w.emitConversation(conversationDTO{RemoteID: info.JID.String(), Title: info.Name, IsGroup: true, ParticipantCount: &count})
}

func (w *WhatsMeowClient) refreshJoinedGroupMetadata() {
	if w.client == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	groups, err := w.client.GetJoinedGroups(ctx)
	if err != nil {
		return
	}
	for _, group := range groups {
		w.emitGroupMetadata(group)
	}
}

func (w *WhatsMeowClient) refreshGroupMetadata(jid types.JID) {
	if w.client == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	group, err := w.client.GetGroupInfo(ctx, jid)
	if err == nil {
		w.emitGroupMetadata(group)
	}
}
