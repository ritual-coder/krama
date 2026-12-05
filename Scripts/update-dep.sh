#!/usr/bin/env bash
set -euo pipefail

# Krama dependency updater.
# Downloads a new upstream release for a tracked dependency in Vendor/DEPS.json,
# verifies checksums / signatures, refreshes Vendor/ (preserving Krama overlay headers),
# updates Vendor/DEPS.json, and optionally runs `swift test`.
#
# Usage:
#   ./Scripts/update-dep.sh --list
#   ./Scripts/update-dep.sh <name> <version | --latest> [--test] [--force]
#
# Examples:
#   ./Scripts/update-dep.sh tree-sitter --latest --test
#   ./Scripts/update-dep.sh glslang vulkan-sdk-1.4.370.0 --test
#   ./Scripts/update-dep.sh uv --latest

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

exec python3 - "$REPO_ROOT" "$@" <<'PY'
import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

repo_root = sys.argv[1]
raw_args = sys.argv[2:]
manifest_path = os.path.join(repo_root, "Vendor", "DEPS.json")

with open(manifest_path, "r", encoding="utf-8") as f:
    manifest = json.load(f)

deps = manifest["dependencies"]
deps_by_name = {d["name"]: d for d in deps}

if not raw_args or "--help" in raw_args or "-h" in raw_args:
    print("Usage: ./Scripts/update-dep.sh --list")
    print("       ./Scripts/update-dep.sh <name> <version | --latest> [--test] [--force]")
    sys.exit(0)

if "--list" in raw_args:
    for d in deps:
        flag = " (manual patch)" if d.get("manual_patch") else ""
        print(f"  {d['name']:<18} {d['pinned']:<24} {d['repo']}{flag}")
    sys.exit(0)

run_tests = "--test" in raw_args
force = "--force" in raw_args
pos = [a for a in raw_args if not a.startswith("--")]
want_latest = "--latest" in raw_args

if not pos or (len(pos) < 2 and not want_latest):
    print("Error: specify <name> and either <version> or --latest", file=sys.stderr)
    sys.exit(2)

name = pos[0]
if name not in deps_by_name:
    print(f"Error: unknown dependency '{name}'. Run --list to see valid names.", file=sys.stderr)
    sys.exit(2)

dep = deps_by_name[name]
github_token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""


def http_json(url: str):
    headers = {"User-Agent": "krama-update-dep/1.0", "Accept": "application/vnd.github+json"}
    if github_token and "api.github.com" in url:
        headers["Authorization"] = f"Bearer {github_token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_semver(s: str):
    m = re.search(r"(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?", s)
    return tuple(int(x or 0) for x in m.groups()) if m else (0, 0, 0, 0)


def resolve_latest(d: dict) -> str:
    repo = d["repo"]
    strat = d["strategy"]
    if strat == "release":
        tag = http_json(f"https://api.github.com/repos/{repo}/releases/latest")["tag_name"]
        strip = d.get("strip_prefix", "")
        return tag[len(strip):] if strip and tag.startswith(strip) else tag
    if strat == "tag_prefix":
        prefix = d.get("tag_prefix", "")
        refs = http_json(f"https://api.github.com/repos/{repo}/git/matching-refs/tags/{prefix}")
        cands = [
            it["ref"].removeprefix("refs/tags/")
            for it in refs
            if not re.search(r"-(rc|alpha|beta|dev|pre)", it["ref"], re.IGNORECASE)
        ]
        best = max(cands, key=parse_semver)
        strip = d.get("strip_prefix", "")
        return best[len(strip):] if strip and best.startswith(strip) else best
    if strat == "branch_commit":
        branch = http_json(f"https://api.github.com/repos/{repo}").get("default_branch", "main")
        return http_json(f"https://api.github.com/repos/{repo}/commits/{branch}")["sha"]
    raise ValueError(f"Unknown strategy {strat}")


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download_file(url: str, dest: str):
    print(f"Downloading {url} ...")
    req = urllib.request.Request(url, headers={"User-Agent": "krama-update-dep/1.0"})
    with urllib.request.urlopen(req, timeout=120) as resp, open(dest, "wb") as out:
        shutil.copyfileobj(resp, out)


