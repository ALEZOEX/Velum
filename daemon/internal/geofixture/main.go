// Command geofixture stages exact catalog files before the isolated Linux
// packet test. The test namespace itself has no route to the Internet.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	"velum/daemon/geodata"
)

func fixtureArgs(args []string) (string, []string, error) {
	ids := []string{"geoip:ru", "geosite:epicgames"}
	if len(args) == 2 && args[0] == "--games" {
		ids = append(ids, "geosite:riot", "geosite:xbox", "geosite:playstation")
		args = args[1:]
	}
	if len(args) != 1 || !filepath.IsAbs(args[0]) {
		return "", nil, fmt.Errorf("usage: geofixture [--games] ABSOLUTE_PRIVATE_CACHE")
	}
	return args[0], ids, nil
}

func main() {
	dir, ids, err := fixtureArgs(os.Args[1:])
	if err != nil {
		log.Fatal(err)
	}
	cache, err := geodata.New(dir)
	if err != nil {
		log.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	for _, id := range ids {
		if err := updateFixture(ctx, id, cache.UpdateWithRetryHint, time.After); err != nil {
			log.Fatalf("%s: %v", id, err)
		}
		if !cache.Installed(ctx, id) {
			log.Fatal("unverified fixture: ", id)
		}
		fmt.Println("Verified", id, geodata.Version)
	}
}

// All fixtures, including any waits and retries, share main's deadline.
func updateFixture(ctx context.Context, id string, update func(context.Context, string) (bool, error), after func(time.Duration) <-chan time.Time) error {
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		retry, err := update(ctx, id)
		if !retry || attempt == 2 {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-after(time.Second << attempt):
		}
	}
}
