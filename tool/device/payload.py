"""Extra checks for a release APK: license assets, native alignment, Flutter registration."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import zipfile


def load_alignment(elf):
    if len(elf) < 64 or elf[:6] != b"\x7fELF\x02\x01":
        raise ValueError("Expected little-endian ELF64")
    base = struct.unpack_from("<Q", elf, 32)[0]
    size, count = struct.unpack_from("<HH", elf, 54)
    if size < 56 or not 1 <= count <= 512 or base + size * count > len(elf):
        raise ValueError("Invalid ELF program headers")
    alignments = []
    for i in range(count):
        typ, _, offset, vaddr, _, _, _, alignment = struct.unpack_from("<IIQQQQQQ", elf, base + i * size)
        if typ != 1:
            continue
        if not alignment or alignment & (alignment - 1) or (vaddr - offset) % alignment:
            raise ValueError("Invalid ELF LOAD alignment")
        alignments.append(alignment)
    if not alignments:
        raise ValueError("ELF without PT_LOAD")
    return min(alignments)


def inspect_apk(apk, root):
    with zipfile.ZipFile(apk) as archive:
        if archive.testzip() is not None:
            raise ValueError("Package CRC check failed")
        names = archive.namelist()
        dex = [archive.read(name) for name in names if name.startswith("classes") and name.endswith(".dex")]
        markers = ["io/flutter/plugins/GeneratedPluginRegistrant", "org/libtorrent4j/swig/libtorrent_jni",
                   "com.example.kazumi/enhanced/torrent/methods", "com.predidit.kazumi/enhanced/library",
                   "com/example/kazumi/torrent/TorrentService", "com/example/kazumi/MainActivity"]
        missing = [x for x in markers if not any(x.encode() in buf for buf in dex)]
        notices = ["LICENSE", "assets/shaders/LICENSE"] + [p.relative_to(root).as_posix() for p in
                   sorted((root / "docs/enhanced/licenses").glob("*.txt"))]
        if len(notices) < 17:
            raise ValueError("Expected project and third-party notices")
        for name in notices:
            packed = archive.read("assets/flutter_assets/" + name)
            # A Git archive may normalize CRLF for upstream LICENSE files.
            if packed.replace(b"\r\n", b"\n") != (root / name).read_bytes().replace(b"\r\n", b"\n"):
                raise ValueError("Mismatched notice: " + name)
        libraries = {}
        for name in names:
            if name.startswith("lib/") and name.endswith(".so"):
                value = archive.read(name)
                libraries[name] = {"min_load_alignment": load_alignment(value),
                                   "sha256": hashlib.sha256(value).hexdigest()}
        return {"apk": apk.name, "verified_notices": len(notices), "missing_dex_markers": missing,
                "all_loads_ge_16k": bool(libraries) and all(v["min_load_alignment"] >= 16384 for v in libraries.values()),
                "native": libraries}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", nargs="+", type=Path)
    args = parser.parse_args()
    results = [inspect_apk(path, Path(__file__).resolve().parents[2]) for path in args.apk]
    print(json.dumps(results, indent=2))
    if any(row["missing_dex_markers"] or not row["native"] for row in results):
        raise SystemExit(1)
