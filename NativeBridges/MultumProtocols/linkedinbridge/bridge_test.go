package linkedinbridge

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
	"go.mau.fi/util/jsontime"
)

func fixture(t *testing.T, raw string) li.Message {
	t.Helper()
	var m li.Message
	if err := json.Unmarshal([]byte(raw), &m); err != nil {
		t.Fatal(err)
	}
	return m
}
func session() *Session {
	return &Session{self: li.NewURN("urn:li:fsd_profile:self"), conversations: map[string]li.Conversation{}, messages: map[string]li.Message{}, media: map[string]string{}}
}
func TestMessageParsing(t *testing.T) {
	s := session()
	m := fixture(t, `{"entityUrn":"urn:li:msg_message:(self,chat,message)","deliveredAt":1700000000123,"body":{"text":"Привет 👩‍💻\nhttps://example.com"},"sender":{"entityUrn":"urn:li:fsd_profile:self","participantType":{"member":{"firstName":{"text":"Анна"},"lastName":{"text":"Шерко"}}}},"renderContent":[{"file":{"name":"report.pdf","mediaType":"application/pdf","byteSize":345,"url":"https://media.licdn.com/report"}},{"vectorImage":{"rootUrl":"https://media.licdn.com/","artifacts":[{"height":40,"fileIdentifyingUrlPathSegment":"small"},{"height":1000,"fileIdentifyingUrlPathSegment":"large"}]}},{"video":{"progressiveStreams":[{"height":720,"size":456,"mediaType":"video/mp4","streamingLocations":[{"url":"https://media.licdn.com/video"}]}]}},{"audio":{"url":"https://media.licdn.com/audio"}},{"externalMedia":{"media":{"url":"https://media.licdn.com/gif"}}},{"repliedMessageContent":{"originalMessage":{"entityUrn":"urn:li:msg_message:original","body":{"text":"Previous"},"sender":{"participantType":{"member":{"firstName":{"text":"Peer"}}}}}}}],"reactionSummaries":[{"count":3,"emoji":"👍","viewerReacted":true,"firstReactedAt":1700000000000}]}`)
	out := s.convert(m, "li:chat")
	if !out.IsOutgoing || out.SenderName != "Анна Шерко" || out.Body != "Привет 👩‍💻\nhttps://example.com" || out.Timestamp != 1700000000.123 {
		t.Fatalf("text/sender/timestamp mapping failed: %+v", out)
	}
	if len(out.Attachments) != 5 || out.Attachments[0].MimeType != "application/pdf" || out.Attachments[2].MimeType != "video/mp4" || out.Attachments[3].MimeType != "audio/mp4" {
		t.Fatal("media types were lost")
	}
	if out.ReplyToMessageID != "urn:li:msg_message:original" || out.ReplyToPreview != "Previous" || out.ReplyToSenderName != "Peer" {
		t.Fatal("reply quote was lost")
	}
	if len(out.Reactions) != 3 || !out.Reactions[0].IsFromMe || out.Reactions[1].IsFromMe {
		t.Fatal("reaction count/ownership changed")
	}
	first := out.Attachments[1].RemotePayload
	m.RenderContent[1].VectorImage.RootURL = "https://media.licdn.com/rotated/"
	again := s.convert(m, "li:chat")
	if again.Attachments[1].RemotePayload != first || !strings.Contains(s.media[first], "rotated") {
		t.Fatal("signed URL refresh changed media identity")
	}
	if strings.Contains(first, "https:") {
		t.Fatal("media URL leaked into opaque reference")
	}
}
func TestSpecialMessagesAreNotDropped(t *testing.T) {
	s := session()
	cases := []struct{ raw, want string }{
		{`{"body":{"text":"old"},"messageBodyRenderFormat":"RECALLED","renderContent":[{"file":{"name":"x","url":"https://media.licdn.com/x"}}]}`, "[Message deleted]"},
		{`{"renderContent":[{"forwardedMessageContent":{"forwardedBody":{"text":"Forwarded text"}}}]}`, "Forwarded text"},
		{`{"renderContent":[{"callMessageContent":{"callStatus":"MISSED"}}]}`, "[Call: MISSED]"},
		{`{"renderContent":[{"unavailableContent":{"unavailableReason":{"text":"Attachment expired"}}}]}`, "Attachment expired"},
		{`{"renderContentFallbackText":"Invitation message"}`, "Invitation message"},
		{`{}`, "[Unsupported LinkedIn message]"},
	}
	for _, c := range cases {
		out := s.convert(fixture(t, c.raw), "li:chat")
		if out.Body != c.want {
			t.Errorf("expected %q got %q", c.want, out.Body)
		}
		if c.want == "[Message deleted]" && len(out.Attachments) != 0 {
			t.Fatal("deleted attachment remained")
		}
	}
	if threadID(li.NewURN("urn:li:msg_conversation:(urn:li:fsd_profile:self,thread)")) != "li:thread" {
		t.Fatal("web conversation identity changed")
	}
	if validURL("file:///etc/passwd") || validURL("https://user:pass@example.com/a") {
		t.Fatal("invalid media location accepted")
	}
	if _, err := NewClient("account", `{"JSESSIONID":"guest"}`); err == nil {
		t.Fatal("guest session accepted")
	}
}

