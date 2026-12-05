#!/usr/bin/env bash
set -euo pipefail

# Krama dependency manifest & upstream version auditor.
# Reads pinned versions from Vendor/DEPS.json, verifies on-disk vendored paths
# and RuntimeManager.swift / libghostty-vt.a consistency, and compares against
# official upstream GitHub releases/tags/commits.
#
# Usage:
#   ./Scripts/check-deps.sh [--offline] [--json | --markdown] [--strict]
#
# Flags:
#   --offline    Validate Vendor/DEPS.json and local consistency only (no network)
#   --json       Print machine-readable JSON report
#   --markdown   Print GitHub Issue-ready Markdown summary
#   --strict     Treat UPSTREAM-AHEAD commit-pinned deps as non-zero exit too
#
# Environment:
#   GITHUB_TOKEN  Optional GitHub API token to avoid anonymous rate limits.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

exec python3 - "$REPO_ROOT" "$@" <<'PY'
import json
import os
import re
import sys
import urllib.error
import urllib.request

repo_root = sys.argv[1]
args = set(sys.argv[2:])
offline = "--offline" in args
as_json = "--json" in args
as_markdown = "--markdown" in args
strict = "--strict" in args

github_token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
manifest_path = os.path.join(repo_root, "Vendor", "DEPS.json")

with open(manifest_path, "r", encoding="utf-8") as f:
    manifest = json.load(f)

deps = manifest.get("dependencies", [])


def http_json(url: str):
    headers = {
        "User-Agent": "krama-check-deps/2.0",
        "Accept": "application/vnd.github+json",
    }
    if github_token and "api.github.com" in url:
        headers["Authorization"] = f"Bearer {github_token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_semver(s: str):
    m = re.search(r"(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?", s)
    if not m:
        return (0, 0, 0, 0)
    return tuple(int(x or 0) for x in m.groups())


def verify_local_consistency(dep: dict):
    issues = []
    name = dep["name"]
    pinned = dep["pinned"]
    vpath = os.path.join(repo_root, dep["vendor_path"])
    if not os.path.exists(vpath):
        issues.append(f"missing {dep['vendor_path']}")
        return issues

    if name == "libghostty-vt":
        lib_path = os.path.join(vpath, "macos-arm64_x86_64", "libghostty-vt.a")
        if os.path.exists(lib_path):
            raw = open(lib_path, "rb").read()
            m = re.search(rb'"library_version":"([^"]+)"', raw)
            if m:
                embedded = m.group(1).decode("utf-8", errors="replace")
                if embedded != pinned:
                    issues.append(f"libghostty-vt.a reports {embedded}, DEPS.json pins {pinned}")
    elif name in ("uv", "bun"):
        rt_text = open(vpath, "r", encoding="utf-8").read()
        m = re.search(rf'case\s+\.{re.escape(name)}:\s+return\s+"([^"]+)"', rt_text)
        if not m:
            issues.append(f"could not find .{name} pinnedVersion in {dep['vendor_path']}")
        elif m.group(1) != pinned:
            issues.append(f"RuntimeManager.swift pins {m.group(1)}, DEPS.json pins {pinned}")

    return issues


def fetch_latest(dep: dict):
    repo = dep["repo"]
    strategy = dep["strategy"]
    if strategy == "release":
        data = http_json(f"https://api.github.com/repos/{repo}/releases/latest")
        tag = data.get("tag_name", "")
        strip = dep.get("strip_prefix", "")
        if strip and tag.startswith(strip):
            tag = tag[len(strip):]
        return tag, data.get("published_at", "")[:10], data.get("html_url", f"https://github.com/{repo}/releases")
    if strategy == "tag_prefix":
        prefix = dep.get("tag_prefix", "")
        refs = http_json(f"https://api.github.com/repos/{repo}/git/matching-refs/tags/{prefix}")
        candidates = []
        for item in refs:
            tag = item.get("ref", "").removeprefix("refs/tags/")
            if re.search(r"-(rc|alpha|beta|dev|pre)", tag, re.IGNORECASE):
                continue
            candidates.append(tag)
        if not candidates:
            return "unknown", "", f"https://github.com/{repo}/tags"
        best = max(candidates, key=parse_semver)
        strip = dep.get("strip_prefix", "")
        disp = best[len(strip):] if strip and best.startswith(strip) else best
        return disp, "", f"https://github.com/{repo}/releases/tag/{best}"
    if strategy == "branch_commit":
        info = http_json(f"https://api.github.com/repos/{repo}")
        branch = info.get("default_branch", "main")
        commit = http_json(f"https://api.github.com/repos/{repo}/commits/{branch}")
        sha = commit.get("sha", "")
        date = commit.get("commit", {}).get("committer", {}).get("date", "")[:10]
        return sha, date, commit.get("html_url", f"https://github.com/{repo}/commits/{branch}")
    raise ValueError(f"Unknown strategy: {strategy}")


