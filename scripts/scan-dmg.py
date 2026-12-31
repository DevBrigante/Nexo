#!/usr/bin/env python3
"""Pre-release scanner for Nexo DMG packages.

Inspects a DMG (mounted read-only on macOS and always detached) or an unpacked
staging directory and fails if it finds:
  - personal-path       (local user home directory paths)
  - email               (e-mail addresses, excluding retina scale suffixes and exact Sparkle LICENSE)
  - private-key         (PEM / OpenSSH / PGP key headers)
  - credential          (GitHub, OpenAI/Anthropic, AWS, Slack, Bearer or key=value credentials)
  - unexpected-file     (anything outside the closed allowlist, including extra Sparkle files, .DS_Store, empty dirs, XPCServices)
  - unreadable-path     (any directory or file that cannot be walked or read)
  - unexpected-xattr    (extended attributes other than com.apple.provenance on macOS)
  - xattr-read-error    (inability to read extended attributes on the host platform)
  - zip-limit-exceeded  (nested archive depth, entry count, or uncompressed size limit exceeded)

Never prints matched sensitive values — not even when embedded in a filename or directory name.
"""
import argparse
import errno
import hashlib
import io
import os
from pathlib import Path
import platform
import re
import stat
import subprocess
import sys
import tempfile
import zipfile

SPARKLE_LICENSE_SHA256 = "389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"

MAX_ZIP_DEPTH = 2
MAX_ZIP_ENTRIES = 1500
MAX_ZIP_UNCOMPRESSED_BYTES = 64 * 1024 * 1024  # 64 MiB

# Retina scale suffixes (for example 2x and 3x PNG/TIFF assets) are not e-mail addresses.
ASSET_SCALE_SUFFIX_RE = re.compile(
    rb"@[123]x\.(?:png|jpg|jpeg|tiff|tif|icns|pdf|webp|svg|heic|gif)$",
    re.IGNORECASE,
)

EMAIL_RE = re.compile(rb"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")

# Build sensitive-pattern regexes without embedding literal markers in source.
HOME_PATH_RE = re.compile(rb"/" + rb"(?:Users|home)/[A-Za-z0-9._-]+")
PEM_KEY_RE = re.compile(
    rb"-----" + rb"BEGIN (?:[A-Z0-9 ]*PRIVATE " + rb"KEY|OPENSSH PRIVATE " + rb"KEY|PGP PRIVATE " + rb"KEY BLOCK)-----"
)
CREDENTIAL_RE = re.compile(
    rb"(?:"
    rb"(?<![A-Za-z0-9_-])gh[pousr]_[A-Za-z0-9]{20,}|"
    rb"(?<![A-Za-z0-9_-])github_pat_[A-Za-z0-9_]{20,}|"
    rb"(?<![A-Za-z0-9_-])sk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}|"
    rb"(?<![A-Za-z0-9_-])AKIA[0-9A-Z]{16}(?![A-Za-z0-9])|"
    rb"(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{10,}|"
    rb"(?<![A-Za-z0-9_-])" + rb"Bearer[ \t]+[A-Za-z0-9._-]{20,}|"
    rb"(?<![A-Za-z0-9_-])(?:api" + rb"[_-]?key|secret" + rb"[_-]?token|access" + rb"[_-]?token)[ \t]*[:=][ \t]*[\"']?[A-Za-z0-9._-]{16,}"
    rb")"
)

CONTENT_PATTERNS = (
    ("personal-path", HOME_PATH_RE),
    ("email", EMAIL_RE),
    ("private-key", PEM_KEY_RE),
    ("credential", CREDENTIAL_RE),
)

# Real printable UTF-16LE / UTF-16BE runs (>= 6 characters) to avoid Mach-O false positives.
UTF16_LE_RUN = re.compile(rb"(?:[\x20-\x7e]\x00){6,}")
UTF16_BE_RUN = re.compile(rb"(?:\x00[\x20-\x7e]){6,}")

# Only kernel-generated read-only volume metadata on mounted DMGs is ignored — NEVER .DS_Store.
MOUNTED_DMG_IGNORED_PREFIXES = (
    ".fseventsd/",
    ".HFS+ Private Directory Data",
)

