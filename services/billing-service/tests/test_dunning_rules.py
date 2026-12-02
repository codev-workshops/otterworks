import pytest


@pytest.mark.rule("DUNNING-001")
@pytest.mark.skip(
    reason="dunning endpoint not extracted yet; rule pinned by legacy transcript DUNNING-001"
)
def test_list_overdue_accounts() -> None:
    pass


@pytest.mark.rule("DUNNING-002")
@pytest.mark.skip(
    reason="dunning endpoint not extracted yet; rule pinned by legacy transcript DUNNING-003"
)
def test_schedule_next_attempt() -> None:
    pass


@pytest.mark.rule("DUNNING-003")
@pytest.mark.skip(
    reason="dunning endpoint not extracted yet; rule pinned by legacy transcript DUNNING-004"
)
def test_suspend_eligible_overdue_tenants() -> None:
    pass


@pytest.mark.rule("DUNNING-004")
@pytest.mark.skip(
    reason="dunning endpoint not extracted yet; rule pinned by legacy transcript DUNNING-005"
)
def test_avoid_duplicate_suspension_notifications() -> None:
    pass