rows = []
drift_errors = []

for dep in deps:
    name = dep["name"]
    pinned = dep["pinned"]
    commit_mode = dep["strategy"] == "branch_commit"
    local_issues = verify_local_consistency(dep)
    if local_issues:
        drift_errors.append((name, "; ".join(local_issues)))

    if offline:
        rows.append({
            "name": name,
            "repo": dep["repo"],
            "pinned": pinned[:12] if commit_mode else pinned,
            "latest": "offline",
            "date": "",
            "status": "DRIFT" if local_issues else "OK",
            "url": f"https://github.com/{dep['repo']}",
            "note": "; ".join(local_issues) if local_issues else dep.get("notes", ""),
        })
        continue

    try:
        latest, date, url = fetch_latest(dep)
        if local_issues:
            status = "DRIFT"
        elif commit_mode:
            same = latest.startswith(pinned) or pinned.startswith(latest[:12])
            status = "OK" if same else "UPSTREAM-AHEAD"
        elif "-dev" in pinned:
            status = "DEV-BUILD"
        elif pinned == latest:
            status = "OK"
        else:
            status = "OUTDATED"
        rows.append({
            "name": name,
            "repo": dep["repo"],
            "pinned": pinned[:12] if commit_mode else pinned,
            "latest": latest[:12] if commit_mode else latest,
            "date": date,
            "status": status,
            "url": url,
            "note": "; ".join(local_issues) if local_issues else dep.get("notes", ""),
        })
    except Exception as e:
        rows.append({
            "name": name,
            "repo": dep["repo"],
            "pinned": pinned[:12] if commit_mode else pinned,
            "latest": "error",
            "date": "",
            "status": "CHECK-FAILED",
            "url": f"https://github.com/{dep['repo']}",
            "note": str(e),
        })

outdated = [r for r in rows if r["status"] in ("OUTDATED", "DEV-BUILD", "DRIFT", "CHECK-FAILED")]
ahead = [r for r in rows if r["status"] == "UPSTREAM-AHEAD"]
needs_attention = outdated + (ahead if strict else [])

if as_json:
    print(json.dumps({
        "manifest": "Vendor/DEPS.json",
        "offline": offline,
        "outdated_count": len(outdated),
        "upstream_ahead_count": len(ahead),
        "drift_count": len(drift_errors),
        "dependencies": rows,
    }, indent=2))
elif as_markdown:
    print("## Krama Dependency Audit")
    print()
    print("| Dependency | Pinned | Latest Upstream | Status | Notes |")
    print("|---|---|---|---|---|")
    for r in rows:
        latest_md = f"[`{r['latest']}`]({r['url']})" if r["latest"] not in ("error", "offline") else r["latest"]
        badge = {
            "OK": "✅ OK",
            "OUTDATED": "⬆️ Update available",
            "UPSTREAM-AHEAD": "ℹ️ Upstream ahead",
            "DRIFT": "⚠️ Manifest drift",
            "DEV-BUILD": "🧪 Dev build",
            "CHECK-FAILED": "❌ Check failed",
        }.get(r["status"], r["status"])
        print(f"| `{r['name']}` | `{r['pinned']}` | {latest_md} | {badge} | {r['note']} |")
    actionable = [r for r in rows if r["status"] in ("OUTDATED", "UPSTREAM-AHEAD")]
    if actionable:
        print()
        print("### Suggested Update Commands")
        print("```bash")
        for r in actionable:
            print(f"./Scripts/update-dep.sh {r['name']} {r['latest']} --test")
        print("```")
else:
    hdr = f"{'DEPENDENCY':<18} {'PINNED':<24} {'LATEST UPSTREAM':<24} {'DATE':<12} {'STATUS':<15} NOTE"
    print(hdr)
    print("-" * len(hdr))
    for r in rows:
        print(f"{r['name']:<18} {r['pinned']:<24} {r['latest']:<24} {r['date']:<12} {r['status']:<15} {r['note']}")
    print()
    if offline:
        if drift_errors:
            print(f"Manifest validation FAILED ({len(drift_errors)} drift issue(s)).")
        else:
            print(f"Vendor/DEPS.json OK ({len(rows)} dependencies validated offline).")
    elif needs_attention:
        print(f"Action needed: {len(needs_attention)} dependency check(s) require attention.")
    else:
        print("All tagged release dependencies are up to date and consistent with Vendor/DEPS.json.")

sys.exit(0 if not needs_attention else 1)
PY
