package relaylink

import (
	"errors"
	"fmt"
	"net/http"

	"cobranch.app/kfirs/maxwell/messages/internal/relayapi"
)

var (
	// ErrNotJoined is returned by what needs a Mac that joined.
	ErrNotJoined       = errors.New("this Mac hasn't joined an account at the relay")
	errReplaced        = errors.New("the relay doesn't know this Mac")
	errSignInCancelled = errors.New("the owner said no in the browser")
	errSignInOver      = errors.New("the browser came back from another sign-in")
	errRefused         = errors.New("the relay refused")
	errOffline         = errors.New("the relay can't be reached")
)

// explanations say to the owner what the errors mean.
var explanations = []struct {
	err  error
	text string
}{
	{ErrNotJoined, "Agents aren't connected to this Mac."},
	{errReplaced, "Agents reach another Mac now. Connect them again to have them reach this one."},
	{errSignInCancelled, "It was cancelled in the browser."},
	{errSignInOver, "That sign-in is over. Start it again."},
	{errRefused, "Maxwell's server refused. Try again."},
	{errOffline, "The Mac can't reach Maxwell's server."},
}

// Explain says in a sentence why any of this failed, or nothing of an error that isn't from here.
func Explain(err error) string {
	for _, explanation := range explanations {
		if errors.Is(err, explanation.err) {
			return explanation.text
		}
	}
	return ""
}

// response is any answer of the relay.
type response interface {
	StatusCode() int
	GetApplicationproblemJSONDefault() *relayapi.Problem
}

// contentOf answers the content of a response of the status wanted.
func contentOf[C any](what string, r response, wantedStatus int, content *C) (*C, error) {
	if err := checkStatus(what, r, wantedStatus); err != nil {
		return nil, err
	}
	if content == nil {
		return nil, fmt.Errorf("%s: %w: something else than the relay answered", what, errOffline)
	}
	return content, nil
}

// checkStatus turns a response of another status than the one wanted into an error.
func checkStatus(what string, r response, wantedStatus int) error {
	if r.StatusCode() == wantedStatus {
		return nil
	}
	err := errRefused
	switch {
	case r.StatusCode() == http.StatusUnauthorized:
		err = errReplaced
	case r.StatusCode() >= http.StatusInternalServerError:
		err = errOffline
	}
	problem := r.GetApplicationproblemJSONDefault()
	if problem == nil {
		return fmt.Errorf("%s: %w: status %d", what, err, r.StatusCode())
	}
	return fmt.Errorf("%s: %w: status %d, %s, %s, trace %s", what, err, r.StatusCode(), problem.Title, valueOf(problem.Detail), valueOf(problem.TraceID))
}

func valueOf(optional *string) string {
	if optional == nil {
		return "none"
	}
	return *optional
}

func offline(what string, err error) error { return fmt.Errorf("%s: %w: %w", what, errOffline, err) }
