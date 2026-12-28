//go:build linux

package main

import (
	"context"
	"errors"
	"testing"
)

func TestGuardFailedReadDuringTunnelLoss(t *testing.T) {
	// Losing the link changes the journal interpretation even when the
	// record on disk is unchanged. No real nft or netlink calls are needed.
	for _, tc := range []struct {
		after, state, filter string
	}{
		{"selected", "selected", "unavailable"},
		{"stale", "unconfirmed", "unconfirmed"},
	} {
		t.Run(tc.after, func(t *testing.T) {
			linkState := "selected"
			snapshot := func() (string, *guardRecord) {
				return linkState, &guardRecord{Checksum: "same-record"}
			}
			read := func(context.Context) (string, error) {
				linkState = tc.after
				return "", errors.New("listing unavailable")
			}
			state, filter := compareGuard(t.Context(), snapshot, read)
			if state != tc.state || filter != tc.filter {
				t.Fatalf("after %s: got %s/%s, want %s/%s", tc.after, state, filter, tc.state, tc.filter)
			}
		})
	}
}
