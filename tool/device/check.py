"""Read-only Android APK checks and opt-in device sampling (Python 3.9+)."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import time
import zipfile

PACKAGE = "app.kazumi.enhanced"
ABI = {"arm64-v8a": (2, 183), "x86_64": (2, 62), "armeabi-v7a": (1, 40), "x86": (1, 3)}
PACKAGE_PATTERN = "[A-Za-z][A-Za-z0-9_]*(?:[.][A-Za-z][A-Za-z0-9_]*)+"
SERIAL_PATTERN = "[A-Za-z0-9][A-Za-z0-9_.:-]{0,126}"
SAFE_PROPERTY = "[A-Za-z0-9_.+-]{1,40}"


class CheckError(RuntimeError):
    pass


def emit(value, stream):
    print(json.dumps(value, sort_keys=True), file=stream, flush=True)


def checked_file(path, label):
    if not path.is_file():
        raise CheckError(f"Missing {label}")
    return str(path.resolve())


def exe(directory, name):
    return checked_file(directory / (name + (".exe" if os.name == "nt" else "")), name)


def run(command, label, timeout=20, cwd=None):
    # Never print raw command output, paths, adb serials, certificate subjects, or diagnostics.
    try:
        result = subprocess.run(command, capture_output=True, encoding="utf-8",
                                errors="replace", timeout=timeout, check=False, cwd=cwd)
    except subprocess.TimeoutExpired as exc:
        raise CheckError(f"{label} timed out") from exc
    except OSError as exc:
        raise CheckError(f"Could not execute {label}") from exc
    if result.returncode != 0:
        raise CheckError(f"{label} failed (exit {result.returncode})")
    return result.stdout


def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def inspect_zip(path, expected_abis, required_libraries):
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
        names = {i.filename for i in infos}
        if len(names) != len(infos):
            raise CheckError("APK ZIP contains duplicate entries")
        if not {"AndroidManifest.xml", "resources.arsc", "classes.dex"} <= names:
            raise CheckError("APK ZIP lacks required manifest, resources, or DEX")
        libraries = {}
        for info in infos:
            parts = info.filename.split("/")
            if info.filename.startswith("/") or chr(92) in info.filename or ".." in parts:
                raise CheckError("APK ZIP contains a malformed member path")
            if parts[0] != "lib" or not info.filename.endswith(".so"):
                continue
            if (len(parts) != 3 or parts[1] not in ABI
                    or not re.fullmatch("[A-Za-z0-9_.+-]{1,100}[.]so", parts[2])):
                raise CheckError("Unknown or malformed native-library ABI path")
            with archive.open(info) as so:
                elf = so.read(20)
            klass, machine = ABI[parts[1]]
            if (len(elf) != 20 or elf[:4] != bytes((127, 69, 76, 70)) or elf[4] != klass
                    or elf[5] != 1 or struct.unpack_from("<H", elf, 18)[0] != machine):
                raise CheckError("Native ELF architecture disagrees with its APK ABI directory")
            libraries.setdefault(parts[1], set()).add(parts[2])
        if set(libraries) != set(expected_abis):
            raise CheckError("APK ABI set differs from the requested set: "
                             + ", ".join(sorted(libraries)))
        if any(not set(required_libraries) <= libs for libs in libraries.values()):
            raise CheckError("APK is missing a required native library for at least one ABI")
        return {key: sorted(value) for key, value in sorted(libraries.items())}


def read_badging(text, package):
    pattern = "^package: name='(" + PACKAGE_PATTERN + ")' versionCode='([0-9]+)' versionName='([^']*)'"
    identity = re.search(pattern, text, re.MULTILINE)
    minimum = re.search("^sdkVersion:'([0-9]+)'", text, re.MULTILINE)
    target = re.search("^targetSdkVersion:'([0-9]+)'", text, re.MULTILINE)
    if not identity or identity[1] != package or not minimum or not target:
        raise CheckError("aapt package name or SDK metadata is missing or unexpected")
    version = identity[3] if re.fullmatch(SAFE_PROPERTY, identity[3]) else None
    return {"package": package, "version_code": int(identity[2]), "version_name": version,
            "min_sdk": int(minimum[1]), "target_sdk": int(target[1])}


def offline(args, sdk):
    build = sdk / "build-tools" / args.build_tools
    aapt = exe(build, "aapt")
    signer = checked_file(build / "lib" / "apksigner.jar", "apksigner.jar")
    java_home = os.environ.get("JAVA_HOME")
    java = exe(Path(java_home) / "bin", "java") if java_home else shutil.which("java")
    if not java:
        raise CheckError("No Java runtime available (set JAVA_HOME)")
    run([aapt, "version"], "aapt availability")
    run([java, "-jar", signer, "version"], "apksigner availability")
    if args.apk is None:
        return {"status": "not_tested", "reason": "no APK supplied",
                "build_tools": args.build_tools, "tools_ready": True}
    apk = Path(checked_file(args.apk, "APK"))
    # Windows aapt uses a narrow path API; use an ASCII relative filename even in a Unicode workspace.
    if os.name == "nt" and not apk.name.isascii():
        raise CheckError("Use an ASCII APK filename for Windows aapt compatibility")
    report = read_badging(run([aapt, "dump", "badging", apk.name], "aapt badging", 60, cwd=apk.parent),
                          args.package)
    certs = run([java, "-jar", signer, "verify", "--verbose", "--print-certs", str(apk)],
                "APK signature verification", 120)
    signing_digests = sorted(set(re.findall("^Signer #[0-9]+ certificate SHA-256 digest: ([a-fA-F0-9]{64})$",
                                           certs, re.MULTILINE)))
    signing_digests = [value.lower() for value in signing_digests]
    if not signing_digests:
        raise CheckError("apksigner did not report any signing certificate SHA-256 fingerprints")
    if args.signer_sha256 and signing_digests != [args.signer_sha256.lower()]:
        raise CheckError("Signing-certificate fingerprint does not match the pinned signer")
    report.update(status="pass", apk_sha256=sha256(apk), signer_sha256=signing_digests,
                  signer_pinned=args.signer_sha256 is not None,
                  libraries=inspect_zip(apk, args.abi or ["arm64-v8a", "x86_64"],
                                        ["libflutter.so", "libtorrent4j.so", *args.require_lib]))
    return report


def match_number(pattern, text):
    value = re.search(pattern, text, re.MULTILINE | re.IGNORECASE)
    return int(value[1]) if value else None


def sample(ask, package):
    def optional(label, *commands):
        try:
            return ask(label, *commands)
        except CheckError:
            return ""

    memory = optional("package memory", "shell", "dumpsys", "meminfo", package)
    battery = optional("battery statistics", "shell", "dumpsys", "battery")
    thermal = optional("thermal statistics", "shell", "dumpsys", "thermalservice")
    gfx = optional("package UI frame statistics", "shell", "dumpsys", "gfxinfo", package)
    single_process = len(re.findall("MEMINFO in pid [0-9]+", memory)) == 1
    totals = re.search("(?m)^ +TOTAL +([0-9]+)(?: +[0-9]+){3,}", memory) if single_process else None
    frames = re.findall("(?m)^ *Total frames rendered: *([0-9]+) *$", gfx)
    janky = re.findall("(?m)^ *Janky frames: *([0-9]+)", gfx)
    charge_uah = match_number("^[ ]*Charge counter:[ ]*([0-9]+)", battery)
    return {
        "pss_kib": ((match_number("TOTAL PSS: *([0-9]+)", memory) or (int(totals[1]) if totals else None))
                    if single_process else None),
        "rss_kib": match_number("TOTAL RSS: *([0-9]+)", memory) if single_process else None,
        "battery_level_pct": match_number("^[ ]*level:[ ]*([0-9]+)", battery),
        "battery_temperature_deci_c": match_number("^[ ]*temperature:[ ]*(-?[0-9]+)", battery),
        "battery_charge_uah": charge_uah,
        "battery_voltage_mv": match_number("^[ ]*voltage:[ ]*([0-9]+)", battery),
        "thermal_status": match_number("^[ ]*Thermal Status:[ ]*([0-9]+)", thermal),
        "ui_frames_total": int(frames[0]) if len(frames) == 1 else None,
        "ui_janky_frames_total": int(janky[0]) if len(frames) == len(janky) == 1 else None,
    }


def device(args, sdk, stream):
    adb = exe(sdk / "platform-tools", "adb")

    def ask(label, *commands):
        return run([adb, "-s", args.serial, *commands], label)

    if ask("ADB device state", "get-state").strip() != "device":
        raise CheckError("Explicitly selected ADB device is not ready")
    version = ask("installed package version", "shell", "dumpsys", "package", args.package)
    code = match_number("^ *versionCode=([0-9]+)", version)
    name = re.search("^ *versionName=(" + SAFE_PROPERTY + ") *$", version, re.MULTILINE)
    if code is None:
        raise CheckError("Package is not installed or version is unavailable")
    properties = {}
    for key, prop in [("api", "ro.build.version.sdk"), ("android_release", "ro.build.version.release"),
                      ("cpu_abi", "ro.product.cpu.abi")]:
        value = ask("ADB environment", "shell", "getprop", prop).strip()
        properties[key] = value if re.fullmatch(SAFE_PROPERTY, value) else None
    emit(dict(kind="device", status="connected", package=args.package, version_code=code,
              version_name=name[1] if name else None, **properties), stream)
    if args.duration == 0:
        emit({"kind": "sampling", "status": "not_tested", "reason": "no sampling duration requested"}, stream)
        return
    start = time.monotonic()
    deadline = start + args.duration * 60
    samples = 0
    observed = set()
    while True:
        remaining = deadline - time.monotonic()
        if ask("ADB device state during sampling", "get-state").strip() != "device":
            raise CheckError("Device disconnected during sampling")
        metrics = sample(ask, args.package)
        observed.update(key for key, value in metrics.items() if value is not None)
        emit(dict(kind="sample", elapsed_seconds=round(time.monotonic() - start, 1), **metrics), stream)
        samples += 1
        if remaining <= 0:
            break
        # Keep sampling at a fixed cadence instead of accumulating command latency across the run.
        next_sample = min(deadline, max(time.monotonic(), start + samples * args.interval))
        time.sleep(max(0, next_sample - time.monotonic()))
    emit(dict(kind="sampling", status="collected" if observed else "not_tested",
              requested_minutes=args.duration, sample_count=samples, available=sorted(observed),
              endurance_acceptance="not_evaluated"), stream)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path)
    subs = parser.add_subparsers(dest="mode", required=True)
    apk = subs.add_parser("apk", help="Validate application package without ADB or network")
    apk.add_argument("--apk", type=Path)
    apk.add_argument("--build-tools", default="36.0.0")
    apk.add_argument("--abi", action="append", choices=sorted(ABI))
    apk.add_argument("--require-lib", action="append", default=[])
    apk.add_argument("--signer-sha256")
    online = subs.add_parser("device", help="Read diagnostics from one explicitly selected ADB device")
    online.add_argument("--serial", required=True)
    online.add_argument("--duration", type=int, default=0, help="Minutes, 0 for preflight; use 120 for endurance")
    online.add_argument("--interval", type=int, default=30, help="Sampling interval in seconds")
    online.add_argument("--output", type=Path, help="New JSONL report; defaults to stdout")
    for mode in (apk, online):
        mode.add_argument("--package", default=PACKAGE)
    args = parser.parse_args(argv)
    sdk = args.sdk or os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if not sdk or not re.fullmatch(PACKAGE_PATTERN, args.package):
        parser.error("Android SDK path and valid package ID are required")
    if args.mode == "apk":
        if not re.fullmatch("[0-9]+(?:[.][0-9]+){2}", args.build_tools):
            parser.error("Invalid Build Tools version")
        if args.signer_sha256 and not re.fullmatch("[A-Fa-f0-9]{64}", args.signer_sha256):
            parser.error("Invalid SHA-256 fingerprint")
    elif (not re.fullmatch(SERIAL_PATTERN, args.serial) or not 0 <= args.duration <= 120
          or not 10 <= args.interval <= 600):
        parser.error("Provide a valid serial, duration 0–120 min, and interval 10–600 s")
    try:
        if args.mode == "apk":
            emit(offline(args, Path(sdk)), sys.stdout)
        elif args.output:
            with args.output.open("x", encoding="utf-8") as stream:
                device(args, Path(sdk), stream)
        else:
            device(args, Path(sdk), sys.stdout)
        return 0
    except CheckError as exc:
        emit({"status": "failed", "reason": str(exc)}, sys.stderr)
    except (OSError, zipfile.BadZipFile, NotImplementedError, RuntimeError):
        emit({"status": "failed", "reason": "Invalid/unreadable APK or output path"}, sys.stderr)
    except KeyboardInterrupt:
        emit({"status": "interrupted", "endurance_acceptance": "not_evaluated"}, sys.stderr)
        return 130
    return 1


if __name__ == "__main__":
    sys.exit(main())
