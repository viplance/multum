package linkedinbridge

import (
	"context"
	"errors"
	"net/http"
	"time"

	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
)

const historyTimeout = 3 * time.Minute
const missingHistoryRetries = 2

type historyRetryPolicy struct {
	now  func() time.Time
	wait func(context.Context, time.Duration) error
}

// Keep the cause for internal classification without exposing API payloads or cookies.
type historyRetryExhausted struct{ cause error }

func (e *historyRetryExhausted) Error() string {
	return "LinkedIn message data is unavailable after automatic retries. Try syncing again later; saved history is unchanged"
}
func (e *historyRetryExhausted) Unwrap() error { return e.cause }

func retryableHistoryError(err error) bool {
	var response *li.ResponseError
	return errors.Is(err, li.ErrMissingGraphQLData) ||
		(errors.As(err, &response) && response.StatusCode == http.StatusTooManyRequests)
}

func waitForHistoryRetry(ctx context.Context, delay time.Duration) error {
	if delay <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-timer.C:
		return ctx.Err()
	case <-ctx.Done():
		return ctx.Err()
	}
}

// LinkedIn can omit GraphQL data when its per-minute limit is reached. Match
// upstream's next-minute retry policy, sharing both the gate and cooldown across
// this account's foreground, background and older-history requests. Never hold
// the session mutex while waiting or doing network I/O (sending must stay usable).
func (s *Session) fetchHistoryPage(ctx context.Context, fetch func() (*li.CollectionResponse[li.MessageMetadata, li.Message], error)) (*li.CollectionResponse[li.MessageMetadata, li.Message], error) {
	s.mu.Lock()
	if s.historyGate == nil {
		s.historyGate = make(chan struct{}, 1)
	}
	gate := s.historyGate
	s.mu.Unlock()

	select {
	case gate <- struct{}{}:
		defer func() { <-gate }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	now, wait := s.historyRetry.now, s.historyRetry.wait
	if now == nil {
		now = time.Now
	}
	if wait == nil {
		wait = waitForHistoryRetry
	}
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if delay := s.historyRetryAt.Sub(now()); delay > 0 {
			if err := wait(ctx, delay); err != nil {
				return nil, err
			}
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		page, err := fetch()
		if !retryableHistoryError(err) {
			if err == nil {
				s.historyRetryAt = time.Time{}
			}
			return page, err
		}
		s.historyRetryAt = now().Truncate(time.Minute).Add(time.Minute + time.Second)
		if attempt >= missingHistoryRetries {
			return nil, &historyRetryExhausted{cause: err}
		}
	}
}
