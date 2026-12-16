"""Metadata filtering for the document list endpoint.

The list endpoint supports ad-hoc metadata filters (title fragment, content
type) and caller-chosen ordering. The repository builds the predicate list for
those filters and reads the ``documents`` table directly.
"""

from __future__ import annotations

from typing import Any

import structlog
from sqlalchemy import column, false, func, select, table
from sqlalchemy.ext.asyncio import AsyncSession

logger = structlog.get_logger()

COLUMNS = (
    "id",
    "title",
    "content",
    "content_type",
    "owner_id",
    "folder_id",
    "is_deleted",
    "is_template",
    "word_count",
    "version",
    "created_at",
    "updated_at",
)

SORTABLE_COLUMNS = frozenset(COLUMNS)
SORT_DIRECTIONS = ("asc", "desc")
_documents = table("documents", *(column(c) for c in COLUMNS))


def resolve_order(sort: str, direction: str):
    if sort not in SORTABLE_COLUMNS:
        raise ValueError("Unsupported sort column")
    normalized_direction = direction.lower()
    if normalized_direction not in SORT_DIRECTIONS:
        raise ValueError("Unsupported sort direction")
    column_ = _documents.c[sort]
    return column_.asc() if normalized_direction == "asc" else column_.desc()


class DocumentQueryRepository:
    """Reads the document table for the list endpoint's metadata filters."""

    def __init__(self, db: AsyncSession):
        self.db = db

    def _where(
        self,
        owner_id: str | None,
        title_contains: str | None,
        content_type: str | None,
        folder_id: str | None = None,
    ) -> list:
        columns = _documents.c
        clauses = [columns.is_deleted == false(), columns.is_template == false()]
        if owner_id:
            clauses.append(columns.owner_id == owner_id)
        if folder_id:
            clauses.append(columns.folder_id == folder_id)
        if title_contains:
            escaped = title_contains.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
            pattern = "%" + escaped + "%"
            clauses.append(
                func.lower(columns.title).like(func.lower(pattern), escape="\\")
            )
        if content_type:
            clauses.append(columns.content_type == content_type)
        return clauses

    async def count_documents(
        self,
        *,
        owner_id: str | None = None,
        title_contains: str | None = None,
        content_type: str | None = None,
        folder_id: str | None = None,
    ) -> int:
        """Count documents matching the metadata filters."""
        result = await self.db.execute(
            select(func.count())
            .select_from(_documents)
            .where(*self._where(owner_id, title_contains, content_type, folder_id))
        )
        return int(result.scalar_one())

    async def search_documents(
        self,
        *,
        owner_id: str | None = None,
        title_contains: str | None = None,
        content_type: str | None = None,
        folder_id: str | None = None,
        sort: str = "updated_at",
        direction: str = "desc",
        limit: int = 20,
        offset: int = 0,
    ) -> list[dict[str, Any]]:
        """Return document rows matching the metadata filters, newest first."""
        order = resolve_order(sort, direction)
        statement = (
            select(*(_documents.c[x] for x in COLUMNS))
            .where(*self._where(owner_id, title_contains, content_type, folder_id))
            .order_by(order)
            .limit(int(limit))
            .offset(int(offset))
        )
        logger.debug("document_filter_query", sort=sort, direction=direction)
        result = await self.db.execute(statement)
        return [dict(row._mapping) for row in result]
