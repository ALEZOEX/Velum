// Package geodata verifies the fixed Velum catalog of sing-box source rule sets.
// Only the metadata and approved regular expressions ship with Velum.
package geodata

import (
	"errors"
	"regexp"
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
	// An exact, ordered allowlist for this ID and revision only.
	regex []string
}

// Source and upstream licensing: https://github.com/MetaCubeX/meta-rules-dat
// Review the full revision, sizes, digests, counts, probes and allowed fields
// together. Never substitute the moving sing branch if a pin disappears.
var catalog = [...]source{
	{Entry{"geoip:by", Version, "13e6de4e2f2acc2f937f9229fe3a71d74720e047162b9766454b69210cc85d29", 21642, 738}, "5.44.44.0/24", nil},
	{Entry{"geoip:cloudflare", Version, "908c1f04476a5f8599db3f5d988865afc3a96e71ebe2f73440ba28421b88bf72", 23930, 899}, "1.0.0.0/24", nil},
	{Entry{"geoip:cn", Version, "ce2293cbbfcb6f17f6d9ae8a1422e4bb2788dddb8b895f3c5e048ab161dec9c5", 147072, 5431}, "1.1.8.0/24", nil},
	{Entry{"geoip:facebook", Version, "ac593db7c7372cd37b28d80a0be01d20f11b8f9a7613d80ea13f1dc364b5f7c5", 3557, 123}, "31.13.24.0/21", nil},
	{Entry{"geoip:google", Version, "6c4f821a01725e192b23fc8a91b1516331020bdd4dfa26e3657b24be8fca5bda", 209420, 6681}, "1.179.112.0/21", nil},
	{Entry{"geoip:kz", Version, "a0082d38ed15ffa6c94613022bad60645ce5b79a7943ac133a629924ef551993", 69034, 2376}, "2.27.130.0/23", nil},
	{Entry{"geoip:netflix", Version, "7f8b2d9eb9af5df85cdd168d8392efb4c941a46a58ea6e5fa0d103de9d6eb190", 3662, 122}, "9.187.0.0/16", nil},
	{Entry{"geoip:ru", Version, "96acc395e0631067ffc3e4a98b64698f3fc32388afb18066bcbb21eec51f1536", 732437, 25473}, "2.16.20.0/23", nil},
	{Entry{"geoip:telegram", Version, "f1a14b499ac915d678bccdd9124e9a99868b8d169fd55a8321542c51dc7568b3", 400, 12}, "91.105.192.0/23", nil},
	{Entry{"geoip:tr", Version, "99d2a1d18d76ca7e59a16d7358e47b1074ef35b47dc38f54524ad972eefdeac1", 154537, 5519}, "2.17.132.0/22", nil},
	{Entry{"geoip:twitter", Version, "e88a6daed0a94ef74152193227e00ff23e52feaf4f7e65e4863e119ab869a0a1", 618, 20}, "199.59.148.0/22", nil},
	{Entry{"geoip:ua", Version, "e1370b8bc514e3ebef48e1d26a7f61e92f64c65c161ac19993603f54ae9fad99", 222036, 7898}, "2.19.188.0/22", nil},
	{Entry{"geosite:anthropic", Version, "d956bc8d925a5f393df587163149328a2f671569e0bc31c84d9a34da283b118d", 692, 21}, "claude.ai", nil},
	{Entry{"geosite:apple", Version, "ed1ff2370e698ed61d0782c880cd7b9d9d591be44f63517dcc859f152ede9425", 50355, 1671}, "apple.com", nil},
	{Entry{"geosite:category-ads", Version, "9890b3d5b21d0a95cfd847da733e38cd9b6e6d7855d7260791f5e0a438df318d", 25014, 858}, "doubleclick.net", categoryAdsRegex},
	{Entry{"geosite:category-ru", Version, "c93e123ec1bd07c58cd58fea3ea7d4bd47f163f1a30a7904796c99a3b441fb5b", 30463, 1180}, "vk.com", nil},
	{Entry{"geosite:cloudflare", Version, "e35973da4ef475964e261a13e5863bae8559cb954b04dc33952513d9375a491a", 2254, 76}, "cloudflare.com", nil},
	{Entry{"geosite:discord", Version, "c8c466be048b74e15da1f62389a5c5692081b25dcbf6860d3954309f61e33e68", 906, 28}, "discord.com", nil},
	{Entry{"geosite:epicgames", Version, "ad5cd738e35870e0badd74c19d663c8038bf5fe8e5d9bef0cc93558c273fb5e6", 1089, 33}, "epicgames.com", epicRegex[:]},
	{Entry{"geosite:facebook", Version, "d6c2016e1ce1e7103990f03cb562a03d6a84c3f424cb9ea9f5b5eb1c68c261ce", 10797, 397}, "facebook.com", nil},
	{Entry{"geosite:github", Version, "fa2228474b14254cf7869c48cf16ee4fdcf276c4348b228d2b8e5cb5cfe059f9", 2761, 66}, "github.com", nil},
	{Entry{"geosite:google-play", Version, "8ad0cf408e441912790039f5f17b67291cd3ad0eb4a6646f92e0aedc9a481434", 545, 10}, "play.google.com", googleRegex},
	{Entry{"geosite:google", Version, "23e5cfaa8e07d4c694e0cef4e10a5ee985e545b69c84de3b833c2bdd80cd4c84", 29242, 1087}, "google.com", googleRegex},
	{Entry{"geosite:mozilla", Version, "945dfececf145f24879482c029a0e311d97cc0f5ac1e188aa4f1f5e44c7610e9", 2071, 72}, "mozilla.org", nil},
	{Entry{"geosite:netflix", Version, "7ce386fc66f55c1df605f77b39ce837583b1194e8b208a8d063fd007efb85ce6", 1040, 28}, "netflix.com", netflixRegex},
	{Entry{"geosite:notion", Version, "a0f93dbdc0721a38706a423c661d5c73e27777d4098e64bbd0dd7bc06e184ce2", 260, 7}, "notion.so", nil},
	{Entry{"geosite:openai", Version, "2f4fd1bbdd7405282ffaa76f112ba30cce36b519349848fc821f68bb3b784b76", 1121, 29}, "openai.com", openaiRegex},
	{Entry{"geosite:playstation", Version, "a615b3ce1a8ea92b2e02c15d6bf053bf88eb7993b3c885bdcfc9005c81fd5e2f", 232, 5}, "playstation.com", nil},
	{Entry{"geosite:primevideo", Version, "0d81bdcfa09c6394edf8ef34d1c05a831ab421cc362de81beaca1a468637414c", 904, 24}, "primevideo.com", nil},
	{Entry{"geosite:reddit", Version, "c1766efb6269d0b72569d551f0be5336ad0964953f6e290383814c8168622204", 395, 12}, "reddit.com", nil},
	{Entry{"geosite:riot", Version, "c6c7155702db3a8a64c169c459a9c2b46865d7ed3be28276f113f1c58e07dc0c", 1540, 54}, "riotgames.com", nil},
	{Entry{"geosite:roblox", Version, "d9c7f563e9e92c8534fb46b7064b1191feab61440dbe8955996bcd5cbf31f53e", 1433, 51}, "roblox.com", nil},
	{Entry{"geosite:signal", Version, "a0b635536efbf0a57c303af73c1c5e1bb1fe0731876f021964f788ef5a65a339", 273, 8}, "signal.org", nil},
	{Entry{"geosite:slack", Version, "8804d0c28d3a3e19483349d2506d536a425eda12625b4d4b2ead56d5c80042c7", 360, 11}, "slack.com", nil},
	{Entry{"geosite:spotify", Version, "5d324654aa95ad1d99706f87b655f06aa25332647086d8c56d1a429657660e04", 1004, 28}, "spotify.com", nil},
	{Entry{"geosite:steam", Version, "2bd04a45e29aa2ce25f568083c6ed85272b354dba0c1a1281a8a5cfa83632d5f", 2081, 61}, "steamcommunity.com", nil},
	{Entry{"geosite:telegram", Version, "54a7fc8bdae3b55473763208cbe0e1bcbdc84336d0671d329e587fcf75489d5c", 564, 21}, "telegram.org", nil},
	{Entry{"geosite:tiktok", Version, "18ee2e2ec622c676534dc893f91fb8a7519758bb5cabdf44a1aee1487a2f9aca", 1307, 40}, "tiktok.com", nil},
	{Entry{"geosite:twitch", Version, "8ebd9b55e20aa57c4f1eef75d7432574ea7a737cd211e4c2fe8094cdf58bc693", 1395, 35}, "twitch.tv", nil},
	{Entry{"geosite:viber", Version, "48ed4898d08109be13ce78fd84faf2f17cd5eedd5ed881a04db5cd9032ddf882", 217, 6}, "viber.com", nil},
	{Entry{"geosite:vk", Version, "93d75fb26d0587e909312e841d96462520067eca95f67e7990f8b87fd1f33466", 1334, 52}, "vk.com", nil},
	{Entry{"geosite:whatsapp", Version, "1b5d1694719a11521036a8259eca299d818942e17327dfa10fa0b38bc8d8d0b4", 357, 11}, "whatsapp.com", nil},
	{Entry{"geosite:win-spy", Version, "554c2cc8b9ace188d660bb647aa2635524d65ab048e00e2b41e02bc3438dde65", 12516, 327}, "telemetry.microsoft.com", nil},
	{Entry{"geosite:xbox", Version, "4a5b2f48326453474c8599afd434b0ae8825250bc8bd0490754c6b27164c444e", 1166, 42}, "xbox.com", nil},
	{Entry{"geosite:yandex", Version, "f8d186641ef0244fc6ab5140c3e8e81fd91560c991b6891f002fff1c35469f25", 3949, 155}, "yandex.ru", nil},
	{Entry{"geosite:youtube", Version, "d184b8c982701daabd1a9256fba5eb06abca9613373e23fba98419c9ed776fa3", 4437, 178}, "youtube.com", nil},
	{Entry{"geosite:zoom", Version, "65175a6f212e08c81846cba370ad35ec1feed6bde07270643a755f71fe9aed77", 143, 3}, "zoom.us", nil},
}

