"""Fetches (or creates) App Store provisioning profiles for TGeshka and its
extensions through the App Store Connect API and writes them to
<out>/profiles/*.mobileprovision for Make.py --codesigningInformationPath.

With --adhoc the profiles are ad hoc ones with every enabled iPhone of the
account: such an IPA installs by a direct link, without TestFlight, on those
phones only. A profile that lacks a phone registered later is made anew.

Usage: fetch_profiles.py <out> [--adhoc]
Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, BUNDLE_ID, DIST_CERT_ID.
"""
import base64
import json
import os
import plistlib
import sys
import time
import urllib.error
import urllib.request

import jwt

SUFFIXES = ["", ".Share", ".NotificationContent", ".NotificationService", ".SiriIntents", ".Widget", ".BroadcastUpload"]
API = "https://api.appstoreconnect.apple.com"
# Entitlement each App ID capability puts into a profile, for the capabilities the app's own entitlements ask for:
# a profile without one fails the signed build.
CAPABILITY_ENTITLEMENTS = {
    "USERNOTIFICATIONS_COMMUNICATION": "com.apple.developer.usernotifications.communication",
}
# Capabilities the App ID must have, by bundle suffix (Telegram/BUILD requests their entitlements).
REQUIRED_CAPABILITIES = {
    "": ["USERNOTIFICATIONS_COMMUNICATION"],
}
# Profile type and name prefix by kind; the names differ so that both kinds live side by side.
KINDS = {
    "appstore": ("IOS_APP_STORE", "TGeshka AppStore "),
    "adhoc": ("IOS_APP_ADHOC", "TGeshka AdHoc "),
}


def token():
    now = int(time.time())
    with open(os.environ["ASC_KEY_PATH"]) as f:
        key = f.read()
    return jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1100, "aud": "appstoreconnect-v1"},
                      key, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})


def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def profile_plist(content):
    raw = base64.b64decode(content)
    start, end = raw.find(b"<?xml"), raw.find(b"</plist>")
    if start < 0 or end < 0:
        return {}
    return plistlib.loads(raw[start:end + len(b"</plist>")])


def profile_entitlements(content):
    return profile_plist(content).get("Entitlements", {})


def missing_devices(content, udids):
    """UDIDs the profile does not list: an ad hoc build does not install on those phones."""
    listed = {u.upper() for u in profile_plist(content).get("ProvisionedDevices", [])}
    return sorted(u for u in udids if u.upper() not in listed)


def iphones():
    """Ids and UDIDs of the enabled iPhones registered in the account."""
    code, d = call("GET", "/v1/devices?filter[status]=ENABLED&limit=200")
    if code != 200:
        sys.exit("devices: %s %s" % (code, [e.get("detail") for e in d.get("errors", [])]))
    devices = {x["id"]: x["attributes"]["udid"] for x in d.get("data", [])
               if x["attributes"].get("deviceClass") == "IPHONE" and x["attributes"].get("status") == "ENABLED"}
    if not devices:
        sys.exit("no enabled iPhone is registered in the account: an ad hoc profile needs at least one")
    return devices


def create_profile(name, bundle, cert, profile_type="IOS_APP_STORE", devices=()):
    relationships = {"bundleId": {"data": {"type": "bundleIds", "id": bundle}},
                     "certificates": {"data": [{"type": "certificates", "id": cert}]}}
    if devices:
        relationships["devices"] = {"data": [{"type": "devices", "id": x} for x in devices]}
    code, d = call("POST", "/v1/profiles", {"data": {"type": "profiles", "attributes": {"name": name, "profileType": profile_type},
                                                    "relationships": relationships}})
    if code != 201:
        sys.exit("profile %s: %s %s" % (name, code, [e.get("detail") for e in d.get("errors", [])]))
    return d["data"]["attributes"]["profileContent"]


def main():
    out = sys.argv[1]
    kind = "adhoc" if "--adhoc" in sys.argv[2:] else "appstore"
    profile_type, prefix = KINDS[kind]
    base = os.environ["BUNDLE_ID"]
    cert = os.environ["DIST_CERT_ID"]
    devices = iphones() if kind == "adhoc" else {}
    udids = sorted(devices.values())
    os.makedirs(out + "/profiles", exist_ok=True)
    for suffix in SUFFIXES:
        ident = base + suffix
        code, d = call("GET", "/v1/bundleIds?filter[identifier]=" + ident + "&limit=5")
        ids = [x for x in d.get("data", []) if x["attributes"]["identifier"] == ident]
        if not ids:
            sys.exit("bundle id %s is not registered" % ident)
        bundle = ids[0]["id"]
        code, d = call("GET", "/v1/bundleIds/%s/bundleIdCapabilities" % bundle)
        if code != 200:
            sys.exit("capabilities of %s: %s %s" % (ident, code, [e.get("detail") for e in d.get("errors", [])]))
        capabilities = {x["attributes"].get("capabilityType") for x in d.get("data", [])}
        missing = [c for c in REQUIRED_CAPABILITIES.get(suffix, []) if c not in capabilities]
        if missing:
            sys.exit("App ID %s has no capability %s: enable it in Certificates, Identifiers & Profiles -> Identifiers"
                     % (ident, ", ".join(missing)))
        expected = [CAPABILITY_ENTITLEMENTS[c] for c in sorted(capabilities) if c in CAPABILITY_ENTITLEMENTS]
        name = prefix + ident
        code, d = call("GET", "/v1/bundleIds/%s/profiles?limit=50" % bundle)
        named = [p for p in d.get("data", []) if p["attributes"]["name"] == name]
        profiles = [p for p in named if p["attributes"]["profileState"] == "ACTIVE"]
        # A capability change (App Group) invalidates profiles; they keep the name, so drop them before creating anew.
        stale = named if os.environ.get("RECREATE_PROFILES") == "1" else [p for p in named if p not in profiles]
        for p in stale:
            call("DELETE", "/v1/profiles/" + p["id"])
        if os.environ.get("RECREATE_PROFILES") == "1":
            profiles = []
        content = None
        if profiles:
            code, d = call("GET", "/v1/profiles/" + profiles[0]["id"])
            content = d["data"]["attributes"]["profileContent"]
            # A profile made before a capability was enabled can stay active without its entitlement, and an ad hoc
            # one made before a phone was registered does not install on it: make it anew.
            if any(e not in profile_entitlements(content) for e in expected) or missing_devices(content, udids):
                call("DELETE", "/v1/profiles/" + profiles[0]["id"])
                content = None
        if content is None:
            content = create_profile(name, bundle, cert, profile_type, sorted(devices))
        lacking = [e for e in expected if e not in profile_entitlements(content)]
        if lacking:
            sys.exit("profile %s has no %s" % (ident, ", ".join(lacking)))
        absent = missing_devices(content, udids)
        if absent:
            sys.exit("profile %s lacks %d of %d iPhones" % (ident, len(absent), len(udids)))
        with open("%s/profiles/%s.mobileprovision" % (out, ident), "wb") as f:
            f.write(base64.b64decode(content))
        if kind == "adhoc":
            print("profile", ident, "ok, ad hoc, %d devices" % len(profile_plist(content).get("ProvisionedDevices", [])))
        else:
            print("profile", ident, "ok")


if __name__ == "__main__":
    main()
