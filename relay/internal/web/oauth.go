package web

import (
	"errors"
	"log/slog"
	"net/http"
	"time"

	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
)

// signInCookiePrefix begins the cookie of each sign-in, whose ID follows it, so that two at once don't mix. __Host- has
// the browser keep it for this host alone.
const signInCookiePrefix = "__Host-maxwell-sign-in-"

const maxFormByteCount = 64 << 10

func (h *handler) addOAuth(mux *http.ServeMux) {
	mux.HandleFunc("GET /.well-known/oauth-authorization-server", h.serverMetadata)
	mux.HandleFunc("GET /oauth/authorize", h.authorize)
	mux.HandleFunc("GET "+GoogleCallbackPath, h.finishGoogle)
	mux.HandleFunc("GET /oauth/consent", h.askConsent)
	mux.HandleFunc("POST /oauth/consent", h.answerConsent)
	mux.HandleFunc("POST /oauth/token", h.token)
	mux.HandleFunc("POST /oauth/revoke", h.revoke)
}

// serverMetadata tells apps how to sign in (RFC 8414): with the document at their own URL, PKCE and no secret.
func (h *handler) serverMetadata(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	writeJSON(w, http.StatusOK, map[string]any{
		"issuer":                                         h.config.URL,
		"authorization_endpoint":                         h.config.URL + "/oauth/authorize",
		"token_endpoint":                                 h.config.URL + "/oauth/token",
		"revocation_endpoint":                            h.config.URL + "/oauth/revoke",
		"response_types_supported":                       []string{"code"},
		"grant_types_supported":                          []string{"authorization_code", "refresh_token"},
		"code_challenge_methods_supported":               []string{"S256"},
		"token_endpoint_auth_methods_supported":          []string{"none"},
		"revocation_endpoint_auth_methods_supported":     []string{"none"},
		"client_id_metadata_document_supported":          true,
		"authorization_response_iss_parameter_supported": true,
	})
}

// authorize starts a sign-in, and sends the browser to Google.
func (h *handler) authorize(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	pending, googleURL, err := h.accounts.StartSignIn(r.Context(), accounts.AuthorizationRequest{
		ResponseType: query.Get("response_type"), ClientID: query.Get("client_id"), RedirectURI: query.Get("redirect_uri"),
		State: query.Get("state"), CodeChallenge: query.Get("code_challenge"),
		CodeChallengeMethod: query.Get("code_challenge_method"), Resource: query.Get("resource"),
	})
	if err != nil {
		h.failSignIn(w, r, err)
		return
	}
	setSignInCookie(w, pending)
	redirect(w, r, googleURL)
}

// finishGoogle takes the browser back from Google, and sends it to the consent page.
func (h *handler) finishGoogle(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	pending := pendingSignIn(r, query.Get("state"))
	if query.Get("error") != "" {
		location, err := h.accounts.CancelSignIn(pending)
		h.leave(w, r, pending, location, err)
		return
	}
	pending, err := h.accounts.IdentifyOwner(r.Context(), pending, query.Get("code"))
	if err != nil {
		h.failSignIn(w, r, err)
		return
	}
	setSignInCookie(w, pending)
	redirect(w, r, "/oauth/consent?sign_in="+pending.ID)
}

// askConsent asks the owner whether to let the app in.
func (h *handler) askConsent(w http.ResponseWriter, r *http.Request) {
	pending := pendingSignIn(r, r.URL.Query().Get("sign_in"))
	consent, err := h.accounts.ReadConsent(r.Context(), pending)
	if err != nil {
		h.failSignIn(w, r, err)
		return
	}
	writePage(w, r, http.StatusOK, consent.RedirectURI, page{Consent: &consent, SignInID: pending.ID})
}

// answerConsent takes the owner's answer from the page alone, and sends the browser back to the app.
func (h *handler) answerConsent(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxFormByteCount)
	if err := http.NewCrossOriginProtection().Check(r); err != nil {
		h.failSignIn(w, r, accounts.ErrSignInOver)
		return
	}
	pending := pendingSignIn(r, r.PostFormValue("sign_in"))
	location, err := h.accounts.AnswerConsent(r.Context(), pending, r.PostFormValue("answer") == "allow")
	h.leave(w, r, pending, location, err)
}