// History is explicit and newest first per ID. Skip unchanged digests and
// remove revoked pins. Never discover revisions by scanning files or fetching
// a branch. No predecessor has been approved for the first trusted release.
type history map[string][]source

var previousCatalog = history{}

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
	return findSource(catalog[:], id)
}

func findSource(targets []source, id string) (source, bool) {
	for _, src := range targets {
		if id == src.ID {
			return src, true
		}
	}
	return source{}, false
}

var (
	commitID   = regexp.MustCompile(`^[0-9a-f]{40}$`)
	fileDigest = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

func (s source) validPin() bool {
	return commitID.MatchString(s.Version) && fileDigest.MatchString(s.SHA256) &&
		s.Size > 0 && s.Size <= MaxSize && s.Count > 0 && s.Count <= MaxRules && s.probe != ""
}

func (s source) sourcePath() string {
	return s.Version + "/geo/" + strings.Replace(s.ID, ":", "/", 1) + ".json"
}

// Only the private, matched catalog record can supply the request path.
func (s source) url() string {
	return "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/" + s.sourcePath()
}

var (
	ErrUnknown   = errors.New("unknown geodata ID")
	ErrIntegrity = errors.New("geodata size or SHA-256 mismatch")
	ErrInvalid   = errors.New("invalid or unsupported geodata")
)
