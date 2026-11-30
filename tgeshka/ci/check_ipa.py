"""Checks a signed TGeshka IPA for what notifications with the sender's or the chat's photo need: the
communication notifications entitlement in the app's signature and INSendMessageIntent in the Info.plist of the
app and of its notification service extension. Without them iOS draws the notification service's message intent
as a plain notification with the app icon. Runs on macOS after the release build, before the upload.

Usage: check_ipa.py <Telegram.ipa>
"""
import glob
import os
import plistlib
import subprocess
import sys
import tempfile

COMMUNICATION = "com.apple.developer.usernotifications.communication"
INTENT = "INSendMessageIntent"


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


def main():
    with tempfile.TemporaryDirectory() as stage:
        subprocess.run(["unzip", "-q", sys.argv[1], "-d", stage], check=True)
        app = glob.glob(os.path.join(stage, "Payload", "*.app"))[0]
        app_info = info(app)
        service = None
        for appex in glob.glob(os.path.join(app, "PlugIns", "*.appex")):
            if info(appex).get("CFBundleIdentifier") == app_info.get("CFBundleIdentifier", "") + ".NotificationService":
                service = appex
        found = problems(entitlements(app), app_info, info(service) if service else None)
        if service:
            print("notification service signed with %s: %s" % (COMMUNICATION, entitlements(service).get(COMMUNICATION) is True))
        for problem in found:
            print("::error::" + problem)
        if not found:
            print("ok: %s in the app's signature, %s in the app and the notification service" % (COMMUNICATION, INTENT))
        sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
