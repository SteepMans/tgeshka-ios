"""Checks a signed TGeshka IPA for what notifications with the sender's or the chat's photo need: the
communication notifications entitlement in the app's signature and INSendMessageIntent in the Info.plist of the
app and of its notification service extension. Without them iOS draws the notification service's message intent
as a plain notification with the app icon. Runs on macOS after the release build, before the upload.

With --adhoc it also checks that the app and every extension carry an ad hoc profile with the same phones and
that pushes go to the production environment, and prints the version, the build and the number of phones.

Usage: check_ipa.py [--adhoc] <Telegram.ipa>
"""
import glob
import os
import plistlib
import subprocess
import sys
import tempfile

COMMUNICATION = "com.apple.developer.usernotifications.communication"
INTENT = "INSendMessageIntent"
APS = "aps-environment"


def entitlements(bundle):
    out = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", bundle],
                         check=True, capture_output=True).stdout
    return plistlib.loads(out) if out.strip() else {}


def info(bundle):
    with open(os.path.join(bundle, "Info.plist"), "rb") as f:
        return plistlib.load(f)


def problems(app_entitlements, app_info, service_info):
    found = []
    if app_entitlements.get(COMMUNICATION) is not True:
        found.append("the app's signature has no %s" % COMMUNICATION)
    if INTENT not in app_info.get("NSUserActivityTypes", []):
        found.append("the app's Info.plist has no %s in NSUserActivityTypes" % INTENT)
    if service_info is None:
        found.append("the app has no notification service extension")
    elif INTENT not in service_info.get("NSExtension", {}).get("NSExtensionAttributes", {}).get("IntentsSupported", []):
        found.append("the notification service's Info.plist has no %s in IntentsSupported" % INTENT)
    return found


def embedded_profile(bundle):
    path = os.path.join(bundle, "embedded.mobileprovision")
    if not os.path.exists(path):
        return None
    with open(path, "rb") as f:
        raw = f.read()
    start, end = raw.find(b"<?xml"), raw.find(b"</plist>")
    return plistlib.loads(raw[start:end + len(b"</plist>")]) if start >= 0 and end >= 0 else None


def adhoc_problems(app_entitlements, profiles):
    """profiles: bundle name -> embedded profile (None if absent), the app's first."""
    found = []
    if app_entitlements.get(APS) != "production":
        found.append("the app's signature has %s %r, not production" % (APS, app_entitlements.get(APS)))
    app_devices = None
    for name, profile in profiles.items():
        if profile is None:
            found.append("%s has no embedded provisioning profile" % name)
            continue
        devices = set(profile.get("ProvisionedDevices", []))
        if not devices or profile.get("ProvisionsAllDevices") or profile.get("Entitlements", {}).get("get-task-allow"):
            found.append("%s is signed with a profile that is not ad hoc" % name)
        elif app_devices is None:
            app_devices = devices
        elif devices != app_devices:
            found.append("%s's profile lists other phones than the app's" % name)
    return found


def main():
    adhoc = "--adhoc" in sys.argv[1:]
    ipa = [a for a in sys.argv[1:] if a != "--adhoc"][0]
    with tempfile.TemporaryDirectory() as stage:
        subprocess.run(["unzip", "-q", ipa, "-d", stage], check=True)
        app = glob.glob(os.path.join(stage, "Payload", "*.app"))[0]
        app_info = info(app)
        service = None
        appexes = glob.glob(os.path.join(app, "PlugIns", "*.appex"))
        for appex in appexes:
            if info(appex).get("CFBundleIdentifier") == app_info.get("CFBundleIdentifier", "") + ".NotificationService":
                service = appex
        found = problems(entitlements(app), app_info, info(service) if service else None)
        if adhoc:
            profiles = {os.path.basename(b): embedded_profile(b) for b in [app] + sorted(appexes)}
            found += adhoc_problems(entitlements(app), profiles)
            app_profile = profiles[os.path.basename(app)] or {}
            print("ad hoc %s %s (%s): %d phones in the app's profile, %d extensions" % (
                app_info.get("CFBundleIdentifier"), app_info.get("CFBundleShortVersionString"),
                app_info.get("CFBundleVersion"), len(app_profile.get("ProvisionedDevices", [])), len(appexes)))
        if service:
            print("notification service signed with %s: %s" % (COMMUNICATION, entitlements(service).get(COMMUNICATION) is True))
        for problem in found:
            print("::error::" + problem)
        if not found:
            print("ok: %s in the app's signature, %s in the app and the notification service" % (COMMUNICATION, INTENT))
        sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
