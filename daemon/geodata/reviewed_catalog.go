package geodata

// ReviewedVersion is an unsigned snapshot available only by explicit selection.
// Every expression comes from the existing per-ID allowlist in reviewed order.
const ReviewedVersion = "3136ff1071dc3189e43f31912dce6e48b63610ad"

var reviewedEpicRegex = []string{epicRegex[1], epicRegex[2], epicRegex[0]}
var reviewedGoogleRegex = []string{googleRegex[1], googleRegex[0]}

var reviewedCatalog = [...]source{
	{Entry{"geoip:by", ReviewedVersion, "ccdc4c2ba67b98d35ad57e247e48303a831c3bfb14f79e54a1e7c69601535df7", 21540, 734}, "5.44.44.0/24", nil},
	{Entry{"geoip:cloudflare", ReviewedVersion, "50b51c78625648519f5d4124c8fa5bf2ac49f224bc863a8e3b98d8ef97f8c574", 24333, 914}, "1.0.0.0/24", nil},
	{Entry{"geoip:cn", ReviewedVersion, "9a7a776ef1702e9de3dc44faf3e9319015c69bda0be6d52b05aec9d53384b5ce", 146335, 5404}, "1.1.8.0/24", nil},
	{Entry{"geoip:facebook", ReviewedVersion, "1e70a2abf760bded677f7f1bb81c9a788c21327a1454b599773a748dc74c51e4", 3616, 125}, "31.13.24.0/21", nil},
	{Entry{"geoip:google", ReviewedVersion, "812adf947ac180a334abd8335862a402e832c5177ec6504c08eedfcbc5c34f5a", 209988, 6698}, "1.179.112.0/21", nil},
	{Entry{"geoip:kz", ReviewedVersion, "b5845a03bc1364da7b1cf344468570140ce19f8296566842182fbe2f15eb9f8a", 70376, 2423}, "2.27.130.0/23", nil},
	{Entry{"geoip:netflix", ReviewedVersion, "7f8b2d9eb9af5df85cdd168d8392efb4c941a46a58ea6e5fa0d103de9d6eb190", 3662, 122}, "9.187.0.0/16", nil},
	{Entry{"geoip:ru", ReviewedVersion, "6e7bda810fa8b55c3cad3c7fe635a3349e31112a3bfc4fe887c4381e18b1f407", 734406, 25537}, "2.16.20.0/23", nil},
	{Entry{"geoip:telegram", ReviewedVersion, "f1a14b499ac915d678bccdd9124e9a99868b8d169fd55a8321542c51dc7568b3", 400, 12}, "91.105.192.0/23", nil},
	{Entry{"geoip:tr", ReviewedVersion, "65e5cbba34aa01b2c9ea424d550163ad38fd4f1f713ed5b7fb136ea620879b22", 177570, 6212}, "2.17.132.0/22", nil},
	{Entry{"geoip:twitter", ReviewedVersion, "e88a6daed0a94ef74152193227e00ff23e52feaf4f7e65e4863e119ab869a0a1", 618, 20}, "199.59.148.0/22", nil},
	{Entry{"geoip:ua", ReviewedVersion, "d16ce7aab7942985e804691e2e8cb0b02b0c94abbc4e791d60b17fa66e20d5ac", 221634, 7881}, "2.19.188.0/22", nil},
	{Entry{"geosite:anthropic", ReviewedVersion, "e2e4c2cc56021927b9c20166a071c41a6e95dc9853b4616943d10572dfa61aa6", 692, 21}, "claude.ai", nil},
	{Entry{"geosite:apple", ReviewedVersion, "3f83adfe880dbaa929b2b8e4fc7b863961edf12782d72bdd4b10cd3f0ec61679", 50183, 1668}, "apple.com", nil},
	{Entry{"geosite:category-ads", ReviewedVersion, "e92984a0ba54bbc423c3444b137042c8d6feca946e9f9077c600c2226f18d93d", 24999, 857}, "doubleclick.net", categoryAdsRegex},
	{Entry{"geosite:category-ru", ReviewedVersion, "8789dbe0b80aafa1bfe6d5a024bfcabc275ea3bb025be3a31e0982e7b9b3b707", 30170, 1179}, "vk.com", nil},
	{Entry{"geosite:cloudflare", ReviewedVersion, "63ae0c2f7d1c27c054a63fe687854700ccb181ed557708d986706076c5648f1d", 2254, 76}, "cloudflare.com", nil},
	{Entry{"geosite:discord", ReviewedVersion, "d7f6531aef843b666a95ba19cab6c6d6666552ac3c17316b89748516006a1667", 906, 28}, "discord.com", nil},
	{Entry{"geosite:epicgames", ReviewedVersion, "8594ab92bccb37b8cedd4680979081fcee78c7e6e1b9b79ce667331830b3f830", 1089, 33}, "epicgames.com", reviewedEpicRegex},
	{Entry{"geosite:facebook", ReviewedVersion, "f129846b093062ad68c2f89d197e0b657fcbe75aea7090fc024bc63761cda867", 10797, 397}, "facebook.com", nil},
	{Entry{"geosite:github", ReviewedVersion, "cf0ee82fb2484c3db79170864aabc08bf7f30a38fd40c0839bc7406c27237555", 2670, 64}, "github.com", nil},
	{Entry{"geosite:google-play", ReviewedVersion, "159e92ffacbe34587cdc2760c6fae6a3785dd2af4d50df59d47a49d75d1c1515", 545, 10}, "play.google.com", reviewedGoogleRegex},
	{Entry{"geosite:google", ReviewedVersion, "85b06ac6f906e2fcac35d9c80e52795f4f9d6ab3e2e22b15f82b6193f33a199f", 25108, 971}, "google.com", reviewedGoogleRegex},
	{Entry{"geosite:mozilla", ReviewedVersion, "701ecb6197f6321b9c1cffd505a69b585d7c4c3c5d4ace407b21843f007d2fc9", 2039, 71}, "mozilla.org", nil},
	{Entry{"geosite:netflix", ReviewedVersion, "ef9f33be2216d311421f7971b2e89085e03c50ae9fa17e49ce3594957c339a28", 1040, 28}, "netflix.com", netflixRegex},
	{Entry{"geosite:notion", ReviewedVersion, "a0f93dbdc0721a38706a423c661d5c73e27777d4098e64bbd0dd7bc06e184ce2", 260, 7}, "notion.so", nil},
	{Entry{"geosite:openai", ReviewedVersion, "7c65a395addd1e795bbf46fec7e64664c0c3fbec856e68f5654d6cdf464327d4", 1153, 30}, "openai.com", openaiRegex},
	{Entry{"geosite:playstation", ReviewedVersion, "a615b3ce1a8ea92b2e02c15d6bf053bf88eb7993b3c885bdcfc9005c81fd5e2f", 232, 5}, "playstation.com", nil},
	{Entry{"geosite:primevideo", ReviewedVersion, "763d2d64a421ed078cd2d8547ae74ad8092984da31191264ab3b6b9a023b5d25", 904, 24}, "primevideo.com", nil},
	{Entry{"geosite:reddit", ReviewedVersion, "2bef989b42055a6fb2a2e24fdf07bca5093aef850286c58777c083f7e6977730", 424, 13}, "reddit.com", nil},
	{Entry{"geosite:riot", ReviewedVersion, "dac93403fa25b020409c4d1aab1ba63f4b598a789e80d7837d63152a8b59c222", 2177, 76}, "riotgames.com", nil},
	{Entry{"geosite:roblox", ReviewedVersion, "c7a56f062eb705d6223fef394f68e064b5a05d430fc435a0e64c71f650cc154e", 1433, 51}, "roblox.com", nil},
	{Entry{"geosite:signal", ReviewedVersion, "923fdfd3c97eaa419cc28146d93339ebc93101048610597a539c14236fdc0201", 273, 8}, "signal.org", nil},
	{Entry{"geosite:slack", ReviewedVersion, "8804d0c28d3a3e19483349d2506d536a425eda12625b4d4b2ead56d5c80042c7", 360, 11}, "slack.com", nil},
	{Entry{"geosite:spotify", ReviewedVersion, "9503096618b1517ced19e6d58772a6822c086765463ee3eb2844eacb27f26718", 1004, 28}, "spotify.com", nil},
	{Entry{"geosite:steam", ReviewedVersion, "9eabf4278699dbfc1be59d77c1cc3f6831699d616db6a42817264ca9548c7c7e", 2081, 61}, "steamcommunity.com", nil},
	{Entry{"geosite:telegram", ReviewedVersion, "54a7fc8bdae3b55473763208cbe0e1bcbdc84336d0671d329e587fcf75489d5c", 564, 21}, "telegram.org", nil},
	{Entry{"geosite:tiktok", ReviewedVersion, "034401be3c1ace4d060ee9e585921c9d24461bd9941ba3c5b7fbfadec6fe1606", 1307, 40}, "tiktok.com", nil},
	{Entry{"geosite:twitch", ReviewedVersion, "8ebd9b55e20aa57c4f1eef75d7432574ea7a737cd211e4c2fe8094cdf58bc693", 1395, 35}, "twitch.tv", nil},
	{Entry{"geosite:viber", ReviewedVersion, "954d6543d5c641910afa3217914ad650898d47b79553d2318778db9aea6e00c7", 217, 6}, "viber.com", nil},
	{Entry{"geosite:vk", ReviewedVersion, "c7398276f3733e959fd27b42ae88a6619ebf209582eabea64a5268a2c0ad6171", 1334, 52}, "vk.com", nil},
	{Entry{"geosite:whatsapp", ReviewedVersion, "1b5d1694719a11521036a8259eca299d818942e17327dfa10fa0b38bc8d8d0b4", 357, 11}, "whatsapp.com", nil},
	{Entry{"geosite:win-spy", ReviewedVersion, "62d3663df65ae3ba4fcd8926f21267ce86744273d997e9aba44484ef5014b0f5", 12516, 327}, "telemetry.microsoft.com", nil},
	{Entry{"geosite:xbox", ReviewedVersion, "e566726a2295d9d1dcb4874683b2be450a02cd4e86cc571f147e9aa1f0698d3b", 1166, 42}, "xbox.com", nil},
	{Entry{"geosite:yandex", ReviewedVersion, "31c213f56635b40a70813312300fcd03c8cc1ce1e3e48d7aeb74ab4d779031af", 3949, 155}, "yandex.ru", nil},
	{Entry{"geosite:youtube", ReviewedVersion, "162180735f24d33dd86aaaec6fc067c0db1ace24263934c212176ba7efbd8fa7", 4470, 179}, "youtube.com", nil},
	{Entry{"geosite:zoom", ReviewedVersion, "0e7595214b0cb4881400ce7005bbc72d19373b8ac6e9c88d71750ce27ae05b87", 143, 3}, "zoom.us", nil},
}

// An empty revision retains the default for clients predating explicit selection.
// Never merge histories across policies. A missing selected file must fail closed.
func revisionCatalog(revision string) ([]source, history) {
	switch revision {
	case "", Version:
		return catalog[:], previousCatalog
	case ReviewedVersion:
		return reviewedCatalog[:], nil
	default:
		return nil, nil
	}
}

// ValidRevision reports whether a connection can request this catalog.
func ValidRevision(revision string) bool {
	targets, _ := revisionCatalog(revision)
	return targets != nil
}
