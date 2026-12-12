package profile

import (
	"cmp"
	"errors"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
)

func sniKey(key string) bool {
	for i := range len(key) {
		if key[i] >= 128 {
			return false
		}
	}
	switch strings.ToLower(key) {
	case "sni", "servername", "server_name", "peer":
		return true
	}
	return false
}

var dnsLabel = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)

func validServerName(value string) bool {
	// An IP can identify a certificate even when TLS sends no SNI extension.
	if ip, err := netip.ParseAddr(value); err == nil {
		return ip.Zone() == ""
	}
	name := strings.TrimSuffix(value, ".")
	if len(name) > 253 {
		return false
	}
	for label := range strings.SplitSeq(name, ".") {
		if !dnsLabel.MatchString(label) {
			return false
		}
	}
	return true
}

// Normalize only TLS names. The transport's Host and the physical server
// address each have their own meaning and must not override this value.
func normalizeSNI(q url.Values) error {
	var explicit, peer string
	for key, values := range q {
		if !sniKey(key) {
			continue
		}
		if len(values) != 1 {
			return errors.New("Повторный параметр SNI")
		}
		q.Del(key)
		value := values[0]
		if value == "" {
			continue
		}
		if !validServerName(value) {
			return errors.New("Некорректное имя сервера TLS")
		}
		target := &explicit
		if strings.EqualFold(key, "peer") {
			target = &peer
		}
		if *target != "" && !strings.EqualFold(*target, value) {
			return errors.New("Противоречивые имена сервера TLS")
		}
		// If aliases only differ by case, make the spelling deterministic.
		if *target == "" || value < *target {
			*target = value
		}
	}
	if name := cmp.Or(explicit, peer); name != "" {
		q.Set("sni", name)
	}
	return nil
}
