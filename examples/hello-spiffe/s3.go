package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/s3"
)

// useS3 shows a workload using AWS without keys. On EKS, Pod Identity gives the
// server's service account a role, and the SDK finds its credentials by itself.
// It retries until it succeeds, and never stops the server from serving.
func useS3(ctx context.Context, bucket string) {
	for {
		err := s3RoundTrip(ctx, bucket)
		if err == nil {
			slog.Info("used S3", "bucket", bucket)
			return
		}
		if ctx.Err() == nil {
			slog.Error("S3 failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(10 * time.Second):
		}
	}
}

// s3RoundTrip writes an object and reads it back.
func s3RoundTrip(ctx context.Context, bucket string) error {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	cfg, err := config.LoadDefaultConfig(ctx)
	if err != nil {
		return err
	}
	client := s3.NewFromConfig(cfg)
	key := aws.String("last-started")
	want := time.Now().UTC().Format(time.RFC3339Nano)
	if _, err := client.PutObject(ctx, &s3.PutObjectInput{
		Bucket: &bucket, Key: key, Body: strings.NewReader(want),
	}); err != nil {
		return fmt.Errorf("writing: %w", err)
	}
	obj, err := client.GetObject(ctx, &s3.GetObjectInput{Bucket: &bucket, Key: key})
	if err != nil {
		return fmt.Errorf("reading: %w", err)
	}
	defer obj.Body.Close()
	got, err := io.ReadAll(io.LimitReader(obj.Body, 1<<10))
	if err != nil {
		return fmt.Errorf("reading: %w", err)
	}
	if string(got) != want {
		return errors.New("read back something other than what was written")
	}
	return nil
}
