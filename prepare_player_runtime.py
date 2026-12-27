"""Assemble the two pinned, isolated UltraBench player dependency trees."""
import argparse
import hashlib
import json
import re
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request


def npm_ci(folder):
    npm = shutil.which("npm.cmd") or shutil.which("npm")
    if not npm:
        raise RuntimeError("Install Node.js and npm before preparing the player runtime.")
    subprocess.run(
        # No CLI shims are needed. Nested .bin symlinks break the payload manifest.
        [npm, "ci", "--no-bin-links", "--ignore-scripts", "--no-audit", "--no-fund"],
        cwd=folder, check=True,
    )


def overlay(pin, modules, scratch):
    package = pin["Package"]
    archive = scratch / (package + ".tar.gz")
    url = f"https://codeload.github.com/{pin['Repository']}/tar.gz/{pin['Commit']}"
    with urllib.request.urlopen(url, timeout=120) as response, archive.open("wb") as output:
        shutil.copyfileobj(response, output)
    with archive.open("rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    if digest != pin["ArchiveSha256"]:
        raise ValueError(f"Compatibility archive checksum mismatch: {package}")
    target = modules / package
    if package == "minecraft-data":
        target /= "minecraft-data"
        shutil.rmtree(target)
        target.mkdir()
    with tarfile.open(archive, "r:gz") as bundle:
        members = []
        for member in bundle.getmembers():
            parts = PurePosixPath(member.name).parts
            if len(parts) < 2:
                continue
            relative = parts[1:]
            if any(part in ("", ".", "..") or "\\" in part for part in relative):
                raise ValueError(f"Unsafe compatibility archive path: {member.name}")
            if not (member.isfile() or member.isdir()):
                raise ValueError(f"Unexpected compatibility archive entry: {member.name}")
            members.append(member.replace(name="/".join(relative)))
        bundle.extractall(target, members=members, filter="data")


# Keep every version and data path. Match strings before whitespace so escapes,
# duplicate keys, numeric spellings and the order of entries survive unchanged.
_JSON_TOKEN = re.compile(rb'"(?:[^"\\]++|\\.)*+"|[ \t\r\n]+')


def compact_java_data(modules):
    root = modules / "minecraft-data/minecraft-data/data/pc"
    saved = 0
    for path in root.rglob("*.json"):
        if path.is_symlink():
            raise ValueError(f"Unexpected linked dataset: {path}")
        original = path.read_bytes()
        compact = _JSON_TOKEN.sub(lambda m: m[0] if m[0].startswith(b'"') else b'', original)
        if len(compact) < len(original):
            if json.loads(compact) != json.loads(original):
                raise ValueError(f"Compaction changed dataset: {path}")
            path.write_bytes(compact)
            saved += len(original) - len(compact)
    return saved


def prune_modules(modules):
    # Only Java Edition is used. Keep common Bedrock metadata loaded by the
    # wrapper, but do not bundle the large, unused per-version datasets.
    bedrock = modules / "minecraft-data/minecraft-data/data/bedrock"
    if bedrock.is_dir():
        for child in bedrock.iterdir():
            if child.is_dir() and child.name != "common":
                shutil.rmtree(child)
    for path in (modules / ".bin", modules / ".package-lock.json"):
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()


def install_protocol_779(modules, node):
    """Build the 26.4.1 client schema on the integrity-locked Volmit 26.4 stack."""
    wrapper = modules / "minecraft-data"
    data = wrapper / "minecraft-data/data"
    pc = data / "pc"
    target = pc / "26.4.1"
    target.mkdir()

    def read(path):
        return json.loads(path.read_text(encoding="utf-8"))

    def write(path, value):
        path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8", newline="\n")

    # Mojang 26.4.1 ServerboundSetGameRulePacket.Entry uses holderRegistry
    # (VarInt) instead of a resource key. Clientbound game_rule_values still
    # uses the original GameRule. Custom payloads remain opaque byte buffers.
    protocol = read(pc / "26.4/protocol.json")
    entries = protocol["play"]["toServer"]["types"]["packet_set_game_rule"][1][0]
    if entries != {"name": "entries", "type": ["array", {"countType": "varint", "type": "GameRule"}]}:
        raise ValueError("Unexpected 26.4 game-rule codec. Review the 779 patch before rebuilding.")
    entries["type"][1]["type"] = ["container", [
        {"name": "id", "type": "varint"}, {"name": "value", "type": "string"},
    ]]
    write(target / "protocol.json", protocol)
    version = {"version": 779, "minecraftVersion": "26.4.1", "majorVersion": "26.4", "releaseType": "release"}
    write(target / "version.json", version)
    paths = read(data / "dataPaths.json")
    paths["pc"]["26.4.1"] = {**paths["pc"]["26.4"], "version": "pc/26.4.1", "protocol": "pc/26.4.1"}
    write(data / "dataPaths.json", paths)
    versions = pc / "common/versions.json"
    write(versions, [*read(versions), "26.4.1"])
    releases = pc / "common/protocolVersions.json"
    write(releases, [dict(version, dataVersion=5141, usesNetty=True), *read(releases)])
    subprocess.run([node, "bin/generate_data.js"], cwd=wrapper, check=True)

    # Extend only the pinned clients' version lists, preserving explicit
    # version selection and the existing 26.4 default.
    for name in ("mineflayer/lib/version.js", "minecraft-protocol/src/version.js"):
        path = modules / name
        source = path.read_bytes()
        if source.count(b"'26.4']") != 1:
            raise ValueError(f"Unexpected version list in {name}. Review the 779 patch.")
        path.write_bytes(source.replace(b"'26.4']", b"'26.4', '26.4.1']"))


def prepare(harness, output):
    harness, output = Path(harness).resolve(), Path(output).resolve()
    output.mkdir(parents=True, exist_ok=False)
    for name in ("package.json", "package-lock.json", "BenchPlayers.cjs", "Test-Players.cjs"):
        shutil.copyfile(harness / name, output / name)
    npm_ci(output)
    modules = output / "node_modules"
    sources = json.loads((harness / "PLAYER-RUNTIME-SOURCES.json").read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory(prefix="ultrabench-pins-") as folder:
        for pin in sources["compatibilityPins"]:
            overlay(pin, modules, Path(folder))
    node = shutil.which("node")
    if not node:
        raise RuntimeError("Node.js is required to regenerate the pinned data index.")
    subprocess.run([node, "bin/generate_data.js"], cwd=modules / "minecraft-data", check=True)
    prune_modules(modules)

    modern = modules / "ultrabench-26.4"
    modern.mkdir()
    shutil.copyfile(harness / "package-26.4.json", modern / "package.json")
    shutil.copyfile(harness / "package-26.4-lock.json", modern / "package-lock.json")
    npm_ci(modern)
    install_protocol_779(modern / "node_modules", node)
    prune_modules(modern / "node_modules")

    saved = compact_java_data(modules) + compact_java_data(modern / "node_modules")
    print(f"Removed {saved:,} bytes of JSON whitespace from player data.")
    subprocess.run([node, "--test", "Test-Players.cjs"], cwd=output, check=True)
    return modules


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--harness", type=Path, default=Path(__file__).parent / "harness")
    parser.add_argument("--output", type=Path, required=True, help="New scratch directory; must not exist.")
    args = parser.parse_args()
    prepare(args.harness, args.output)
