#!/usr/bin/env python3
"""Bundle built-in, opted-in example, and optional local skills without stale build resources."""
import argparse
import json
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


def read_included_examples(local_config):
    if local_config is None:
        return []
    if local_config.is_symlink():
        raise ValueError(f"Skill config cannot be a symbolic link: {local_config}")
    if not local_config.exists():
        return []
    try:
        data = json.loads(local_config.read_text(encoding="utf-8"))
    except json.JSONDecodeError as error:
        raise ValueError(f"Invalid skill config JSON: {local_config}") from error
    if not isinstance(data, dict):
        raise ValueError(f"Skill config must be a JSON object: {local_config}")
    include_examples = data.get("include_examples", [])
    if not isinstance(include_examples, list) or not all(
        isinstance(item, str) and item.strip() for item in include_examples
    ):
        raise ValueError(
            f"Skill config 'include_examples' must be a list of non-empty strings: {local_config}"
        )
    for name in include_examples:
        if (
            name.startswith(".")
            or name in IGNORED_DIR_NAMES
            or name in (".", "..")
            or any(c in name for c in ("/", "\\", ":"))
        ):
            raise ValueError(f"Invalid example skill name in {local_config}: {name}")
    return include_examples


def bundle_skills(builtin, local, output, examples=None, local_config=None):
    sources = {}
    if builtin.is_symlink():
        raise ValueError(f"Skill roots cannot be symbolic links: {builtin}")
    if not builtin.exists():
        raise ValueError(f"Missing built-in skill folder: {builtin}")
    for folder in sorted(builtin.iterdir()):
        if folder.name.startswith(".") or folder.name in IGNORED_DIR_NAMES:
            continue
        if folder.is_symlink():
            raise ValueError(f"Skill folders cannot be symbolic links: {folder}")
        if not folder.is_dir():
            continue
        if folder.name in sources:
            raise ValueError(f"Duplicate skill folder: {folder.name}")
        sources[folder.name] = read_skill(folder)

    include_examples = read_included_examples(local_config)
    if include_examples:
        if examples is None:
            raise ValueError("Example skill root is required when include_examples is configured")
        if examples.is_symlink():
            raise ValueError(f"Skill roots cannot be symbolic links: {examples}")
        if not examples.is_dir():
            raise ValueError(f"Missing example skill folder: {examples}")
        for name in include_examples:
            folder = examples / name
            if folder.is_symlink():
                raise ValueError(f"Skill folders cannot be symbolic links: {folder}")
            if not folder.is_dir():
                raise ValueError(f"Missing configured example skill: {folder}")
            if name in sources:
                raise ValueError(f"Duplicate skill folder: {name}")
            sources[name] = read_skill(folder)

    if local is not None:
        if local.is_symlink():
            raise ValueError(f"Skill roots cannot be symbolic links: {local}")
        if local.exists():
            for folder in sorted(local.iterdir()):
                if folder.name.startswith(".") or folder.name in IGNORED_DIR_NAMES:
                    continue
                if folder.is_symlink():
                    raise ValueError(f"Skill folders cannot be symbolic links: {folder}")
                if not folder.is_dir():
                    continue
                if folder.name in sources:
                    raise ValueError(f"Duplicate skill folder: {folder.name}")
                sources[folder.name] = read_skill(folder)

    output.parent.mkdir(parents=True, exist_ok=True)
    # Validate every package before replacing the previous generated resources.
    with tempfile.TemporaryDirectory(prefix=".skills-", dir=output.parent) as temporary:
        staged = Path(temporary) / (output.name or "Skills")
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
    parser.add_argument("--examples", type=Path)
    parser.add_argument("--local", type=Path, required=True)
    parser.add_argument("--local-config", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    bundle_skills(
        args.builtin,
        args.local,
        args.output,
        examples=args.examples,
        local_config=args.local_config,
    )


if __name__ == "__main__":
    main()
