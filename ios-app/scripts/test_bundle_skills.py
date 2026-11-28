#!/usr/bin/env python3
"""Exercise local skill packaging (including CLI scripts) and stale output removal."""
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
        self.builtin = self.root / "builtin"
        self.local = self.root / "local"
        self.output = self.root / "app/BuiltinSkills"
        self.skill(self.builtin, "base")

    def skill(self, root, name):
        folder = root / name
        folder.mkdir(parents=True)
        (folder / "SKILL.md").write_text(
            f"---\nname: {name}\ndescription: Synthetic guide\n---\nGuide",
            encoding="utf-8",
        )
        return folder

    def build(self):
        bundle_skills(self.builtin, self.local, self.output)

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


if __name__ == "__main__":
    unittest.main()
