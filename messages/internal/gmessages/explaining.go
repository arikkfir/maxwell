package gmessages

import (
	"errors"
	"net/url"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
)

// explanations say to the owner what the errors they can do something about mean. An error is explained by the first one
// it wraps.
var explanations = []struct {
	err  error
	text string
}{
	{ErrNotPaired, "Maxwell isn't connected to the Pixel."},
	{errRefused, "The Pixel refused."},
	{errStillUnread, "The Pixel still shows the conversation as unread."},
	{errFileTooLarge, "The file is larger than Google Messages takes."},
	{libgm.ErrPhoneNotResponding, "The Pixel didn't answer."},
	{libgm.ErrConnectionClosed, "The connection to Google broke off."},
	{libgm.ErrNoServerResponse, "Google didn't answer."},
	{libgm.ErrNoDevicesFound, "This Google account has no phone with Google Messages. Is it the account the Pixel's Messages uses?"},
	{libgm.ErrPairingInitTimeout, "The Pixel didn't answer. Is it unlocked and online?"},
	{libgm.ErrIncorrectEmoji, "Another emoji was tapped on the Pixel."},
	{libgm.ErrPairingCancelled, "It was cancelled on the Pixel."},
	{libgm.ErrPairingTimeout, "Nobody tapped the emoji on the Pixel in time."},
	{errPairingStartTimeout, "Google didn't answer."},
}

// Explain implements messaging.Phone.
func (p *Phone) Explain(err error) string {
	for _, explanation := range explanations {
		if errors.Is(err, explanation.err) {
			return explanation.text
		}
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return "The Mac can't reach Google."
	}
	return "Something went wrong. Maxwell's log says what."
}