# On macOS ignore ONLY com.apple.provenance.
MACOS_IGNORED_XATTRS = {"com.apple.provenance"}

FONT_FILES = {
    "GeistMono.ttf",
    "GeistMono-LICENSE.txt",
    "InstrumentSans.ttf",
    "InstrumentSans-LICENSE.txt",
    "JetBrainsMono-Variable.ttf",
    "JetBrainsMono-LICENSE.txt",
    "SwiftTerm-LICENSE.txt",
}

ICON_FILES = {
    "Nexo.svg",
    "NexoDebug.svg",
    "NexoStaging.svg",
    "antigravity-dark.svg",
    "antigravity-light.svg",
    "claude-code-dark.svg",
    "claude-code-light.svg",
    "codex-dark.svg",
    "codex-light.svg",
    "opencode-dark.svg",
    "opencode-light.svg",
    "unknown-dark.svg",
    "unknown-light.svg",
}

SPARKLE_FRAMEWORK_PREFIX = "Nexo.app/Contents/Helpers/NexoUpdater.app/Contents/Frameworks/Sparkle.framework/"

# Exact closed manifest for Sparkle 2.11.2 (without XPCServices).
SPARKLE_LOCALES = {
    "Base", "ar", "ca", "cs", "da", "de", "el", "es", "fa", "fi", "fr", "he",
    "hr", "hu", "is", "it", "ja", "ko", "nb", "nl", "nn", "pl", "pt-BR",
    "pt-PT", "ro", "ru", "sk", "sl", "sv", "th", "tr", "uk", "vi",
    "zh_CN", "zh_HK", "zh_TW",
}

SPARKLE_HEADERS = {
    "SPUAppcastSigningValidationStatus.h",
    "SPUDownloadData.h",
    "SPUStandardUpdaterController.h",
    "SPUStandardUserDriver.h",
    "SPUStandardUserDriverDelegate.h",
    "SPUUpdateCheck.h",
    "SPUUpdatePermissionRequest.h",
    "SPUUpdater.h",
    "SPUUpdaterDelegate.h",
    "SPUUpdaterSettings.h",
    "SPUUserDriver.h",
    "SPUUserUpdateState.h",
    "SUAppcast.h",
    "SUAppcastItem.h",
    "SUErrors.h",
    "SUExport.h",
    "SUStandardVersionComparator.h",
    "SUUpdatePermissionResponse.h",
    "SUUpdater.h",
    "SUUpdaterDelegate.h",
    "SUVersionComparisonProtocol.h",
    "SUVersionDisplayProtocol.h",
    "Sparkle.h",
}

SPARKLE_PRIVATE_HEADERS = {
    "SPUAppcastItemStateResolver.h",
    "SPUGentleUserDriverReminders.h",
    "SPUInstallationType.h",
    "SPUStandardUserDriver+Private.h",
    "SPUUserAgent+Private.h",
    "SUAppcastItem+Private.h",
    "SUInstallerLauncher+Private.h",
}

SPARKLE_EXACT_SYMLINKS = {
    SPARKLE_FRAMEWORK_PREFIX + "Headers": "Versions/Current/Headers",
    SPARKLE_FRAMEWORK_PREFIX + "Modules": "Versions/Current/Modules",
    SPARKLE_FRAMEWORK_PREFIX + "PrivateHeaders": "Versions/Current/PrivateHeaders",
    SPARKLE_FRAMEWORK_PREFIX + "Resources": "Versions/Current/Resources",
    SPARKLE_FRAMEWORK_PREFIX + "Updater.app": "Versions/Current/Updater.app",
    SPARKLE_FRAMEWORK_PREFIX + "Autoupdate": "Versions/Current/Autoupdate",
    SPARKLE_FRAMEWORK_PREFIX + "Sparkle": "Versions/Current/Sparkle",
    SPARKLE_FRAMEWORK_PREFIX + "Versions/Current": "B",
}


