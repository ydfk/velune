"""合成版本、隔离 Git 仓库和假发布器，不读真实签名资料，不修改线上服务。"""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import release_github as github
from release_checks import digest

release = runpy.run_path(str(HERE / "release"))


class LocalReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        (self.root / "scripts").mkdir()
        (self.root / "release").mkdir()
        for filename in ("release", "release_github.py", "release_checks.py", "release_bump.py"):
            shutil.copy2(HERE / filename, self.root / "scripts")
        (self.root / "release/versions.json").write_text(json.dumps({
            "ios": {"version": "1.2.3", "build": 50}, "macos": {"version": "2.3.4", "build": 80}}))
        (self.root / ".gitignore").write_text(".build/\n__pycache__/\n")
        self.entry = self.root / "scripts/release"
        self.git("init", "-q")
        self.git("add", ".")
        self.git("commit", "-qm", "synthetic release")

    def git(self, *args):
        return subprocess.check_output(["git", "-c", "user.email=test@example.invalid", "-c", "user.name=Test",
                                        "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", *args],
                                       text=True, cwd=self.root).strip()

    def test_plan_no_mutations_and_dirty_guard(self):
        for platform in ("ios", "macos"):
            for channel in ("test", "private", "public"):
                subprocess.run([self.entry, platform, channel, "--plan"], cwd=self.root, capture_output=True, check=True)
        self.assertFalse((self.root / ".git/velune-releases").exists())
        self.assertEqual(self.git("status", "--porcelain"), "")
        (self.root / "dirty").touch()
        for channel in ("private", "public"):
            run = subprocess.run([self.entry, "ios", channel], cwd=self.root, text=True, capture_output=True)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("干净", run.stderr)

    def test_bump_plan_and_guards(self):
        for platform, target in (("ios", "1.2.4 (51)"), ("macos", "2.3.5 (81)")):
            for channel in ("private", "public"):
                preview = subprocess.check_output([self.entry, platform, channel, "--bump", "--plan"],
                                                  cwd=self.root, text=True)
                self.assertIn(target, preview)
            for args in (["test"], ["private", "--build-only"]):
                result = subprocess.run([self.entry, platform, *args, "--bump"], cwd=self.root, capture_output=True)
                self.assertEqual(result.returncode, 2)
        self.assertFalse((self.root / ".git/velune-releases").exists())
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_bump_before_distribution(self):
        original = Path.cwd()
        self.addCleanup(os.chdir, original)
        os.chdir(self.root)
        with tempfile.TemporaryDirectory() as remote:
            self.git("init", "--bare", "-q", remote)
            self.git("remote", "add", "origin", remote)
            self.git("push", "-qu", "origin", "HEAD")
            main = release["main"]
            with patch("release_checks.ROOT", self.root), patch.dict(main.__globals__, {"ROOT": self.root}), \
                 patch.dict(os.environ, GIT_AUTHOR_NAME="Test", GIT_COMMITTER_NAME="Test",
                            GIT_AUTHOR_EMAIL="test@example.invalid", GIT_COMMITTER_EMAIL="test@example.invalid",
                            GIT_CONFIG_GLOBAL=os.devnull), patch("os.umask"):
                for platform, version, build in [("ios", "1.2.4", "51"), ("macos", "2.3.5", "81")]:
                    with patch.dict(main.__globals__, distribute=unittest.mock.Mock()) as scope:
                        for channel, options in [("private", ["--bump"]), ("public", [])]:
                            with patch.object(sys, "argv", ["release", platform, channel, *options]):
                                main()
                            head = self.git("rev-parse", "@{upstream}")
                            self.assertEqual(scope["distribute"].call_args.args[:5],
                                             (platform, channel, version, build, head))
                        self.assertEqual(scope["distribute"].call_args_list[0].args[4], head)

    def test_version_lock(self):
        fn = release["reserve"]
        for _ in range(2):
            fn(self.root, "1.2.3", "5", "a")
        for pair in [("1.2.3", "5", "b"), ("1.2.3", "6", "a"), ("1.2.4", "4", "b")]:
            with self.assertRaises(SystemExit):
                fn(self.root, *pair)

    def test_real_router_with_fake_destinations(self):
        original = Path.cwd()
        self.addCleanup(os.chdir, original)
        os.chdir(self.root)
        fn = release["distribute"]
        commit = self.git("rev-parse", "HEAD")
        dest = self.root / ".git/records"
        calls = []
        built = []

        def fake_nas(action, *args):
            if action in ("prefix", "link"):
                base = "https://updates.example.com:18443/demo/" + args[1] + "/"
                return base + ("releases/1.2.3-50/" if action == "prefix" else "manifest.plist")
            if action == "publish":
                calls.append("private")
            return ""

        def fake_build(platform, channel, version, number, directory, prefix, feed):
            built.append((channel, version, number, os.environ["RELEASE_COMMIT"]))
            if channel == "private":
                self.assertIn(":18443/", feed)
                files = [directory / "Velune-1.2.3-iOS-arm64-adhoc.ipa", directory / "manifest.plist"]
            else:
                self.assertNotIn("example.com", prefix)
                directory = directory / "output"
                directory.mkdir()
                files = [directory / "Velune-1.2.3-iOS-arm64-unsigned.ipa", directory / "Velune-1.2.3-iOS-arm64-unsigned.ipa.sha256"]
            for item in files:
                item.write_bytes(b"sample")
            return files

        with patch("release_checks.ROOT", self.root), patch.dict(os.environ, RELEASE_VERSION="9.9.9"), patch.dict(fn.__globals__, {
            "ROOT": self.root, "NAS": self.entry, "nas": fake_nas, "local_settings": lambda: None,
            "build": fake_build, "prerequisites": lambda _: None,
        }), patch.object(github, "preflight"), patch.object(github, "publish", side_effect=lambda *_: calls.append("public")):
            for channel in ("private", "public"):
                fn("ios", channel, "1.2.3", "50", commit, dest, True)
                self.assertNotIn(channel, calls)
                fn("ios", channel, "1.2.3", "50", commit, dest, False)
            self.assertEqual(calls, ["private", "public"])
            self.assertEqual(built, [(c, "1.2.3", "50", commit) for c in calls])
            next(self.root.rglob("*-unsigned.ipa")).write_bytes(b"modified")
            with self.assertRaises(SystemExit):
                fn("ios", "public", "1.2.3", "50", commit, dest, False)

    def test_draft_retry_skips_existing_assets(self):
        first, second = self.root / "a.ipa", self.root / "a.sha256"
        first.write_bytes(b"a")
        second.write_bytes(b"b")
        existing = {"assets": [{"name": first.name}], "isDraft": True}
        with patch.object(github, "preflight"), patch.object(github, "ref_commit", return_value="abc"), \
             patch.object(github, "gh", return_value='[{"tagName":"ios-v1.2.3"}]') as gh, \
             patch.object(github, "view", return_value=existing), patch.object(github, "verify") as verify:
            github.publish("ios-v1.2.3", "abc", [first, second], "50")
            uploads = [c.args for c in gh.call_args_list if c.args[0] == "upload"]
            self.assertEqual(uploads, [("upload", "ios-v1.2.3", str(second))])
            self.assertEqual(verify.call_count, 2)

    def test_failed_feed_switch_restores_original(self):
        xml = self.root / "appcast.xml"
        xml.write_bytes(b"candidate")
        old = self.root / "old"
        old.write_text(f'<item xmlns:sparkle="{github.SPARKLE[1:-1]}"><sparkle:version>4</sparkle:version></item>')
        assets = [{"id": 1, "name": "appcast.xml", "digest": "sha256:" + digest(old)},
                  {"id": 2, "name": "candidate-5.xml", "digest": "sha256:" + digest(xml)}]

        def rename(asset_id, name):
            assets[asset_id - 1]["name"] = name

        def download(tag, name, path):
            path.write_bytes(old.read_bytes() if path.name == "old.xml" else b"broken")

        with patch.object(github, "api", return_value={"assets": assets}), patch.object(github, "rename", rename), \
             patch.object(github, "download", download), self.assertRaises(SystemExit):
            github.update_feed(xml, "5")
        self.assertEqual(assets[0]["name"], "appcast.xml")


if __name__ == "__main__":
    unittest.main()
