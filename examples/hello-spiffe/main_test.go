package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/spiffe/go-spiffe/v2/spiffeid"
)

const (
	serverID = "spiffe://test.internal/ns/hello-spiffe/sa/server"
	clientID = "spiffe://test.internal/ns/hello-spiffe/sa/client"
	otherID  = "spiffe://test.internal/ns/hello-spiffe/sa/other"
	secret   = "the-secret-greeting"
)

type testCA struct {
	t    *testing.T
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

func newKey(t *testing.T) *ecdsa.PrivateKey {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func newCA(t *testing.T) *testCA {
	t.Helper()
	key := newKey(t)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test-ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return &testCA{t, cert, key}
}

// issue writes tls.crt, tls.key and ca.crt to dir, as the CSI driver does:
// one URI SAN and no DNS names.
func (ca *testCA) issue(dir, id string, serial int64) fileSource {
	ca.t.Helper()
	uri, err := url.Parse(id)
	if err != nil {
		ca.t.Fatal(err)
	}
	key := newKey(ca.t)
	der, err := x509.CreateCertificate(rand.Reader, &x509.Certificate{
		SerialNumber: big.NewInt(serial), URIs: []*url.URL{uri},
		NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour),
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		ca.t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		ca.t.Fatal(err)
	}
	for name, block := range map[string]*pem.Block{
		"tls.crt": {Type: "CERTIFICATE", Bytes: der},
		"tls.key": {Type: "PRIVATE KEY", Bytes: keyDER},
		"ca.crt":  {Type: "CERTIFICATE", Bytes: ca.cert.Raw},
	} {
		if err := os.WriteFile(filepath.Join(dir, name), pem.EncodeToMemory(block), 0o600); err != nil {
			ca.t.Fatal(err)
		}
	}
	return fileSource{dir: dir}
}

// startServer runs the real handler and TLS config, allowing only clientID.
func startServer(t *testing.T, certs fileSource) (addr, greetingFile string) {
	t.Helper()
	greetingFile = filepath.Join(t.TempDir(), "greeting")
	if err := os.WriteFile(greetingFile, []byte(secret), 0o600); err != nil {
		t.Fatal(err)
	}
	// Not httptest's TLS server: that adds a certificate of its own.
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{
		Handler:   greetingHandler(greetingFile),
		TLSConfig: serverTLS(certs, spiffeid.RequireFromString(clientID)),
		ErrorLog:  slog.NewLogLogger(slog.DiscardHandler, slog.LevelError),
	}
	go func() { _ = srv.ServeTLS(listener, "", "") }()
	t.Cleanup(func() { _ = srv.Close() })
	return "https://" + listener.Addr().String(), greetingFile
}

func get(certs fileSource, peer, addr string) (body string, serial int64, err error) {
	resp, err := httpClient(certs, spiffeid.RequireFromString(peer)).Get(addr)
	if err != nil {
		return "", 0, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	return string(b), resp.TLS.PeerCertificates[0].SerialNumber.Int64(), err
}

func TestMutualTLS(t *testing.T) {
	ca, otherCA := newCA(t), newCA(t)
	addr, _ := startServer(t, ca.issue(t.TempDir(), serverID, 10))

	tests := []struct {
		name  string
		certs fileSource
		peer  string
		ok    bool
	}{
		{"expected client", ca.issue(t.TempDir(), clientID, 20), serverID, true},
		{"client with another identity", ca.issue(t.TempDir(), otherID, 21), serverID, false},
		{"client from another CA", otherCA.issue(t.TempDir(), clientID, 22), serverID, false},
		{"server isn't who the client expects", ca.issue(t.TempDir(), clientID, 23), otherID, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			body, _, err := get(tt.certs, tt.peer, addr)
			if tt.ok && (err != nil || body != secret) {
				t.Fatalf("got %q, %v; want the greeting", body, err)
			}
			if !tt.ok && err == nil {
				t.Fatal("request succeeded; want it refused")
			}
		})
	}
}

func TestServerRefusesClientWithoutCertificate(t *testing.T) {
	ca := newCA(t)
	addr, _ := startServer(t, ca.issue(t.TempDir(), serverID, 10))
	client := httpClient(ca.issue(t.TempDir(), clientID, 20), spiffeid.RequireFromString(serverID))
	transport := client.Transport.(*http.Transport)
	transport.TLSClientConfig.GetClientCertificate = nil
	if resp, err := client.Get(addr); err == nil {
		resp.Body.Close()
		t.Fatal("request succeeded; want it refused")
	}
}

func TestRenewedCertificateAndSecretNeedNoRestart(t *testing.T) {
	ca := newCA(t)
	serverDir := t.TempDir()
	addr, greetingFile := startServer(t, ca.issue(serverDir, serverID, 10))
	client := ca.issue(t.TempDir(), clientID, 20)

	if _, serial, err := get(client, serverID, addr); err != nil || serial != 10 {
		t.Fatalf("before renewal: serial %d, %v", serial, err)
	}
	ca.issue(serverDir, serverID, 11)
	if err := os.WriteFile(greetingFile, []byte("changed"), 0o600); err != nil {
		t.Fatal(err)
	}
	body, serial, err := get(client, serverID, addr)
	if err != nil || serial != 11 || body != "changed" {
		t.Fatalf("after renewal: serial %d, body %q, %v", serial, body, err)
	}
}

func TestSecretIsNotLogged(t *testing.T) {
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, nil)))
	t.Cleanup(func() { slog.SetDefault(previous) })

	ca := newCA(t)
	addr, _ := startServer(t, ca.issue(t.TempDir(), serverID, 10))
	client := httpClient(ca.issue(t.TempDir(), clientID, 20), spiffeid.RequireFromString(serverID))
	if err := fetch(t.Context(), client, addr); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(logs.String(), "got greeting") || strings.Contains(logs.String(), secret) {
		t.Fatalf("unexpected logs:\n%s", logs.String())
	}
}

func TestHealth(t *testing.T) {
	greeting := filepath.Join(t.TempDir(), "greeting")
	if err := os.WriteFile(greeting, []byte(secret), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, tt := range []struct {
		name  string
		certs fileSource
		want  int
	}{
		{"ready", newCA(t).issue(t.TempDir(), serverID, 10), http.StatusOK},
		{"no certificate", fileSource{dir: t.TempDir()}, http.StatusServiceUnavailable},
	} {
		t.Run(tt.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			healthHandler(tt.certs, greeting).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
			if rec.Code != tt.want {
				t.Fatalf("got %d, want %d", rec.Code, tt.want)
			}
		})
	}
}
