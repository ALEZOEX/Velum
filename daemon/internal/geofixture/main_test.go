package main

import (
	"context"
	"slices"
	"testing"
	"time"

	"velum/daemon/geodata"
)

func TestUpdateFixture(t *testing.T) {
	for _, test := range []struct {
		name     string
		failures int
		want     error
		waits    []time.Duration
	}{
		{"cached", 0, nil, nil},
		{"recovered", 1, nil, []time.Duration{time.Second}},
		{"exhausted", 3, geodata.ErrDownload, []time.Duration{time.Second, 2 * time.Second}},
		{"permanent after outage", 1, geodata.ErrDownload, []time.Duration{time.Second}},
		{"integrity", 0, geodata.ErrIntegrity, nil},
		{"format", 0, geodata.ErrInvalid, nil},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			calls := 0
			update := func(got context.Context, id string) (bool, error) {
				calls++
				if got != ctx || id != "fixture" || calls > 3 {
					t.Fatal("changed context, fixture or exceeded attempts")
				}
				if calls <= test.failures {
					return true, geodata.ErrDownload
				}
				return false, test.want
			}
			var waits []time.Duration
			ready := make(chan time.Time)
			close(ready)
			err := updateFixture(ctx, "fixture", update, func(d time.Duration) <-chan time.Time {
				waits = append(waits, d)
				return ready
			})
			if err != test.want || calls != len(test.waits)+1 || !slices.Equal(waits, test.waits) {
				t.Fatalf("got %v after %d calls, waits %v", err, calls, waits)
			}
		})
	}
}

func TestCancelDuringRetryWait(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	calls := 0
	err := updateFixture(ctx, "fixture", func(context.Context, string) (bool, error) {
		calls++
		return true, geodata.ErrDownload
	}, func(time.Duration) <-chan time.Time {
		cancel()
		return nil
	})
	if err != context.Canceled || calls != 1 {
		t.Fatalf("got %v after %d calls", err, calls)
	}
}

func TestFixtureArgs(t *testing.T) {
	dir := t.TempDir()
	base := []string{"geoip:ru", "geosite:epicgames"}
	for _, test := range []struct {
		args []string
		want []string
	}{
		{[]string{dir}, base},
		{[]string{"--games", dir}, append(base, "geosite:riot", "geosite:xbox", "geosite:playstation", "geosite:steam")},
	} {
		got, ids, err := fixtureArgs(test.args)
		if err != nil || got != dir || !slices.Equal(ids, test.want) {
			t.Fatalf("%q: got %q %v, %v", test.args, got, ids, err)
		}
		for _, id := range ids {
			if _, ok := geodata.Lookup(id); !ok {
				t.Fatalf("unknown catalog fixture %q", id)
			}
		}
	}
	for _, args := range [][]string{
		nil, {""}, {"--games"}, {"--games", "relative"}, {"--game", dir},
		{dir, "--games"}, {"--games", dir, "geosite:unknown"}, {"geosite:unknown", dir},
	} {
		if _, _, err := fixtureArgs(args); err == nil {
			t.Errorf("accepted %q", args)
		}
	}
}
