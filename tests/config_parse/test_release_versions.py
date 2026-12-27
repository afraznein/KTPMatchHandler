"""A version cut on a release branch is never reused for a build from main.

Such a version is marked "(release branch)" in the changelog heading. Main holds other
changes too, so the same number on both would name two different builds.
"""
from __future__ import annotations

import re

from .conftest import REPO_ROOT

SOURCE = (REPO_ROOT / "KTPMatchHandler.sma").read_text(encoding="utf-8")
CHANGELOG = (REPO_ROOT / "CHANGELOG.md").read_text(encoding="utf-8")


def _taken(changelog: str) -> set[str]:
    return set(re.findall(r"^## \[([\d.]+)\][^\n]*\(release branch\)", changelog, re.M))


def test_main_does_not_reuse_a_release_branch_version() -> None:
    version = re.search(r'^#define PLUGIN_VERSION "([\d.]+)"', SOURCE, re.M)
    assert version, "PLUGIN_VERSION not found"
    taken = _taken(CHANGELOG)
    assert taken, "no release-branch version found: this test would check nothing"
    assert version.group(1) not in taken
