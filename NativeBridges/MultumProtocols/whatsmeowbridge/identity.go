package whatsmeowbridge

import (
	"context"
	"go.mau.fi/whatsmeow/types"
	"time"
)

// Prefer phone-number identities for DMs. A LID is never itself a phone number.
func (w *WhatsMeowClient) canonicalRemoteID(raw string) string {
	jid, err := types.ParseJID(raw)
	if err != nil {
		return raw
	}
	jid = jid.ToNonAD()
	if jid.Server != types.HiddenUserServer || w.client == nil || w.client.Store == nil || w.client.Store.LIDs == nil {
		return jid.String()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	pn, err := w.client.Store.LIDs.GetPNForLID(ctx, jid)
	if err == nil && pn.Server == types.DefaultUserServer && !pn.IsEmpty() {
		return pn.ToNonAD().String()
	}
	return jid.String()
}

func (w *WhatsMeowClient) pairedLID(pn types.JID) types.JID {
	if w.client == nil || w.client.Store == nil || w.client.Store.LIDs == nil {
		return types.EmptyJID
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	lid, err := w.client.Store.LIDs.GetLIDForPN(ctx, pn)
	if err != nil || lid.Server != types.HiddenUserServer {
		return types.EmptyJID
	}
	return lid.ToNonAD()
}

// Reconcile already persisted split chats after reconnect, without creating chats for contacts.
func (w *WhatsMeowClient) emitContactIdentities() {
	if w.client == nil || w.client.Store == nil || w.client.Store.Contacts == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	contacts, err := w.client.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return
	}
	for jid := range contacts {
		if jid.Server != types.DefaultUserServer {
			continue
		}
		if lid := w.pairedLID(jid.ToNonAD()); !lid.IsEmpty() {
			w.emitConversation(conversationDTO{RemoteID: jid.ToNonAD().String(), Title: w.resolveChatTitle(jid, "", ""), IdentityOnly: true})
		}
	}
}