def expected_sparkle_dirs():
    p = SPARKLE_FRAMEWORK_PREFIX
    dirs = {
        p.rstrip("/"),
        p + "Versions",
        p + "Versions/B",
        p + "Versions/B/Headers",
        p + "Versions/B/Modules",
        p + "Versions/B/PrivateHeaders",
        p + "Versions/B/Resources",
        p + "Versions/B/Updater.app",
        p + "Versions/B/Updater.app/Contents",
        p + "Versions/B/Updater.app/Contents/MacOS",
        p + "Versions/B/Updater.app/Contents/_CodeSignature",
        p + "Versions/B/_CodeSignature",
    }
    for locale in SPARKLE_LOCALES:
        dirs.add(p + f"Versions/B/Resources/{locale}.lproj")
    return dirs


def expected_sparkle_files():
    p = SPARKLE_FRAMEWORK_PREFIX
    files = {
        p + "Versions/B/Autoupdate",
        p + "Versions/B/Sparkle",
        p + "Versions/B/Updater.app/Contents/Info.plist",
        p + "Versions/B/Updater.app/Contents/PkgInfo",
        p + "Versions/B/Updater.app/Contents/_CodeSignature/CodeResources",
        p + "Versions/B/Updater.app/Contents/MacOS/Updater",
        p + "Versions/B/_CodeSignature/CodeResources",
        p + "Versions/B/Modules/module.modulemap",
        p + "Versions/B/Modules/module.private.modulemap",
        p + "Versions/B/Resources/Info.plist",
        p + "Versions/B/Resources/ReleaseNotesColorStyle.css",
        p + "Versions/B/Resources/SUUpdateAlert.nib",
        p + "Versions/B/Resources/SUUpdatePermissionPrompt.nib",
    }
    for h in SPARKLE_HEADERS:
        files.add(p + f"Versions/B/Headers/{h}")
    for h in SPARKLE_PRIVATE_HEADERS:
        files.add(p + f"Versions/B/PrivateHeaders/{h}")
    for locale in SPARKLE_LOCALES:
        files.add(p + f"Versions/B/Resources/{locale}.lproj/Sparkle.strings")
    return files


def expected_bundle_files():
    base = "Nexo.app/Contents/"
    helper = base + "Helpers/NexoUpdater.app/Contents/"
    files = {
        base + "Info.plist",
        base + "_CodeSignature/CodeResources",
        base + "MacOS/Nexo",
        base + "MacOS/nexo-service",
        base + "MacOS/nexo-mcp",
        base + "MacOS/nexo-cli",
        base + "Resources/Assets.car",
        base + "Resources/Nexo.icns",
        base + "Resources/Sparkle-LICENSE.txt",
        helper + "Info.plist",
        helper + "MacOS/NexoUpdater",
        helper + "Resources/Sparkle-LICENSE.txt",
        helper + "_CodeSignature/CodeResources",
    }
    for name in FONT_FILES:
        files.add(base + "Resources/Fonts/" + name)
    for name in ICON_FILES:
        files.add(base + "Resources/Icons/" + name)
    files.update(expected_sparkle_files())
    return files


def expected_bundle_dirs():
    base = "Nexo.app/Contents"
    helper = base + "/Helpers/NexoUpdater.app"
    dirs = {
        "Nexo.app",
        base,
        base + "/MacOS",
        base + "/Resources",
        base + "/Resources/Fonts",
        base + "/Resources/Icons",
        base + "/Helpers",
        base + "/_CodeSignature",
        helper,
        helper + "/Contents",
        helper + "/Contents/MacOS",
        helper + "/Contents/Resources",
        helper + "/Contents/Frameworks",
        helper + "/Contents/_CodeSignature",
    }
    dirs.update(expected_sparkle_dirs())
    return dirs


def is_ignored_mounted_metadata(rel_posix, mounted_dmg):
    if not mounted_dmg:
        return False
    return any(rel_posix.startswith(prefix) for prefix in MOUNTED_DMG_IGNORED_PREFIXES)


def matches_pattern(category, regex, data):
    if category != "email":
        return regex.search(data) is not None
    for match in regex.finditer(data):
        if not ASSET_SCALE_SUFFIX_RE.search(match.group(0)):
            return True
    return False


