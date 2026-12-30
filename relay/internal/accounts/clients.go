package accounts

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"slices"
	"strings"
)

// Maxwell itself signs in as this client, whose sign-in joins a Mac instead of letting an agent in. The system hands the
// address it is sent back to to Maxwell alone.
const (
	macClientID    = "maxwell-mac"
	macRedirectURI = "app.maxwell.mac:/connected"
)

// maxNameLength is how much of a name that others chose is kept, in characters.
const maxNameLength = 100

// Client is an app that signs in.
type Client struct {
	// ID is the URL of the document that describes it, whose host says whose it is, or macClientID.
	ID   string
	Name string
}

// IsMac tells Maxwell itself from an agent's app.
func (c Client) IsMac() bool { return c.ID == macClientID }

// ClientError is a sign-in whose app can't be told apart from an impostor, so nothing is sent back to it: the owner is
// told in its place.
type ClientError struct {
	ClientID string
	Err      error
}

func (e *ClientError) Error() string {
	return fmt.Sprintf("client %q can't sign in: %v", e.ClientID, e.Err)
}

func (e *ClientError) Unwrap() error { return e.Err }

// clientDocument is what the relay reads of an app's Client ID Metadata Document.
type clientDocument struct {
	ClientID                string   `json:"client_id"`
	ClientName              string   `json:"client_name"`
	RedirectURIs            []string `json:"redirect_uris"`
	GrantTypes              []string `json:"grant_types"`
	ResponseTypes           []string `json:"response_types"`
	TokenEndpointAuthMethod string   `json:"token_endpoint_auth_method"`
}

// client answers the app of an ID, and where it may be sent back to.
func (s *Service) client(ctx context.Context, clientID string) (Client, []string, error) {
	if clientID == macClientID {
		return Client{ID: macClientID, Name: "Maxwell"}, []string{macRedirectURI}, nil
	}
	if err := validateClientID(clientID); err != nil {
		return Client{}, nil, &ClientError{ClientID: clientID, Err: err}
	}
	body, err := s.documents.Fetch(ctx, clientID)
	if err != nil {
		return Client{}, nil, &ClientError{ClientID: clientID, Err: err}
	}
	var document clientDocument
	if err := json.Unmarshal(body, &document); err != nil {
		return Client{}, nil, &ClientError{ClientID: clientID, Err: fmt.Errorf("read its document: %w", err)}
	}
	if err := document.validate(clientID); err != nil {
		return Client{}, nil, &ClientError{ClientID: clientID, Err: err}
	}
	name := strings.TrimSpace(document.ClientName)
	if name == "" {
		name = hostOf(clientID)
	}
	return Client{ID: clientID, Name: truncate(name, maxNameLength)}, document.RedirectURIs, nil
}

// validateClientID takes an https URL with a path, and no user, fragment or dot segments.
func validateClientID(clientID string) error {
	u, err := url.Parse(clientID)
	switch {
	case err != nil:
		return fmt.Errorf("read the client's ID: %w", err)
	case u.Scheme != "https" || u.Host == "" || u.User != nil || strings.Contains(clientID, "#"):
		return errors.New("a client's ID is the https URL of the document that describes it")
	case u.Path == "" || u.Path == "/":
		return errors.New("a client's ID has a path")
	}
	for segment := range strings.SplitSeq(u.EscapedPath(), "/") {
		if segment == "." || segment == ".." {
			return errors.New("a client's ID has no dot segments")
		}
	}
	return nil
}

// validate takes the document of the client itself, which proves itself with no secret and lists where it is sent back to.
func (d clientDocument) validate(clientID string) error {
	switch {
	case d.ClientID != clientID:
		return errors.New("the document's client_id is not its URL")
	case len(d.RedirectURIs) == 0:
		return errors.New("the document lists no redirect_uris")
	case d.TokenEndpointAuthMethod != "" && d.TokenEndpointAuthMethod != "none":
		return errors.New("the document's token_endpoint_auth_method is not none")
	case d.GrantTypes != nil && !slices.Contains(d.GrantTypes, "authorization_code"):
		return errors.New("the document's grant_types leave out authorization_code")
	case d.ResponseTypes != nil && !slices.Contains(d.ResponseTypes, "code"):
		return errors.New("the document's response_types leave out code")
	}
	for _, redirectURI := range d.RedirectURIs {
		if err := validateRedirectURI(redirectURI); err != nil {
			return fmt.Errorf("the document's redirect %q: %w", redirectURI, err)
		}
	}
	return nil
}

// validateRedirectURI takes an https URL, or an http one of this computer, which a native app listens on (RFC 8252,
// section 7.3). Anything else would carry the code in the clear, or run in the owner's browser.
func validateRedirectURI(redirectURI string) error {
	u, err := url.Parse(redirectURI)
	switch {
	case err != nil:
		return fmt.Errorf("read the redirect: %w", err)
	case u.User != nil || strings.Contains(redirectURI, "#"):
		return errors.New("a redirect has no user or fragment")
	case u.Scheme == "https" && u.Host != "", u.Scheme == "http" && isLoopback(u.Hostname()):
		return nil
	}
	return errors.New("a redirect is an https URL, or an http one of this computer")
}

// matchRedirectURI answers where a sign-in goes back to: what the app asked for, if its document lists it, or the only one
// listed if it asked for none. A native app listens on whatever port is free, so the port of a loopback one may differ.
func matchRedirectURI(requested string, listed []string) (string, bool) {
	if requested == "" {
		return listed[0], len(listed) == 1
	}
	for _, redirectURI := range listed {
		if redirectURI == requested || isSameLoopback(redirectURI, requested) {
			return requested, true
		}
	}
	return "", false
}

func isSameLoopback(listed, requested string) bool {
	l, listedErr := url.Parse(listed)
	r, requestedErr := url.Parse(requested)
	if listedErr != nil || requestedErr != nil || l.Scheme != "http" || !isLoopback(l.Hostname()) {
		return false
	}
	return validateRedirectURI(requested) == nil && r.Scheme == "http" && r.Hostname() == l.Hostname() &&
		r.EscapedPath() == l.EscapedPath() && r.RawQuery == l.RawQuery
}

// isLoopback tells whether a host names this computer.
func isLoopback(host string) bool {
	ip := net.ParseIP(host)
	return host == "localhost" || ip != nil && ip.IsLoopback()
}

func hostOf(address string) string {
	u, err := url.Parse(address)
	if err != nil {
		return ""
	}
	return u.Hostname()
}

func truncate(text string, length int) string {
	runes := []rune(text)
	return string(runes[:min(len(runes), length)])
}
