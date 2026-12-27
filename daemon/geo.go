package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"

	"velum/daemon/geodata"
	"velum/daemon/profile"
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
	var id, revision string
	switch r.Method {
	case http.MethodGet:
		query, err := url.ParseQuery(r.URL.RawQuery)
		if err != nil || (len(query) != 0 && (len(query) != 1 || len(query["revision"]) != 1)) {
			geoError(w, 400, "Некорректная версия геобаз")
			return
		}
		revision = query.Get("revision")
	case http.MethodPost:
		raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, geodata.MaxManageRequest))
		if err != nil || r.URL.RawQuery != "" {
			geoError(w, 400, "Некорректный запрос обновления базы")
			return
		}
		id, revision, err = geodata.DecodeManageRequest(raw)
		if err != nil || id == "" {
			geoError(w, 400, "Укажите идентификатор базы")
			return
		}
	default:
		w.Header().Set("Allow", "GET, POST")
		geoError(w, 405, "Недопустимый метод")
		return
	}
	body, err := geodata.ManageRevision(r.Context(), s.geoDir, id, revision)
	writeGeoResult(w, body, err, "Не удалось обновить базу. Проверьте подключение и повторите попытку")
}

func (s *service) handleGeoImport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		geoError(w, http.StatusMethodNotAllowed, "Недопустимый метод")
		return
	}
	if r.URL.RawQuery != "" {
		geoError(w, 400, "Укажите версию геобаз в теле запроса")
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, geodata.MaxImportRequest))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			geoError(w, http.StatusRequestEntityTooLarge, "Превышен размер запроса импорта")
		} else {
			geoError(w, http.StatusBadRequest, "Не удалось прочитать запрос импорта")
		}
		return
	}
	body, err := geodata.ImportRequest(r.Context(), s.geoDir, raw)
	if errors.Is(err, geodata.ErrInvalid) {
		geoError(w, http.StatusBadRequest, "Некорректный запрос импорта базы")
		return
	}
	writeGeoResult(w, body, err, "Не удалось импортировать базу")
}

func writeGeoResult(w http.ResponseWriter, body []byte, err error, fallback string) {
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
		geoError(w, 502, fallback)
	}
}
func geoError(w http.ResponseWriter, code int, message string) {
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
}

// UnmarshalJSON preserves decodeBody's strict field checks while the original
// JSON is still available for checking the Geo selector on both desktop OSes.
func (req *ConnectRequest) UnmarshalJSON(body []byte) error {
	type wire ConnectRequest
	d := json.NewDecoder(bytes.NewReader(body))
	d.DisallowUnknownFields()
	if err := d.Decode((*wire)(req)); err != nil {
		return err
	}
	if !profile.ValidGeoSelection(body) {
		return geodata.ErrInvalid
	}
	return nil
}