def parse_xattr_hex_output(raw_bytes):
    hex_chars = re.sub(rb"[^0-9A-Fa-f]", b"", raw_bytes).decode("ascii")
    if not hex_chars:
        return b""
    return bytes.fromhex(hex_chars)


def read_xattrs_darwin(path):
    listed = subprocess.run(
        ["/usr/bin/xattr", "-s", str(path)],
        capture_output=True,
        timeout=15,
    )
    if listed.returncode != 0:
        raise OSError(f"xattr -s returned {listed.returncode}")
    names = [line.strip() for line in listed.stdout.decode("utf-8", errors="replace").splitlines() if line.strip()]
    result = {}
    for attr in sorted(names):
        if attr in MACOS_IGNORED_XATTRS:
            continue
        val_proc = subprocess.run(
            ["/usr/bin/xattr", "-s", "-px", attr, str(path)],
            capture_output=True,
            timeout=15,
        )
        if val_proc.returncode != 0:
            raise OSError(f"xattr -s -px returned {val_proc.returncode}")
        result[attr] = parse_xattr_hex_output(val_proc.stdout)
    return result


def read_xattrs_linux(path):
    if not hasattr(os, "listxattr"):
        raise OSError("extended attributes unavailable")
    try:
        names = os.listxattr(path, follow_symlinks=False)
    except OSError as err:
        if err.errno in (errno.ENOTSUP, errno.EOPNOTSUPP):
            return {}
        raise
    result = {}
    for attr in sorted(names):
        if attr == "security.selinux":
            continue
        result[attr] = os.getxattr(path, attr, follow_symlinks=False)
    return result


def read_xattrs(path):
    if platform.system() == "Darwin":
        return read_xattrs_darwin(path)
    return read_xattrs_linux(path)


class ScanContext:
    def __init__(self, xattr_reader=None):
        self.findings = []
        self.checked = 0
        self.zip_entries_seen = 0
        self.zip_bytes_seen = 0
        self._redacted_map = {}
        self._xattr_reader = xattr_reader or read_xattrs

    def safe_label(self, raw_label):
        if raw_label in self._redacted_map:
            return self._redacted_map[raw_label]
        encoded = raw_label.encode("utf-8", errors="ignore")
        name_hits = [cat for cat, rx in CONTENT_PATTERNS if matches_pattern(cat, rx, encoded)]
        if name_hits:
            redacted = f"<redacted-path#{len(self._redacted_map) + 1}>"
            self._redacted_map[raw_label] = redacted
            for cat in name_hits:
                self.findings.append((redacted, cat))
            return redacted
        return raw_label

    def add_finding(self, raw_label, category):
        label = self.safe_label(raw_label)
        self.findings.append((label, category))

    def scan_bytes(self, data, raw_label, allow_sparkle_license=False):
        label = self.safe_label(raw_label)
        if allow_sparkle_license and hashlib.sha256(data).hexdigest() == SPARKLE_LICENSE_SHA256:
            patterns = tuple(item for item in CONTENT_PATTERNS if item[0] != "email")
        else:
            patterns = CONTENT_PATTERNS

        seen = set()
        for category, regex in patterns:
            if matches_pattern(category, regex, data):
                seen.add(category)
                self.findings.append((label, category))

        if len(seen) < len(patterns) and b"\x00" in data:
            for utf16_rx, codec in ((UTF16_LE_RUN, "utf-16-le"), (UTF16_BE_RUN, "utf-16-be")):
                for match in utf16_rx.finditer(data):
                    decoded = match.group(0).decode(codec, errors="ignore").encode("ascii", errors="ignore")
                    for category, regex in patterns:
                        if category not in seen and matches_pattern(category, regex, decoded):
                            seen.add(category)
                            self.findings.append((label, category))

    def scan_xattrs(self, path, raw_label):
        try:
            attrs = self._xattr_reader(path)
        except Exception:
            self.add_finding(raw_label, "xattr-read-error")
            return
        for attr, value in sorted(attrs.items()):
            attr_label = f"{raw_label}[xattr:{attr}]"
            self.add_finding(attr_label, "unexpected-xattr")
            if value:
                self.scan_bytes(value, attr_label)

    def scan_zip_stream(self, stream, container_label, depth):
        if depth > MAX_ZIP_DEPTH:
            self.add_finding(container_label, "zip-limit-exceeded")
            return
        try:
            with zipfile.ZipFile(stream, "r") as archive:
                for entry in archive.infolist():
                    if entry.is_dir():
                        continue
                    self.zip_entries_seen += 1
                    if self.zip_entries_seen > MAX_ZIP_ENTRIES:
                        self.add_finding(container_label, "zip-limit-exceeded")
                        return
                    member_label = f"{container_label}!/{entry.filename}"
                    remaining = MAX_ZIP_UNCOMPRESSED_BYTES - self.zip_bytes_seen
                    if remaining < 0 or entry.file_size > remaining:
                        self.add_finding(member_label, "zip-limit-exceeded")
                        return
                    with archive.open(entry, "r") as member_fp:
                        raw = member_fp.read(remaining + 1)
                    if len(raw) > remaining:
                        self.add_finding(member_label, "zip-limit-exceeded")
                        return
                    self.zip_bytes_seen += len(raw)
                    self.scan_bytes(raw, member_label)
                    self.checked += 1
                    if entry.filename.lower().endswith(".zip") or raw.startswith(b"PK\x03\x04"):
                        self.scan_zip_stream(io.BytesIO(raw), member_label, depth + 1)
        except zipfile.BadZipFile:
            self.add_finding(container_label, "unexpected-file")


