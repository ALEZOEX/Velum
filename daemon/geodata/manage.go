package geodata

import (
	"context"
	"encoding/json"
	"time"
)

// Both the authenticated desktop API and Android JNI expose only catalog IDs.
// A list request never downloads anything. Serialize updates even when JNI
// creates separate Store handles for the same private directory.
var manageSlot = make(chan struct{}, 1)

type inventoryItem struct {
	Entry
	Installed bool `json:"installed"`
}

func Manage(ctx context.Context, dir string, id string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	if id != "" {
		if _, ok := Lookup(id); !ok {
			return nil, ErrUnknown
		}
	}
	select {
	case manageSlot <- struct{}{}:
		defer func() { <-manageSlot }()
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
	if id != "" {
		if err := store.Update(ctx, id); err != nil {
			return nil, err
		}
	}
	entries := make([]inventoryItem, 0, len(catalog))
	for _, e := range Catalog() {
		installed := store.Installed(ctx, e.ID)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if e.ID == id && !installed {
			return nil, ErrIntegrity
		}
		entries = append(entries, inventoryItem{e, installed})
	}
	return json.Marshal(map[string]any{"entries": entries})
}
