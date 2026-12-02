import pytest


@pytest.mark.rule("INVOICE-001")
@pytest.mark.skip(
    reason="invoicing endpoint not extracted yet; rule pinned by legacy transcript INVOICE-002"
)
def test_preview_invoice_lines() -> None:
    pass


@pytest.mark.rule("INVOICE-002")
@pytest.mark.skip(
    reason="invoicing endpoint not extracted yet; rule pinned by legacy transcript INVOICE-002"
)
def test_apply_split_tax_or_exemption() -> None:
    pass


@pytest.mark.rule("INVOICE-003")
@pytest.mark.skip(
    reason="invoicing endpoint not extracted yet; rule pinned by legacy transcript INVOICE-005"
)
def test_issue_invoice_with_rounded_totals() -> None:
    pass


@pytest.mark.rule("INVOICE-004")
@pytest.mark.skip(
    reason="invoicing endpoint not extracted yet; rule pinned by legacy transcript INVOICE-004"
)
def test_consume_credits_in_order() -> None:
    pass


@pytest.mark.rule("INVOICE-005")
@pytest.mark.skip(
    reason="invoicing endpoint not extracted yet; rule pinned by legacy transcript INVOICE-006"
)
def test_return_persisted_invoice_lines() -> None:
    pass
