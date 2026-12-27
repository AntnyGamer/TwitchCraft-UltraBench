"""Repack UltraBench with the original launcher and rebuilt pinned player modules."""

import argparse
import hashlib
import io
import lzma
from pathlib import Path
import struct
import tarfile
import tempfile

from prepare_player_runtime import prepare


ORIGINAL_SHA256 = "6fbff62599e22f373f9f12ae3dc6bb5d8c3d5683271db325ac6c3d4ebe12ee23"
ORIGINAL_PAYLOAD_SHA256 = "592E67E1D9FBD851AED4762DA138ABC415C63CC685D78AEA57074C27D7F01229"
LAUNCHER_LENGTH = 18_944
ORIGINAL_PAYLOAD_LENGTH = 29_248_412
ADDED_FILES = {"Measure-UltraBenchStorage.ps1", "Run-LogCases.ps1", "package-26.4.json", "package-26.4-lock.json"}


def digest(data):
    return hashlib.sha256(data).hexdigest().upper()


def read_harness(harness, upstream_checksums, runtime_manifest):
    files = {}
    for line in upstream_checksums.decode("utf-8-sig").splitlines():
        _, name = line.split("  ", 1)
        files[name] = (harness / name).read_bytes()
    for name in sorted(ADDED_FILES):
        files[name] = (harness / name).read_bytes()
    files["PLAYER-RUNTIME.sha256"] = runtime_manifest
    files["SHA256SUMS.txt"] = (
        "\n".join(f"{digest(data)}  {name}" for name, data in files.items()) + "\n"
    ).encode("ascii")
    return files


def runtime_checksums(original_manifest, modules):
    # The verified input executable supplies the untouched bundled Node runtime.
    retained = []
    for line in original_manifest.decode("utf-8-sig").splitlines():
        digest_text, name = line.split("  ", 1)
        if name.startswith("player-runtime/"):
            retained.append(f"{digest_text.lower()}  {name}")
    if not any(line.endswith("  player-runtime/node.exe") for line in retained):
        raise ValueError("The verified archive lacks the bundled Node checksum.")
    for path in sorted(modules.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Unexpected symlink in rebuilt player runtime: {path}")
        if path.is_file():
            with path.open("rb") as source:
                file_hash = hashlib.file_digest(source, "sha256").hexdigest()
            retained.append(f"{file_hash}  node_modules/{path.relative_to(modules).as_posix()}")
    return ("\n".join(sorted(retained)) + "\n").encode("ascii")


def write_payload(original_payload, destination, harness, modules):
    # Read both manifests from the verified original archive, not the source
    # checkout. The original runtime manifest is retained in Git as provenance.
    manifests = {}
    with tarfile.open(fileobj=lzma.LZMAFile(io.BytesIO(original_payload)), mode="r|") as original:
        for entry in original:
            if entry.name in {"SHA256SUMS.txt", "PLAYER-RUNTIME.sha256"}:
                manifests[entry.name] = original.extractfile(entry).read()
                if len(manifests) == 2:
                    break
    if len(manifests) != 2:
        raise ValueError("Original archive is missing a checksum manifest.")
    replacements = read_harness(
        harness, manifests["SHA256SUMS.txt"],
        runtime_checksums(manifests["PLAYER-RUNTIME.sha256"], modules),
    )

    with (
        tarfile.open(fileobj=lzma.LZMAFile(io.BytesIO(original_payload)), mode="r|") as original,
        lzma.open(destination, "wb", preset=3) as compressed,
        tarfile.open(fileobj=compressed, mode="w|", format=tarfile.PAX_FORMAT) as updated,
    ):
        for entry in original:
            if entry.name == "node_modules" or entry.name.startswith("node_modules/"):
                continue
            if entry.name in replacements:
                data = replacements.pop(entry.name)
                entry.size = len(data)
                entry.pax_headers.pop("size", None)
                updated.addfile(entry, io.BytesIO(data))
            else:
                updated.addfile(entry, original.extractfile(entry) if entry.isfile() else None)
        if set(replacements) != ADDED_FILES:
            raise ValueError(f"Unexpected differences in the archive's file list: {sorted(replacements)}")
        for name, data in replacements.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            entry.mode = 0o644
            updated.addfile(entry, io.BytesIO(data))
        updated.add(modules, arcname="node_modules")


def update_launcher(original, payload):
    launcher = bytearray(original[:LAUNCHER_LENGTH])
    # The known launcher uses the payload length in IL and in assembly metadata.
    for offset, encoding in ((2699, "<I"), (16067, "<Q")):
        if struct.unpack_from(encoding, launcher, offset)[0] != ORIGINAL_PAYLOAD_LENGTH:
            raise ValueError("The original launcher's payload length field changed.")
        struct.pack_into(encoding, launcher, offset, len(payload))
    for offset in (17620, 17628):  # VS_FIXEDFILEINFO file and product version
        if struct.unpack_from("<I", launcher, offset)[0] != 15 << 16:
            raise ValueError("The original launcher's version resource changed.")
        struct.pack_into("<I", launcher, offset, 16 << 16)

    replacements = (
        (ORIGINAL_PAYLOAD_SHA256, digest(payload), 2),
        ("R15-", "R16-", 1),
        ("Reviewed-15", "Reviewed-16", 2),
        ("1.0.15.0", "1.0.16.0", 3),
    )
    for previous, current, count in replacements:
        before = previous.encode("utf-16-le")
        after = current.encode("utf-16-le")
        if len(before) != len(after) or launcher.count(before) != count:
            raise ValueError(f"Unexpected launcher string table entry: {previous}")
        launcher = launcher.replace(before, after)
    return launcher


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original_r15_exe", type=Path)
    parser.add_argument("output_exe", type=Path)
    parser.add_argument("--harness", type=Path, default=Path(__file__).parent / "harness")
    parser.add_argument("--work-directory", type=Path)
    args = parser.parse_args()

    original = args.original_r15_exe.read_bytes()
    if digest(original).lower() != ORIGINAL_SHA256:
        parser.error("Use the original Reviewed-15 Windows x64 executable.")
    original_payload = original[LAUNCHER_LENGTH:]
    if digest(original_payload) != ORIGINAL_PAYLOAD_SHA256:
        raise ValueError("The original payload checksum is unexpected.")
    with tempfile.TemporaryDirectory(dir=args.work_directory, prefix="ultrabench-") as folder:
        packed = Path(folder) / "payload.tar.xz"
        modules = prepare(args.harness, Path(folder) / "players")
        write_payload(original_payload, packed, args.harness, modules)
        payload = packed.read_bytes()
        launcher = update_launcher(original, payload)
        with args.output_exe.open("xb") as destination:
            destination.write(launcher)
            destination.write(payload)
    print(f"Executable: {args.output_exe}")
    print(f"SHA-256: {digest(args.output_exe.read_bytes())}")
    print(f"Cache folder: R16-{digest(payload)[:12]}")


if __name__ == "__main__":
    main()
