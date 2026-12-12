package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"runtime"

	"velum/daemon/geodata"
)

// Never use a request-provided path, the cwd or a privileged user's HOME.
// SCM and older systemd units can still use the per-process private cache.
func geoDirectory(mode, scratch string) string {
	if runtime.GOOS == "linux" && mode == "systemd" && os.Getenv("CACHE_DIRECTORY") == "/var/cache/velum-geodata" {
		return "/var/cache/velum-geodata"
	}
	if mode == "console" && (runtime.GOOS == "windows" || os.Geteuid() != 0) {
		if root, err := os.UserCacheDir(); err == nil && filepath.IsAbs(root) {
			return filepath.Join(root, "velum-geodata")
		}
	}
	return filepath.Join(scratch, "geo")
}

// Called after the bearer check. A read may verify files, never fetch them.
func (s *service) handleGeo(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID string `json:"id"`
	}
	switch r.Method {
	case http.MethodGet:
	case http.MethodPost:
		if decodeBody(w, r, &req) != nil || req.ID == "" {
			geoError(w, 400, "Укажите идентификатор базы")
			return
		}
	default:
		w.Header().Set("Allow", "GET, POST")
		geoError(w, 405, "Недопустимый метод")
		return
	}
	body, err := geodata.Manage(r.Context(), s.geoDir, req.ID)
	switch {
	case err == nil:
		_, _ = w.Write(body)
	case errors.Is(err, geodata.ErrUnknown):
		geoError(w, 400, "Неизвестная база маршрутизации")
	case errors.Is(err, geodata.ErrCache):
		geoError(w, 500, "Защищённый каталог геобаз недоступен")
	case errors.Is(err, geodata.ErrIntegrity):
		geoError(w, 502, "Проверка содержимого базы не пройдена")
	default:
		geoError(w, 502, "Не удалось обновить базу. Проверьте подключение и повторите попытку")
	}
}
func geoError(w http.ResponseWriter, code int, message string) {
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
}
