#!/usr/bin/python3
"""Build offline from the exact public source ZIP. Use only trusted local source."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
import unicodedata
import zipfile


HERE = Path(__file__).resolve().parent
VERSION = "1.2"
RELEASE = "Mesto-" + VERSION
DOCS = ("Инструкция.txt", "Промт для ИИ.txt")
SOURCES = (
    "Info.plist", "Main.m", "Review.h", "Review.m", "ChatGPT.h", "ChatGPT.m", "Icon.m",
    "Scan.h", "Scan.m", "report.html", "build.sh", "Сборка.txt",
) + DOCS
EXECUTABLE = "Contents/MacOS/Mesto"
TEMPLATE = "Contents/Resources/report.html"
APP_FILES = ("Contents/Info.plist", EXECUTABLE, "Contents/Resources/Mesto.icns",
             TEMPLATE, "Contents/_CodeSignature/CodeResources")
BLOCKED = (
    "/Users/", "/private/var/folders/", "/var/folders/",
    "com.apple.quarantine", ".command",
    "bin/codex", "Tools/codex", "codex-cli/", "@openai/codex", "codex login",
    *{s for s in (Path.home().name, os.environ.get("USER")) if s and len(s) > 4 and s != "runner"},
)
SECRET = re.compile(rb"(?:sk-[A-Za-z0-9_-]{24,}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]+\.|"
                    rb"-----BEGIN [A-Z ]*PRIVATE KEY-----|Bearer [A-Za-z0-9_.-]{18,})")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def inspect_file(path):
    require(path.is_file() and not path.is_symlink(), f"Missing or unsafe file: {path}")
    data = path.read_bytes()
    require(data, f"Empty file: {path}")
    for token in BLOCKED:
        require(token.encode() not in data and token.encode("utf-16le") not in data,
                f"Personal data or legacy installer reference in {path.name}")
    require(not SECRET.search(data), f"Possible credential in {path.name}")
    if path.name == "build.sh":
        require(not re.search(rb"\b(curl|wget|npm|npx|brew|codex)\b", data),
                "Unexpected external dependency in build.sh")
    if path.name == "Mesto":
        for token in (b"MESTO_MOCK", b"MESTO_FIXTURE", b"MESTO_OUTPUT"):
            require(token not in data, "Testing hook in release executable")
    return data


def mode_for(path):
    return 0o755 if path.name in ("Mesto", "build.sh") else 0o644


def pack(stage, name, entries):
    dest = stage / (name + ".zip")
    with zipfile.ZipFile(dest, "x") as archive:
        for rel, path in entries.items():
            info = zipfile.ZipInfo(name + "/" + rel, date_time=(2026, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (stat.S_IFREG | mode_for(path)) << 16
            archive.writestr(info, inspect_file(path), compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with zipfile.ZipFile(dest) as archive:
        require(archive.testzip() is None, f"Corrupt archive: {dest}")
        for rel, path in entries.items():
            info = archive.getinfo(name + "/" + rel)
            require((info.external_attr >> 16) == (stat.S_IFREG | mode_for(path)),
                    f"Unexpected ZIP mode: {rel}")
    subprocess.run(["/usr/bin/ditto", "-x", "-k", dest, stage], check=True)
    root = stage / name
    check_tree(root, entries)
    for rel, path in entries.items():
        require((root / rel).read_bytes() == path.read_bytes(), f"Round-trip failed: {rel}")
        require(bool((root / rel).stat().st_mode & stat.S_IXUSR) == bool(mode_for(path) & stat.S_IXUSR),
                f"Unexpected executable permission: {rel}")
    return root


def check_tree(root, files):
    seen = set()
    for item in root.rglob("*"):
        require(not item.is_symlink(), f"Unexpected symlink: {item}")
        if not item.is_dir():
            seen.add(unicodedata.normalize("NFC", item.relative_to(root).as_posix()))
    require(seen == set(files), f"Unexpected or missing files: {seen ^ set(files)}")


def build(src, stage):
    info = plistlib.loads((src / "Info.plist").read_bytes())
    require(info["CFBundleShortVersionString"] == VERSION and info["CFBundleExecutable"] == "Mesto",
            "Wrong app version or executable")
    require(os.access(src / "build.sh", os.X_OK), "build.sh lost its executable bit")
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "TMPDIR": str(stage) + "/"}
    for key in ("HOME", "SDKROOT", "DEVELOPER_DIR"):
        if os.environ.get(key):
            env[key] = os.environ[key]
    output = subprocess.check_output(["/bin/zsh", "-f", "./build.sh", stage / "build"],
                                     cwd=src, env=env, text=True)
    app = Path(output.strip()).resolve()
    require(app.name == "Место.app" and stage / "build" in app.parents, "Unexpected build output")
    check_tree(app, APP_FILES)
    for rel in ("Contents/Info.plist", TEMPLATE):
        require((app / rel).read_bytes() == (src / Path(rel).name).read_bytes(), f"Changed {rel}")
    require((app / TEMPLATE).read_bytes().count(b"/*DATA*/") == 1, "Expected an empty report template")
    return app


def verify(app):
    binary = app / EXECUTABLE
    require(os.access(binary, os.X_OK), "App lost its executable bit")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", app],
                   check=True)
    archs = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).split()
    require(set(archs) == {"arm64", "x86_64"}, f"Expected universal binary, got {archs}")


def release(source, out):
    require(source.is_dir(), f"Missing source directory: {source}")
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".release-", dir=out) as tmp:
        stage = Path(tmp)
        source_name = RELEASE + "-source"
        src = pack(stage, source_name, {name: source / name for name in SOURCES})
        app = build(src, stage)
        entries = {"Место.app/" + rel: app / rel for rel in APP_FILES}
        entries.update({name: src / name for name in DOCS})
        unpacked = pack(stage, RELEASE, entries)
        verify(unpacked / "Место.app")
        print("Verified ZIP contents, privacy markers, executable bits, signatures and arm64 + x86_64")
        app_zip = stage / (RELEASE + ".zip")
        checksum = hashlib.sha256(app_zip.read_bytes()).hexdigest()
        checksum_file = stage / (app_zip.name + ".sha256")
        checksum_file.write_text(f"{checksum}  {app_zip.name}\n", encoding="ascii")
        for name in (RELEASE, source_name):
            dest = out / (name + ".zip")
            (stage / dest.name).replace(dest)
            print(hashlib.sha256(dest.read_bytes()).hexdigest(), dest)
        checksum_file.replace(out / checksum_file.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, nargs="?", default=HERE.parent / "src")
    parser.add_argument("output", type=Path, nargs="?", default=HERE.parent / "dist")
    args = parser.parse_args()
    release(args.source.resolve(), args.output.resolve())