type historyAPI struct {
	*li.Client
	repeats bool
	calls   int
}

func (f *historyAPI) GetMessagesBefore(context.Context, li.URN, time.Time, int) (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
	return f.page(0), nil
}
func (f *historyAPI) GetMessagesWithPrevCursor(_ context.Context, _ li.URN, cursor string, _ int) (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
	f.calls++
	if f.repeats {
		return f.page(0), nil
	}
	return f.page(f.calls), nil
}
func (f *historyAPI) page(index int) *li.CollectionResponse[li.MessageMetadata, li.Message] {
	page := &li.CollectionResponse[li.MessageMetadata, li.Message]{}
	if index < 2 {
		page.Metadata.PrevCursor = fmt.Sprint(index + 1)
	}
	for i := 0; i < 100; i++ {
		n := index*100 + i
		page.Elements = append(page.Elements, li.Message{EntityURN: li.NewURN(fmt.Sprintf("urn:li:msg_message:%d", n)), DeliveredAt: jsontime.UM(time.UnixMilli(1700000000000 + int64(n))), Body: li.AttributedText{Text: fmt.Sprint(n)}})
	}
	if index > 0 {
		page.Elements = append(page.Elements, li.Message{EntityURN: li.NewURN("urn:li:msg_message:0")})
	}
	return page
}
func TestHistoryPaginatesDeduplicatesAndPreservesMillisecondOrdering(t *testing.T) {
	s := session()
	api := &historyAPI{}
	s.client = api
	s.conversations["li:thread"] = li.Conversation{EntityURN: li.NewURN("urn:li:msg_conversation:thread")}
	raw, err := s.SyncMessagesJSON("li:thread")
	if err != nil {
		t.Fatal(err)
	}
	var messages []message
	if err = json.Unmarshal([]byte(raw), &messages); err != nil {
		t.Fatal(err)
	}
	if len(messages) != 300 || api.calls != 2 || messages[0].Body != "0" || messages[299].Body != "299" {
		t.Fatal("history truncated, duplicated or reordered")
	}
	api.repeats = true
	api.calls = 0
	if _, err = s.SyncMessagesJSON("li:thread"); err == nil {
		t.Fatal("repeated page silently truncated history")
	}
}

func TestUnauthorizedSessionCannotValidate(t *testing.T) {
	s := session()
	s.self = li.URN{}
	s.client = &rejectingProfileAPI{}
	if err := s.Validate(); err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatal("unauthorized profile was accepted")
	}
	if !s.self.IsEmpty() {
		t.Fatal("failed validation marked the session authenticated")
	}
}

type rejectingProfileAPI struct{ *li.Client }

func (*rejectingProfileAPI) GetCurrentUserProfile(context.Context) (*li.UserProfile, error) {
	return nil, &li.ResponseError{StatusCode: 401}
}
func TestBrowserSessionMetadataAndCookies(t *testing.T) {
	s, err := NewClient("account", `{"li_at":"session","JSESSIONID":"\"ajax:123\"","_linkedin_user_agent":"Browser used for sign-in"}`)
	if err != nil {
		t.Fatal(err)
	}
	if s.userAgent != "Browser used for sign-in" || s.jar.GetCookie("JSESSIONID") != "ajax:123" {
		t.Fatal("browser identity or CSRF cookie changed")
	}
	if s.jar.GetCookie("_linkedin_user_agent") != "" {
		t.Fatal("browser metadata was sent as a cookie")
	}
}

func TestLatestAndOlderMessagesWithoutInboxScan(t *testing.T) {
	s := session()
	api := &historyAPI{}
	s.client = api
	// No entry in s.conversations: threadURN must synthesize the conversation URN directly.
	rawLatest, err := s.SyncLatestMessagesJSON("li:thread-direct")
	if err != nil {
		t.Fatal(err)
	}
	var latest []message
	if err = json.Unmarshal([]byte(rawLatest), &latest); err != nil {
		t.Fatal(err)
	}
	if len(latest) != 100 || api.calls != 0 {
		t.Fatalf("expected 1 page (100 msgs, 0 prev-cursor calls), got %d msgs and %d calls", len(latest), api.calls)
	}
	rawOlder, err := s.SyncOlderMessagesJSON("li:thread-direct", 0)
	if err != nil {
		t.Fatal(err)
	}
	var older []message
	if err = json.Unmarshal([]byte(rawOlder), &older); err != nil {
		t.Fatal(err)
	}
	if len(older) != 101 || api.calls != 1 {
		t.Fatalf("expected 1 older page (101 msgs, 1 prev-cursor call), got %d msgs and %d calls", len(older), api.calls)
	}
}

func TestThreadURNNormalizesMiniProfileToFsdProfile(t *testing.T) {
	s := &Session{
		self:          li.NewURN("urn:li:fs_miniProfile:ACoAAB_test"),
		conversations: map[string]li.Conversation{},
	}
	urn, _, err := s.threadURN("li:2-abc==")
	if err != nil {
		t.Fatal(err)
	}
	want := "urn:li:msg_conversation:(urn:li:fsd_profile:ACoAAB_test,2-abc==)"
	if urn.String() != want {
		t.Fatalf("got %q, want %q", urn.String(), want)
	}
}
