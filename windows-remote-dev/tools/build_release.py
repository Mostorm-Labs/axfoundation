"""Build or verify a byte-reproducible Windows Remote Dev release (Python 3.9+)."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import stat
import tempfile
from zipfile import ZIP_STORED, ZipFile, ZipInfo


SOURCE = Path(__file__).resolve().parents[1]
PRODUCT = "axfoundation-windows-remote-dev"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def source_files():
    paths = [SOURCE / "version.json", SOURCE / "README.md", *SOURCE.glob("*.ps1")]
    paths.extend((SOURCE / "lib").glob("*.ps1"))
    paths.extend(path for path in (SOURCE / "templates").rglob("*") if path.is_file())
    files = {}
    for path in sorted(paths):
        for entry in (path, *path.relative_to(SOURCE).parents):
            candidate = entry if entry.is_absolute() else SOURCE / entry
            attributes = getattr(candidate.lstat(), "st_file_attributes", 0)
            if candidate.is_symlink() or attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                raise ValueError(f"Reparse point in release source: {candidate}")
        files[path.relative_to(SOURCE).as_posix()] = path.read_bytes()
    return files


def build(output):
    files = source_files()
    manifest = json.loads(files["version.json"])
    version = manifest["version"]
    if manifest["product"] != PRODUCT or not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Invalid product or version in version.json")
    manifest["files"] = [
        {"path": path, "bytes": len(data), "sha256": sha256(data)}
        for path, data in sorted(files.items())
    ]
    files["release.json"] = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
    output.mkdir(parents=True, exist_ok=True)
    archive = output / f"{PRODUCT}-{version}.zip"
    with tempfile.TemporaryDirectory(dir=output) as work:
        temporary = Path(work) / archive.name
        with ZipFile(temporary, mode="w", compression=ZIP_STORED) as bundle:
            for path, data in sorted(files.items()):
                item = ZipInfo(path, date_time=(1980, 1, 1, 0, 0, 0))
                item.create_system = 3
                item.external_attr = (stat.S_IFREG | 0o644) << 16
                bundle.writestr(item, data)
        digest = sha256(temporary.read_bytes())
        verify(temporary, digest)
        temporary.replace(archive)
        checksum = Path(work) / f"{archive.name}.sha256"
        checksum.write_bytes(f"{digest}  {archive.name}\n".encode("ascii"))
        checksum.replace(output / checksum.name)
    print(f"{digest}  {archive.name}")


def verify(archive, expected):
    if not re.fullmatch(r"[a-fA-F0-9]{64}", expected) or sha256(archive.read_bytes()) != expected.lower():
        raise ValueError("Archive SHA-256 differs from the pinned value")
    with ZipFile(archive) as bundle:
        names = bundle.namelist()
        if len({name.casefold() for name in names}) != len(names):
            raise ValueError("Duplicate ZIP member")
        for item in bundle.infolist():
            parts = item.filename.split("/")
            if not all(re.fullmatch(r"[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)*", part) for part in parts):
                raise ValueError("Unsafe ZIP member name")
            if not stat.S_ISREG(item.external_attr >> 16):
                raise ValueError("Expected a regular ZIP member")
        manifest = json.loads(bundle.read("release.json"))
        if manifest["product"] != PRODUCT or manifest["schemaVersion"] != 1:
            raise ValueError("Unknown release manifest")
        files = manifest["files"]
        if sorted(names) != sorted(["release.json", *(entry["path"] for entry in files)]):
            raise ValueError("Archive and manifest file lists differ")
        for entry in files:
            data = bundle.read(entry["path"])
            if len(data) != entry["bytes"] or sha256(data) != entry["sha256"]:
                raise ValueError(f"Manifest checksum mismatch: {entry['path']}")
    return manifest["version"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    builder = commands.add_parser("build")
    builder.add_argument("--output", type=Path, required=True)
    verifier = commands.add_parser("verify")
    verifier.add_argument("archive", type=Path)
    verifier.add_argument("--sha256", required=True)
    args = parser.parse_args()
    try:
        if args.command == "build":
            build(args.output)
        else:
            print(f"Verified {PRODUCT} {verify(args.archive, args.sha256)}")
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"Release operation failed: {error}\n")


if __name__ == "__main__":
    main()
