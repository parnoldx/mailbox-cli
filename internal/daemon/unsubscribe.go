package daemon

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"

	compose "mailbox/internal/message"
	"mailbox/internal/unsubscribe"
)

// isPublicIP rejects loopback, private (RFC 1918 / ULA), link-local,
// multicast, unspecified, and CGNAT/documentation ranges so RFC 8058 one-click
// POSTs from untrusted email headers cannot reach localhost or LAN services.
func isPublicIP(ip net.IP) bool {
	addr, ok := netip.AddrFromSlice(ip)
	if !ok {
		return false
	}
	addr = addr.Unmap()
	if !addr.IsValid() || addr.IsLoopback() || addr.IsPrivate() ||
		addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() ||
		addr.IsMulticast() || addr.IsUnspecified() || addr.IsInterfaceLocalMulticast() {
		return false
	}
	if addr.Is4() {
		// Reject 100.64.0.0/10 (RFC 6598 shared/CGNAT) and 0.0.0.0/8.
		b := addr.As4()
		if b[0] == 0 || (b[0] == 100 && b[1] >= 64 && b[1] <= 127) {
			return false
		}
	}
	return true
}

func safePublicDialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	ips, err := net.DefaultResolver.LookupIPAddr(ctx, host)
	if err != nil {
		return nil, err
	}
	var allowed []net.IP
	for _, ipa := range ips {
		if !isPublicIP(ipa.IP) {
			return nil, fmt.Errorf("refusing non-public address %s for %s", ipa.IP, host)
		}
		allowed = append(allowed, ipa.IP)
	}
	if len(allowed) == 0 {
		return nil, fmt.Errorf("no addresses for %s", host)
	}
	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	var lastErr error
	for _, ip := range allowed {
		conn, err := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
		if err == nil {
			return conn, nil
		}
		lastErr = err
	}
	return nil, lastErr
}

func newUnsubscribeTransport() *http.Transport {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.DialContext = safePublicDialContext
	return t
}

// unsubscribeClient is the one-click POST (RFC 8058): no cookies, no
// redirects followed blind, no private/loopback targets, and a short timeout
// so a dead list host does not hang the request. A redirect is answered as the
// 3xx it is, Go would otherwise turn the POST into a GET, drop the
// List-Unsubscribe body, and report the landing page's 200 as an unsubscribe
// that never happened. The caller's fallback (hand the URL to a browser) is
// the right answer to a redirect anyway.
var unsubscribeClient = &http.Client{
	Timeout:       15 * time.Second,
	Transport:     newUnsubscribeTransport(),
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

// handleUnsubscribe leaves the list a message belongs to, however it offers
// to be left: an RFC 8058 one-click POST, a plain mailto:, or, when neither
// is trustworthy enough to do blind, the link for a client to open.
func (d *Daemon) handleUnsubscribe(ctx context.Context, req Request, resp Response) Response {
	id := req.Str("positional")
	acct, _, _, row, err := d.rowOf(id)
	if err != nil {
		return resp.failed(err)
	}
	target := unsubscribeTarget(row.Message)
	switch target.Kind {
	case unsubscribe.OneClick:
		if err := postOneClick(ctx, target.URL); err != nil {
			// Some list hosts sit behind a WAF that 403s anything that is not
			// a browser, One-Click header or not. That is the host's problem,
			// not a reason to leave the caller with nothing to do about it,
			// the same URL still works from an actual browser.
			if d.Log != nil {
				d.Log.Printf("unsubscribe: one-click POST %s: %v", target.URL, err)
			}
			return resp.ok(map[string]any{"kind": "link", "url": target.URL})
		}
		return resp.ok(map[string]any{"kind": "done", "detail": "Unsubscribed"})
	case unsubscribe.Email:
		if d.Outbox == nil || acct.Courier == nil {
			return resp.api(fmt.Sprintf("account %q cannot send: no outbox", acct.Name))
		}
		subject := target.Subject
		if subject == "" {
			subject = "unsubscribe"
		}
		draft := compose.Draft{
			From: acct.From, To: []compose.Address{{Addr: target.To}},
			Subject: subject, Body: target.Body + "\n",
		}
		resp = d.deliver(ctx, acct, draft, resp, Request{})
		if !resp.OK {
			return resp
		}
		return resp.ok(map[string]any{"kind": "done", "detail": "Unsubscribed"})
	case unsubscribe.Link:
		return resp.ok(map[string]any{"kind": "link", "url": target.URL})
	default:
		return resp.usage("this message carries no unsubscribe link")
	}
}

// postOneClick is the RFC 8058 request itself: the sender named this exact
// body when it sent List-Unsubscribe-Post, so nothing here is a guess.
func postOneClick(ctx context.Context, url string) error {
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, url,
		strings.NewReader("List-Unsubscribe=One-Click"))
	if err != nil {
		return err
	}
	httpReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	// Go's default User-Agent ("Go-http-client/1.1") is on every WAF's bot
	// list, and a one-click endpoint is exactly the sort of thing a WAF
	// guards, a browser-shaped one gets through the same door a person
	// clicking the link would.
	httpReq.Header.Set("User-Agent", "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "+
		"(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36")
	res, err := unsubscribeClient.Do(httpReq)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return fmt.Errorf("list host said %s", res.Status)
	}
	return nil
}
