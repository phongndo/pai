"""Build the same archive from the same executable on any CI host."""

import gzip
import hashlib
import io
import json
import platform
import re
import subprocess
import sys
import tarfile
from pathlib import Path

targets = {
    "aarch64-darwin": ("aarch64-apple-darwin", "darwin-arm64"),
    "x86_64-darwin": ("x86_64-apple-darwin", "darwin-x64"),
    "aarch64-linux": ("aarch64-unknown-linux-gnu", "linux-arm64"),
    "x86_64-linux": ("x86_64-unknown-linux-gnu", "linux-x64"),
}
match = re.search(r'VERSION :: "(\d+\.\d+\.\d+)"', Path("src/cli.odin").read_text())
if match is None:
    sys.exit("No release version found in src/cli.odin")
version = match[1]
out = Path("dist")
base = f"https://github.com/phongndo/pai/releases/download/v{version}"


def archive(path, files):
    with (
        path.open("wb") as raw,
        gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as gz,
        tarfile.open(fileobj=gz, mode="w") as tar,
    ):
        for name, data, mode in files:
            info = tarfile.TarInfo(name)
            info.mode, info.size = mode, len(data)
            tar.addfile(info, io.BytesIO(data))


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def checksums():
    paths = sorted(p for p in out.iterdir() if p.name != "SHA256SUMS")
    (out / "SHA256SUMS").write_text("".join(f"{digest(p)}  {p.name}\n" for p in paths))


def package(binary):
    arch = {"arm64": "aarch64"}.get(platform.machine(), platform.machine())
    target, _ = targets[f"{arch}-{platform.system().lower()}"]
    assert json.loads(subprocess.check_output([binary, "--version"]))["version"] == version
    name = f"pai-v{version}-{target}"
    files = [(name + "/pai", Path(binary).read_bytes(), 0o755)]
    for doc in ("LICENSE", "README.md", "skills/pai/SKILL.md"):
        files.append((name + "/" + doc, Path(doc).read_bytes(), 0o644))
    archive(out / (name + ".tar.gz"), files)
    checksums()


def release():
    # Use only the artifacts from the tested build. Never label one OS as another.
    assets = {system: f"pai-v{version}-{target}.tar.gz" for system, (target, _) in targets.items()}
    if {p.name for p in out.iterdir()} != set(assets.values()):
        sys.exit("expected exactly four release archives for this version")
    systems = {s: {"url": f"{base}/{name}", "sha256": digest(out / name)} for s, name in assets.items()}
    (out / "release.json").write_text(json.dumps({"version": version, "systems": systems}, indent=2) + "\n")
    formula = Path("scripts/pai.rb.in").read_text().replace("@version@", version)
    for key, asset in systems.items():
        formula = formula.replace(f"@{key}@", f'url "{asset["url"]}"\n      sha256 "{asset["sha256"]}"')
    (out / "pai.rb").write_text(formula)
    script = Path("scripts/install.sh").read_text()
    if "PAI_VERSION:-" + version + "}" not in script:
        sys.exit("installer version mismatch")
    (out / "install.sh").write_text(script)

    # One self-contained npm tarball. No postinstall scripts or additional downloads.
    manifest = {
        "name": "@phongndo/pai",
        "version": version,
        "license": "MIT",
        "description": "Dispatch and coordinate coding agents through native drivers and ACP",
        "repository": "github:phongndo/pai",
        "bin": {"pai": "bin/pai.cjs"},
        "os": ["darwin", "linux"],
        "cpu": ["x64", "arm64"],
    }
    files = [
        ("package/package.json", json.dumps(manifest, indent=2).encode(), 0o644),
        ("package/bin/pai.cjs", Path("scripts/pai.cjs").read_bytes(), 0o755),
    ]
    for doc in ("LICENSE", "README.md"):
        files.append(("package/" + doc, Path(doc).read_bytes(), 0o644))
    for system, name in assets.items():
        with tarfile.open(out / name) as tar:
            binary = tar.extractfile(name.removesuffix(".tar.gz") + "/pai")
            if binary is None:
                sys.exit(f"Expected an executable file in {name}")
            with binary:
                data = binary.read()
            files.append(("package/bin/" + targets[system][1], data, 0o755))
    archive(out / "pai.tgz", files)
    checksums()


if __name__ == "__main__":
    out.mkdir(exist_ok=True)
    if sys.argv[1:] == ["release"]:
        release()
    elif sys.argv[1:] == ["version"]:
        print(version)
    else:
        package(sys.argv[1])
