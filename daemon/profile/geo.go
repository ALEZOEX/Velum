package profile

import (
	"context"
	"errors"
	"fmt"
	"velum/daemon/geodata"
)

func geoID(r RouteRule) (string, error) {
	id := r.Type + ":" + r.Value
	if _, ok := geodata.Lookup(id); !ok {
		return "", errors.New("Неизвестная база GeoIP или GeoSite")
	}
	return id, nil
}

// LoadGeo runs before a handover. Never accept paths, downloaded bytes or
// precompiled data in a connection request. Reload on every new generation.
func (s *ConnectionSettings) LoadGeo(ctx context.Context, dir string) error {
	s.sets = nil
	if s.RouteMode != "rules" {
		return nil
	}
	var store *geodata.Store
	var sets map[string]geodata.Set
	for _, rule := range s.Rules {
		if rule.Type != "geoip" && rule.Type != "geosite" {
			continue
		}
		id, err := geoID(rule)
		if err != nil {
			return err
		}
		if _, found := sets[id]; found {
			continue
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if store == nil {
			store, err = geodata.New(dir)
			if err != nil {
				return errors.New("Защищённый каталог геобаз недоступен")
			}
			sets = make(map[string]geodata.Set)
		}
		set, err := store.LoadRevision(ctx, id, s.GeoRevision)
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return fmt.Errorf("Установите или обновите базу %s в настройках маршрутизации", id)
		}
		sets[id] = set
	}
	s.sets = sets
	return nil
}
