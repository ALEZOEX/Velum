package geodata

import (
	"bytes"
	"context"
	"encoding/json"
	"time"
)

// Both the authenticated desktop API and Android JNI select targets by catalog ID.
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
	return ManageRevision(ctx, dir, id, "")
}

// ManageRevision lists or installs only the selected snapshot. No selection
// is persisted in the cache. An empty id is strictly read-only.
func ManageRevision(ctx context.Context, dir, id, revision string) ([]byte, error) {
	return manage(ctx, dir, id, revision, nil)
}

// Import installs only the exact current catalog revision, without fetching.
// Even an empty or malformed file must never select the online update path.
func Import(ctx context.Context, dir, id string, raw []byte) ([]byte, error) {
	return importRevision(ctx, dir, id, "", raw)
}

func importRevision(ctx context.Context, dir, id, revision string, raw []byte) ([]byte, error) {
	if id == "" {
		return nil, ErrUnknown
	}
	if len(raw) == 0 {
		return nil, ErrIntegrity
	}
	return manage(ctx, dir, id, revision, raw)
}

type verifiedFile struct {
	target Entry
	raw    []byte
}

func verifyFile(src source, raw []byte) (*verifiedFile, error) {
	if !src.validPin() || len(raw) != src.Size {
		return nil, ErrIntegrity
	}
	data := bytes.Clone(raw)
	if _, err := src.parse(data); err != nil {
		return nil, err
	}
	return &verifiedFile{target: src.Entry, raw: data}, nil
}

func manage(ctx context.Context, dir, id, revision string, raw []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	targets, previous := revisionCatalog(revision)
	if targets == nil {
		return nil, ErrUnknown
	}
	target, ok := findSource(targets, id)
	slot := inventorySlot
	if id != "" {
		slot = updateSlot
		if !ok {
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
	// Reject bad input before creating a cache or accepting a cache hit.
	var file *verifiedFile
	if raw != nil {
		var err error
		file, err = verifyFile(target, raw)
		if err != nil {
			return nil, err
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	store, err := New(dir)
	if err != nil {
		return nil, err
	}
	return store.manageFile(ctx, id, targets, previous, file)
}

func (s *Store) manage(ctx context.Context, id string, targets []source, previous history) ([]byte, error) {
	return s.manageFile(ctx, id, targets, previous, nil)
}

func (s *Store) manageFile(ctx context.Context, id string, targets []source, previous history, file *verifiedFile) ([]byte, error) {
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
		if _, err := s.install(ctx, target, file); err != nil {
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
