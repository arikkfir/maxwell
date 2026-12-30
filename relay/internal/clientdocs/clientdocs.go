// Package clientdocs fetches the documents that describe agents' apps, from the URLs that are the apps' IDs. Anyone may
// give the relay such a URL, so it connects to public addresses only, follows no redirect, and reads a few kilobytes
// within a few seconds.
package clientdocs

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"syscall"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

var tracer = otel.Tracer("cobranch.app/kfirs/maxwell/relay/internal/clientdocs")

const (
	fetchTimeout = 5 * time.Second
	maxByteCount = 16 << 10
)

// carrierPrefix is the range that providers share among their customers, which netip doesn't count as private.
var carrierPrefix = netip.MustParsePrefix("100.64.0.0/10")

var errNotPublic = errors.New("the address is not a public one")

// Fetcher fetches them.
type Fetcher struct{ client *http.Client }

// New answers a Fetcher.
func New() *Fetcher {
	// The address is checked as it is dialed: a name may resolve to another one each time. No proxy either, which would
	// dial in its place.
	dialer := &net.Dialer{Timeout: fetchTimeout, Control: func(_, address string, _ syscall.RawConn) error { return checkPublic(address) }}
	return &Fetcher{client: &http.Client{
		Timeout:       fetchTimeout,
		Transport:     &http.Transport{DialContext: dialer.DialContext, ForceAttemptHTTP2: true, IdleConnTimeout: time.Minute},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

func checkPublic(address string) error {
	addressPort, err := netip.ParseAddrPort(address)
	if err != nil {
		return fmt.Errorf("read address %q: %w", address, err)
	}
	ip := addressPort.Addr().Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || carrierPrefix.Contains(ip) {
		return fmt.Errorf("%w: %s", errNotPublic, ip)
	}
	return nil
}

// Fetch answers the document at clientID, an https URL.
func (f *Fetcher) Fetch(ctx context.Context, clientID string) (_ []byte, err error) {
	u, err := url.Parse(clientID)
	if err != nil || u.Scheme != "https" {
		return nil, errors.New("a client's ID is an https URL")
	}
	ctx, end := telemetry.StartSpan(ctx, tracer, "clientdocs.Fetch",
		trace.WithSpanKind(trace.SpanKindClient), trace.WithAttributes(attribute.String("server.address", u.Hostname())))
	defer func() { end(err) }()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, clientID, nil)
	if err != nil {
		return nil, fmt.Errorf("ask for %s: %w", clientID, err)
	}
	request.Header.Set("Accept", "application/json")
	response, err := f.client.Do(request)
	if err != nil {
		return nil, fmt.Errorf("fetch %s: %w", clientID, err)
	}
	defer func() { _ = response.Body.Close() }() // read as far as it matters; nothing to tell
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("fetch %s: it answered %s", clientID, response.Status)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, maxByteCount+1))
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", clientID, err)
	}
	if len(body) > maxByteCount {
		return nil, fmt.Errorf("read %s: it is over %d bytes", clientID, maxByteCount)
	}
	return body, nil
}
