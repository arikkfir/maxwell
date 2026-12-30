package clientdocs

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestFetchConnectsToPublicAddressesOnly(t *testing.T) {
	for address, isPublic := range map[string]bool{
		"8.8.8.8:443": true, "[2607:f8b0::1]:443": true,
		"127.0.0.1:443": false, "10.1.2.3:443": false, "192.168.1.1:443": false, "169.254.169.254:80": false, "100.64.0.1:443": false,
		"0.0.0.0:443": false, "[::1]:443": false, "[::ffff:10.1.2.3]:443": false, "[fd00::1]:443": false, "[fe80::1]:443": false,
	} {
		if err := checkPublic(address); (err == nil) != isPublic {
			t.Errorf("%s: %v", address, err)
		}
	}
	server := httptest.NewTLSServer(http.NotFoundHandler())
	defer server.Close()
	if _, err := New().Fetch(t.Context(), server.URL+"/client"); !errors.Is(err, errNotPublic) {
		t.Errorf("fetched from this computer: %v", err)
	}
}
