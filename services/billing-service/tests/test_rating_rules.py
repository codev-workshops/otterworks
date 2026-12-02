from dataclasses import replace
from datetime import UTC, date, datetime
from decimal import Decimal
from uuid import UUID

import pytest

from app.domain import (
    PlanRow,
    RatingPeriodRow,
    RatingResultRow,
    SubscriptionRow,
    UsageEventRow,
    UsageSummaryRow,
    finalize_rating,
    usage_rating,
    usage_summary,
)

TENANT = UUID(int=1)
OTHER_TENANT = UUID(int=2)
START = date(2026, 2, 1)
END = date(2026, 2, 28)
PLAN = PlanRow(UUID(int=10), "STARTER", "starter", Decimal("49"), 100, Decimal("0.055"), True)
SUBSCRIPTION = SubscriptionRow(UUID(int=20), TENANT, PLAN.plan_id, START, None, "active", None)


class FakeRepository:
    def __init__(self) -> None:
        self.events: list[UsageEventRow] = []
        self.subscriptions = [SUBSCRIPTION]
        self.plans = {PLAN.plan_id: PLAN}
        self.prior: list[tuple[UUID, date, int]] = []
        self.periods: dict[tuple[UUID, date], RatingPeriodRow] = {}
        self.results: dict[UUID, RatingResultRow] = {}

    def list_subscriptions(self, tenant_id: UUID) -> list[SubscriptionRow]:
        return [row for row in self.subscriptions if row.tenant_id == tenant_id]

    def find_plan(self, plan_id: UUID) -> PlanRow:
        return self.plans[plan_id]

    def sum_usage(self, tenant_id: UUID, period_start: date, period_end: date) -> int:
        return sum(
            row.units
            for row in self.events
            if row.tenant_id == tenant_id and period_start <= row.occurred_at.date() <= period_end
        )

    def sum_prior_rollover(self, tenant_id: UUID, since: date, before: date) -> int:
        return sum(
            units
            for tenant, day, units in self.prior
            if tenant == tenant_id and since <= day < before
        )

    def upsert_rating_period(self, period: RatingPeriodRow) -> RatingPeriodRow:
        self.periods[period.tenant_id, period.period_start] = period
        return period

    def upsert_rating_result(self, result: RatingResultRow) -> RatingResultRow:
        previous = self.results.get(result.id)
        if previous is not None:
            result = replace(
                previous,
                used_units=result.used_units,
                rollover_units=result.rollover_units,
                billable_units=result.billable_units,
                overage_amount=result.overage_amount,
            )
        self.results[result.id] = result
        return result

    def add_event(self, day: date, units: int, kind: str = "api", tenant_id: UUID = TENANT) -> None:
        timestamp = datetime(day.year, day.month, day.day, 23, 59, 59, tzinfo=UTC)
        self.events.append(
            UsageEventRow(UUID(int=len(self.events) + 30), tenant_id, timestamp, units, kind)
        )


@pytest.mark.rule("RATING-001")
def test_rate_usage_against_quota() -> None:
    repository = FakeRepository()
    other_plan = replace(PLAN, plan_id=UUID(int=11), included_units=10)
    repository.plans[other_plan.plan_id] = other_plan
    older = replace(
        SUBSCRIPTION,
        subscription_id=UUID(int=21),
        plan_id=other_plan.plan_id,
        starts_on=date(2026, 1, 1),
        ends_on=START,
    )
    latest = replace(SUBSCRIPTION, starts_on=END)
    future = replace(older, starts_on=date(2026, 3, 1), ends_on=None)
    repository.subscriptions = [latest, older, future]
    repository.add_event(START, 25)
    repository.add_event(END, 50)
    repository.add_event(date(2026, 1, 31), 100)
    repository.add_event(date(2026, 3, 1), 100)
    repository.add_event(END, 100, tenant_id=OTHER_TENANT)

    rating = usage_rating(repository, TENANT, START, END)

    assert rating.subscription_id == latest.subscription_id
    assert (rating.used_units, rating.quota_units, rating.billable_units) == (75, 100, 0)


