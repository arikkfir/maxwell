package gmessages

import (
	"errors"
	"fmt"
	"net/url"
	"testing"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"

	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
)

func TestExplain(t *testing.T) {
	tests := map[string]struct {
		err  error
		want string
	}{
		"a phone that is silent": {
			fmt.Errorf("send: %w", fmt.Errorf("%w: %w", messaging.ErrOutcomeUnknown, libgm.ErrPhoneNotResponding)),
			"The Pixel didn't answer.",
		},
		"a Mac that is offline": {
			fmt.Errorf("connect: %w", &url.Error{Op: "Post", URL: "https://example.com", Err: errors.New("no route")}),
			"The Mac can't reach Google.",
		},
		"anything else": {errors.New("disk full"), "Something went wrong. Maxwell's log says what."},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			if got := (&Phone{}).Explain(test.err); got != test.want {
				t.Errorf("got %q, want %q", got, test.want)
			}
		})
	}
}
