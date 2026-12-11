package imapdrv

import (
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"math/big"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"mailbox/internal/sync/mailsync"
)

// A server that greets, accepts LOGIN and then goes silent, the shape that
// froze a real account for six hours on 2026-09-15: one APPEND answered by
// nothing, its Wait parked on a socket that never speaks again. cmdCap must
// make the Driver give up instead.
func TestAppendGivesUpWhenServerGoesSilent(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go serveSilent(ln, t)
	oldCap := cmdCap
	cmdCap = 500 * time.Millisecond
	defer func() { cmdCap = oldCap }()

	d, err := Dial(Config{
		Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port,
		Username: "u", Password: "p",
		TLS: &tls.Config{InsecureSkipVerify: true}, // a self-signed fake server
	})
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer d.Close()

	start := time.Now()
	if _, err := d.Append(t.Context(), "Sent", nil, []byte("Subject: x\r\n\r\nbody")); err == nil {
		t.Fatal("append against a silent server returned no error")
	}
	if elapsed := time.Since(start); elapsed > 5*time.Second {
		t.Fatalf("append parked %v instead of giving up at cmdCap", elapsed)
	}
}

func TestAppendRecoversAndRedialsAfterFailure(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	cert := selfSigned(t)
	var appends atomic.Int32
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				tc := tls.Server(conn, &tls.Config{Certificates: []tls.Certificate{cert}})
				defer tc.Close()
				_, _ = tc.Write([]byte("* OK [CAPABILITY IMAP4rev1 UIDPLUS] fake ready\r\n"))
				buf := make([]byte, 4096)
				for {
					n, err := tc.Read(buf)
					if err != nil {
						return
					}
					fields := strings.Fields(string(buf[:n]))
					if len(fields) < 2 {
						continue
					}
					switch fields[1] {
					case "LOGIN":
						_, _ = tc.Write([]byte(fields[0] + " OK logged in\r\n"))
					case "CAPABILITY":
						_, _ = tc.Write([]byte("* CAPABILITY IMAP4rev1 UIDPLUS\r\n" + fields[0] + " OK done\r\n"))
					case "APPEND":
						if appends.Add(1) == 1 {
							// Drop the connection immediately on the first APPEND.
							return
						}
						_, _ = tc.Write([]byte("+ go ahead\r\n"))
						_, _ = tc.Read(buf)
						_, _ = tc.Write([]byte(fields[0] + " OK [APPENDUID 1 42] appended\r\n"))
					case "LOGOUT":
						_, _ = tc.Write([]byte("* BYE\r\n" + fields[0] + " OK\r\n"))
						return
					}
				}
			}()
		}
	}()

	d, err := Dial(Config{
		Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port,
		Username: "u", Password: "p",
		TLS: &tls.Config{InsecureSkipVerify: true},
	})
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer d.Close()

	if _, err := d.Append(t.Context(), "Sent", nil, []byte("Subject: 1\r\n\r\nbody")); err == nil {
		t.Fatal("first append should have failed when server dropped connection")
	}
	uid, err := d.Append(t.Context(), "Sent", nil, []byte("Subject: 2\r\n\r\nbody"))
	if err != nil {
		t.Fatalf("second append did not recover/redial: %v", err)
	}
	if uid != 42 {
		t.Fatalf("uid = %d, want 42", uid)
	}
}

func TestWatchUnblocksOnContextCancelAgainstSilentServer(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go serveSilent(ln, t)
	oldLogout := logoutCap
	logoutCap = 200 * time.Millisecond
	defer func() { logoutCap = oldLogout }()

	d, err := Dial(Config{
		Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port,
		Username: "u", Password: "p",
		TLS: &tls.Config{InsecureSkipVerify: true},
	})
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer d.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	start := time.Now()
	err = d.Watch(ctx, "INBOX", make(chan mailsync.Event, 1))
	if err == nil {
		t.Fatal("Watch returned nil on cancelled context")
	}
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		t.Fatalf("Watch hung %v on cancelled context against silent server", elapsed)
	}
}

// serveSilent speaks just enough IMAP for Dial to get through, greeting,
// LOGIN, CAPABILITY, and then goes silent on APPEND: no continuation, no
// tagged response, nothing. That silence is the whole point of this server.
func serveSilent(ln net.Listener, t *testing.T) {
	cert := selfSigned(t)
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer conn.Close()
			tc := tls.Server(conn, &tls.Config{Certificates: []tls.Certificate{cert}})
			defer tc.Close()
			if _, err := tc.Write([]byte("* OK [CAPABILITY IMAP4rev1] fake ready\r\n")); err != nil {
				return
			}
			buf := make([]byte, 4096)
			for {
				n, err := tc.Read(buf)
				if err != nil {
					return
				}
				fields := strings.Fields(string(buf[:n]))
				if len(fields) < 2 {
					continue
				}
				switch fields[1] {
				case "LOGIN":
					tc.Write([]byte(fields[0] + " OK logged in\r\n"))
				case "CAPABILITY":
					tc.Write([]byte("* CAPABILITY IMAP4rev1\r\n" + fields[0] + " OK done\r\n"))
					// APPEND gets silence, no continuation, no reply.
				}
			}
		}()
	}
}

// selfSigned is the one certificate the fake server needs.
func selfSigned(t *testing.T) tls.Certificate {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, &tmpl, &tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}
