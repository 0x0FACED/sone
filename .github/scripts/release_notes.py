"""Validate a release tag and write its Keep a Changelog entry to stdout."""

import re
import sys
from datetime import date
from pathlib import Path


def release_notes(tag):
    if not re.fullmatch(r"v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", tag):
        raise ValueError(f"Expected a release tag of the form vMAJOR.MINOR.PATCH, got {tag!r}")
    version = tag[1:]
    pubspec = Path("pubspec.yaml").read_text(encoding="utf-8")
    if not re.search(rf"^version: {re.escape(version)}\+[1-9][0-9]*$", pubspec, re.MULTILINE):
        raise ValueError(f"pubspec.yaml must set version: {version}+BUILD (positive integer)")

    changelog = Path("CHANGELOG.md").read_text(encoding="utf-8")
    sections = re.split(r"^## (.+)$", changelog, flags=re.MULTILINE)
    entries = [
        (heading, body)
        for heading, body in zip(sections[1::2], sections[2::2])
        if heading == f"[{version}]" or heading.startswith(f"[{version}] ")
    ]
    if len(entries) != 1:
        raise ValueError(f"CHANGELOG.md must have one '## [{version}] - YYYY-MM-DD' entry")
    heading, body = entries[0]
    dated = re.fullmatch(rf"\[{re.escape(version)}\] - ([0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})", heading)
    if not dated:
        raise ValueError(f"Expected '## [{version}] - YYYY-MM-DD' in CHANGELOG.md")
    date.fromisoformat(dated[1])

    # Release headings and comparison links stay in the changelog, not the notes.
    notes = re.sub(r"(?m)^\[(?:unreleased|[0-9][^\]]*)\]: .*\n?", "", body).strip()
    if not re.search(r"(?m)^- \S", notes):
        raise ValueError(f"CHANGELOG.md entry for {version} has no changes")
    return notes


if __name__ == "__main__":
    try:
        print(release_notes(sys.argv[1]))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
