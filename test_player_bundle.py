"""Exercise the packaged PowerShell checker against a complete rebuilt runtime."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from build_exe import digest, runtime_checksums


def check_bundle(harness, modules):
    node = shutil.which("node")
    powershell = shutil.which("powershell.exe")
    if not node or not powershell:
        raise RuntimeError("The bundle check requires Windows Node.js and PowerShell.")
    with tempfile.TemporaryDirectory(prefix="ultrabench-bundle-") as folder:
        root = Path(folder)
        # Copy exactly the files that the release checksum manifest lists.
        names = []
        for line in (harness / "SHA256SUMS.txt").read_text(encoding="ascii").splitlines():
            expected, name = line.split("  ", 1)
            data = (harness / name).read_bytes()
            if digest(data) != expected.upper():
                raise ValueError(f"Source checksum mismatch: {name}")
            (root / name).write_bytes(data)
            names.append(name)
        runtime = root / "player-runtime"
        runtime.mkdir()
        shutil.copyfile(node, runtime / "node.exe")
        shutil.copytree(modules, root / "node_modules")
        with (runtime / "node.exe").open("rb") as source:
            node_hash = hashlib.file_digest(source, "sha256").hexdigest()
        original_manifest = f"{node_hash}  player-runtime/node.exe\n".encode("ascii")
        (root / "PLAYER-RUNTIME.sha256").write_bytes(
            runtime_checksums(original_manifest, root / "node_modules")
        )
        (root / "SHA256SUMS.txt").write_text(
            "".join(f"{digest((root / name).read_bytes())}  {name}\n" for name in names),
            encoding="ascii",
            newline="\n",
        )
        # A PowerShell 7 parent can supply a module path that hides the
        # Windows PowerShell 5.1 built-in modules. Let the child rebuild it.
        env = {key: value for key, value in os.environ.items() if key.lower() != 'psmodulepath'}
        subprocess.run(
            [powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(root / "CHECK-TOOL.ps1")],
            cwd=root, check=True, env=env,
        )
        subprocess.run([str(runtime / "node.exe"), "--test", "Test-Players.cjs"], cwd=root, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, required=True)
    args = parser.parse_args()
    check_bundle(Path(__file__).parent / "harness", args.runtime / "node_modules")
