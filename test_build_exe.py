import io
import lzma
from pathlib import Path
import tarfile
import tempfile
import unittest

from build_exe import ADDED_FILES, digest, write_payload
from prepare_player_runtime import compact_java_data


class RuntimeRepackTests(unittest.TestCase):
    def test_compaction_preserves_json_tokens_and_paths(self):
        with tempfile.TemporaryDirectory() as folder:
            modules = Path(folder)
            pc = modules / "minecraft-data/minecraft-data/data/pc/26.4.1"
            pc.mkdir(parents=True)
            data = pc / "protocol.json"
            data.write_bytes(rb'{ "text" : "a  b \" c \\ d", "x":1.00, "x": -0, "v": 1e+09 }' + b'\r\n')
            before = data.stat().st_size
            saved = compact_java_data(modules)
            self.assertEqual(data.read_bytes(), rb'{"text":"a  b \" c \\ d","x":1.00,"x":-0,"v":1e+09}')
            self.assertEqual(saved, before - data.stat().st_size)
            self.assertEqual(compact_java_data(modules), 0)

    def test_replaces_modules_and_regenerates_both_manifests(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            harness = root / "harness"
            harness.mkdir()
            modules = root / "node_modules"
            modules.mkdir()
            (modules / "new.js").write_bytes(b"new runtime")
            old_node = b"original node"
            old_manifest = (digest(old_node).lower() + "  player-runtime/node.exe\n").encode()
            old_files = {"tool.txt": b"old tool", "PLAYER-RUNTIME.sha256": old_manifest}
            for name in old_files.keys() | ADDED_FILES:
                (harness / name).write_bytes(b"new source")
            old_checksums = ("\n".join(f"{digest(data)}  {name}" for name, data in old_files.items()) + "\n").encode()
            payload = io.BytesIO()
            with tarfile.open(fileobj=payload, mode="w:xz") as archive:
                for name, data in {
                    **old_files, "SHA256SUMS.txt": old_checksums,
                    "player-runtime/node.exe": old_node, "node_modules/old.js": b"obsolete",
                }.items():
                    entry = tarfile.TarInfo(name)
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
            destination = root / "new.tar.xz"
            write_payload(payload.getvalue(), destination, harness, modules)
            with tarfile.open(destination, "r:xz") as archive:
                files = {entry.name: archive.extractfile(entry).read() for entry in archive if entry.isfile()}
            self.assertNotIn("node_modules/old.js", files)
            self.assertEqual(files["player-runtime/node.exe"], old_node)
            self.assertEqual(files["node_modules/new.js"], b"new runtime")
            for manifest_name in ("SHA256SUMS.txt", "PLAYER-RUNTIME.sha256"):
                for line in files[manifest_name].decode().splitlines():
                    expected, name = line.split("  ", 1)
                    self.assertEqual(digest(files[name]), expected.upper())
            self.assertIn(b"node_modules/new.js", files["PLAYER-RUNTIME.sha256"])


if __name__ == "__main__":
    unittest.main()
