"""Run the PhotoKit grid regression on a specified, booted disposable iOS simulator."""
import argparse
import json
import platform
import plistlib
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("simulator", help="UDID of a disposable simulator; creates two synthetic photos")
simulator = parser.parse_args().simulator
# A unique bundle prevents a previous run's report from being mistaken for this run.
bundle = "dev.livephoto.gridtests.x" + uuid.uuid4().hex
sources = Path(__file__).resolve().parent
sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()


def simctl(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()


with tempfile.TemporaryDirectory(prefix="grid-thumbnail-tests-") as tmp:
    app = Path(tmp) / "Grid.app"
    app.mkdir()
    scene = {"UISceneConfigurationName": "Default", "UISceneDelegateClassName": "GridThumbnailTestScene"}
    info = {
        "CFBundleExecutable": "Grid", "CFBundleIdentifier": bundle, "CFBundleName": "Grid",
        "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1",
        "CFBundleInfoDictionaryVersion": "6.0", "MinimumOSVersion": "15.0", "UIDeviceFamily": [1, 2],
        "NSPhotoLibraryUsageDescription": "Verify synthetic album thumbnails.",
        "NSPhotoLibraryAddUsageDescription": "Create synthetic simulator test photos.",
        "UILaunchScreen": {}, "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [scene]},
        },
    }
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    arch = platform.machine()
    subprocess.run(["xcrun", "--sdk", "iphonesimulator", "swiftc", "-swift-version", "5", "-sdk", sdk,
                    "-target", f"{arch}-apple-ios15.0-simulator",
                    str(sources.parent / "Classes/LocalAlbumGridThumbnails.swift"),
                    str(sources / "LocalAlbumGridThumbnailTests.swift"), "-o", str(app / "Grid")], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
    simctl("install", simulator, str(app))
    try:
        simctl("privacy", simulator, "grant", "photos", bundle)
        simctl("launch", simulator, bundle)
        report = Path(simctl("get_app_container", simulator, bundle, "data")) / "Documents/result.json"
        deadline = time.monotonic() + 30
        while not report.exists() and time.monotonic() < deadline:
            time.sleep(.1)
        result = json.loads(report.read_text())
        print(json.dumps(result, sort_keys=True))
        if not result.get("ok"):
            raise SystemExit(1)
    finally:
        simctl("uninstall", simulator, bundle)
