import json
import os
from pathlib import Path
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from scripts import recipe

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cef-build.sh"


class RecipeTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.gn = self.root / "args.gn"
        self.gn.write_text(recipe.defines("size").replace(" ", "\n") + '\nis_debug=false\ntarget_cpu="arm64"\n')

    def test_configs_only_differ_by_size(self):
        left, right = (set(recipe.defines(v).split()) for v in recipe.VARIANTS)
        self.assertEqual(left ^ right, {"optimize_for_size=true", "optimize_for_size=false"})
        for v in recipe.VARIANTS:
            output = subprocess.check_output(["bash", SCRIPT, "config"], env=dict(os.environ, VARIANT=v), text=True)
            self.assertIn(recipe.defines(v), output)

    def test_local_commands_rejected_before_side_effects(self):
        for stage in ("prepare", "fetch", "restore", "save", "build", "distrib"):
            result = subprocess.run(["bash", SCRIPT, stage], env={"HOME": str(self.root), "PATH": "/bin:/usr/bin"},
                                    text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("disposable", result.stderr)
        self.assertEqual(list(self.root.iterdir()), [self.gn])

    def test_config_mismatch(self):
        for change in ("target_cpu=\"x64\"", "proprietary_codecs=true", "is_debug=true"):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.gn.write_text(self.gn.read_text() + change + "\n")
                recipe.verify_args(self.gn, "size")
        with self.assertRaises(ValueError):
            recipe.defines("other")

    def test_changed_checkout_script_fails_before_execution(self):
        with patch.object(recipe, "urlopen") as fetch, patch.object(subprocess, "run") as run:
            fetch.return_value.__enter__.return_value.read.return_value = b"unexpected"
            with self.assertRaises(ValueError):
                recipe.fetch(self.root, "size")
            run.assert_not_called()

    def test_revisions_and_pgo(self):
        src = self.root / "chromium"
        src.mkdir()
        revisions = [recipe.PINS[k] for k in ("chromium_commit", "cef_commit", "depot_tools")]
        (src / ".gclient").write_text("{'checkout_pgo_profiles': True}")
        with patch.object(subprocess, "check_output", side_effect=revisions):
            recipe.verify_revisions(self.root)
        (src / ".gclient").write_text("{}")
        with patch.object(subprocess, "check_output", side_effect=revisions), self.assertRaises(ValueError):
            recipe.verify_revisions(self.root)
        with patch.object(subprocess, "check_output", return_value="bad"), self.assertRaises(ValueError):
            recipe.verify_revisions(self.root)

    def test_sdk_has_manifest_and_checksum(self):
        sdk = self.root / "package"
        binary = sdk / "Release" / (recipe.FRAMEWORK + ".framework") / recipe.FRAMEWORK
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"fixture")
        out = self.root / "dist"
        recipe.package(sdk, self.gn, "size", out)
        archive, = out.glob("*.tar.gz")
        self.assertEqual(Path(str(archive) + ".sha256").read_text().split()[0], recipe.digest(archive))
        with tarfile.open(archive) as stream:
            manifest = json.load(stream.extractfile("./tsubame-build.json"))
            self.assertEqual(manifest["variant"], "size")
            self.assertEqual(manifest["framework_sha256"], recipe.digest(binary))
            self.assertEqual(stream.extractfile("./args.gn").read(), self.gn.read_bytes())
