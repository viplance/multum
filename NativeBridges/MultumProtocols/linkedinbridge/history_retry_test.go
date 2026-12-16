package linkedinbridge

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
)

type historyPage = li.CollectionResponse[li.MessageMetadata, li.Message]

func fakeHistoryClock(s *Session) (*time.Time, *[]time.Duration) {
	now := time.Date(2026, 12, 16, 10, 20, 15, 0, time.UTC)
	var waits []time.Duration
	s.historyRetry = historyRetryPolicy{
		now: func() time.Time { return now },
		wait: func(ctx context.Context, delay time.Duration) error {
			waits = append(waits, delay)
			now = now.Add(delay)
			return ctx.Err()
		},
	}
	return &now, &waits
}

func TestHistoryRetriesAfterMinuteBoundary(t *testing.T) {
	for _, failure := range []error{li.ErrMissingGraphQLData, &li.ResponseError{StatusCode: http.StatusTooManyRequests}} {
		s := session()
		_, waits := fakeHistoryClock(s)
		calls := 0
		want := &historyPage{}
		got, err := s.fetchHistoryPage(context.Background(), func() (*historyPage, error) {
			calls++
			if calls < 3 {
				return nil, failure
			}
			return want, nil
		})
		if err != nil || got != want || calls != 3 {
			t.Fatalf("retry did not recover: calls=%d error=%v", calls, err)
		}
		if len(*waits) != 2 || (*waits)[0] != 46*time.Second || (*waits)[1] != time.Minute {
			t.Fatalf("incorrect minute reset delays: %v", *waits)
		}
	}
}

func TestHistoryDoesNotRetryAuthenticationOrParsingErrors(t *testing.T) {
	for _, failure := range []error{&li.ResponseError{StatusCode: 401}, errors.New("invalid data"), context.DeadlineExceeded} {
		s := session()
		_, waits := fakeHistoryClock(s)
		calls := 0
		_, err := s.fetchHistoryPage(context.Background(), func() (*historyPage, error) {
			calls++
			return nil, failure
		})
		if !errors.Is(err, failure) || calls != 1 || len(*waits) != 0 {
			t.Fatalf("non-transient error was retried: calls=%d err=%v", calls, err)
		}
	}
}

func TestHistoryExhaustionKeepsCooldownForOtherChats(t *testing.T) {
	s := session()
	_, waits := fakeHistoryClock(s)
	calls := 0
	_, err := s.fetchHistoryPage(context.Background(), func() (*historyPage, error) {
		calls++
		return nil, li.ErrMissingGraphQLData
	})
	var exhausted *historyRetryExhausted
	if !errors.As(err, &exhausted) || calls != 3 || !strings.Contains(apiError(err).Error(), "saved history is unchanged") {
		t.Fatalf("unexpected exhausted retry result: %d %v", calls, err)
	}
	_, err = s.fetchHistoryPage(context.Background(), func() (*historyPage, error) { return &historyPage{}, nil })
	if err != nil || len(*waits) != 3 || (*waits)[2] != time.Minute {
		t.Fatalf("subsequent chat bypassed the account cooldown: %v %v", *waits, err)
	}
}

func TestHistoryCancellationReleasesGate(t *testing.T) {
	s := session()
	_, _ = fakeHistoryClock(s)
	ctx, cancel := context.WithCancel(context.Background())
	s.historyRetry.wait = func(ctx context.Context, _ time.Duration) error { cancel(); return ctx.Err() }
	calls := 0
	_, err := s.fetchHistoryPage(ctx, func() (*historyPage, error) { calls++; return nil, li.ErrMissingGraphQLData })
	if !errors.Is(err, context.Canceled) || calls != 1 {
		t.Fatalf("retry ignored cancellation: %v", err)
	}
	fakeHistoryClock(s)
	_, err = s.fetchHistoryPage(context.Background(), func() (*historyPage, error) { return &historyPage{}, nil })
	if err != nil {
		t.Fatalf("gate not released after cancellation: %v", err)
	}
}

func TestConcurrentHistoryWaitsWithoutHoldingSessionMutex(t *testing.T) {
	s := session()
	started, release, finished := make(chan struct{}), make(chan struct{}), make(chan error, 1)
	defer close(release)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_, err := s.fetchHistoryPage(ctx, func() (*historyPage, error) {
			close(started)
			select {
			case <-release:
			case <-ctx.Done():
			}
			return &historyPage{}, nil
		})
		finished <- err
	}()
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("first fetch did not start")
	}
	// A queued request can be cancelled before issuing any network request.
	queued, stop := context.WithCancel(context.Background())
	stop()
	_, err := s.fetchHistoryPage(queued, func() (*historyPage, error) {
		t.Error("queued request bypassed the active fetch")
		return nil, nil
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("queued request ignored cancellation: %v", err)
	}
	// Session state (and therefore sending) remains available while history is pending.
	s.mu.Lock()
	s.mu.Unlock()
	// Another account must not be blocked by this account's in-flight request.
	other := session()
	if _, err := other.fetchHistoryPage(context.Background(), func() (*historyPage, error) { return &historyPage{}, nil }); err != nil {
		t.Fatal(err)
	}
	cancel()
	select {
	case <-finished:
	case <-time.After(time.Second):
		t.Fatal("fetch did not finish after cancellation")
	}
}

type unavailableHistoryAPI struct{ *historyAPI }

func (f *unavailableHistoryAPI) GetMessagesBefore(context.Context, li.URN, time.Time, int) (*historyPage, error) {
	return nil, li.ErrMissingGraphQLData
}
func (f *unavailableHistoryAPI) GetMessagesWithPrevCursor(context.Context, li.URN, string, int) (*historyPage, error) {
	return nil, li.ErrMissingGraphQLData
}

func TestFailedHistoryLeavesCachedMessagesAndCursorIntact(t *testing.T) {
	for _, older := range []bool{false, true} {
		s := session()
		fakeHistoryClock(s)
		s.client = &unavailableHistoryAPI{historyAPI: &historyAPI{}}
		s.prevCursor = map[string]string{"li:thread": "saved-cursor"}
		s.messages["saved-message"] = li.Message{EntityURN: li.NewURN("urn:li:msg_message:saved-message")}
		var err error
		if older {
			_, err = s.SyncOlderMessagesJSON("li:thread", 0)
		} else {
			_, err = s.SyncLatestMessagesJSON("li:thread")
		}
		if err == nil || len(s.messages) != 1 || s.prevCursor["li:thread"] != "saved-cursor" {
			t.Fatalf("failed request changed existing history: %v", err)
		}
	}
}