def verify_minisig(zip_path: str, sig_path: str, pubkey: str):
    if shutil.which("minisign"):
        subprocess.run(["minisign", "-Vm", zip_path, "-P", pubkey], check=True)
        return
    pub_raw = base64.b64decode(pubkey)
    pub_key_id, ed25519_pub = pub_raw[2:10], pub_raw[10:42]
    lines = [ln.rstrip("\r\n") for ln in open(sig_path, "r", encoding="utf-8")]
    sig_raw = base64.b64decode(lines[1])
    if sig_raw[:2] != b"ED" or sig_raw[2:10] != pub_key_id:
        raise RuntimeError("Ghostty minisign key ID mismatch")
    sig_bytes = sig_raw[10:74]
    trusted_comment = lines[2][len("trusted comment: "):].encode("utf-8")
    global_sig = base64.b64decode(lines[3])
    h = hashlib.blake2b(digest_size=64)
    with open(zip_path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    swift_code = (
        "import CryptoKit\nimport Foundation\n"
        "let a = CommandLine.arguments\n"
        "let pub = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: a[1])!)\n"
        "guard pub.isValidSignature(Data(base64Encoded: a[2])!, for: Data(base64Encoded: a[3])!) else { exit(1) }\n"
        "guard pub.isValidSignature(Data(base64Encoded: a[4])!, for: Data(base64Encoded: a[5])!) else { exit(2) }\n"
    )
    subprocess.run(
        [
            "swift", "-",
            base64.b64encode(ed25519_pub).decode(),
            base64.b64encode(sig_bytes).decode(),
            base64.b64encode(h.digest()).decode(),
            base64.b64encode(global_sig).decode(),
            base64.b64encode(sig_bytes + trusted_comment).decode(),
        ],
        input=swift_code,
        text=True,
        check=True,
    )
    print("Verified Ed25519 + BLAKE2b-512 minisign signature.")


target_version = resolve_latest(dep) if want_latest else pos[1]
print(f"Updating {name}: {dep['pinned']} -> {target_version}")

# 1. RuntimeManager.swift on-demand runtimes (uv / bun)
if name in ("uv", "bun"):
    rt_path = os.path.join(repo_root, dep["vendor_path"])
    text = open(rt_path, "r", encoding="utf-8").read()
    pattern = rf'(case\s+\.{re.escape(name)}:\s+return\s+")[^"]+(")'
    new_text, count = re.subn(pattern, rf'\g<1>{target_version}\g<2>', text, count=1)
    if count != 1:
        raise RuntimeError(f"Could not update .{name} in {dep['vendor_path']}")
    open(rt_path, "w", encoding="utf-8").write(new_text)
    dep["pinned"] = target_version
    open(manifest_path, "w", encoding="utf-8").write(json.dumps(manifest, indent=2) + "\n")
    print(f"Updated {dep['vendor_path']} and Vendor/DEPS.json to {target_version}.")
else:
    dl_dir = os.path.join(repo_root, "Vendor", "_downloads")
    os.makedirs(dl_dir, exist_ok=True)
    url = dep["download_url"].format(version=target_version)
    ext = ".zip" if url.endswith(".zip") else ".tar.gz"
    archive_path = os.path.join(dl_dir, f"{name}-{target_version}{ext}")
    download_file(url, archive_path)
    digest = sha256_file(archive_path)
    print(f"SHA-256: {digest}")

    if dep.get("minisign_pubkey"):
        sig_path = archive_path + ".minisig"
        download_file(url + ".minisig", sig_path)
        verify_minisig(archive_path, sig_path, dep["minisign_pubkey"])

    if dep.get("manual_patch") and not force:
        stage = os.path.join(dl_dir, f"{name}-{target_version}-staging")
        shutil.rmtree(stage, ignore_errors=True)
        os.makedirs(stage, exist_ok=True)
        with tarfile.open(archive_path, "r:*") as tf:
            tf.extractall(stage)
        print(f"\n'{name}' carries Krama-specific patches ({dep.get('notes', '')}).")
        print(f"Extracted upstream source to: {stage}")
        print("Review/reapply patches before replacing Vendor/, or re-run with --force.")
        sys.exit(0)

    vendor_dest = os.path.join(repo_root, dep["vendor_path"])
    preserve = dep.get("preserve_paths", [])
    with tempfile.TemporaryDirectory() as tmp:
        saved = []
        for rel in preserve:
            src_keep = os.path.join(vendor_dest, rel)
            if os.path.exists(src_keep):
                dst_keep = os.path.join(tmp, "keep", rel)
                os.makedirs(os.path.dirname(dst_keep), exist_ok=True)
                if os.path.isdir(src_keep):
                    shutil.copytree(src_keep, dst_keep)
                else:
                    shutil.copy2(src_keep, dst_keep)
                saved.append((dst_keep, rel))

        extract_dir = os.path.join(tmp, "extract")
        os.makedirs(extract_dir, exist_ok=True)
        if ext == ".zip":
            with zipfile.ZipFile(archive_path, "r") as zf:
                zf.extractall(extract_dir)
        else:
            with tarfile.open(archive_path, "r:*") as tf:
                tf.extractall(extract_dir)

        entries = [e for e in os.listdir(extract_dir) if not e.startswith(".")]
        src_root = os.path.join(extract_dir, entries[0]) if len(entries) == 1 else extract_dir

        shutil.rmtree(vendor_dest, ignore_errors=True)
        shutil.copytree(src_root, vendor_dest)

        for dst_keep, rel in saved:
            restore_to = os.path.join(vendor_dest, rel)
            shutil.rmtree(restore_to, ignore_errors=True)
            if os.path.isdir(dst_keep):
                shutil.copytree(dst_keep, restore_to)
            else:
                shutil.copy2(dst_keep, restore_to)

    dep["pinned"] = target_version
    dep["sha256"] = digest
    open(manifest_path, "w", encoding="utf-8").write(json.dumps(manifest, indent=2) + "\n")
    print(f"Replaced {dep['vendor_path']} and updated Vendor/DEPS.json.")

if run_tests:
    print("\nRunning swift test to verify compatibility...")
    subprocess.run(["swift", "test"], cwd=repo_root, check=True)
PY
