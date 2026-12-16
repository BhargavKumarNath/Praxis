"""The post-deploy smoke test must pick a usable approver token after a rotation."""

import importlib
from collections.abc import Callable

import pytest


@pytest.fixture
def newest_token(monkeypatch: pytest.MonkeyPatch) -> Callable[[str], str]:
    # the script reads CLOUD_PROJECT at import time; no cloud call is made here
    monkeypatch.setenv("CLOUD_PROJECT", "test-project")
    script = importlib.import_module("scripts.cloud_smoke")
    pick: Callable[[str], str] = script.newest_approver_token
    return pick


@pytest.mark.parametrize(
    "raw",
    [
        "owner=new@2027-02-06",
        "owner=old@2026-11-15,owner=new@2027-02-06",  # rotate appends the new token
        "owner=new@2027-02-06,owner=old@2026-11-15",
        "owner=new",
    ],
)
def test_picks_the_token_that_expires_last(newest_token: Callable[[str], str], raw: str) -> None:
    assert newest_token(raw) == "new"
