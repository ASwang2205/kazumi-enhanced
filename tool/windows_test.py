"""Windows x64 Flutter host tests. Run with --help for setup and options."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname

ARCHIVE_SHA = "d45ed98f2d4083c3b62200df49d8704e4818024ecd033ea2d284b395c35524f6"
ARCHIVE_URL = ("https://github.com/Predidit/libmpv-win32-video-cmake/releases/download/"
               "202612130251/mpv-dev-x86_64-20261213-git-1eb941f.7z")
FILES = {
    "libmpv-2.dll": "ffac8bc00bb96a2344e329858565da21ad1023d2388760d4020286fcb76554ce",
    "libmpv.dll.a": "bd90e5da40135c953970f35727d683cc3e7c2f5340a01d0147dbc4422f750c6f",
    "include/mpv/client.h": "ba4e134b75ad48ccda90c56292b04a5222b815795682bfb946300ab6edbbb12a",
    "include/mpv/render.h": "56952833d52fd6e8ac699c06b34ae87a219e4f80e592cafbd18422734ccbd51e",
    "include/mpv/render_d3d11.h": "7b880453ee3c780b0d0f1c3f8ecaa1d23b289522f4c687e6857c8475f4a3f6fb",
    "include/mpv/render_gl.h": "48662c0ed9872a14dd9e1684105c97f69f94a0414709c254c5d372adc41d2e69",
    "include/mpv/stream_cb.h": "188e58b6d14383e15a5dffdc4ecebbdfbf2e412b9c099ff21b571f747a8ce32d",
}
CA_ERROR = re.compile(r"C2026", re.IGNORECASE)


class SetupError(RuntimeError):
    pass


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def plain(path):
    if not path.exists():
        return not path.is_symlink()
    return not path.is_symlink() and not (getattr(path.lstat(), "st_file_attributes", 0) & 0x400)


def media_bundle_is_pinned(package):
    catalog = json.loads((package / "hook" / "native_bundles.json").read_text(encoding="utf-8"))
    if catalog.get("schema") != 1:
        raise SetupError("Unsupported media_kit bundle catalog")
    bundle = catalog["bundles"]["windows_x64"]
    if bundle != {"url": ARCHIVE_URL, "sha256": ARCHIVE_SHA, "format": "7z", "library": "libmpv-2.dll"}:
        raise SetupError("Resolved media_kit bundle changed; independently review and update the Windows pins")


def valid_files(base):
    if not base.is_dir() or not plain(base):
        return False
    found = set()
    for root, dirs, files in os.walk(base):
        path = Path(root)
        if any(not plain(path / name) for name in dirs + files):
            return False
        for name in files:
            file = path / name
            rel = file.relative_to(base).as_posix()
            if rel not in FILES or not file.is_file() or digest(file) != FILES[rel]:
                return False
            found.add(rel)
    return found == FILES.keys()


def expected_stamp():
    return {str(Path(name)): sha for name, sha in FILES.items()}


def valid_stamp(path):
    try:
        return plain(path) and json.loads(path.read_text(encoding="utf-8")) == expected_stamp()
    except (OSError, ValueError):
        return False


def find_7zip(override):
    if override:
        p = Path(override)
        if p.is_file():
            return str(p.resolve())
        raise SetupError("Specified 7-Zip CLI was not found")
    if on_path := shutil.which("7z.exe"):
        return on_path
    for name in ("ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"):
        if base := os.environ.get(name):
            p = Path(base) / "7-Zip" / "7z.exe"
            if p.is_file():
                return str(p)
    raise SetupError("Install the official 7-Zip CLI (https://www.7-zip.org/) or pass --seven-zip")


def media_prepare(shared, args):
    cache = shared / "media_kit" / "build" / "prebuilt" / ARCHIVE_SHA
    archive, extracted, stamp = (cache / s for s in ("archive.7z", "files", "extracted.json"))
    for p in (shared.parent.parent, shared.parent, shared, cache.parent.parent.parent,
              cache.parent.parent, cache.parent, cache, archive, extracted, stamp):
        if not plain(p):
            raise SetupError("Refusing an unexpected junction or symlink in the media hook cache")
    archive_ok = archive.is_file() and digest(archive) == ARCHIVE_SHA
    if archive_ok and valid_files(extracted) and valid_stamp(stamp):
        print("Verified cached Windows libmpv and all seven extracted file hashes.", flush=True)
        return
    if args.check_only:
        raise SetupError("Windows media cache is missing or invalid (no files changed in --check-only)")
    seven_zip = find_7zip(args.seven_zip)
    cache.mkdir(parents=True, exist_ok=True)
    # Use a short staging path on the same volume, away from the nested Dart cache.
    with tempfile.TemporaryDirectory(prefix="mpv-", dir=shared.parent.parent) as tmp:
        work = Path(tmp)
        staged_archive = work / "archive.7z"
        if archive_ok:
            shutil.copyfile(archive, staged_archive)
        elif args.archive:
            shutil.copyfile(args.archive, staged_archive)
        else:
            if args.offline:
                raise SetupError("Offline: supply a verified archive using --archive")
            curl = shutil.which("curl.exe")
            if not curl:
                raise SetupError("No curl.exe available; supply the pinned archive via --archive")
            print("Downloading the pinned Windows libmpv archive.", flush=True)
            subprocess.run([curl, "-q", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
                            "--retry", "2", "--max-time", "180", "-o", str(staged_archive), ARCHIVE_URL], check=True)
        if digest(staged_archive) != ARCHIVE_SHA:
            raise SetupError("Windows libmpv archive SHA-256 mismatch; not extracting or publishing")
        stage = work / "files"
        stage.mkdir()
        subprocess.run([seven_zip, "x", "-y", "-bd", "-bb0", "-bso0", "-o" + str(stage), "--",
                        str(staged_archive)], check=True)
        if not valid_files(stage):
            raise SetupError("Extracted Windows libmpv files do not match the seven pinned SHA-256 digests")
        staged_stamp = work / "stamp.json"
        staged_stamp.write_text(json.dumps(expected_stamp()), encoding="utf-8")
        # Keep the old extraction until all staging and verification are complete.
        backup = work / "prior-files"
        if extracted.exists():
            extracted.rename(backup)
        try:
            stage.rename(extracted)
        except OSError:
            if backup.exists():
                backup.rename(extracted)
            raise
        if not archive_ok:
            staged_archive.replace(archive)
        staged_stamp.replace(stamp)
    print("Prepared the pinned Windows libmpv cache; archive and all files passed SHA-256.", flush=True)


def package_roots(config):
    packages = json.loads(config.read_text(encoding="utf-8-sig"))["packages"]
    paths = {}
    for entry in packages:
        name = entry["name"]
        if name not in {"media_kit", "ech_http"}:
            continue
        uri = urlparse(urljoin(config.absolute().as_uri(), entry["rootUri"]))
        if uri.scheme != "file" or uri.netloc:
            raise SetupError("Native hook runtime packages must be local directories")
        paths[name] = Path(url2pathname(uri.path))
    if paths.keys() != {"media_kit", "ech_http"}:
        raise SetupError("Run flutter pub get first to resolve both native hooks")
    return paths


def parse_cache(path):
    result = {}
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        if re.match(r"^[A-Za-z_][A-Za-z0-9_-]*:[A-Z]+=", line):
            key, value = line.split("=", 1)
            result[key.split(":", 1)[0]] = value
    return result


def windows_cache(path, source):
    c = parse_cache(path)
    if c.get("CMAKE_PROJECT_NAME") != "ech_http" or c.get("CMAKE_GENERATOR") != "Ninja":
        return None
    if any(c.get(key) for key in ("ANDROID_ABI", "CMAKE_ANDROID_ARCH_ABI", "CMAKE_TOOLCHAIN_FILE")):
        return None
    # Require the exact Windows host compiler recorded by the upstream hook.
    if any(Path(c.get("CMAKE_" + lang + "_COMPILER", "")).name.lower() != "cl.exe" for lang in ("C", "CXX")):
        return None
    if c.get("CMAKE_SYSTEM_NAME", "Windows") != "Windows":
        return None
    declared_source = Path(c.get("CMAKE_HOME_DIRECTORY", ""))
    native = Path(c.get("CMAKE_CACHEFILE_DIR", ""))
    if not (declared_source.is_absolute() and native.is_absolute()):
        return None
    if not (declared_source.is_dir() and native.is_dir() and declared_source.samefile(source)
            and native.samefile(path.parent)):
        return None
    return c


def visual_studio_env(c):
    # Walk up from the precise MSVC used by the cache, not a possibly different VS installation.
    compiler = Path(c["CMAKE_CXX_COMPILER"])
    arch = compiler.parent.name.lower()
    if arch not in {"x86", "x64", "arm64"}:
        raise SetupError("Unrecognized MSVC target architecture in the ECH cache")
    vs = next((parent / "Common7" / "Tools" / "VsDevCmd.bat" for parent in compiler.parents
               if (parent / "Common7" / "Tools" / "VsDevCmd.bat").is_file()), None)
    if vs is None or any(ch in str(vs) for ch in "%!" + chr(34) + chr(10) + chr(13)):
        raise SetupError("Could not safely locate the cached compiler Visual Studio developer shell")
    command = f'call "{vs}" -no_logo -host_arch=x64 -arch={arch} >nul && set'
    cmd = os.environ.get("COMSPEC", "cmd.exe")
    output = subprocess.check_output(
        f'"{cmd}" /d /u /v:off /s /c "{command}"', executable=cmd,
        encoding="utf-16le", errors="replace", timeout=45,
    )
    env = dict(line.split("=", 1) for line in output.splitlines() if "=" in line and not line.startswith("="))
    if not env.get("INCLUDE") or not env.get("LIB"):
        raise SetupError("Visual Studio environment did not provide compiler include and library paths")
    return env


def configure_ech(shared, source, fix, *, check_only=False):
    configured = 0
    if any(not plain(p) for p in (shared.parent.parent, shared.parent, shared, shared / "ech_http")):
        raise SetupError("Refusing an unexpected junction or symlink in the ECH hook cache")
    for cache in sorted((shared / "ech_http" / "build").glob("*/native/CMakeCache.txt")):
        if any(not plain(p) for p in (cache, cache.parent, cache.parent.parent, cache.parent.parent.parent)):
            continue
        c = windows_cache(cache, source)
        if c is None:
            continue
        include = c.get("CMAKE_PROJECT_INCLUDE", "")
        installed = Path(include)
        if include and not (installed.is_file() and installed.samefile(fix)):
            raise SetupError("Refusing to replace an unrelated CMAKE_PROJECT_INCLUDE in the ECH cache")
        header = cache.parent / "ca_bundle.h"
        if not plain(header):
            raise SetupError("Refusing an unexpected link at the ECH generated header")
        if installed.is_file() and installed.samefile(fix) and header.is_file() and (
                "KZ_PEM" in header.read_text(encoding="utf-8")) and header.stat().st_mtime_ns >= fix.stat().st_mtime_ns:
            continue
        if check_only:
            print("Windows ECH CMake cache would be reconfigured (read-only check).", flush=True)
            continue
        cmake = Path(c.get("CMAKE_COMMAND", ""))
        if not cmake.is_file() or cmake.name.lower() != "cmake.exe":
            raise SetupError("Cached ECH CMake executable is unavailable; use a fresh checkout/toolchain")
        print("Reconfiguring Windows ECH/HTTP CA header only.", flush=True)
        subprocess.run([str(cmake), "-S", c["CMAKE_HOME_DIRECTORY"], "-B", c["CMAKE_CACHEFILE_DIR"],
                        "-DCMAKE_PROJECT_INCLUDE:FILEPATH=" + fix.as_posix()],
                       env=visual_studio_env(c), check=True)
        if not header.is_file() or "KZ_PEM" not in header.read_text(encoding="utf-8"):
            raise SetupError("Windows ECH CMake configuration did not generate the expected bounded CA strings")
        configured += 1
    return configured


def flutter_test(root, flutter, arguments):
    dart = flutter / "bin" / "cache" / "dart-sdk" / "bin" / "dart.exe"
    snapshot = flutter / "bin" / "cache" / "flutter_tools.snapshot"
    tool_packages = flutter / "packages" / "flutter_tools" / ".dart_tool" / "package_config.json"
    if not all(p.is_file() for p in (dart, snapshot, tool_packages)):
        raise SetupError("Initialize Flutter with flutter --version before running this wrapper")
    env = dict(os.environ, FLUTTER_ROOT=str(flutter))
    # Invoke the initialized flutter.bat snapshot directly to avoid CMD reinterpreting test arguments.
    command = [str(dart), "--packages=" + str(tool_packages), str(snapshot), "test",
               "--no-pub", "--concurrency=1", *arguments]
    with subprocess.Popen(command, cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, encoding="utf-8", errors="replace") as child:
        failed_ca = False
        for line in child.stdout:
            print(line, end="", flush=True)
            failed_ca |= "ca_bundle.h" in line.lower() and CA_ERROR.search(line) is not None
        return child.wait(), failed_ca


def main():
    p = argparse.ArgumentParser(description=__doc__, epilog=(
        "Prerequisites: initialized Flutter SDK, flutter pub get, Visual Studio C++ tools, "
        "official 7-Zip CLI; do not run a concurrent Flutter build in this checkout. "
        "Use -- to separate Flutter test arguments. --offline disables this wrapper's libmpv download only."))
    p.add_argument("--flutter-root", type=Path, help="Flutter SDK root; defaults to FLUTTER_ROOT or flutter.bat on PATH")
    p.add_argument("--seven-zip", type=Path, help="Official 7-Zip CLI executable, e.g. 7z.exe or 7zz.exe")
    p.add_argument("--archive", type=Path, help="Local copy of the pinned libmpv .7z archive")
    p.add_argument("--offline", action="store_true", help="Do not download the libmpv archive")
    p.add_argument("--check-only", action="store_true", help="Inspect existing caches without changing them or running Flutter")
    p.add_argument("--prepare-only", action="store_true", help="Prepare libmpv and existing ECH caches without running Flutter")
    argv = sys.argv[1:]
    if "--" in argv:
        separator = argv.index("--")
        opts, remaining = p.parse_args(argv[:separator]), argv[separator + 1:]
    else:
        opts, remaining = p.parse_args(argv), []
    if any(flag in {"--pub", "--no-no-pub", "--no-pub=false"}
           or flag.startswith(("--pub=", "--no-no-pub=")) for flag in remaining):
        p.error("The wrapper requires --no-pub")
    if sys.platform != "win32" or (os.environ.get("PROCESSOR_ARCHITEW6432") or
                                  os.environ.get("PROCESSOR_ARCHITECTURE")) != "AMD64":
        p.error("This wrapper targets Windows x64 host tests only")
    root = Path(__file__).absolute().parent.parent
    tool = root / ".dart_tool"
    if not (tool / "package_config.json").is_file():
        raise SetupError("Run flutter pub get first; package configuration is missing")
    packages = package_roots(tool / "package_config.json")
    media_bundle_is_pinned(packages["media_kit"])
    shared = tool / "hooks_runner" / "shared"
    fix = root / "tool" / "msvc_ca.cmake"
    source = packages["ech_http"] / "src"
    media_prepare(shared, opts)
    configure_ech(shared, source, fix, check_only=opts.check_only)
    if opts.check_only or opts.prepare_only:
        return 0
    flutter = opts.flutter_root or os.environ.get("FLUTTER_ROOT")
    if not flutter and (launcher := shutil.which("flutter.bat")):
        flutter = Path(launcher).absolute().parent.parent
    if not flutter:
        raise SetupError("Set FLUTTER_ROOT, add flutter.bat to PATH, or use --flutter-root")
    status, failed_ca = flutter_test(root, Path(flutter).absolute(), remaining)
    if status and failed_ca and configure_ech(shared, source, fix):
        print("Retrying once after the Windows ECH CA header workaround.", flush=True)
        status, _ = flutter_test(root, Path(flutter).absolute(), remaining)
    return status


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (SetupError, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        print(f"Windows test setup: {exc}", file=sys.stderr)
        sys.exit(1)
