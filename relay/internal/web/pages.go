package web

import (
	"bytes"
	"crypto/rand"
	_ "embed"
	"html/template"
	"log/slog"
	"net/http"
	"net/url"
	"strings"

	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
)

//go:embed page.html
var pageSource string

var pageTemplate = template.Must(template.New("page").Parse(pageSource))

// page is what the owner sees in the browser: what they are asked, or why the sign-in stopped.
type page struct {
	Consent  *accounts.Consent
	SignInID string
	Problem  string
	// Nonce lets the page's own style in, and no other.
	Nonce string
}

// writePage answers a page that runs no script, loads nothing, stays out of frames, and whose form leads only here and, by
// this server's redirect, to redirectURI.
func writePage(w http.ResponseWriter, r *http.Request, status int, redirectURI string, p page) {
	p.Nonce = rand.Text()
	var body bytes.Buffer
	if err := pageTemplate.Execute(&body, p); err != nil {
		slog.ErrorContext(r.Context(), "Writing a page failed", "error", err)
		http.Error(w, "Something went wrong here.", http.StatusInternalServerError)
		return
	}
	header := w.Header()
	header.Set("Content-Type", "text/html; charset=utf-8")
	header.Set("Cache-Control", "no-store")
	// With no-referrer, browsers would send the page's own form from the origin "null", which answerConsent refuses.
	header.Set("Referrer-Policy", "same-origin")
	header.Set("Content-Security-Policy", "default-src 'none'; style-src 'nonce-"+p.Nonce+"'; base-uri 'none'; frame-ancestors 'none'; "+
		"form-action 'self' "+formTarget(redirectURI))
	w.WriteHeader(status)
	_, _ = w.Write(body.Bytes()) // the browser is gone
}

// formTarget is a redirect as form-action takes it: browsers hold a form's redirects to that list too.
func formTarget(redirectURI string) string {
	u, err := url.Parse(redirectURI)
	if err != nil || u.Scheme == "" {
		return ""
	}
	// The policy has no way to write an IPv6 address.
	if u.Host == "" || strings.Contains(u.Hostname(), ":") {
		return u.Scheme + ":"
	}
	return u.Scheme + "://" + u.Host
}
