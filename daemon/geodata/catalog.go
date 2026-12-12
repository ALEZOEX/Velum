// Package geodata verifies the fixed Velum catalog of sing-box source rule sets.
// Only the metadata and the three permitted Epic regexes ship with Velum.
package geodata

import (
	"errors"
	"strings"
)

const (
	// Version is the immutable source revision in MetaCubeX/meta-rules-dat.
	Version  = "45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088"
	MaxSize  = 2 << 20 // bytes per source file
	MaxRules = 65536   // entries, before removing duplicates
)

// Entry is safe to return over the API. Count is the normalized entry count.
type Entry struct {
	ID      string `json:"id"`
	Version string `json:"version"`
	SHA256  string `json:"sha256"`
	Size    int    `json:"size"`
	Count   int    `json:"count"`
}

type source struct {
	Entry
	// Require a known member of the IP or domain suffix list.
	probe string
}

// Source and upstream licensing: https://github.com/MetaCubeX/meta-rules-dat
// Review the full revision, sizes, digests, counts, probes and allowed fields
// together. Never substitute the moving sing branch if a pin disappears.
var catalog = [...]source{
	{Entry{"geoip:ru", Version, "96acc395e0631067ffc3e4a98b64698f3fc32388afb18066bcbb21eec51f1536", 732437, 25473}, "2.16.20.0/23"},
	{Entry{"geoip:telegram", Version, "f1a14b499ac915d678bccdd9124e9a99868b8d169fd55a8321542c51dc7568b3", 400, 12}, "91.105.192.0/23"},
	{Entry{"geosite:category-ru", Version, "c93e123ec1bd07c58cd58fea3ea7d4bd47f163f1a30a7904796c99a3b441fb5b", 30463, 1180}, "vk.com"},
	{Entry{"geosite:discord", Version, "c8c466be048b74e15da1f62389a5c5692081b25dcbf6860d3954309f61e33e68", 906, 28}, "discord.com"},
	{Entry{"geosite:epicgames", Version, "ad5cd738e35870e0badd74c19d663c8038bf5fe8e5d9bef0cc93558c273fb5e6", 1089, 33}, "epicgames.com"},
	{Entry{"geosite:github", Version, "fa2228474b14254cf7869c48cf16ee4fdcf276c4348b228d2b8e5cb5cfe059f9", 2761, 66}, "github.com"},
	{Entry{"geosite:steam", Version, "2bd04a45e29aa2ce25f568083c6ed85272b354dba0c1a1281a8a5cfa83632d5f", 2081, 61}, "steamcommunity.com"},
	{Entry{"geosite:telegram", Version, "54a7fc8bdae3b55473763208cbe0e1bcbdc84336d0671d329e587fcf75489d5c", 564, 21}, "telegram.org"},
	{Entry{"geosite:twitch", Version, "8ebd9b55e20aa57c4f1eef75d7432574ea7a737cd211e4c2fe8094cdf58bc693", 1395, 35}, "twitch.tv"},
	{Entry{"geosite:yandex", Version, "f8d186641ef0244fc6ab5140c3e8e81fd91560c991b6891f002fff1c35469f25", 3949, 155}, "yandex.ru"},
	{Entry{"geosite:youtube", Version, "d184b8c982701daabd1a9256fba5eb06abca9613373e23fba98419c9ed776fa3", 4437, 178}, "youtube.com"},
}

// Catalog returns an independent snapshot of the approved metadata.
func Catalog() []Entry {
	result := make([]Entry, len(catalog))
	for i, src := range catalog {
		result[i] = src.Entry
	}
	return result
}

// Lookup accepts exact, case-sensitive identifiers such as "geoip:ru".
func Lookup(id string) (Entry, bool) {
	src, ok := lookup(id)
	return src.Entry, ok
}

func lookup(id string) (source, bool) {
	for _, src := range catalog {
		if id == src.ID {
			return src, true
		}
	}
	return source{}, false
}

// Only the private, matched catalog record can supply the request path.
func (s source) url() string {
	return "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/" + s.Version + "/geo/" + strings.Replace(s.ID, ":", "/", 1) + ".json"
}

var (
	ErrUnknown   = errors.New("unknown geodata ID")
	ErrIntegrity = errors.New("geodata size or SHA-256 mismatch")
	ErrInvalid   = errors.New("invalid or unsupported geodata")
)
