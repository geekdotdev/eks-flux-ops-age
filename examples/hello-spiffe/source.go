package main

import (
	"path/filepath"
	"time"

	"github.com/spiffe/go-spiffe/v2/bundle/x509bundle"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"github.com/spiffe/go-spiffe/v2/svid/x509svid"
)

// fileSource provides this workload's certificate and the CA bundle from the
// files csi-driver-spiffe mounts. go-spiffe asks for them on every handshake
// and they are read each time, so renewed certificates need no restart.
type fileSource struct{ dir string }

func (s fileSource) GetX509SVID() (*x509svid.SVID, error) {
	var svid *x509svid.SVID
	var err error
	// A renewal between reading the two files gives a mismatched pair: retry.
	for range 3 {
		svid, err = x509svid.Load(filepath.Join(s.dir, "tls.crt"), filepath.Join(s.dir, "tls.key"))
		if err == nil {
			return svid, nil
		}
		time.Sleep(20 * time.Millisecond)
	}
	return nil, err
}

// GetX509BundleForTrustDomain returns the CA only for our own trust domain.
func (s fileSource) GetX509BundleForTrustDomain(td spiffeid.TrustDomain) (*x509bundle.Bundle, error) {
	svid, err := s.GetX509SVID()
	if err != nil {
		return nil, err
	}
	bundle, err := x509bundle.Load(svid.ID.TrustDomain(), filepath.Join(s.dir, "ca.crt"))
	if err != nil {
		return nil, err
	}
	return bundle.GetX509BundleForTrustDomain(td)
}