def is_expected_sparkle_symlink(rel_posix, target):
    return SPARKLE_EXACT_SYMLINKS.get(rel_posix) == target


def scan_directory(root_dir, mounted_dmg=False, xattr_reader=None):
    root = Path(root_dir)
    if not root.is_dir():
        raise ValueError("target is not a readable directory")

    allowed_files = expected_bundle_files()
    allowed_dirs = expected_bundle_dirs()
    ctx = ScanContext(xattr_reader=xattr_reader)
    required_seen = set()
    required_files = {
        "Nexo.app/Contents/MacOS/Nexo",
        "Nexo.app/Contents/MacOS/nexo-service",
        "Nexo.app/Contents/MacOS/nexo-mcp",
        "Nexo.app/Contents/MacOS/nexo-cli",
        "Nexo.app/Contents/Resources/Sparkle-LICENSE.txt",
        "Nexo.app/Contents/Helpers/NexoUpdater.app/Contents/MacOS/NexoUpdater",
        "Nexo.app/Contents/Helpers/NexoUpdater.app/Contents/Resources/Sparkle-LICENSE.txt",
    }
    saw_applications_link = False

    def on_walk_error(err):
        raw_path = getattr(err, "filename", None) or str(root)
        try:
            label = Path(raw_path).relative_to(root).as_posix()
        except ValueError:
            label = "<unreadable>"
        ctx.add_finding(label, "unreadable-path")

    for dirpath, dirnames, filenames in os.walk(root, followlinks=False, onerror=on_walk_error):
        current = Path(dirpath)
        kept_dirs = []
        for dirname in sorted(dirnames):
            full = current / dirname
            rel_posix = full.relative_to(root).as_posix()
            if full.is_symlink():
                target = os.readlink(full)
                ctx.scan_xattrs(full, rel_posix)
                if rel_posix == "Aplicativos" and target == "/Applications":
                    saw_applications_link = True
                elif is_expected_sparkle_symlink(rel_posix, target):
                    pass
                else:
                    ctx.add_finding(rel_posix, "unexpected-file")
                continue
            if is_ignored_mounted_metadata(rel_posix + "/", mounted_dmg):
                continue
            ctx.safe_label(rel_posix)
            if rel_posix not in allowed_dirs:
                ctx.add_finding(rel_posix, "unexpected-file")
            ctx.scan_xattrs(full, rel_posix)
            kept_dirs.append(dirname)
        dirnames[:] = kept_dirs

        for filename in sorted(filenames):
            full = current / filename
            rel_posix = full.relative_to(root).as_posix()
            if is_ignored_mounted_metadata(rel_posix, mounted_dmg):
                continue
            ctx.scan_xattrs(full, rel_posix)

            if full.is_symlink():
                target = os.readlink(full)
                if rel_posix == "Aplicativos" and target == "/Applications":
                    saw_applications_link = True
                elif is_expected_sparkle_symlink(rel_posix, target):
                    ctx.scan_bytes(target.encode("utf-8", errors="ignore"), rel_posix)
                    ctx.checked += 1
                else:
                    ctx.add_finding(rel_posix, "unexpected-file")
                continue

            if rel_posix not in allowed_files:
                ctx.add_finding(rel_posix, "unexpected-file")

            if rel_posix in required_files:
                required_seen.add(rel_posix)

            try:
                if rel_posix.lower().endswith(".zip"):
                    with full.open("rb") as fp:
                        ctx.scan_zip_stream(fp, rel_posix, depth=1)
                else:
                    data = full.read_bytes()
                    allow_license = rel_posix in {
                        "Nexo.app/Contents/Resources/Sparkle-LICENSE.txt",
                        "Nexo.app/Contents/Helpers/NexoUpdater.app/Contents/Resources/Sparkle-LICENSE.txt",
                    }
                    if allow_license and hashlib.sha256(data).hexdigest() != SPARKLE_LICENSE_SHA256:
                        ctx.add_finding(rel_posix, "unexpected-file")
                    ctx.scan_bytes(data, rel_posix, allow_sparkle_license=allow_license)
                    ctx.checked += 1
            except OSError:
                ctx.add_finding(rel_posix, "unreadable-path")

    for missing in sorted(required_files - required_seen):
        ctx.add_finding(missing, "unexpected-file")
    if not saw_applications_link:
        ctx.add_finding("Aplicativos", "unexpected-file")

    deduped = list(dict.fromkeys(ctx.findings))
    return deduped, ctx.checked


