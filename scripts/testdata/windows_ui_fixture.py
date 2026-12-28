"""Emit an offline profiles.json for the Windows desktop UI smoke test."""

import json


def profile(number, provider_id):
    name = {1: "VelumFixtureA", 2: "VelumFixtureB", 51: "VelumFixtureC"}.get(
        number, f"VelumServer{number:03d}"
    )
    # xray_subscription.dart persists imported Xray outbounds as VLESS links.
    user = f"00000000-0000-4000-8000-{number:012d}"
    transport = "tcp" if number % 2 else "xhttp"
    uri = (
        f"vless://{user}@127.0.0.1:{41000 + number}"
        f"?type={transport}&security=tls&encryption=none#{name}"
    )
    return {
        "id": f"fixture-{number:03d}",
        "name": name,
        "uri": uri,
        "subscriptionId": provider_id,
        "favorite": name == "VelumFixtureC",
    }


def fixture():
    subscriptions = []
    profiles = []
    for index, count in enumerate((50, 48, 48, 48), start=1):
        provider_id = f"provider-{index}"
        subscriptions.append({
            "id": provider_id,
            "title": f"VelumProvider{index}",
            "url": f"https://127.0.0.1:{42000 + index}/fixture",
            "autoUpdate": False,
            "importFormat": "xray",
        })
        for _ in range(count):
            profiles.append(profile(len(profiles) + 1, provider_id))
    return {
        "version": 2,
        "selected": 0,
        "subscriptions": subscriptions,
        "profiles": profiles,
        "settings": {
            "autoConnect": False,
            "reconnect": False,
            "systemProxy": False,
            "autostart": False,
            "geoAutoUpdate": False,
            "minimizeToTray": False,
        },
    }


if __name__ == "__main__":
    print(json.dumps(fixture(), ensure_ascii=True))
