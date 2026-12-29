package gmessages

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"
)

func TestAConversationIsReadOnceThePhoneShowsIt(t *testing.T) {
	silentErr := errors.New("no answer")
	for name, test := range map[string]struct {
		readTime time.Duration
		checkErr error
		wantErr  error
		wantTime time.Duration
	}{
		"soon":         {3 * time.Second, nil, nil, 3 * time.Second},
		"never":        {time.Hour, nil, errStillUnread, readTimeout},
		"phone silent": {time.Hour, silentErr, silentErr, 0},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				startTime := time.Now()
				err := waitUntilRead(t.Context(), func(context.Context) (bool, error) {
					return time.Since(startTime) >= test.readTime, test.checkErr
				})
				duration := time.Since(startTime)
				if !errors.Is(err, test.wantErr) || duration < test.wantTime || duration > test.wantTime+readCheckInterval {
					t.Errorf("got error %v after %s", err, duration)
				}
			})
		})
	}
}
