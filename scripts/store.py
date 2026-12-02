"""Prepare a Store submission or check it against immutable GitHub source."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath
from urllib.error import URLError
from urllib.parse import quote, urlencode
from urllib.request import urlopen


STORE = "https://github.com/hyprzero-ai/hyprzero-rudiments"
JSON_LIMIT = 8 * 1024 * 1024
PACKAGE_KEY = re.compile(r"[a-z][a-z0-9._-]{0,127}")
NUMBER = r"(?:0|[1-9][0-9]*)"
PRERELEASE = r"(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = re.compile(
    rf"{NUMBER}\.{NUMBER}\.{NUMBER}(?:-{PRERELEASE}(?:\.{PRERELEASE})*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
)


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd, stderr=subprocess.PIPE)


def object_fields(value, required, optional=()):
    if not isinstance(value, dict) or not set(required) <= value.keys():
        raise ValueError("Expected an object with " + ", ".join(required))
    extra = value.keys() - set(required) - set(optional)
    if extra:
        raise ValueError("Unknown field: " + ", ".join(sorted(extra)))


def relative_path(value):
    if (not isinstance(value, str) or "\\" in value
            or any(part in ("", ".", "..") for part in value.split("/"))
            or any(ord(char) < 32 or ord(char) == 127 for char in value)):
        raise ValueError(f"Expected a relative file path, got {value!r}")
    return PurePosixPath(value)


def json_object(data, path):
    if len(data) > JSON_LIMIT:
        raise ValueError(f"{path} exceeds {JSON_LIMIT} bytes")
    try:
        value = json.loads(data)
    except (ValueError, UnicodeError) as error:
        raise ValueError(f"{path}: {error}") from error
    if not isinstance(value, dict):
        raise ValueError(f"{path} must contain a JSON object")
    return value


class Source:
    def __init__(self, submission, local_source=None):
        object_fields(submission, ("repository", "commit", "manifest"))
        self.repo = submission["repository"]
        self.commit = submission["commit"]
        self.manifest = relative_path(submission["manifest"])
        self.local = local_source
        if not isinstance(self.repo, str) or not re.fullmatch(
            r"[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+", self.repo
        ) or self.repo.split("/")[1] in (".", ".."):
            raise ValueError("repository must be a GitHub owner/repository")
        if not isinstance(self.commit, str) or not re.fullmatch(r"[0-9a-f]{40}", self.commit):
            raise ValueError("commit must be the full 40-character Git commit SHA")
        if self.manifest.name not in ("rudiment.template.json", "rudiment.json"):
            raise ValueError("manifest must name rudiment.template.json or rudiment.json")

    def read(self, path, size):
        if self.local is not None:
            try:
                return git("cat-file", "blob", f"{self.commit}:{path}", cwd=self.local)[:size]
            except subprocess.CalledProcessError as error:
                raise ValueError(f"Missing file at commit {self.commit}: {path}") from error
        url = f"https://raw.githubusercontent.com/{self.repo}/{self.commit}/{quote(str(path))}"
        try:
            with urlopen(url, timeout=20) as response:
                return response.read(size)
        except (URLError, OSError) as error:
            raise ValueError(f"Could not read {path} at {self.repo}@{self.commit}: {error}") from error

    def json(self, path):
        return json_object(self.read(path, JSON_LIMIT + 1), path)

    def check_image(self, directory, image):
        object_fields(image, ("path", "alt"))
        path = directory / relative_path(image["path"])
        if not isinstance(image["alt"], str) or not image["alt"].strip():
            raise ValueError(f"Add alt text for {path}")
        header = self.read(path, 12)
        formats = {
            ".png": header.startswith(b"\x89PNG\r\n\x1a\n"),
            ".jpg": header.startswith(b"\xff\xd8\xff"),
            ".jpeg": header.startswith(b"\xff\xd8\xff"),
            ".webp": header[:4] == b"RIFF" and header[8:12] == b"WEBP",
        }
        if not formats.get(path.suffix.lower()):
            raise ValueError(f"Expected a PNG, JPEG or WebP image matching the extension: {path}")

    def submission_path(self):
        manifest = self.json(self.manifest)
        identity = manifest.get("package")
        if not isinstance(identity, dict):
            raise ValueError("Manifest is missing its package identity")
        publisher, name = identity.get("publisher"), identity.get("name")
        for key in (publisher, name):
            if not isinstance(key, str) or not PACKAGE_KEY.fullmatch(key) or ".." in key:
                raise ValueError(f"Invalid manifest package identity: {key!r}")
        prefix = "ferment-rudiment-"
        if not name.startswith(prefix) or name == prefix:
            raise ValueError(f"Expected a package named {prefix}<name>")
        version = manifest.get("version")
        if not isinstance(version, str) or len(version) > 128 or not VERSION.fullmatch(version):
            raise ValueError("The manifest needs an exact SemVer version")
        if not isinstance(manifest.get("name"), str) or not manifest["name"].strip():
            raise ValueError("The manifest needs a display name")

        directory = self.manifest.parent / "store"
        card = self.json(directory / "listing.json")
        object_fields(card, ("summary",), ("cover", "screenshots"))
        if not isinstance(card["summary"], str) or not card["summary"].strip():
            raise ValueError("Add a short description in store/listing.json")
        if card.get("cover") is not None:
            self.check_image(directory, card["cover"])
        screenshots = card.get("screenshots", [])
        if not isinstance(screenshots, list):
            raise ValueError("screenshots must be an array of images")
        for screenshot in screenshots:
            self.check_image(directory, screenshot)
        return f"submissions/{publisher}/{name}/{version}.json"


def prepare(submission, local_source=None):
    path = Source(submission, local_source).submission_path()
    body = json.dumps(submission, ensure_ascii=False, indent=2) + "\n"
    query = urlencode({"filename": path, "value": body})
    return f"[Open Store submission]({STORE}/new/main?{query})\n\n`{path}`\n\n```json\n{body}```"


def check(path, data, local_source=None):
    submission = json_object(data, path)
    expected = Source(submission, local_source).submission_path()
    if path != expected:
        raise ValueError(f"Expected submission at {expected}, got {path}")
    print(f"Checked {path}")


def check_pr(base):
    # A pull_request checkout is GitHub's proposed merge. Its first parent is the base.
    diff = git("diff", "--no-renames", "--name-status", "-z", base, "HEAD", "--", "submissions")
    fields = diff.decode().split("\0")[:-1]
    for status, path in zip(fields[::2], fields[1::2]):
        if status != "A":
            raise ValueError(f"Keep existing versions immutable. Propose a new version for {path}")
        check(path, git("cat-file", "blob", f"HEAD:{path}"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    generate = commands.add_parser("prepare", help="prepare a link and JSON for the author")
    generate.add_argument("repository")
    generate.add_argument("commit")
    generate.add_argument("manifest", nargs="?", default="rudiment.template.json")
    verify = commands.add_parser("check", help="check one relative submission path from the Store root")
    verify.add_argument("file")
    for command in (generate, verify):
        command.add_argument("--local-source", help="read that exact commit from a local Git checkout")
    commands.add_parser("check-pr", help="check new versions in the Store pull request").add_argument("base")
    args = parser.parse_args()
    if args.command == "prepare":
        submission = {"repository": args.repository, "commit": args.commit, "manifest": args.manifest}
        print(prepare(submission, args.local_source))
    elif args.command == "check":
        check(args.file, Path(args.file).read_bytes(), args.local_source)
    else:
        check_pr(args.base)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
