package linkedinbridge

import (
	"context"
	"errors"
	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
	"testing"
)

type editAPI struct {
	clientAPI
	calls int
	urn   li.URN
	body  li.SendMessageBody
	err   error
}

func (f *editAPI) EditMessage(_ context.Context, urn li.URN, body li.SendMessageBody) error {
	f.calls++
	f.urn = urn
	f.body = body
	return f.err
}

func TestEditUpdatesExistingMessageAndPreservesIdentity(t *testing.T) {
	s := session()
	api := &editAPI{}
	s.client = api
	original := fixture(t, `{"entityUrn":"urn:li:msg_message:(self,chat,message)","body":{"text":"Original"},"sender":{"entityUrn":"urn:li:fsd_profile:self"},"deliveredAt":1700000000123}`)
	id := original.EntityURN.String()
	s.messages[id] = original
	if err := s.EditText(id, "Updated text\nSecond line 👩‍💻"); err != nil {
		t.Fatal(err)
	}
	if api.calls != 1 || api.urn.String() != id || api.body.Text != "Updated text\nSecond line 👩‍💻" {
		t.Fatal("wrong edit request")
	}
	updated := s.messages[id]
	if len(s.messages) != 1 || updated.EntityURN != original.EntityURN || updated.DeliveredAt != original.DeliveredAt {
		t.Fatal("edit replaced message identity or timestamp")
	}
	if updated.Body.Text != api.body.Text || !s.convert(updated, "li:chat").IsEdited {
		t.Fatal("edited state was not preserved during sync")
	}
}

func TestRejectedEditDoesNotChangeCachedText(t *testing.T) {
	s := session()
	api := &editAPI{err: errors.New("editing time limit exceeded")}
	s.client = api
	original := fixture(t, `{"entityUrn":"urn:li:msg_message:message","body":{"text":"Original"},"sender":{"entityUrn":"urn:li:fsd_profile:self"}}`)
	id := original.EntityURN.String()
	s.messages[id] = original
	if s.EditText(id, "Updated") == nil {
		t.Fatal("server rejection was swallowed")
	}
	if s.messages[id].Body.Text != "Original" {
		t.Fatal("failed edit overwrote original text")
	}
}

func TestEditRejectsOtherSendersAndEmptyText(t *testing.T) {
	s := session()
	api := &editAPI{}
	s.client = api
	original := fixture(t, `{"entityUrn":"urn:li:msg_message:message","body":{"text":"Original"},"sender":{"entityUrn":"urn:li:fsd_profile:peer"}}`)
	id := original.EntityURN.String()
	s.messages[id] = original
	if s.EditText(id, "Updated") == nil {
		t.Fatal("peer message was editable")
	}
	if s.EditText(id, " \n ") == nil {
		t.Fatal("blank edit was accepted")
	}
	if s.EditText("local-pending", "Updated") == nil {
		t.Fatal("temporary ID was accepted")
	}
	if api.calls != 0 {
		t.Fatal("invalid edit reached the API")
	}
}
