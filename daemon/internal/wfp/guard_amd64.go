// Package wfp implements an experimental Windows x64 probe. No daemon,
// installer or application entry point opens a session.
package wfp

import (
	"context"
	"errors"
	"sync"
)

// Guard owns one dynamic BFE session. Its lifetime is independent of the
// tunnel process and of the context used during setup. Do not copy a Guard.
type Guard struct {
	mu     sync.Mutex
	engine engine
}

// Close removes only this session's dynamic objects. A failed close retains
// ownership for retry. A successful close can be repeated safely.
func (g *Guard) Close() error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.engine == nil {
		return nil
	}
	if err := g.engine.close(); err != nil {
		return err
	}
	g.engine = nil
	return nil
}

type engine interface {
	begin() error
	addSubLayer(*subLayer0) error
	addFilter(*filter0) error
	commit() error
	abort() error
	close() error
}

// install takes ownership of an already open dynamic session. Even on
// failure return the owner if teardown fails, so a caller can retry Close.
func install(ctx context.Context, e engine, app *byteBlob, luid uint64, key guid, name *uint16) (*Guard, error) {
	g := &Guard{engine: e}
	if err := configure(ctx, e, app, luid, key, name); err != nil {
		if closeErr := g.Close(); closeErr != nil {
			return g, errors.Join(err, closeErr)
		}
		return nil, err
	}
	return g, nil
}

func configure(ctx context.Context, e engine, app *byteBlob, luid uint64, key guid, name *uint16) (err error) {
	if app == nil || app.size == 0 || app.data == nil || luid == 0 || key == (guid{}) || name == nil {
		return errors.New("invalid WFP probe scope")
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	if err = e.begin(); err != nil {
		return err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, e.abort())
		}
	}()
	if err = ctx.Err(); err != nil {
		return err
	}
	label := displayData{name: name}
	if err = e.addSubLayer(&subLayer0{key: key, display: label, weight: 1}); err != nil {
		return err
	}
	for _, layer := range []guid{connect4, connect6} {
		// In our private sublayer the interface-specific soft permit wins
		// over our own block. No CLEAR_ACTION_RIGHT or global permits.
		// A missing interface still matches the application-only block.
		for _, permit := range []bool{false, true} {
			if err = ctx.Err(); err != nil {
				return err
			}
			f := probeFilter(app, luid, layer, key, label, permit)
			if err = e.addFilter(f); err != nil {
				return err
			}
		}
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	return e.commit()
}