def scan_dmg(dmg_path):
    target = Path(dmg_path)
    if target.is_dir():
        return scan_directory(target, mounted_dmg=False)
    if not target.is_file():
        raise ValueError("package not found")
    if platform.system() != "Darwin":
        raise RuntimeError("mounting .dmg requires macOS (hdiutil)")

    mount_dir = Path(tempfile.mkdtemp(prefix="nexo-dmg-scan-"))
    mounted = False
    try:
        attach = subprocess.run(
            [
                "/usr/bin/hdiutil",
                "attach",
                str(target),
                "-readonly",
                "-nobrowse",
                "-noautoopen",
                "-mountpoint",
                str(mount_dir),
            ],
            capture_output=True,
            timeout=60,
        )
        if attach.returncode != 0:
            raise RuntimeError(f"hdiutil attach returned {attach.returncode}")
        mounted = True
        return scan_directory(mount_dir, mounted_dmg=True)
    finally:
        if mounted:
            subprocess.run(
                ["/usr/bin/hdiutil", "detach", str(mount_dir), "-force"],
                capture_output=True,
                timeout=30,
            )
        try:
            mount_dir.rmdir()
        except OSError:
            pass


def run_self_test():
    """Exercises good and bad package vectors in an isolated temp folder without printing secrets."""
    with tempfile.TemporaryDirectory(prefix="nexo-scan-selftest-") as tmp:
        root = Path(tmp) / "good"
        for d in expected_bundle_dirs():
            (root / d).mkdir(parents=True, exist_ok=True)
        for f in expected_bundle_files():
            target = root / f
            target.parent.mkdir(parents=True, exist_ok=True)
            if f.endswith("Sparkle-LICENSE.txt"):
                target.write_bytes(b"placeholder")
            else:
                target.write_bytes(b"disk-image-helper-session-name icon" + b"@2x.png")
        for rel_link, link_target in SPARKLE_EXACT_SYMLINKS.items():
            (root / rel_link).symlink_to(link_target)
        (root / "Aplicativos").symlink_to("/Applications")

        # 1. Placeholder license must fail checksum check.
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert any(cat == "unexpected-file" and "Sparkle-LICENSE.txt" in path for path, cat in findings), findings

        # 2. .DS_Store (2 bytes) must be rejected.
        (root / ".DS_Store").write_bytes(b"XX")
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert (".DS_Store", "unexpected-file") in findings, findings
        (root / ".DS_Store").unlink()

        # 3. Empty unexpected directory must be rejected.
        (root / "extra-empty").mkdir()
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert ("extra-empty", "unexpected-file") in findings, findings
        (root / "extra-empty").rmdir()

        # 4. Extra file inside Sparkle.framework (closed allowlist check) must be rejected.
        evil_dir = root / SPARKLE_FRAMEWORK_PREFIX / "Versions/B/evil"
        evil_dir.mkdir(parents=True)
        (evil_dir / "run.sh").write_bytes(b"#!/bin/sh\n")
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert any(path.endswith("Versions/B/evil/run.sh") and cat == "unexpected-file" for path, cat in findings), findings
        (evil_dir / "run.sh").unlink()
        evil_dir.rmdir()

        # 5. XPCServices inside Sparkle.framework must be rejected.
        xpc = root / SPARKLE_FRAMEWORK_PREFIX / "Versions/B/XPCServices"
        xpc.mkdir(parents=True)
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert any("XPCServices" in path and cat == "unexpected-file" for path, cat in findings), findings
        xpc.rmdir()

        # 6. Personal path in UTF-16LE must be rejected without leaking.
        bait_path = "/" + "Users" + "/alice/project"
        (root / "Nexo.app/Contents/Info.plist").write_bytes(bait_path.encode("utf-16-le"))
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert any(cat == "personal-path" for _, cat in findings), findings
        assert all("alice" not in path for path, _ in findings), findings
        (root / "Nexo.app/Contents/Info.plist").write_bytes(b"clean")

        # 7. Sensitive filename must be redacted in findings.
        bait_cred = "ghp_" + ("A" * 24)
        bad_file = root / bait_cred
        bad_file.write_bytes(b"x")
        findings, _ = scan_directory(root, xattr_reader=lambda _: {})
        assert any(cat == "credential" and path.startswith("<redacted-path#") for path, cat in findings), findings
        assert all(bait_cred not in path for path, _ in findings), findings
        bad_file.unlink()

        # 8. Unexpected xattr and xattr read error must fail.
        findings, _ = scan_directory(root, xattr_reader=lambda _: {"com.example.note": b"hello"})
        assert any(cat == "unexpected-xattr" for _, cat in findings), findings

        def fail_reader(_):
            raise OSError("denied")

        findings, _ = scan_directory(root, xattr_reader=fail_reader)
        assert any(cat == "xattr-read-error" for _, cat in findings), findings

        # 9. Unreadable directory must fail via os.walk onerror (when not root).
        if os.geteuid() != 0:
            locked = root / "Nexo.app/Contents/Resources/Icons"
            os.chmod(locked, 0o000)
            try:
                findings, _ = scan_directory(root, xattr_reader=lambda _: {})
                assert any(cat == "unreadable-path" for _, cat in findings), findings
            finally:
                os.chmod(locked, 0o700)

    print("scan-dmg self-test: ok")
    return 0


def main(argv=None):
    os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    parser = argparse.ArgumentParser(description="Scan a Nexo DMG or bundle directory before release.")
    parser.add_argument("target", nargs="?", help="Path to .dmg file or unpacked staging directory.")
    parser.add_argument("--self-test", action="store_true", help="Run internal scanner vector checks.")
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()
    if not args.target:
        parser.error("target is required unless --self-test is passed")

    try:
        findings, checked = scan_dmg(args.target)
    except Exception as error:
        print(f"scan-dmg: error: {error}", file=sys.stderr)
        return 2

    if findings:
        for rel_path, category in findings:
            print(f"scan-dmg: FAIL {rel_path} ({category})", file=sys.stderr)
        return 1

    print(f"scan-dmg: ok ({checked} items verified)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