@pytest.mark.rule("RATING-002")
def test_cap_prior_rollover() -> None:
    repository = FakeRepository()
    month_end = date(2026, 3, 31)
    repository.add_event(month_end, 260)
    repository.prior = [
        (TENANT, date(2025, 12, 30), 100),
        (TENANT, date(2025, 12, 31), 60),
        (TENANT, date(2026, 2, 1), 100),
        (TENANT, month_end, 100),
        (OTHER_TENANT, date(2026, 2, 1), 100),
    ]
    below_cap = usage_rating(repository, TENANT, month_end, month_end)
    assert (below_cap.rollover_units, below_cap.billable_units) == (160, 0)

    repository.prior.append((TENANT, date(2026, 3, 1), 100))
    capped = usage_rating(repository, TENANT, month_end, month_end)
    assert (capped.rollover_units, capped.billable_units, capped.overage_amount) == (
        200,
        0,
        Decimal("0.00"),
    )


@pytest.mark.rule("RATING-003")
@pytest.mark.parametrize(
    ("units", "first", "second", "amount"),
    [(201, 101, 0, "5.56"), (202, 101, 1, "5.64"), (260, 101, 59, "10.42")],
)
def test_price_overage_tiers(units: int, first: int, second: int, amount: str) -> None:
    repository = FakeRepository()
    repository.add_event(START, units)
    rating = usage_rating(repository, TENANT, START, END)
    assert (rating.first_tier_units, rating.second_tier_units, rating.overage_amount) == (
        first,
        second,
        Decimal(amount),
    )


@pytest.mark.rule("RATING-004")
def test_prorate_suspended_subscription() -> None:
    repository = FakeRepository()
    repository.subscriptions = [
        replace(SUBSCRIPTION, status="suspended", suspended_on=date(2026, 2, 15))
    ]
    repository.add_event(START, 201)

    rating = usage_rating(repository, TENANT, START, END)

    assert (rating.billable_units, rating.overage_amount) == (51, Decimal("2.78"))
    assert (rating.first_tier_units, rating.second_tier_units) == (101, 0)


@pytest.mark.rule("RATING-005")
def test_summarize_usage_by_kind() -> None:
    repository = FakeRepository()
    repository.add_event(START, 30, "storage")
    repository.add_event(START, 8)
    repository.add_event(END, 12)
    assert usage_summary(repository.events) == [
        UsageSummaryRow("api", 2, 20),
        UsageSummaryRow("storage", 1, 30),
    ]
    assert usage_summary([]) == []


@pytest.mark.rule("RATING-006")
def test_persist_final_rating() -> None:
    repository = FakeRepository()
    repository.add_event(START, 50)
    repository.prior = [(TENANT, date(2026, 1, 1), 100)]

    period, result = finalize_rating(repository, TENANT, START, END)

    assert period == RatingPeriodRow(
        UUID("27cdd7d2-32b3-afc0-922c-e9858e767b6d"), TENANT, START, END
    )
    assert result == RatingResultRow(
        UUID("175fe5b7-8f91-1c3a-8586-1ef5c455fc9a"),
        period.id,
        SUBSCRIPTION.subscription_id,
        50,
        100,
        50,
        0,
        Decimal("0.00"),
        datetime(2026, 2, 28, tzinfo=UTC),
    )

    new_end = date(2026, 3, 1)
    repository.add_event(new_end, 160)
    updated_period, updated_result = finalize_rating(repository, TENANT, START, new_end)
    assert repository.periods == {(TENANT, START): replace(period, period_end=new_end)}
    assert updated_period == repository.periods[TENANT, START]
    assert updated_result == replace(
        result, used_units=210, rollover_units=0, billable_units=10, overage_amount=Decimal("0.55")
    )
    assert repository.results == {result.id: updated_result}
