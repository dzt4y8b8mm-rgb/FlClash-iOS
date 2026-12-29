#!/usr/bin/env python3
"""Upstream tracking, changelog inspection, 3-way merge-tree sync, and iOS invariant
verifier for the FlClash iOS port (tracking https://github.com/concord-net/FlClash.git).
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import urllib.request
import xml.etree.ElementTree as ET

UPSTREAM_URL = "https://github.com/concord-net/FlClash.git"
UPSTREAM_REPO = "concord-net/FlClash"
ROOT = pathlib.Path(__file__).resolve().parents[2]
BASE_META_PATH = ROOT / "tool/ios/upstream_base.json"

REQUIRED_IOS_FILES = [
    ".github/workflows/build-ios.yml",
    "ios/Runner/AppDelegate.swift",
    "ios/Runner/SceneDelegate.swift",
    "ios/Runner/IosVpnPlugin.swift",
    "ios/Runner/ConcordBridge.h",
    "ios/Runner/SystemDnsHelper.c",
    "ios/Runner/Info.plist",
    "ios/Runner/Runner.entitlements",
    "ios/PacketTunnel/PacketTunnelProvider.swift",
    "ios/PacketTunnel/ConcordClient.swift",
    "ios/PacketTunnel/TunSettingsBuilder.swift",
    "ios/PacketTunnel/UtunHelper.c",
    "ios/PacketTunnel/Info.plist",
    "ios/PacketTunnel/PacketTunnel.entitlements",
    "lib/core/ios.dart",
    "lib/core/api/channels/ios_channel.dart",
    "lib/core/api/channels/ios_ipc_client.dart",
    "lib/plugins/ios_vpn.dart",
    "lib/manager/ios_manager.dart",
    "lib/providers/actions/setup_ios.dart",
    "tool/ios/build_concord_framework.sh",
    "tool/ios/configure_xcode_project.rb",
    "tool/ios/generate_app_icon.sh",
    "tool/ios/upstream_base.json",
]

REQUIRED_HOOKS: list[tuple[str, str]] = [
    ("lib/core/controller.dart", "coreIos"),
    ("lib/application.dart", "IosManager"),
    ("lib/main.dart", "iosHomePathResolver"),
    ("lib/providers/action.dart", "setup_ios.dart"),
    ("plugins/setup/setup_hooks/lib/src/target.dart", "OS.iOS"),
    ("plugins/native/rust/Cargo.toml", 'target_os = "ios"'),
    ("plugins/native/rust/src/hotkey/mod.rs", 'target_os = "ios"'),
    ("plugins/native/rust/src/ipc/mod.rs", 'target_os = "ios"'),
]


def git(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(ROOT), *args],
        text=True,
        encoding="utf-8",
        errors="replace",
        capture_output=True,
        check=check,
    )


def load_base_meta() -> dict[str, str]:
    if BASE_META_PATH.exists():
        return json.loads(BASE_META_PATH.read_text(encoding="utf-8"))
    return {"upstream_url": UPSTREAM_URL, "base_commit": "", "base_tag": "", "base_version": ""}


def save_base_meta(base_commit: str, base_tag: str, base_version: str) -> None:
    payload = {
        "upstream_url": UPSTREAM_URL,
        "base_commit": base_commit,
        "base_tag": base_tag,
        "base_version": base_version,
    }
    BASE_META_PATH.write_bytes((json.dumps(payload, indent=2) + "\n").encode("utf-8"))


def ensure_upstream(fetch: bool = True, base_commit: str = "") -> None:
    res = git("remote", "get-url", "upstream", check=False)
    if res.returncode != 0:
        git("remote", "add", "upstream", UPSTREAM_URL)
    elif res.stdout.strip() != UPSTREAM_URL:
        git("remote", "set-url", "upstream", UPSTREAM_URL)
    if fetch:
        git("fetch", "--no-recurse-submodules", "--depth=100", "upstream", "main", "--tags")
    if base_commit and git("cat-file", "-e", f"{base_commit}^{{commit}}", check=False).returncode != 0:
        git("fetch", "--no-recurse-submodules", "--depth=1", "upstream", base_commit)


def resolve_merge_base(target: str) -> str:
    meta = load_base_meta()
    recorded = meta.get("base_commit", "").strip()
    if recorded and git("cat-file", "-e", f"{recorded}^{{commit}}", check=False).returncode == 0:
        return recorded
    mb = git("merge-base", "HEAD", target, check=False)
    return mb.stdout.strip() if mb.returncode == 0 else ""


def read_version_at(rev: str) -> str:
    res = git("show", f"{rev}:pubspec.yaml", check=False)
    if res.returncode != 0:
        return "unknown"
    m = re.search(r"^version:\s*(\S+)", res.stdout, re.M)
    return m.group(1) if m else "unknown"


def read_submodule_sha(rev: str, path: str) -> str:
    res = git("ls-tree", rev, path, check=False)
    if res.returncode != 0 or not res.stdout.strip():
        return "unknown"
    parts = res.stdout.strip().split()
    return parts[2][:12] if len(parts) >= 3 else "unknown"


def latest_upstream_tag() -> str | None:
    res = git("tag", "-l", "v*", "--sort=-v:refname", check=False)
    tags = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    stable = [t for t in tags if "-" not in t]
    return stable[0] if stable else (tags[0] if tags else None)


def fetch_latest_release_notes() -> dict[str, str] | None:
    req = urllib.request.Request(
        f"https://api.github.com/repos/{UPSTREAM_REPO}/releases/latest",
        headers={"Accept": "application/vnd.github+json", "User-Agent": "flclash-ios-sync"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            return {
                "tag_name": data.get("tag_name", ""),
                "published_at": data.get("published_at", ""),
                "body": (data.get("body") or "").strip(),
            }
    except Exception:
        return None


def sync_ci_env(fix: bool) -> list[str]:
    issues: list[str] = []
    upstream_wf = ROOT / ".github/workflows/build.yaml"
    ios_wf = ROOT / ".github/workflows/build-ios.yml"
    if not upstream_wf.exists() or not ios_wf.exists():
        return issues

    up_text = upstream_wf.read_text(encoding="utf-8")
    ios_text = ios_wf.read_text(encoding="utf-8")
    updated = ios_text

    for key in ("FLUTTER_VERSION", "CA_BUNDLE", "CA_BUNDLE_SHA256"):
        up_m = re.search(rf"^\s*{key}:\s*(['\"]?[^'\"\n]+['\"]?)", up_text, re.M)
        ios_m = re.search(rf"^(\s*{key}:\s*)(['\"]?[^'\"\n]+['\"]?)", updated, re.M)
        if up_m and ios_m and up_m.group(1).strip() != ios_m.group(2).strip():
            if fix:
                updated = (
                    updated[: ios_m.start(2)]
                    + up_m.group(1).strip()
                    + updated[ios_m.end(2) :]
                )
            else:
                issues.append(
                    f"build-ios.yml {key}={ios_m.group(2).strip()} differs from upstream build.yaml {up_m.group(1).strip()}"
                )

    if fix and updated != ios_text:
        ios_wf.write_bytes(updated.replace("\r\n", "\n").encode("utf-8"))
    return issues


def verify_invariants(fix: bool = False) -> list[str]:
    issues: list[str] = []

    gitmodules = ROOT / ".gitmodules"
    if gitmodules.exists():
        gm = gitmodules.read_text(encoding="utf-8")
        if "git@github.com:" in gm:
            if fix:
                gm = gm.replace("git@github.com:", "https://github.com/")
                gitmodules.write_bytes(gm.replace("\r\n", "\n").encode("utf-8"))
            else:
                issues.append(".gitmodules contains SSH git@github.com: URL (breaks CI checkout)")

    for wf_rel in (
        ".github/workflows/build.yaml",
        ".github/workflows/issue-gate.yaml",
        ".github/workflows/pages.yaml",
    ):
        wf = ROOT / wf_rel
        if wf.exists():
            text = wf.read_text(encoding="utf-8")
            on_block = re.search(r"^on:\n(?:  .+\n)+", text, re.M)
            if on_block and any(
                trig in on_block.group(0)
                for trig in ("  push:", "  schedule:", "  issues:", "  workflow_run:")
            ):
                if fix:
                    fixed = re.sub(
                        r"^on:\n(?:  .+\n)+",
                        "on:\n  workflow_dispatch:\n",
                        text,
                        count=1,
                        flags=re.M,
                    )
                    wf.write_bytes(fixed.replace("\r\n", "\n").encode("utf-8"))
                else:
                    issues.append(f"{wf_rel} has non-manual triggers active")

    issues.extend(sync_ci_env(fix=fix))

    for rel in REQUIRED_IOS_FILES:
        if not (ROOT / rel).exists():
            issues.append(f"Missing required iOS file: {rel}")

    for rel, token in REQUIRED_HOOKS:
        p = ROOT / rel
        if not p.exists() or token not in p.read_text(encoding="utf-8", errors="ignore"):
            issues.append(f"Missing iOS integration hook '{token}' in {rel}")

    plist_path = ROOT / "ios/Runner/Info.plist"
    if plist_path.exists():
        try:
            tree = ET.parse(plist_path)
            raw_plist = plist_path.read_text(encoding="utf-8")
            for key in (
                "CFBundleLocalizations",
                "zh-Hans",
                "NSAppTransportSecurity",
                "CFBundleDocumentTypes",
                "UIApplicationSceneManifest",
            ):
                if key not in raw_plist:
                    issues.append(f"ios/Runner/Info.plist missing '{key}'")
            _ = tree.getroot()
        except Exception as exc:
            issues.append(f"ios/Runner/Info.plist invalid XML: {exc}")

    ratchet_file = ROOT / "test/lint/length_ratchets.txt"
    ratchets: dict[str, int] = {}
    exempt: set[str] = set()
    if ratchet_file.exists():
        for line in ratchet_file.read_text(encoding="utf-8").splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            parts = s.split()
            if parts[0] == "file-exempt":
                exempt.add(parts[1])
            elif parts[0] == "file-lines":
                ratchets[parts[1]] = int(parts[2])

    for rel in REQUIRED_IOS_FILES + [h[0] for h in REQUIRED_HOOKS]:
        if not rel.endswith(".dart"):
            continue
        p = ROOT / rel
        if not p.exists() or rel in exempt:
            continue
        txt = p.read_text(encoding="utf-8")
        count = txt.count("\n") + (0 if not txt or txt.endswith("\n") else 1)
        limit = ratchets.get(rel, 600 if rel.startswith("test/") else 800)
        if count > limit:
            issues.append(f"Line ratchet exceeded: {rel} has {count} lines (ceiling {limit})")

    path_dart = ROOT / "lib/common/path.dart"
    if path_dart.exists() and "plugins/ios_vpn.dart" in path_dart.read_text(encoding="utf-8"):
        issues.append("lib/common/path.dart upward-imports plugins/ios_vpn.dart (breaks layer_direction_test)")

    return issues


def cmd_check(args: argparse.Namespace) -> int:
    meta = load_base_meta()
    ensure_upstream(fetch=not args.no_fetch, base_commit=meta.get("base_commit", ""))
    target = args.target
    merge_base = resolve_merge_base(target)

    head_sha = git("rev-parse", "--short", "HEAD").stdout.strip()
    target_sha = git("rev-parse", "--short", target).stdout.strip()
    commits: list[str] = []
    overlap: list[str] = []

    if merge_base:
        log_res = git("log", "--oneline", f"{merge_base}..{target}", check=False)
        commits = [c for c in log_res.stdout.splitlines() if c.strip()]
        our_files = set(git("diff", "--name-only", f"{merge_base}..HEAD").stdout.splitlines())
        up_files = set(git("diff", "--name-only", f"{merge_base}..{target}").stdout.splitlines())
        overlap = sorted(our_files & up_files)

    report = {
        "head": head_sha,
        "head_version": read_version_at("HEAD"),
        "target": target,
        "target_sha": target_sha,
        "target_version": read_version_at(target),
        "latest_upstream_tag": latest_upstream_tag(),
        "base_commit": merge_base[:12] if merge_base else None,
        "behind_commit_count": len(commits),
        "submodules": {
            "concord": {
                "head": read_submodule_sha("HEAD", "concord"),
                "target": read_submodule_sha(target, "concord"),
            },
            "prism_ui": {
                "head": read_submodule_sha("HEAD", "plugins/prism_ui"),
                "target": read_submodule_sha(target, "plugins/prism_ui"),
            },
        },
        "overlapping_ios_files": overlap,
        "new_upstream_commits": commits[:50],
        "latest_github_release": fetch_latest_release_notes(),
    }
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    issues = verify_invariants(fix=args.fix)
    if issues:
        print(json.dumps({"ok": False, "issues": issues}, indent=2, ensure_ascii=False))
        return 1
    print(json.dumps({"ok": True, "issues": []}, indent=2, ensure_ascii=False))
    return 0


def cmd_merge(args: argparse.Namespace) -> int:
    meta = load_base_meta()
    ensure_upstream(fetch=not args.no_fetch, base_commit=meta.get("base_commit", ""))
    status = git("status", "--porcelain").stdout.strip()
    if status and not args.dry_run:
        print("Working tree is not clean; commit or stash changes before merging.", file=sys.stderr)
        return 2

    target = args.target
    merge_base = resolve_merge_base(target)
    if not merge_base:
        print("Unable to resolve upstream merge base.", file=sys.stderr)
        return 2

    mt = git(
        "merge-tree",
        "--write-tree",
        f"--merge-base={merge_base}",
        "HEAD",
        target,
        check=False,
    )
    lines = [l.strip() for l in mt.stdout.splitlines() if l.strip()]
    clean = mt.returncode == 0 and bool(lines)
    conflicts = [l for l in lines[1:] if "CONFLICT" in l]

    if args.dry_run:
        print(
            json.dumps(
                {
                    "dry_run": True,
                    "target": target,
                    "base_commit": merge_base[:12],
                    "clean_merge": clean,
                    "tree_sha": lines[0] if lines else None,
                    "conflicts": conflicts,
                },
                indent=2,
                ensure_ascii=False,
            )
        )
        return 0 if clean else 1

    if not clean:
        print(
            json.dumps(
                {
                    "merged": False,
                    "target": target,
                    "base_commit": merge_base[:12],
                    "conflicts": conflicts,
                    "raw_output": mt.stdout,
                },
                indent=2,
                ensure_ascii=False,
            )
        )
        return 1

    merged_tree = lines[0]
    git("read-tree", "-u", "-m", "HEAD", merged_tree)
    target_full_sha = git("rev-parse", target).stdout.strip()
    save_base_meta(
        base_commit=target_full_sha,
        base_tag=latest_upstream_tag() or "",
        base_version=read_version_at(target),
    )
    issues = verify_invariants(fix=True)
    git("add", "-A")
    print(
        json.dumps(
            {
                "merged": True,
                "target": target,
                "new_base_commit": target_full_sha[:12],
                "invariants_ok": len(issues) == 0,
                "remaining_issues": issues,
                "next": "Run `git submodule update --init --recursive` and `git commit` when ready.",
            },
            indent=2,
            ensure_ascii=False,
        )
    )
    return 0 if not issues else 1


def main() -> int:
    parser = argparse.ArgumentParser(description="FlClash iOS upstream sync & verification tool")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check", help="Check upstream releases, commits, submodules, and overlap")
    p_check.add_argument("--target", default="upstream/main", help="Upstream ref/tag to compare against")
    p_check.add_argument("--no-fetch", action="store_true", help="Skip git fetch")
    p_check.set_defaults(func=cmd_check)

    p_verify = sub.add_parser("verify", help="Verify all iOS port files, plists, hooks, and lints")
    p_verify.add_argument("--fix", action="store_true", help="Auto-fix .gitmodules, workflows, and CI versions")
    p_verify.set_defaults(func=cmd_verify)

    p_merge = sub.add_parser("merge", help="3-way merge-tree upstream ref onto HEAD and enforce iOS invariants")
    p_merge.add_argument("--target", default="upstream/main", help="Upstream tag or branch to merge")
    p_merge.add_argument("--dry-run", action="store_true", help="Test 3-way mergeability without touching files")
    p_merge.add_argument("--no-fetch", action="store_true", help="Skip git fetch")
    p_merge.set_defaults(func=cmd_merge)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
