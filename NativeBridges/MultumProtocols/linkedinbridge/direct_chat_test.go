package linkedinbridge

import (
	"context"
	"testing"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
)

type directChatAPI struct {
	*li.Client
	created       int
	lookups       int
	body          string
	conversations []li.Conversation
}

func (f *directChatAPI) GetConversationsByRecipient(_ context.Context, peer li.URN) ([]li.Conversation, error) {
	f.lookups++
	return f.conversations, nil
}

func (f *directChatAPI) NewChat(_ context.Context, title string, peers []li.URN, body li.SendMessageBody, _ []li.SendRenderContent, _ string) (*li.MessageSentResponse, error) {
	f.created++
	f.body = body.Text
	return &li.MessageSentResponse{Data: li.Message{
		EntityURN:       li.NewURN("urn:li:msg_message:sent"),
		ConversationURN: li.NewURN("urn:li:msg_conversation:created"),
	}}, nil
}

func TestOpenDirectConversationDefersCreationUntilFirstUserMessage(t *testing.T) {
	s := session()
	api := &directChatAPI{}
	s.client = api
	id, err := s.OpenDirectConversation("urn:li:fsd_profile:peer")
	if err != nil || id != "li-dm:urn:li:fsd_profile:peer" || api.created != 0 {
		t.Fatalf("opening must not send: %q %v", id, err)
	}
	if history, err := s.SyncLatestMessagesJSON(id); err != nil || history != "[]" {
		t.Fatalf("new DM must open with empty history: %s %v", history, err)
	}
	if err := s.MarkRead(id); err != nil || api.created != 0 {
		t.Fatal("reading an unsent draft must not create a remote thread", err)
	}
	messageID, err := s.SendText(id, "User's first message", "")
	if err != nil || messageID != "urn:li:msg_message:sent" || api.created != 1 || api.body != "User's first message" {
		t.Fatalf("first send failed or sent a placeholder: %q %v", messageID, err)
	}
	canonical, err := s.OpenDirectConversation("urn:li:fsd_profile:peer")
	if err != nil || canonical != "li:created" || api.created != 1 {
		t.Fatal("confirmed draft did not promote to the canonical thread", canonical, err)
	}
}

func TestOpenDirectConversationReusesExistingRemoteDM(t *testing.T) {
	s := session()
	api := &directChatAPI{conversations: []li.Conversation{
		{EntityURN: li.NewURN("urn:li:msg_conversation:group"), GroupChat: true},
		{EntityURN: li.NewURN("urn:li:msg_conversation:personal")},
	}}
	s.client = api
	id, err := s.OpenDirectConversation("urn:li:fsd_profile:peer")
	if err != nil || id != "li:personal" || api.created != 0 {
		t.Fatalf("existing personal chat was not reused: %q %v", id, err)
	}
}
