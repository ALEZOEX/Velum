//go:build unix

package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

const (
	bundleName     = "velum-geo-bundle.json"
	maxBundleItems = 64
	maxBundleBytes = 2 << 20
)

type exportFile struct {
	name string
	data []byte
}

func encodeBundle(files []exportFile) ([]byte, error) {
	if len(files) == 0 || len(files) > maxBundleItems {
		return nil, errors.New("invalid bundle item count")
	}
	items := []string{"velum-geo-v1"}
	for _, file := range files {
		// json.Marshal would silently replace invalid bytes, breaking the pin.
		if !utf8.Valid(file.data) {
			return nil, fmt.Errorf("%s: invalid UTF-8", file.name)
		}
		items = append(items, string(file.data))
	}
	data, err := json.Marshal(items)
	if err != nil {
		return nil, err
	}
	if len(data) > maxBundleBytes {
		return nil, errors.New("encoded bundle exceeds 2 MiB")
	}
	return data, nil
}

// Publish only complete files, without replacing existing names. Keep the
// temporary links until the end so rollback can check file identity.
func publishBundle(out *os.File, files []exportFile) error {
	data, err := encodeBundle(files)
	if err != nil {
		return err
	}
	files = append(files, exportFile{bundleName, data})
	if err := publishFiles(out, files); err != nil {
		return err
	}
	for _, file := range files {
		fmt.Printf("%s %x\n", file.name, sha256.Sum256(file.data))
	}
	return nil
}

func publishFiles(out *os.File, files []exportFile) (err error) {
	fd := int(out.Fd())
	temps := make([]string, len(files))
	published := 0
	defer func() {
		for i, tmp := range temps {
			if tmp == "" {
				break
			}
			if published < len(files) && i < published {
				var staged, current unix.Stat_t
				name := files[i].name
				if unix.Fstatat(fd, tmp, &staged, unix.AT_SYMLINK_NOFOLLOW) == nil &&
					unix.Fstatat(fd, name, &current, unix.AT_SYMLINK_NOFOLLOW) == nil &&
					staged.Dev == current.Dev && staged.Ino == current.Ino {
					err = errors.Join(err, unix.Unlinkat(fd, name, 0))
				}
			}
			err = errors.Join(err, unix.Unlinkat(fd, tmp, 0))
		}
	}()
	for i, file := range files {
		tmp := ".geoexport-" + rand.Text()
		if err := write(out, tmp, file.data); err != nil {
			return fmt.Errorf("%s: %w", file.name, err)
		}
		temps[i] = tmp
	}
	for i, file := range files {
		if err := unix.Linkat(fd, temps[i], fd, file.name, 0); err != nil {
			return fmt.Errorf("%s: %w", file.name, err)
		}
		published++
	}
	return nil
}
