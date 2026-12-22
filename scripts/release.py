#!/usr/bin/python3
"""Build locally or package an already notarized Xcode export without re-signing."""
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
BUNDLE_ID = "local.mesto.diskreport"
TEAM_ID = "YBBAN7R28K"
DOCS = ("Инструкция.txt", "Промт для ИИ.txt")
SOURCES = (
    "Info.plist", "Main.m", "Review.h", "Review.m", "ChatGPT.h", "ChatGPT.m", "Icon.m",
    "Scan.h", "Scan.m", "report.html", "build.sh", "Сборка.txt",
) + DOCS
EXECUTABLE = "Contents/MacOS/Mesto"
TEMPLATE = "Contents/Resources/report.html"
APP_FILES = ("Contents/Info.plist", EXECUTABLE, "Contents/Resources/Mesto.icns",
             TEMPLATE, "Contents/_CodeSignature/CodeResources")
# Xcode writes PkgInfo. Stapler adds the ticket alongside the sealed resource manifest.
NOTARIZED_FILES = APP_FILES + ("Contents/PkgInfo", "Contents/CodeResources")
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


def pack(stage, name, entries, *, explicit_dirs=False):
    dest = stage / (name + ".zip")
    dirs = sorted({parent for rel in entries for parent in Path(name, rel).parents if parent != Path(".")})
    with zipfile.ZipFile(dest, "x") as archive:
        if explicit_dirs:
            # A restrictive umask must not make the installed application owner-only.
            for folder in dirs:
                info = zipfile.ZipInfo(folder.as_posix() + "/", date_time=(2026, 1, 1, 0, 0, 0))
                info.create_system = 3
                info.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
                archive.writestr(info, b"")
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
    if explicit_dirs:
        for folder in dirs:
            require(stat.S_IMODE((stage / folder).stat().st_mode) == 0o755,
                    f"Unexpected directory permissions: {folder}")
    for rel, path in entries.items():
        require((root / rel).read_bytes() == path.read_bytes(), f"Round-trip failed: {rel}")
        require(stat.S_IMODE((root / rel).stat().st_mode) == mode_for(path), f"Unexpected permissions: {rel}")
    return root


def check_tree(root, files):
    seen = set()
    for item in root.rglob("*"):
        require(not item.is_symlink(), f"Unexpected symlink: {item}")
        if not item.is_dir():
            seen.add(unicodedata.normalize("NFC", item.relative_to(root).as_posix()))
    require(seen == set(files), f"Unexpected or missing files: {seen ^ set(files)}")


def release_name(src):
    info = plistlib.loads(inspect_file(src / "Info.plist"))
    version = info["CFBundleShortVersionString"]
    require(isinstance(version, str) and re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", version), "Invalid version")
    require(info["CFBundleIdentifier"] == BUNDLE_ID and info["CFBundleExecutable"] == "Mesto",
            "Wrong app version or executable")
    return "Mesto-" + version


def build(src, stage):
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


def verify(app, signed_source=None):
    binary = app / EXECUTABLE
    require(os.access(binary, os.X_OK), "App lost its executable bit")
    command = ["/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures"]
    if signed_source:
        require(app.is_dir() and not app.is_symlink(), "Expected a real app directory")
        check_tree(app, NOTARIZED_FILES)
        expected = plistlib.loads((signed_source / "Info.plist").read_bytes())
        actual = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        # Xcode inserts additional platform keys. All source fields, including build and version, must match.
        for key, value in expected.items():
            require(actual.get(key) == value, f"Signed app differs from source Info.plist: {key}")
        require((app / TEMPLATE).read_bytes() == (signed_source / "report.html").read_bytes(),
                "Signed report template differs from source")
        command.append(f'-R=anchor apple generic and identifier "{BUNDLE_ID}" and '
                       'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                       f'certificate leaf[subject.OU] = "{TEAM_ID}"')
    subprocess.run(command + [app], check=True)
    archs = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).split()
    require(set(archs) == {"arm64", "x86_64"}, f"Expected universal binary, got {archs}")
    if signed_source:
        for arch in archs:
            details = subprocess.check_output(
                ["/usr/bin/codesign", "--display", "--verbose=4", "--architecture", arch, app],
                stderr=subprocess.STDOUT, text=True)
            flags = re.search(r"^CodeDirectory .*flags=(0x[0-9a-fA-F]+)", details, re.MULTILINE)
            require(flags and int(flags[1], 16) & 0x10000, f"Missing hardened runtime for {arch}")
            require(re.search(r"^Timestamp=.+", details, re.MULTILINE), f"No secure timestamp for {arch}")
        subprocess.run(["/usr/bin/xcrun", "stapler", "validate", app], check=True)
        subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=4", app], check=True)


def release(source, out, notarized_app=None):
    require(source.is_dir(), f"Missing source directory: {source}")
    base = release_name(source)
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".release-", dir=out) as tmp:
        stage = Path(tmp)
        source_name = base + "-source"
        src = pack(stage, source_name, {name: source / name for name in SOURCES})
        require(release_name(src) == base, "Version changed while packaging")
        if notarized_app:
            app = notarized_app
            verify(app, src)
        else:
            app = build(src, stage)
        files = NOTARIZED_FILES if notarized_app else APP_FILES
        entries = {"Место.app/" + rel: app / rel for rel in files}
        entries.update({name: src / name for name in DOCS})
        unpacked = pack(stage, base, entries, explicit_dirs=bool(notarized_app))
        verify(unpacked / "Место.app", src if notarized_app else None)
        print("Verified ZIP contents, privacy markers, executable bits, signatures and arm64 + x86_64")
        app_zip = stage / (base + ".zip")
        checksum = hashlib.sha256(app_zip.read_bytes()).hexdigest()
        checksum_file = stage / (app_zip.name + ".sha256")
        checksum_file.write_text(f"{checksum}  {app_zip.name}\n", encoding="ascii")
        subprocess.run(["/usr/bin/shasum", "-a", "256", "-c", checksum_file.name], cwd=stage, check=True)
        for name in (base, source_name):
            dest = out / (name + ".zip")
            (stage / dest.name).replace(dest)
            print(hashlib.sha256(dest.read_bytes()).hexdigest(), dest)
        checksum_file.replace(out / checksum_file.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, nargs="?", default=HERE.parent / "src")
    parser.add_argument("output", type=Path, nargs="?", default=HERE.parent / "dist")
    parser.add_argument("--notarized-app", type=Path, help="package a verified, stapled Xcode export as-is")
    args = parser.parse_args()
    release(args.source.resolve(), args.output.resolve(), args.notarized_app)
