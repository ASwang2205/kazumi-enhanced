"""Pinned, project-only SDK restore for webview_windows; no global NuGet state."""
from pathlib import Path
import hashlib
import subprocess
import sys
import tempfile
import zipfile

# NuGet.org registration catalog SHA-512 verified before pinning this pair.
PACKAGES = {
    "Microsoft.Windows.ImplementationLibrary": ("1.0.220914.1", "b6b1d55bc8df309105cd7733fd200cccc678d703b61b31398a63a146a7148b09"),
    "Microsoft.Web.WebView2": ("1.0.1210.39", "d67144c38d18196af4c20d3e28c5cc1dcc0971f69c688032e3159fe37903f8d3"),
}


def restore(name, version, folder):
    wanted, digest = PACKAGES[name]
    if version != wanted:
        raise SystemExit("Unexpected Windows SDK version; review the plugin lock first")
    folder.mkdir(parents=True, exist_ok=True)
    cache = folder / "archives"
    cache.mkdir(exist_ok=True)
    archive = cache / f"{name}.{version}.nupkg"
    if not archive.is_file():
        slug = name.lower()
        url = f"https://api.nuget.org/v3-flatcontainer/{slug}/{version}/{slug}.{version}.nupkg"
        with tempfile.TemporaryDirectory(dir=cache) as work:
            part = Path(work) / "sdk.nupkg"
            subprocess.run(["curl.exe", "-q", "--proto", "=https", "--fail", "--silent", "--show-error",
                            "--retry", "2", "--max-time", "90", "-o", str(part), url], check=True)
            if hashlib.sha256(part.read_bytes()).hexdigest() != digest:
                raise SystemExit("SDK verification failed")
            part.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise SystemExit("Cached SDK verification failed")
    target = folder / name
    with zipfile.ZipFile(archive) as z:
        for item in z.infolist():
            if item.is_dir():
                continue
            path = target / item.filename
            if not path.resolve().is_relative_to(target.resolve()):
                raise SystemExit("Unexpected SDK member")
            value = z.read(item)
            if not path.exists() or path.read_bytes() != value:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(value)
    print("Verified", name, version)


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["sqlite", config]:
            import json
            from urllib.request import url2pathname
            from urllib.parse import urlsplit
            packages = json.loads(Path(config).read_text(encoding="utf-8"))["packages"]
            uri = next(p["rootUri"] for p in packages if p["name"] == "sqflite_common_ffi")
            lib = Path(url2pathname(urlsplit(uri).path)) / "lib/src/windows/sqlite3.dll"
            print(lib.resolve(strict=True).as_posix())
        case ["install", name, "-Version", version, "-ExcludeVersion", "-OutputDirectory", directory] if name in PACKAGES:
            restore(name, version, Path(directory))
        case _:
            raise SystemExit("Unsupported SDK request from Windows plugin")