// leave ends the sign-in in the browser, and sends it to the app.
func (h *handler) leave(w http.ResponseWriter, r *http.Request, pending accounts.PendingSignIn, location string, err error) {
	if err != nil {
		h.failSignIn(w, r, err)
		return
	}
	http.SetCookie(w, signInCookie(pending.ID, "", -1))
	redirect(w, r, location)
}

// failSignIn sends an app its error, or tells the owner why the sign-in can't go on.
func (h *handler) failSignIn(w http.ResponseWriter, r *http.Request, err error) {
	var authorizationErr *accounts.AuthorizationError
	var clientErr *accounts.ClientError
	switch {
	case errors.As(err, &authorizationErr):
		redirect(w, r, authorizationErr.Location)
	case errors.As(err, &clientErr):
		slog.WarnContext(r.Context(), "An app can't sign in", "client", clientErr.ClientID, "error", clientErr.Err)
		writePage(w, r, http.StatusBadRequest, "", page{Problem: "Maxwell can't tell which app sent you here, or the app asked to send you " +
			"somewhere it doesn't list. Nothing was shared. Its maker needs to fix that."})
	case errors.Is(err, accounts.ErrSignInOver):
		writePage(w, r, http.StatusBadRequest, "", page{Problem: "This sign-in took too long, was answered already, or started in another " +
			"browser. Nothing was shared. Start again from the app."})
	default:
		slog.ErrorContext(r.Context(), "A sign-in failed", "error", err)
		writePage(w, r, http.StatusInternalServerError, "", page{Problem: "Something went wrong here, and nothing was shared. Start again from the app."})
	}
}

// token trades a code or a refresh token for new tokens.
func (h *handler) token(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	r.Body = http.MaxBytesReader(w, r.Body, maxFormByteCount)
	pair, err := h.accounts.Trade(r.Context(), accounts.TokenRequest{
		GrantType: r.PostFormValue("grant_type"), ClientID: r.PostFormValue("client_id"), Code: r.PostFormValue("code"),
		CodeVerifier: r.PostFormValue("code_verifier"), RedirectURI: r.PostFormValue("redirect_uri"),
		RefreshToken: r.PostFormValue("refresh_token"), Resource: r.PostFormValue("resource"),
	})
	var tokenErr *accounts.TokenError
	switch {
	case errors.As(err, &tokenErr):
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": tokenErr.Code, "error_description": tokenErr.Description})
	case err != nil:
		slog.ErrorContext(r.Context(), "Trading a token failed", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "server_error"})
	default:
		writeJSON(w, http.StatusOK, map[string]any{
			"access_token": pair.Access, "refresh_token": pair.Refresh, "token_type": "Bearer",
			"expires_in": int(accounts.AccessTokenTTL / time.Second),
		})
	}
}

// revoke signs an agent out when its app asks.
func (h *handler) revoke(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxFormByteCount)
	if err := h.accounts.Revoke(r.Context(), r.PostFormValue("token"), r.PostFormValue("client_id")); err != nil {
		slog.ErrorContext(r.Context(), "Revoking a token failed", "error", err)
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "server_error"})
	}
}

// pendingSignIn is the sign-in of an ID, as the browser kept it. Without its cookie the domain refuses it.
func pendingSignIn(r *http.Request, id string) accounts.PendingSignIn {
	cookie, err := r.Cookie(signInCookiePrefix + id)
	if err != nil {
		return accounts.PendingSignIn{ID: id}
	}
	return accounts.PendingSignIn{ID: id, Sealed: cookie.Value}
}

func setSignInCookie(w http.ResponseWriter, pending accounts.PendingSignIn) {
	http.SetCookie(w, signInCookie(pending.ID, pending.Sealed, int(accounts.SignInTTL/time.Second)))
}

// signInCookie is Lax, since the browser comes back from Google with it.
func signInCookie(id, value string, maxAgeSeconds int) *http.Cookie {
	return &http.Cookie{
		Name: signInCookiePrefix + id, Value: value, Path: "/", MaxAge: maxAgeSeconds, Secure: true, HttpOnly: true, SameSite: http.SameSiteLaxMode,
	}
}

// redirect sends the browser on, with an address that may hold a code, which nothing keeps.
func redirect(w http.ResponseWriter, r *http.Request, location string) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	http.Redirect(w, r, location, http.StatusSeeOther)
}
