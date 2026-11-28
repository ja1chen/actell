#!/usr/bin/env python3
"""Bundle repository and optional local skills without stale build resources."""
import argparse
from pathlib import Path
import shutil
import tempfile

ALLOWED_EXTENSIONS = {
    ".md",
    ".txt",
    ".markdown",
    ".py",
    ".sh",
    ".js",
    ".json",
    ".yaml",
    ".yml",
    ".toml",
}
IGNORED_DIR_NAMES = {"__pycache__"}
IGNORED_SUFFIXES = {".pyc", ".pyo"}
MAX_VISITED_ENTRIES = 256
MAX_FILES_PER_SKILL = 64
MAX_FILE_BYTES = 256 * 1024
MAX_PACKAGE_BYTES = 2 * 1024 * 1024


def _should_ignore(relative):
    if any(part.startswith(".") or part in IGNORED_DIR_NAMES for part in relative.parts):
        return True
    if relative.suffix.lower() in IGNORED_SUFFIXES:
        return True
    return False


def read_skill(folder):
    documents = {}
    visited = 0
    for path in sorted(folder.rglob("*")):
        relative = path.relative_to(folder)
        if _should_ignore(relative):
            continue
        visited += 1
        if visited > MAX_VISITED_ENTRIES or path.is_symlink():
            raise ValueError(f"Invalid skill folder or symbolic link: {path}")
        if path.is_dir():
            continue
        if (
            not path.is_file()
            or path.suffix.lower() not in ALLOWED_EXTENSIONS
            or len(relative.as_posix().encode("utf-8")) > 240
            or any(c in str(relative) for c in (":", "\\"))
            or path.stat().st_size > MAX_FILE_BYTES
        ):
            raise ValueError(f"Unsupported or oversized skill file: {path}")
        text = path.read_text(encoding="utf-8")
        if "\0" in text:
            raise ValueError(f"Invalid skill text: {path}")
        documents[relative] = text
    total_bytes = sum(len(text.encode("utf-8")) for text in documents.values())
    if (
        Path("SKILL.md") not in documents
        or len(documents) > MAX_FILES_PER_SKILL
        or total_bytes > MAX_PACKAGE_BYTES
    ):
        raise ValueError(
            f"Skill requires SKILL.md, at most {MAX_FILES_PER_SKILL} files and "
            f"{MAX_PACKAGE_BYTES // 1024} KiB: {folder}"
        )
    return documents


def bundle_skills(builtin, local, output):
    sources = {}
    for root in (builtin, local):
        if root.is_symlink():
            raise ValueError(f"Skill roots cannot be symbolic links: {root}")
        if not root.exists():
            if root == builtin:
                raise ValueError(f"Missing built-in skill folder: {root}")
            continue
        for folder in sorted(root.iterdir()):
            if folder.name.startswith(".") or folder.name in IGNORED_DIR_NAMES:
                continue
            if folder.is_symlink():
                raise ValueError(f"Skill folders cannot be symbolic links: {folder}")
            if not folder.is_dir():
                continue
            if folder.name in sources:
                raise ValueError(f"Duplicate built-in skill folder: {folder.name}")
            sources[folder.name] = read_skill(folder)
    output.parent.mkdir(parents=True, exist_ok=True)
    # Validate every package before replacing the previous generated resources.
    with tempfile.TemporaryDirectory(prefix=".skills-", dir=output.parent) as temporary:
        staged = Path(temporary) / "BuiltinSkills"
        staged.mkdir()
        for name, documents in sources.items():
            for relative, text in documents.items():
                target = staged / name / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(text, encoding="utf-8")
        if output.is_symlink():
            raise ValueError(f"Skill output cannot be a symbolic link: {output}")
        if output.exists():
            shutil.rmtree(output)
        staged.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builtin", type=Path, required=True)
    parser.add_argument("--local", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    bundle_skills(args.builtin, args.local, args.output)


if __name__ == "__main__":
    main()
