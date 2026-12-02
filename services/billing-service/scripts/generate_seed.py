from __future__ import annotations

import re
from hashlib import md5
from pathlib import Path
from uuid import UUID

ROOT = Path(__file__).resolve().parents[3]
LEGACY = ROOT / "services" / "legacy-billing" / "db" / "seed.sql"
OUTPUT = ROOT / "services" / "billing-service" / "db" / "seed.sql"
TABLES = (
    "tenants",
    "plans",
    "subscriptions",
    "usage_events",
    "rating_periods",
    "rating_results",
)


def _rating_id(value: str) -> str:
    return str(UUID(md5(value.encode(), usedforsecurity=False).hexdigest()))


def generate() -> str:
    source = LEGACY.read_text()
    statements = []
    period_ids = {}
    for table in TABLES:
        match = re.search(
            rf"INSERT INTO billing\.{table}\s+.*?;\n",
            source,
            flags=re.DOTALL,
        )
        if match is None:
            raise RuntimeError(f"missing legacy seed section: {table}")
        statement = match.group(0).replace(f"billing.{table}", f"billing_svc.{table}")
        if table == "rating_periods":
            for legacy_id, tenant_id, period_start in re.findall(
                r"\('([\da-f-]+)', '([\da-f-]+)', '(\d{4}-\d{2}-\d{2})'", statement
            ):
                period_ids[legacy_id] = _rating_id(tenant_id + period_start)
                statement = statement.replace(legacy_id, period_ids[legacy_id])
        elif table == "rating_results":
            for legacy_id, legacy_period_id in re.findall(
                r"\('([\da-f-]+)', '([\da-f-]+)'", statement
            ):
                period_id = period_ids[legacy_period_id]
                statement = statement.replace(legacy_id, _rating_id(period_id))
                statement = statement.replace(legacy_period_id, period_id)
        statements.append(statement)
    return "\n".join(statements)


if __name__ == "__main__":
    OUTPUT.write_text(generate())
