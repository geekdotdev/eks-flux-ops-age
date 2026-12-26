package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Stands in for the two services involved on EKS: the Pod Identity agent, which
// swaps the pod's token for credentials, and S3.
func TestS3WithPodIdentity(t *testing.T) {
	agent := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "pod-token" {
			http.Error(w, "bad token", http.StatusForbidden)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"AccessKeyId":"ROLEKEY","SecretAccessKey":"s","Token":"session","Expiration":"`+
			time.Now().Add(time.Hour).UTC().Format(time.RFC3339)+`"}`)
	}))
	defer agent.Close()

	objects := map[string]string{}
	bucket := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.Contains(r.Header.Get("Authorization"), "Credential=ROLEKEY/") ||
			r.Header.Get("X-Amz-Security-Token") != "session" {
			http.Error(w, "not signed with the role", http.StatusForbidden)
			return
		}
		if r.Method == http.MethodPut {
			body, _ := io.ReadAll(r.Body)
			objects[r.Host+r.URL.Path] = string(body)
			return
		}
		_, _ = io.WriteString(w, objects[r.Host+r.URL.Path])
	}))
	defer bucket.Close()

	token := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(token, []byte("pod-token"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, value := range map[string]string{
		// What EKS adds to the pod.
		"AWS_REGION":                             "us-west-2",
		"AWS_CONTAINER_CREDENTIALS_FULL_URI":     agent.URL,
		"AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE": token,
		// Sends the request to the stand-in, and ignores this machine's own setup.
		"AWS_ENDPOINT_URL_S3":         bucket.URL,
		"AWS_CONFIG_FILE":             os.DevNull,
		"AWS_SHARED_CREDENTIALS_FILE": os.DevNull,
		"AWS_EC2_METADATA_DISABLED":   "true",
		"AWS_MAX_ATTEMPTS":            "1",
		"AWS_PROFILE":                 "",
		"AWS_ACCESS_KEY_ID":           "",
		"AWS_SECRET_ACCESS_KEY":       "",
	} {
		t.Setenv(name, value)
	}

	// An IP address as the endpoint, so the SDK puts the bucket in the path.
	if err := s3RoundTrip(context.Background(), "test-bucket"); err != nil {
		t.Fatal(err)
	}
	if len(objects) != 1 {
		t.Fatalf("stored %d objects, want 1", len(objects))
	}

	if err := os.WriteFile(token, []byte("another-pod"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := s3RoundTrip(context.Background(), "test-bucket"); err == nil {
		t.Fatal("worked without the pod's token")
	}
}
