package linkedinbridge

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"time"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
)

// Query IDs are versioned by LinkedIn, just like the message queries in linkedingo.
// A rejected snapshot query is non-fatal; realtime receipts remain authoritative.
const seenReceiptsQueryID = "messengerSeenReceipts.dc29d9bcecad524b9dd264acbbde3b5c"

type readState struct {
	ReadThrough int64    `json:"readThrough"`
	MessageIDs  []string `json:"messageIDs"`
}

func (s *Session) handleReceiptEvent(_ context.Context, event *li.DecoratedEvent) {
	if event == nil || event.Payload.Data.DecoratedSeenReceipt == nil {
		return
	}
	receipt := event.Payload.Data.DecoratedSeenReceipt.Result
	s.mu.Lock()
	defer s.mu.Unlock()
	s.applySeenReceiptLocked("", receipt)
}

func (s *Session) applySeenReceiptLocked(remoteID string, receipt li.SeenReceipt) {
	peer := receipt.SeenByParticipant.EntityURN.ID()
	if peer == "" || peer == s.self.ID() || receipt.Message.EntityURN.IsEmpty() {
		return
	}
	conversation := receipt.Message.ConversationURN
	if conversation.IsEmpty() {
		conversation = receipt.Message.Conversation.EntityURN
	}
	if remoteID != "" && !conversation.IsEmpty() && threadID(conversation) != remoteID {
		return
	}
	id := receipt.Message.EntityURN.String()
	if remoteID == "" {
		remoteID = s.messageThreads[id]
	}
	if remoteID == "" && !receipt.Message.ConversationURN.IsEmpty() {
		remoteID = threadID(receipt.Message.ConversationURN)
	}
	if remoteID == "" {
		if s.pendingSeenReceipts == nil {
			s.pendingSeenReceipts = map[string]map[string]li.SeenReceipt{}
		}
		if s.pendingSeenReceipts[id] == nil {
			s.pendingSeenReceipts[id] = map[string]li.SeenReceipt{}
		}
		s.pendingSeenReceipts[id][peer] = receipt
		return
	}
	if s.seenMessageIDs == nil {
		s.seenMessageIDs = map[string]map[string]bool{}
	}
	if s.seenMessageIDs[remoteID] == nil {
		s.seenMessageIDs[remoteID] = map[string]bool{}
	}
	s.seenMessageIDs[remoteID][id] = true
	timestamp := receipt.Message.DeliveredAt.UnixMilli()
	if receipt.Message.DeliveredAt.IsZero() {
		timestamp = s.messages[id].DeliveredAt.UnixMilli()
	}
	if timestamp <= 0 {
		if s.pendingSeenReceipts == nil {
			s.pendingSeenReceipts = map[string]map[string]li.SeenReceipt{}
		}
		if s.pendingSeenReceipts[id] == nil {
			s.pendingSeenReceipts[id] = map[string]li.SeenReceipt{}
		}
		s.pendingSeenReceipts[id][peer] = receipt
	}
	if timestamp > 0 {
		if s.readThrough == nil {
			s.readThrough = map[string]int64{}
		}
		if timestamp > s.readThrough[remoteID] {
			s.readThrough[remoteID] = timestamp
		}
	}
}

// Return only explicit recipient acknowledgements. Conversation.Read/LastReadAt
// describe our own inbox state and must never mark outgoing messages as read.
func (s *Session) ReadReceiptsJSON(remoteID string) (string, error) {
	if exists, err := s.prepareDirectHistory(remoteID); err != nil {
		return "", err
	} else if !exists {
		return `{"readThrough":0,"messageIDs":[]}`, nil
	}
	ctx, cancel := context.WithTimeout(s.context(), 10*time.Second)
	defer cancel()
	_, _, err := s.ensureStarted(ctx)
	if err != nil {
		return "", err
	}
	urn, _, err := s.threadURN(remoteID)
	if err != nil {
		return "", err
	}
	s.refreshSeenReceipts(ctx, remoteID, urn)
	s.mu.Lock()
	defer s.mu.Unlock()
	state := readState{ReadThrough: s.readThrough[remoteID], MessageIDs: []string{}}
	for id := range s.seenMessageIDs[remoteID] {
		state.MessageIDs = append(state.MessageIDs, id)
	}
	data, err := json.Marshal(state)
	return string(data), err
}

func (s *Session) refreshSeenReceipts(ctx context.Context, remoteID string, urn li.URN) {
	s.mu.Lock()
	if s.receiptAttempts == nil {
		s.receiptAttempts = map[string]time.Time{}
	}
	if time.Since(s.receiptAttempts[remoteID]) < 15*time.Second {
		s.mu.Unlock()
		return
	}
	s.receiptAttempts[remoteID] = time.Now()
	client := s.receiptHTTP
	s.mu.Unlock()
	if client == nil {
		return
	}
	requestCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	endpoint := "https://www.linkedin.com/voyager/api/voyagerMessagingGraphQL/graphql?queryId=" + seenReceiptsQueryID + "&variables=(conversationUrn:" + url.QueryEscape(urn.String()) + ")"
	request, err := http.NewRequestWithContext(requestCtx, http.MethodGet, endpoint, nil)
	if err != nil {
		return
	}
	request.Header.Set("Accept", "application/graphql")
	request.Header.Set("User-Agent", s.userAgent)
	request.Header.Set("Referer", "https://www.linkedin.com/messaging/")
	request.Header.Set("Origin", "https://www.linkedin.com")
	request.Header.Set("X-Restli-Protocol-Version", "2.0.0")
	if s.jar != nil {
		request.Header.Set("csrf-token", s.jar.GetCookie("JSESSIONID"))
	}
	response, err := client.Do(request)
	if err != nil {
		return
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return
	}
	raw, err := io.ReadAll(io.LimitReader(response.Body, 2<<20))
	if err != nil {
		return
	}
	receipts, err := parseSeenReceipts(raw)
	if err != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, receipt := range receipts {
		s.applySeenReceiptLocked(remoteID, receipt)
	}
}

func parseSeenReceipts(raw []byte) ([]li.SeenReceipt, error) {
	var root any
	if err := json.Unmarshal(raw, &root); err != nil {
		return nil, err
	}
	result := []li.SeenReceipt{}
	var walk func(any, int)
	walk = func(value any, depth int) {
		if depth > 12 {
			return
		}
		switch value := value.(type) {
		case map[string]any:
			if value["seenByParticipant"] != nil && value["message"] != nil {
				data, _ := json.Marshal(value)
				var receipt li.SeenReceipt
				if json.Unmarshal(data, &receipt) == nil {
					result = append(result, receipt)
				}
				return
			}
			for _, child := range value {
				walk(child, depth+1)
			}
		case []any:
			for _, child := range value {
				walk(child, depth+1)
			}
		}
	}
	walk(root, 0)
	return result, nil
}

func (s *Session) Stop() {
	s.mu.Lock()
	if s.stopped {
		s.mu.Unlock()
		return
	}
	s.stopped = true
	client := s.client
	cancel := s.receiptCancel
	s.receiptCancel = nil
	s.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if realtime, ok := client.(*li.Client); ok {
		realtime.RealtimeDisconnect()
	}
}
