from __future__ import annotations

import hashlib
from calendar import monthrange
from dataclasses import dataclass
from datetime import UTC, date, datetime, time, timedelta
from decimal import ROUND_HALF_UP, Decimal
from typing import Protocol
from uuid import UUID, uuid5

PLAN_CHANGE_NAMESPACE = UUID("d8e9df63-6e46-4d6a-b9c2-2ef6e99cb5ee")


@dataclass(frozen=True)
class PlanRow:
    plan_id: UUID
    code: str
    tier: str
    monthly_fee: Decimal
    included_units: int
    overage_rate: Decimal
    active: bool


@dataclass(frozen=True)
class SubscriptionRow:
    subscription_id: UUID
    tenant_id: UUID
    plan_id: UUID
    starts_on: date
    ends_on: date | None
    status: str
    suspended_on: date | None


@dataclass(frozen=True)
class EntitlementRow:
    tenant_id: UUID
    plan_code: str
    tier: str
    monthly_fee: Decimal
    included_units: int
    subscription_status: str
    ends_on: date | None
    starts_on: date


@dataclass(frozen=True)
class UsageEventRow:
    id: UUID
    tenant_id: UUID
    occurred_at: datetime
    units: int
    kind: str


@dataclass(frozen=True)
class UsageSummaryRow:
    kind: str
    event_count: int
    units: int


@dataclass(frozen=True)
class UsageRating:
    subscription_id: UUID | None
    used_units: int
    quota_units: int | None
    rollover_units: int
    billable_units: int
    first_tier_units: int
    second_tier_units: int
    overage_amount: Decimal | None


@dataclass(frozen=True)
class RatingPeriodRow:
    id: UUID
    tenant_id: UUID
    period_start: date
    period_end: date


@dataclass(frozen=True)
class RatingResultRow:
    id: UUID
    period_id: UUID
    subscription_id: UUID
    used_units: int
    quota_units: int
    rollover_units: int
    billable_units: int
    overage_amount: Decimal
    created_at: datetime


class MissingRatingSubscriptionError(ValueError):
    pass


class RatingRepository(Protocol):
    def list_subscriptions(self, tenant_id: UUID) -> list[SubscriptionRow]: ...

    def find_plan(self, plan_id: UUID) -> PlanRow: ...

    def sum_usage(self, tenant_id: UUID, period_start: date, period_end: date) -> int: ...

    def sum_prior_rollover(self, tenant_id: UUID, since: date, before: date) -> int: ...

    def upsert_rating_period(self, period: RatingPeriodRow) -> RatingPeriodRow: ...

    def upsert_rating_result(self, result: RatingResultRow) -> RatingResultRow: ...


class PlansRepository(Protocol):
    def list_plans(self) -> list[PlanRow]: ...

    def find_entitlements(self, tenant_id: UUID) -> list[EntitlementRow]: ...

    def list_subscriptions(self, tenant_id: UUID) -> list[SubscriptionRow]: ...

    def update_subscription(self, subscription_id: UUID, ends_on: date, status: str) -> None: ...

    def insert_subscription(
        self,
        subscription_id: UUID,
        tenant_id: UUID,
        plan_id: UUID,
        starts_on: date,
        status: str,
    ) -> None: ...


def catalog(plans: list[PlanRow]) -> list[PlanRow]:
    return sorted(
        (plan for plan in plans if plan.active),
        key=lambda plan: (plan.monthly_fee, plan.code),
    )


def entitlement(rows: list[EntitlementRow], tenant_id: UUID, on: date) -> EntitlementRow | None:
    eligible = [
        row
        for row in rows
        if row.tenant_id == tenant_id
        and row.starts_on <= on
        and (row.ends_on is None or row.ends_on >= on)
    ]
    return max(eligible, key=lambda row: row.starts_on, default=None)


