import pytest


@pytest.mark.rule("RATING-001")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-001"
)
def test_rate_usage_against_quota() -> None:
    pass


@pytest.mark.rule("RATING-002")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-002"
)
def test_cap_prior_rollover() -> None:
    pass


@pytest.mark.rule("RATING-003")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-006"
)
def test_price_overage_tiers() -> None:
    pass


@pytest.mark.rule("RATING-004")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-003"
)
def test_prorate_suspended_subscription() -> None:
    pass


@pytest.mark.rule("RATING-005")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-007"
)
def test_summarize_usage_by_kind() -> None:
    pass


@pytest.mark.rule("RATING-006")
@pytest.mark.skip(
    reason="rating endpoint not extracted yet; rule pinned by legacy transcript RATING-008"
)
def test_persist_final_rating() -> None:
    pass
