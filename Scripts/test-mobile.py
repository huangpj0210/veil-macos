#!/usr/bin/env python3
"""Run opt-in device tests against disposable local simulators only."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[1]


def check(test, environment):
    subprocess.run(
        ["swift", "test", "--filter", test],
        cwd=ROOT, env=environment, check=True,
    )


def android(base, package):
    sdk = Path(base.get("ANDROID_HOME") or base.get("ANDROID_SDK_ROOT") or Path.home() / "Library/Android/sdk")
    manager = sdk / "cmdline-tools/latest/bin/avdmanager"
    if not manager.is_file() or not (sdk / "emulator/emulator").is_file():
        raise SystemExit("Install the Android SDK command-line tools and Emulator first.")
    with tempfile.TemporaryDirectory(prefix="veil-avd-test-") as directory:
        name = "Veil_Test_" + str(uuid.uuid4())
        env = dict(base, ANDROID_HOME=str(sdk), ANDROID_AVD_HOME=directory, VEIL_TEST_AVD=name, VEIL_AVD_LIVE="1")
        studio_java = Path("/Applications/Android Studio.app/Contents/jbr/Contents/Home")
        if "JAVA_HOME" not in env and studio_java.is_dir():
            env["JAVA_HOME"] = str(studio_java)
        subprocess.run(
            [str(manager), "create", "avd", "-n", name, "-k", package,
             "-p", str(Path(directory) / (name + ".avd")), "-d", "pixel_6"],
            env=env, input=b"no\n", check=True, timeout=90,
        )
        check("isolatedAndroidCaptureAndGesture", env)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=["ios", "android", "both"])
    parser.add_argument("--android-image", default="system-images;android-33;google_apis;arm64-v8a")
    args = parser.parse_args()
    env = os.environ.copy()
    for name in ("VEIL_AVD_LIVE", "VEIL_SIM_LIVE", "VEIL_TEST_AVD"):
        env.pop(name, None)
    if args.platform in ("ios", "both"):
        check("publicSimulatorPreviewAndOwnedShutdown", dict(env, VEIL_SIM_LIVE="1"))
    if args.platform in ("android", "both"):
        android(env, args.android_image)


if __name__ == "__main__":
    main()