def change_plan(
    repository: PlansRepository,
    tenant_id: UUID,
    plan_id: UUID,
    effective_on: date,
) -> tuple[list[SubscriptionRow], SubscriptionRow]:
    subscriptions = repository.list_subscriptions(tenant_id)
    for subscription in subscriptions:
        if subscription.ends_on is None and subscription.starts_on < effective_on:
            next_status = (
                subscription.status if subscription.status == "cancelled" else "active"
            )
            repository.update_subscription(
                subscription.subscription_id,
                effective_on - timedelta(days=1),
                next_status,
            )
    created_id = uuid5(PLAN_CHANGE_NAMESPACE, f"{tenant_id}{plan_id}{effective_on.isoformat()}")
    repository.insert_subscription(
        created_id,
        tenant_id,
        plan_id,
        effective_on,
        "active",
    )
    subscriptions = sorted(
        repository.list_subscriptions(tenant_id), key=lambda item: item.starts_on
    )
    created = next(item for item in subscriptions if item.subscription_id == created_id)
    return subscriptions, created


def _three_months_before(day: date) -> date:
    year, month = divmod(day.year * 12 + day.month - 4, 12)
    return date(year, month + 1, min(day.day, monthrange(year, month + 1)[1]))


def usage_rating(
    repository: RatingRepository, tenant_id: UUID, period_start: date, period_end: date
) -> UsageRating:
    subscription = max(
        (
            row
            for row in repository.list_subscriptions(tenant_id)
            if row.tenant_id == tenant_id
            and row.starts_on <= period_end
            and (row.ends_on is None or row.ends_on >= period_start)
        ),
        key=lambda row: row.starts_on,
        default=None,
    )
    used = repository.sum_usage(tenant_id, period_start, period_end)
    prior = repository.sum_prior_rollover(
        tenant_id, _three_months_before(period_start), period_start
    )
    if subscription is None:
        return UsageRating(None, used, None, prior, 0, 0, 0, None)

    plan = repository.find_plan(subscription.plan_id)
    quota = plan.included_units
    rollover = min(prior, 2 * quota)
    billable = max(used - rollover - quota, 0)
    first = min(billable, 101)
    second = max(billable - 101, 0)
    cents = Decimal("0.01")
    amount = ((first + second * Decimal("1.5")) * plan.overage_rate).quantize(
        cents, rounding=ROUND_HALF_UP
    )
    suspended_on = subscription.suspended_on
    if (
        subscription.status == "suspended"
        and suspended_on is not None
        and period_start <= suspended_on <= period_end
    ):
        days = (period_end - suspended_on).days + 1
        total_days = (period_end - period_start).days + 1
        billable = int((Decimal(billable * days) / total_days).quantize(
            Decimal("1"), rounding=ROUND_HALF_UP
        ))
        amount = (amount * days / total_days).quantize(cents, rounding=ROUND_HALF_UP)
    return UsageRating(
        subscription.subscription_id, used, quota, rollover, billable, first, second, amount
    )


def usage_summary(events: list[UsageEventRow]) -> list[UsageSummaryRow]:
    totals: dict[str, tuple[int, int]] = {}
    for event in events:
        count, units = totals.get(event.kind, (0, 0))
        totals[event.kind] = count + 1, units + event.units
    return [UsageSummaryRow(kind, count, units) for kind, (count, units) in sorted(totals.items())]


def finalize_rating(
    repository: RatingRepository, tenant_id: UUID, period_start: date, period_end: date
) -> tuple[RatingPeriodRow, RatingResultRow]:
    period_id = UUID(
        hashlib.md5(f"{tenant_id}{period_start}".encode(), usedforsecurity=False).hexdigest()
    )
    period = repository.upsert_rating_period(
        RatingPeriodRow(period_id, tenant_id, period_start, period_end)
    )
    rating = usage_rating(repository, tenant_id, period_start, period_end)
    if (
        rating.subscription_id is None
        or rating.quota_units is None
        or rating.overage_amount is None
    ):
        raise MissingRatingSubscriptionError("no subscription overlaps the rating period")
    result = repository.upsert_rating_result(
        RatingResultRow(
            id=UUID(hashlib.md5(str(period_id).encode(), usedforsecurity=False).hexdigest()),
            period_id=period_id,
            subscription_id=rating.subscription_id,
            used_units=rating.used_units,
            quota_units=rating.quota_units,
            rollover_units=max(rating.quota_units - rating.used_units, 0),
            billable_units=rating.billable_units,
            overage_amount=rating.overage_amount,
            created_at=datetime.combine(period_end, time.min, UTC),
        )
    )
    return period, result
