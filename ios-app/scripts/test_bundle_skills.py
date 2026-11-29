#!/usr/bin/env python3
"""Exercise built-in, opted-in example, and local skill packaging and stale output removal."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bundle_skills import bundle_skills


class BundleSkillsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.builtin = self.root / "Skills/Builtin"
        self.examples = self.root / "Skills/Examples"
        self.local = self.root / "local/skills"
        self.local_config = self.root / "local/skills.json"
        self.output = self.root / "app/Skills"
        self.skill(self.builtin, "base")

    def skill(self, root, name):
        folder = root / name
        folder.mkdir(parents=True)
        (folder / "SKILL.md").write_text(
            f"---\nname: {name}\ndescription: Synthetic guide\n---\nGuide",
            encoding="utf-8",
        )
        return folder

    def write_config(self, payload):
        self.local_config.parent.mkdir(parents=True, exist_ok=True)
        self.local_config.write_text(json.dumps(payload), encoding="utf-8")

    def build(self):
        bundle_skills(
            self.builtin,
            self.local,
            self.output,
            examples=self.examples,
            local_config=self.local_config,
        )

    def test_optional_local_skills_copy_references_scripts_and_remove_stale_output(self):
        self.build()
        self.assertEqual([p.name for p in self.output.iterdir()], ["base"])
        folder = self.skill(self.local, "personal")
        (folder / "references").mkdir()
        (folder / "references/guide.md").write_text("Synthetic reference", encoding="utf-8")
        (folder / "scripts").mkdir()
        (folder / "scripts/run.py").write_text("print('ok')\n", encoding="utf-8")
        (folder / "scripts/__pycache__").mkdir()
        (folder / "scripts/__pycache__/run.cpython-314.pyc").write_bytes(b"\x00pyc")
        (folder / ".DS_Store").write_bytes(b"ignored")
        self.build()
        self.assertEqual(
            (self.output / "personal/references/guide.md").read_text(encoding="utf-8"),
            "Synthetic reference",
        )
        self.assertEqual(
            (self.output / "personal/scripts/run.py").read_text(encoding="utf-8"),
            "print('ok')\n",
        )
        self.assertFalse((self.output / "personal/scripts/__pycache__").exists())
        self.assertFalse((self.output / "personal/.DS_Store").exists())
        folder.rename(self.root / "removed")
        self.build()
        self.assertFalse((self.output / "personal").exists())
        self.assertTrue((self.output / "base/SKILL.md").exists())

    def test_examples_excluded_by_default_and_included_when_configured(self):
        example = self.skill(self.examples, "demo")
        (example / "scripts").mkdir()
        (example / "scripts/cli.py").write_text("print('demo')\n", encoding="utf-8")
        self.skill(self.examples, "unused")
        self.build()
        self.assertEqual([p.name for p in self.output.iterdir()], ["base"])

        self.write_config({"include_examples": ["demo"]})
        self.build()
        self.assertEqual(sorted(p.name for p in self.output.iterdir()), ["base", "demo"])
        self.assertEqual(
            (self.output / "demo/scripts/cli.py").read_text(encoding="utf-8"),
            "print('demo')\n",
        )

        self.write_config({"include_examples": []})
        self.build()
        self.assertEqual([p.name for p in self.output.iterdir()], ["base"])

    def test_invalid_example_config_fails_without_replacing_previous_output(self):
        self.skill(self.examples, "demo")
        self.build()
        for payload in (
            {"include_examples": ["missing"]},
            {"include_examples": ["../base"]},
            {"include_examples": ["demo", "demo"]},
            {"include_examples": "demo"},
        ):
            self.write_config(payload)
            with self.assertRaises(ValueError):
                self.build()
            self.assertEqual([p.name for p in self.output.iterdir()], ["base"])

    def test_invalid_local_package_does_not_replace_previous_output(self):
        self.build()
        folder = self.skill(self.local, "bad")
        for filename, mode in (("payload.bin", "binary"), ("reference.md", "symlink"), ("nul.py", "nul")):
            path = folder / filename
            if mode == "binary":
                path.write_bytes(b"\x01\x02\x03")
            elif mode == "nul":
                path.write_bytes(b"x = '\x00'")
            else:
                path.symlink_to(self.builtin / "base/SKILL.md")
            with self.assertRaises(ValueError):
                self.build()
            self.assertTrue((self.output / "base/SKILL.md").exists())
            self.assertFalse((self.output / "bad").exists())
            path.unlink()

    def test_local_names_cannot_overwrite_repository_skills(self):
        self.skill(self.local, "base")
        with self.assertRaises(ValueError):
            self.build()
        (self.local / "base").rename(self.root / "moved-base")
        self.skill(self.examples, "demo")
        self.write_config({"include_examples": ["demo"]})
        self.skill(self.local, "demo")
        with self.assertRaises(ValueError):
            self.build()


if __name__ == "__main__":
    unittest.main()
