package geodata

import (
	"context"
	"encoding/json"
	"time"
)

// Both the authenticated desktop API and Android JNI expose only catalog IDs.
// Serialize updates even when JNI creates separate Store handles. Bound
// inventory scans separately so a stalled download never blocks local reads.
var (
	updateSlot    = make(chan struct{}, 1)
	inventorySlot = make(chan struct{}, 1)
)

type inventoryItem struct {
	Entry
	Installed        bool   `json:"installed"`
	UpdateAvailable  bool   `json:"updateAvailable"`
	InstalledVersion string `json:"installedVersion,omitempty"`
	InstalledSHA256  string `json:"installedSha256,omitempty"`
	LocalError       string `json:"localError,omitempty"`
}

// Manage lists local installations when id is empty. A caller that opted in
// to upgrades can submit the same ID for each installed, updatable entry.
func Manage(ctx context.Context, dir string, id string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	slot := inventorySlot
	if id != "" {
		slot = updateSlot
		if _, ok := Lookup(id); !ok {
			return nil, ErrUnknown
		}
	}
	select {
	case slot <- struct{}{}:
		defer func() { <-slot }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	store, err := New(dir)
	if err != nil {
		return nil, err
	}
	return store.manage(ctx, id, catalog[:], previousCatalog)
}

func (s *Store) manage(ctx context.Context, id string, targets []source, previous history) ([]byte, error) {
	// Complete the cancellable inventory scan before publishing an update.
	// A timeout scanning an unrelated dataset must not turn a commit into
	// a reported failure.
	entries := make([]inventoryItem, len(targets))
	requested := -1
	for i, target := range targets {
		if target.ID == id {
			requested = i
			continue
		}
		_, active, err := s.active(ctx, target, previous[target.ID]...)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		entries[i] = inventoryItem{Entry: target.Entry}
		switch err {
		case nil:
			entries[i] = installedItem(target.Entry, active)
		case ErrNotInstalled:
			// A missing file is normal. Expose only fixed error codes for
			// other failures, never paths, source bytes or upstream errors.
		case ErrCache:
			entries[i].LocalError = "cache"
		case ErrIntegrity:
			entries[i].LocalError = "integrity"
		case ErrInvalid:
			entries[i].LocalError = "invalid"
		default:
			return nil, err
		}
	}
	if id != "" {
		if requested < 0 {
			return nil, ErrUnknown
		}
		target := targets[requested]
		if err := s.update(ctx, target); err != nil {
			return nil, err
		}
		entries[requested] = installedItem(target.Entry, target.Entry)
	}
	return json.Marshal(map[string]any{"entries": entries})
}

func installedItem(target, active Entry) inventoryItem {
	return inventoryItem{
		Entry: target, Installed: true, UpdateAvailable: target.SHA256 != active.SHA256,
		InstalledVersion: active.Version, InstalledSHA256: active.SHA256,
	}
}
