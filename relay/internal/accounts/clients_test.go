package accounts

import "testing"

func TestValidateClientID(t *testing.T) {
	for clientID, isValid := range map[string]bool{
		"https://claude.ai/oauth/mcp-oauth-client-metadata": true,
		"https://claude.ai":               false,
		"https://claude.ai/":              false,
		"http://claude.ai/client":         false,
		"https://user@claude.ai/client":   false,
		"https://claude.ai/client#one":    false,
		"https://claude.ai/a/../client":   false,
		"https://claude.ai/a/%2E%2E/none": true, // a name of its own, which no server takes for the parent
		"claude":                          false,
	} {
		if err := validateClientID(clientID); (err == nil) != isValid {
			t.Errorf("%s: %v", clientID, err)
		}
	}
}

func TestValidateRedirectURI(t *testing.T) {
	for redirectURI, isValid := range map[string]bool{
		"https://claude.ai/api/mcp/auth_callback": true,
		"http://localhost/callback":               true,
		"http://127.0.0.1:4321/callback":          true,
		"http://[::1]/callback":                   true,
		"http://claude.ai/callback":               false,
		"http://localhost.evil.example/callback":  false,
		"https://claude.ai/callback#one":          false,
		"https://user@claude.ai/callback":         false,
		"javascript:alert(1)":                     false,
		"app.maxwell.mac:/connected":              false,
	} {
		if err := validateRedirectURI(redirectURI); (err == nil) != isValid {
			t.Errorf("%s: %v", redirectURI, err)
		}
	}
}

func TestMatchRedirectURI(t *testing.T) {
	const web, local = "https://claude.ai/callback", "http://localhost/callback"
	for _, c := range []struct {
		requested string
		listed    []string
		want      string
	}{
		{web, []string{local, web}, web},
		{"", []string{web}, web},
		{"", []string{web, local}, ""},
		{"https://claude.ai/callback/other", []string{web}, ""},
		{"https://claude.ai:8443/callback", []string{web}, ""},
		{"http://localhost:4321/callback", []string{local}, "http://localhost:4321/callback"},
		{"http://localhost:4321/other", []string{local}, ""},
		{"http://127.0.0.1:4321/callback", []string{local}, ""},
		{"https://localhost:4321/callback", []string{local}, ""},
	} {
		got, isListed := matchRedirectURI(c.requested, c.listed)
		if isListed != (c.want != "") || isListed && got != c.want {
			t.Errorf("%q among %q: %q, %t", c.requested, c.listed, got, isListed)
		}
	}
}
