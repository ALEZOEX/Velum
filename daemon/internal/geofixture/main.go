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
		ids = append(ids, "geosite:riot", "geosite:xbox", "geosite:playstation", "geosite:steam")
		args = args[1:]
	}
	if len(args) != 1 || !filepath.IsAbs(args[0]) {
		return "", nil, fmt.Errorf("usage: geofixture [--cache-paths] [--games] ABSOLUTE_PRIVATE_CACHE")
	}
	return args[0], ids, nil
}

func main() {
	args := os.Args[1:]
	pathsOnly := len(args) > 0 && args[0] == "--cache-paths"
	if pathsOnly {
		args = args[1:]
	}
	dir, ids, err := fixtureArgs(args)
	if err != nil {
		log.Fatal(err)
	}
	cache, err := geodata.New(dir)
	if err != nil {
		log.Fatal(err)
	}
	if pathsOnly {
		paths, err := cachePaths(dir, ids)
		if err != nil {
			log.Fatal(err)
		}
		for _, path := range paths {
			fmt.Println(path)
		}
		return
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

// List only the current pins. Never archive the directory or a glob.
func cachePaths(dir string, ids []string) ([]string, error) {
	paths := make([]string, 0, len(ids))
	for _, id := range ids {
		entry, ok := geodata.Lookup(id)
		if !ok {
			return nil, geodata.ErrUnknown
		}
		paths = append(paths, filepath.Join(dir, entry.SHA256+".json"))
	}
	return paths, nil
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
