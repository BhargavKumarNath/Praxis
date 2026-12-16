"""The post-deploy smoke test must pick a usable approver token after a rotation."""

import pytest

from scripts.cloud_smoke import newest_approver_token


@pytest.mark.parametrize(
    "raw",
    [
        "owner=old@2026-11-15,owner=new@2027-02-06",  # rotate appends the new token
        "owner=new@2027-02-06,owner=old@2026-11-15",
        "owner=new@2027-02-06",
    ],
)
def test_picks_the_token_that_expires_last(raw: str) -> None:
    assert newest_approver_token(raw) == "new"


def test_token_without_expiry() -> None:
    assert newest_approver_token("owner=new") == "new"
