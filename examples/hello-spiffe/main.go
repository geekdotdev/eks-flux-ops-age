// hello-spiffe shows two workloads authenticating each other with SPIFFE
// certificates, from either cert-manager's csi-driver-spiffe or SPIRE, and one of
// them reading a secret that Flux decrypted from git. On EKS the server also uses
// an S3 bucket.
//
//	hello-spiffe server   serves a greeting over mutual TLS
//	hello-spiffe client   fetches it in a loop
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"github.com/spiffe/go-spiffe/v2/spiffetls/tlsconfig"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := run(ctx, os.Args[1:]); err != nil {
		slog.Error("exiting", "error", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string) error {
	if len(args) != 1 {
		return errors.New("usage: hello-spiffe server|client")
	}
	// The one SPIFFE ID this process talks to. This check replaces hostname
	// verification: not every issuer puts DNS names in its certificates.
	peer, err := spiffeid.FromString(os.Getenv("PEER_SPIFFE_ID"))
	if err != nil {
		return fmt.Errorf("PEER_SPIFFE_ID: %w", err)
	}
	certs, err := newSource(ctx)
	if err != nil {
		return err
	}

	switch args[0] {
	case "server":
		// Set on EKS only.
		if bucket := os.Getenv("S3_BUCKET"); bucket != "" {
			go useS3(ctx, bucket)
		}
		return serve(ctx, certs, peer, env("GREETING_FILE", "/etc/hello-spiffe/greeting"))
	case "client":
		return poll(ctx, certs, peer, env("SERVER_URL", "https://hello-spiffe-server:8443"))
	default:
		return fmt.Errorf("unknown mode %q", args[0])
	}
}

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func serverTLS(certs source, peer spiffeid.ID) *tls.Config {
	cfg := tlsconfig.MTLSServerConfig(certs, certs, tlsconfig.AuthorizeID(peer))
	// A resumed session would skip the peer check above.
	cfg.SessionTicketsDisabled = true
	return cfg
}

func httpClient(certs source, peer spiffeid.ID) *http.Client {
	return &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: tlsconfig.MTLSClientConfig(certs, certs, tlsconfig.AuthorizeID(peer)),
			// Handshake every time, so each call uses the current certificates.
			DisableKeepAlives: true,
		},
	}
}

// greetingHandler reads the file on every request, so a changed secret is
// picked up without a restart.
func greetingHandler(path string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		greeting, err := os.ReadFile(path)
		if err != nil {
			slog.Error("reading greeting", "error", err)
			http.Error(w, "greeting unavailable", http.StatusInternalServerError)
			return
		}
		slog.Info("served greeting", "peer", r.TLS.PeerCertificates[0].URIs[0].String())
		_, _ = w.Write(greeting)
	})
}

// healthHandler is served without TLS, because kubelet probes have no SVID.
func healthHandler(certs source, greetingFile string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, certErr := certs.GetX509SVID()
		_, secretErr := os.Stat(greetingFile)
		if err := errors.Join(certErr, secretErr); err != nil {
			slog.Error("not ready", "error", err)
			http.Error(w, "not ready", http.StatusServiceUnavailable)
			return
		}
		_, _ = io.WriteString(w, "ok\n")
	})
}

func serve(ctx context.Context, certs source, peer spiffeid.ID, greetingFile string) error {
	api := &http.Server{
		Addr:              ":8443",
		Handler:           greetingHandler(greetingFile),
		TLSConfig:         serverTLS(certs, peer),
		ReadHeaderTimeout: 5 * time.Second,
	}
	health := &http.Server{
		Addr:              ":8080",
		Handler:           healthHandler(certs, greetingFile),
		ReadHeaderTimeout: 5 * time.Second,
	}

	failed := make(chan error, 2)
	go func() { failed <- api.ListenAndServeTLS("", "") }()
	go func() { failed <- health.ListenAndServe() }()
	slog.Info("listening", "mtls", api.Addr, "health", health.Addr, "allowed_peer", peer.String())

	var err error
	select {
	case err = <-failed:
	case <-ctx.Done():
	}
	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return errors.Join(err, api.Shutdown(shutdown), health.Shutdown(shutdown))
}

func poll(ctx context.Context, certs source, peer spiffeid.ID, url string) error {
	client := httpClient(certs, peer)
	tick := time.NewTicker(10 * time.Second)
	defer tick.Stop()
	for {
		if err := fetch(ctx, client, url); err != nil && ctx.Err() == nil {
			slog.Error("request failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
}

// fetch logs who answered and how much, but never the greeting: it's a secret.
func fetch(ctx context.Context, client *http.Client, url string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("server returned %s", resp.Status)
	}
	cert := resp.TLS.PeerCertificates[0]
	slog.Info("got greeting", "bytes", len(body), "peer", cert.URIs[0].String(),
		"serial", cert.SerialNumber.String(), "expires", cert.NotAfter,
		"dns", cert.DNSNames)
	return nil
}
