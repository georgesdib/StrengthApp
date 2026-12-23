#!/usr/bin/env bash
# Marketing version and release-tag checks for StrengthApp.
#
# MARKETING_VERSION (CFBundleShortVersionString) is the user-visible release version: it equals
# the release tag without its leading v, on StrengthApp, StrengthWatch, StrengthWidgets and
# StrengthWatchWidgets.
# CURRENT_PROJECT_VERSION (CFBundleVersion) stays at the Xcode default 1; device installers
# override it with scripts/watch-build-number.sh. It is a monotonic compatibility field, not the
# release version, and version bumps must not change it.
#
# The project file is Xcode 27's JSON dialect, which allows trailing commas; it is normalised
# before parsing.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/version.sh [--print] [repo-root]
       scripts/version.sh --check [repo-root]
       scripts/version.sh --bump X.Y [repo-root]

  --print  print the current marketing version (default)
  --check  validate the three bundle versions, the build-number default and the tag at HEAD
  --bump   raise MARKETING_VERSION to X.Y on the four bundle targets; needs a clean
           development tree and no tag at HEAD
EOF
}

mode="print"
new_version=""
root=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --print|--check)
      mode="${1#--}"
      shift
      ;;
    --bump)
      mode="bump"
      [[ $# -ge 2 && -n "${2:-}" ]] || { echo "error: --bump needs a version (X.Y)" >&2; exit 2; }
      new_version="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
    *)
      [[ -z "$root" ]] || { echo "error: unexpected argument '$1'" >&2; exit 2; }
      root="$1"
      shift
      ;;
  esac
done

root="${root:-$(cd "$(dirname "$0")/.." && pwd)}"

exec python3 - "$root" "$mode" "$new_version" <<'PY'
import json
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
mode = sys.argv[2]
new_version = sys.argv[3]
project_path = root / "StrengthApp.xcodeproj" / "project.xcproj"
bundle_targets = ("StrengthApp", "StrengthWatch", "StrengthWidgets", "StrengthWatchWidgets")
version_pattern = re.compile(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)$")


def fail(message: str) -> None:
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_project(raw: str, path: Path) -> dict:
    # Xcode 27's project format is JSON with trailing commas.
    normalised = re.sub(r",(\s*})", r"\1", raw)
    normalised = re.sub(r",(\s*])", r"\1", normalised)
    try:
        return json.loads(normalised)
    except ValueError as error:
        fail(f"{path} is not readable as Xcode JSON: {error}")


def load_project(path: Path) -> tuple[str, dict]:
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as error:
        fail(f"cannot read {path}: {error}")
    return raw, parse_project(raw, path)


def target_settings(project: dict) -> dict[str, dict]:
    found = {
        target["name"]: target.get("build-settings") or {}
        for target in project.get("targets") or []
        if target.get("name") in bundle_targets
    }
    missing = [name for name in bundle_targets if name not in found]
    if missing:
        fail("project is missing target(s): " + ", ".join(missing))
    return found


def versions_from(project: dict) -> str:
    settings = target_settings(project)
    marketing = {name: settings[name].get("MARKETING_VERSION") for name in bundle_targets}
    for name, value in marketing.items():
        if not value:
            fail(f"{name} has no MARKETING_VERSION")
        if not version_pattern.match(str(value)):
            fail(f"{name} MARKETING_VERSION {value!r} is not X.Y")
    distinct = set(marketing.values())
    if len(distinct) != 1:
        detail = ", ".join(f"{name}={value}" for name, value in marketing.items())
        fail(f"MARKETING_VERSION differs across targets: {detail}")
    for name in bundle_targets:
        build = settings[name].get("CURRENT_PROJECT_VERSION")
        if build != "1":
            fail(f"{name} CURRENT_PROJECT_VERSION is {build!r}; the Xcode default must stay 1 "
                 "(device installers pass scripts/watch-build-number.sh)")
    return next(iter(distinct))


def git(*args: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", "-C", str(root), *args], text=True, capture_output=True
    )
    if check and result.returncode != 0:
        fail(f"git {' '.join(args)} failed: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def require_git() -> None:
    if subprocess.run(
        ["git", "-C", str(root), "rev-parse", "--git-dir"],
        text=True,
        capture_output=True,
    ).returncode != 0:
        fail(f"{root} is not a git repository; --check and --bump need git")


def release_tags() -> list[str]:
    tags = [tag for tag in git("tag", "--list", "v*").splitlines() if tag]
    malformed = [tag for tag in tags if not re.fullmatch(r"v\d+\.\d+", tag)]
    if malformed:
        fail("release tags must be vX.Y; found: " + ", ".join(malformed))
    return tags


def head_tags() -> list[str]:
    return [
        tag
        for tag in git("tag", "--points-at", "HEAD").splitlines()
        if tag.startswith("v")
    ]


raw, project = load_project(project_path)
current = versions_from(project)

if mode == "print":
    print(current)
    raise SystemExit(0)

if mode == "check":
    require_git()
    if git("rev-parse", "--is-shallow-repository").strip() == "true":
        fail(
            "release-tag checks need full history and tags; use a full clone "
            "(CI checks out with fetch-depth: 0)"
        )
    tags = release_tags()
    at_head = head_tags()
    if at_head:
        expected = f"v{current}"
        mismatched = [tag for tag in at_head if tag != expected]
        if mismatched:
            fail(
                f"HEAD is tagged {', '.join(at_head)} but MARKETING_VERSION is {current}; "
                f"expected tag {expected}"
            )
        for tag in at_head:
            kind = git("cat-file", "-t", f"refs/tags/{tag}").strip()
            if kind != "tag":
                fail(
                    f"release tag {tag} is lightweight; use an annotated tag "
                    f"(git tag -a {tag} -m ...)"
                )
        main_refs = [
            ref
            for ref in ("refs/heads/main", "refs/remotes/origin/main")
            if subprocess.run(
                ["git", "-C", str(root), "rev-parse", "--verify", "--quiet", ref],
                capture_output=True,
            ).returncode == 0
        ]
        if main_refs and not any(
            subprocess.run(
                ["git", "-C", str(root), "merge-base", "--is-ancestor", "HEAD", ref],
                capture_output=True,
            ).returncode == 0
            for ref in main_refs
        ):
            fail(
                f"HEAD is tagged {at_head[0]} but is not on main; tag the main release "
                "merge commit"
            )
        print(f"version: {current}; build default: 1; HEAD tag {at_head[0]} matches")
    else:
        print(
            f"version: {current}; build default: 1; no release tag at HEAD "
            f"({len(tags)} release tag(s) in the repository)"
        )
    raise SystemExit(0)

if mode == "bump":
    require_git()
    tags = release_tags()
    if not version_pattern.match(new_version):
        fail(f"new version {new_version!r} is not X.Y")
    current_parts = tuple(int(part) for part in current.split("."))
    new_parts = tuple(int(part) for part in new_version.split("."))
    tag_versions = [
        tuple(int(part) for part in tag[1:].split(".")) for tag in tags
    ]
    highest_parts = max([current_parts, *tag_versions])
    if new_parts <= highest_parts:
        highest = ".".join(str(part) for part in highest_parts)
        fail(
            f"MARKETING_VERSION must move beyond the current version and existing tags: "
            f"current {current}, highest tag v{highest}, requested {new_version}"
        )
    branch = git("rev-parse", "--abbrev-ref", "HEAD").strip()
    if branch != "development":
        fail(f"--bump runs on development only; HEAD is on {branch!r}")
    if head_tags():
        fail("HEAD is tagged; bump the version before tagging the release")
    if git("status", "--porcelain").strip():
        fail("working tree is not clean; commit or stash before bumping the version")
    pattern = re.compile(r'("MARKETING_VERSION"\s*:\s*")([^"]*)(")')
    matches = list(pattern.finditer(raw))
    if len(matches) != len(bundle_targets) or any(
        match.group(2) != current for match in matches
    ):
        fail(
            f"expected exactly {len(bundle_targets)} MARKETING_VERSION entries equal to "
            f"{current} in {project_path}"
        )
    updated = pattern.sub(
        lambda match: match.group(1) + new_version + match.group(3), raw
    )
    updated_project = parse_project(updated, project_path)
    if versions_from(updated_project) != new_version:
        fail("internal error: the bumped project does not report the new version")
    project_path.write_text(updated, encoding="utf-8")
    print(
        f"MARKETING_VERSION: {current} -> {new_version} "
        "(StrengthApp, StrengthWatch, StrengthWidgets, StrengthWatchWidgets); "
        "build default unchanged at 1"
    )
    print(
        f"next: review, run scripts/ci.sh, commit on development, merge into main and "
        f"tag v{new_version}"
    )
    raise SystemExit(0)

fail(f"unknown mode: {mode}")
PY
