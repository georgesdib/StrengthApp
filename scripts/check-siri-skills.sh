#!/usr/bin/env bash
# Validate the static Siri Skills bundle without requiring Xcode or the 27.3 SDK.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bundle="${1:-$root/Skills.skillsbundle}"
built_app="${2:-}"

python3 - "$bundle" "$built_app" "$root/StrengthApp.xcodeproj/project.xcproj" <<'PY'
from pathlib import Path
import re
import sys

bundle = Path(sys.argv[1])
built_app = Path(sys.argv[2]) if sys.argv[2] else None
project_file = Path(sys.argv[3])
expected = {
    "training-overview": (
        "Use when the athlete asks for a broad summary of current training or how training is going.",
    ),
    "exercise-progression": (
        "Use when the athlete asks how a particular exercise or lift is progressing.",
    ),
    "weekly-review": (
        "Use when the athlete asks for a review of a completed training week.",
    ),
}
problems: list[str] = []

if not bundle.is_dir():
    print(f"error: Skills bundle directory not found: {bundle}", file=sys.stderr)
    sys.exit(1)

if not project_file.is_file():
    problems.append(f"Xcode project manifest not found: {project_file}")
else:
    project_text = project_file.read_text(encoding="utf-8")
    folder_reference = re.compile(
        r'\{\s*"kind"\s*:\s*"folder"\s*,\s*"path"\s*:\s*"Skills\.skillsbundle"\s*,?\s*\}',
        re.DOTALL,
    )
    if len(folder_reference.findall(project_text)) != 1:
        problems.append(
            "Xcode project must include exactly one Skills.skillsbundle source folder"
        )
    if '"name": "Copy Siri Skills"' not in project_text:
        problems.append("Xcode project must include the Copy Siri Skills build phase")

bundle_contents = [p for p in bundle.iterdir() if p.name != ".DS_Store"]
if {p.name for p in bundle_contents} != {"Skills"}:
    problems.append("bundle root must contain only the Skills directory")

skills_root = bundle / "Skills"
if not skills_root.is_dir():
    problems.append("missing Skills directory")
else:
    skill_entries = [p for p in skills_root.iterdir() if p.name != ".DS_Store"]
    actual_dirs = {p.name for p in skill_entries if p.is_dir()}
    actual_files = {p.name for p in skill_entries if p.is_file()}
    if actual_dirs != set(expected):
        problems.append(
            f"expected skill directories {sorted(expected)}, found {sorted(actual_dirs)}"
        )
    if actual_files:
        problems.append(f"unexpected files directly under Skills/: {sorted(actual_files)}")

for skill_name, (description,) in expected.items():
    skill_dir = skills_root / skill_name
    skill_file = skill_dir / "SKILL.md"
    if not skill_file.is_file():
        problems.append(f"missing {skill_name}/SKILL.md")
        continue

    contents = [p for p in skill_dir.rglob("*") if p.name != ".DS_Store"]
    unexpected = [p.relative_to(skill_dir).as_posix() for p in contents if p.is_dir() or p.name != "SKILL.md"]
    if unexpected:
        problems.append(f"{skill_name}: unexpected scripts or reference files/directories: {unexpected}")

    try:
        text = skill_file.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        problems.append(f"{skill_name}: SKILL.md must be UTF-8")
        continue

    lines = text.splitlines()
    if not lines or lines[0] != "---":
        problems.append(f"{skill_name}: frontmatter must start with ---")
        continue
    try:
        end = lines.index("---", 1)
    except ValueError:
        problems.append(f"{skill_name}: frontmatter must end with ---")
        continue

    frontmatter = lines[1:end]
    metadata: dict[str, str] = {}
    for line in frontmatter:
        match = re.fullmatch(r"([a-z][a-z0-9_-]*): (.+)", line)
        if not match:
            problems.append(f"{skill_name}: unsupported frontmatter line: {line!r}")
            continue
        key, value = match.groups()
        if key in metadata:
            problems.append(f"{skill_name}: duplicate frontmatter key {key!r}")
        metadata[key] = value

    if set(metadata) != {"name", "description"}:
        problems.append(f"{skill_name}: frontmatter keys must be exactly name and description")
    if metadata.get("name") != skill_name:
        problems.append(f"{skill_name}: frontmatter name must be {skill_name!r}")
    if metadata.get("description") != description:
        problems.append(f"{skill_name}: description differs from the owner-approved wording")

    body = "\n".join(lines[end + 1:]).strip()
    if not body:
        problems.append(f"{skill_name}: Markdown body is empty")
    if len(body) > 10_000:
        problems.append(f"{skill_name}: Markdown body exceeds 10,000 characters ({len(body)})")

if built_app is not None:
    packaged_skills = built_app / "Skills"
    if not built_app.is_dir():
        problems.append(f"built app bundle not found: {built_app}")
    elif not packaged_skills.is_dir():
        problems.append("built app is missing Skills/ as a folder resource")
    else:
        def snapshot(root: Path):
            entries = {}
            for path in root.rglob("*"):
                if path.name == ".DS_Store":
                    continue
                relative = path.relative_to(root).as_posix()
                if path.is_dir():
                    entries[relative] = ("directory", None)
                elif path.is_file():
                    entries[relative] = ("file", path.read_bytes())
                else:
                    entries[relative] = ("other", None)
            return entries

        if snapshot(bundle / "Skills") != snapshot(packaged_skills):
            problems.append("packaged Skills/ tree or file contents differ from the source")

if problems:
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    sys.exit(1)

message = "Siri Skills bundle: ok (3 skills, approved frontmatter and body limits)"
if built_app is not None:
    message += "; packaged Skills/ tree matches source"
print(message)
PY
