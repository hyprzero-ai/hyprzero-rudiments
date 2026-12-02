import base64
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, unquote, urlsplit

from scripts import store


PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk"
    "+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


def init_repo(path):
    store.git("init", "-q", cwd=path)
    store.git("config", "user.name", "Store test", cwd=path)
    store.git("config", "user.email", "store@example.invalid", cwd=path)
    store.git("config", "commit.gpgsign", "false", cwd=path)


def commit(path):
    store.git("add", "-A", cwd=path)
    store.git("commit", "-qm", "Test revision", cwd=path)
    return store.git("rev-parse", "HEAD", cwd=path).decode().strip()


class SubmissionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.author = self.root / "author"
        self.author.mkdir()
        init_repo(self.author)
        self.package = self.author / "effects" / "Tape Echo"
        self.art = self.package / "store"
        self.art.mkdir(parents=True)
        self.manifest = {"package": {"publisher": "audio.lab", "name": "ferment-rudiment-echo"},
                         "version": "0.2.1-rc.1+demo", "name": "Tape Echo"}
        (self.package / "rudiment.json").write_text(json.dumps(self.manifest))
        self.card = {"summary": "Tape delay", "cover": {"path": "cover.png", "alt": "Delay panel"},
                     "screenshots": [{"path": "screenshots/01 mix.png", "alt": "Mix controls"}]}
        (self.art / "screenshots").mkdir()
        (self.art / "screenshots" / "01 mix.png").write_bytes(PNG)
        (self.art / "cover.png").write_bytes(PNG)
        self.write_card()
        self.record = {"repository": "audio-lab/tape", "commit": commit(self.author),
                       "manifest": "effects/Tape Echo/rudiment.json"}
        self.path = "submissions/audio.lab/ferment-rudiment-echo/0.2.1-rc.1+demo.json"

    def write_card(self):
        (self.art / "listing.json").write_text(json.dumps(self.card))

    def test_author_can_use_the_summary_as_a_pull_request_file(self):
        result = store.prepare(self.record, self.author)
        link = result.split("](", 1)[1].split(")", 1)[0]
        self.assertEqual(urlsplit(link).path, "/hyprzero-ai/hyprzero-rudiments/new/main")
        query = parse_qs(urlsplit(link).query)
        self.assertEqual(query["filename"], [self.path])
        self.assertEqual(json.loads(query["value"][0]), self.record)
        store.check(self.path, query["value"][0].encode(), self.author)
        with self.assertRaisesRegex(ValueError, "Expected submission at"):
            store.check(self.path.replace("audio.lab", "other.lab"), query["value"][0].encode(), self.author)

    def test_images_are_read_from_the_pinned_commit(self):
        (self.art / "cover.png").unlink()
        new_revision = commit(self.author)
        self.assertEqual(store.Source(self.record, self.author).submission_path(), self.path)
        with self.assertRaisesRegex(ValueError, "cover.png"):
            store.prepare(dict(self.record, commit=new_revision), self.author)

    def test_minimal_card_and_root_template(self):
        (self.author / "rudiment.template.json").write_text(json.dumps(self.manifest))
        (self.author / "store").mkdir()
        (self.author / "store" / "listing.json").write_text('{"summary":"Delay"}')
        record = dict(self.record, commit=commit(self.author), manifest="rudiment.template.json")
        self.assertEqual(store.Source(record, self.author).submission_path(), self.path)

    def test_rejects_unpinned_or_unsafe_sources(self):
        for change in ({"commit": "main"}, {"repository": "file:///tmp/local"},
                       {"manifest": "../rudiment.json"}, {"manifest": "/rudiment.json"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                store.prepare(dict(self.record, **change), self.author)

    def test_rejects_broken_image_references(self):
        for image, expected in (({"path": "../cover.png", "alt": "Cover"}, "relative"),
                                ({"path": "cover.png", "alt": ""}, "alt text"),
                                ({"path": "listing.json", "alt": "Cover"}, "PNG, JPEG or WebP")):
            self.card["cover"] = image
            self.write_card()
            record = dict(self.record, commit=commit(self.author))
            with self.subTest(image=image), self.assertRaisesRegex(ValueError, expected):
                store.prepare(record, self.author)

    def test_pr_reads_public_blobs_at_the_pin_and_keeps_existing_versions(self):
        registry = self.root / "registry"
        registry.mkdir()
        init_repo(registry)
        (registry / "README.md").write_text("Store\n")
        base = commit(registry)
        entry = registry / self.path
        entry.parent.mkdir(parents=True)
        entry.write_text(json.dumps(self.record))
        first_submission = commit(registry)
        git = store.git
        prefix = f"https://raw.githubusercontent.com/audio-lab/tape/{self.record['commit']}/"
        reads = []

        def public_blob(url, timeout):
            self.assertTrue(url.startswith(prefix))
            path = unquote(url[len(prefix):])
            reads.append(path)
            return io.BytesIO(git("cat-file", "blob", f"{self.record['commit']}:{path}", cwd=self.author))

        with patch.object(store, "git", side_effect=lambda *args: git(*args, cwd=registry)), \
                patch.object(store, "urlopen", side_effect=public_blob):
            store.check_pr(base)
        self.assertEqual(reads, ["effects/Tape Echo/rudiment.json", "effects/Tape Echo/store/listing.json",
                                 "effects/Tape Echo/store/cover.png", "effects/Tape Echo/store/screenshots/01 mix.png"])
        entry.write_text(json.dumps(dict(self.record, commit="a" * 40)))
        replacement = commit(registry)
        with patch.object(store, "git", side_effect=lambda *args: git(*args, cwd=registry)), \
                self.assertRaisesRegex(ValueError, "immutable"):
            store.check_pr(first_submission)
        entry.unlink()
        commit(registry)
        with patch.object(store, "git", side_effect=lambda *args: git(*args, cwd=registry)), \
                self.assertRaisesRegex(ValueError, "immutable"):
            store.check_pr(replacement)


if __name__ == "__main__":
    unittest.main()
