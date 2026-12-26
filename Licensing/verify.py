"""Verify packaged notice bytes offline. Optionally compare the vendor dSYMs."""
import argparse
import csv
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent
SDK = "dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912"
SYMBOLS = "ffc0c27ad6362a12583e54c572084d12dfe960614dd545cc82f4d6ae9eb5276b"
SLICES = {"ios-arm64": "iOS arm64", "ios-x86_64_arm64-simulator": "iOS Simulator arm64",
          "macos-x86_64_arm64": "macOS arm64"}


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def rows(path):
    with (ROOT / path).open(encoding="utf-8") as source:
        return list(csv.DictReader(source, delimiter="\t"))


def verify_notices():
    subprocess.run([ROOT.parent / "scripts/install-notices.sh", "--check"], check=True)
    data = (ROOT / "Third Party Notices.txt").read_bytes()
    seen = set()
    end = 0
    for row in rows("Manifest.tsv"):
        name = row["component"]
        start, size = int(row["offset"]), int(row["bytes"])
        require(name not in seen and size > 0 and end <= start < start + size <= len(data), name)
        require(row["source"].startswith("https://") and row["source"].encode() in data[end:start], name)
        end = start + size
        require(hashlib.sha256(data[start:end]).hexdigest() == row["sha256"], name)
        seen.add(name)
    require({r["primary notice"] for r in rows("Components.tsv")} <= seen, "Unmapped dependency")
    require({"wrapper", "webrtc", "libaom-patents", "rust-MIT", "rust-compiler-builtins",
             "libc-MIT", "rustc-demangle-MIT", "rust-stdarch"} <= seen, "Missing notices")
    print(f"Verified {len(seen)} original texts")


def check_archive(path, expected):
    h = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            h.update(block)
    require(h.hexdigest() == expected, f"Unexpected archive {path}")


def dwarf(path, *options):
    return subprocess.check_output(["xcrun", "dwarfdump", "--arch=arm64", *options, path])


def uuid(path):
    return re.search(rb"UUID: ([0-9A-F-]+) \(arm64\)", dwarf(path, "--uuid")).group(1)


def compare(path):
    framework = path / "WebRTC-M158.xcframework.zip"
    debug = path / "WebRTC-M158-dSYM.zip"
    check_archive(framework, SDK)
    check_archive(debug, SYMBOLS)
    with tempfile.TemporaryDirectory() as work, zipfile.ZipFile(framework) as sdk, zipfile.ZipFile(debug) as symbols:
        for variant, label in SLICES.items():
            directory = f"WebRTC.xcframework/{variant}/WebRTC.framework/"
            binary = directory + ("Versions/A/" if variant.startswith("macos") else "") + "WebRTC"
            fw = sdk.extract(binary, work)
            ds = symbols.extract(f"WebRTC-{variant}.dSYM/Contents/Resources/DWARF/WebRTC", work)
            require(uuid(fw) == uuid(ds), f"{label} UUID mismatch")
            units = [s for s in dwarf(ds, "--debug-info", "--recurse-depth=0").splitlines() if b"DW_AT_name" in s]
            found = set()
            with subprocess.Popen(["xcrun", "dwarfdump", "--arch=arm64", "--debug-line", ds],
                                  stdout=subprocess.PIPE) as proc:
                for line in proc.stdout:
                    if b"third_party/" in line:
                        found.update(re.findall(rb"third_party/([\w+.\-]+)", line))
                require(proc.wait() == 0, "Line table failure")
            for unit in units:
                found.update(re.findall(rb"third_party/([\w+.\-]+)", unit))
            expected = {r["DWARF directory"] for r in rows("Components.tsv") if r[label] == "yes"}
            delta = expected ^ {s.decode() for s in found}
            require(not delta, f"{label} unexpected inventory difference {delta}")
            print(label, uuid(fw).decode(), len(units), "units,", len(found), "directory names")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--vendor", type=Path, help="Directory containing both original M158 archives")
    args = parser.parse_args()
    verify_notices()
    if args.vendor:
        compare(args.vendor)
