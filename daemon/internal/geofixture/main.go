// Command geofixture stages exact catalog files before the isolated Linux
// packet test. The test namespace itself has no route to the Internet.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"time"

	"velum/daemon/geodata"
)

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: geofixture ABSOLUTE_PRIVATE_CACHE")
	}
	cache, err := geodata.New(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	for _, id := range []string{"geoip:ru", "geosite:epicgames"} {
		if err := cache.Update(ctx, id); err != nil {
			log.Fatalf("%s: %v", id, err)
		}
		if !cache.Installed(ctx, id) {
			log.Fatal("unverified fixture: ", id)
		}
		fmt.Println("Verified", id, geodata.Version)
	}
}
