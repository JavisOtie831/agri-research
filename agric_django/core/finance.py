"""Double-entry totals, the balance sheet, and receipt PDFs.

Each posted transaction is two lines that name the same amount: one debit and
one credit. The trial balance adds those columns. The balance sheet keeps
assets on the debit side and liabilities, equity, and the surplus on the
credit side, so the two sides stay equal when the books are complete.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from io import BytesIO
from pathlib import Path

from django.db import DatabaseError, connection, transaction
from django.utils import timezone

from core.models import Expense, FinanceReceipt, JournalEntry, JournalLine

CENT = Decimal("0.01")
NORMAL_BALANCE = {
    "asset": "debit",
    "expense": "debit",
    "liability": "credit",
    "equity": "credit",
    "income": "credit",
}


class FinanceError(Exception):
    """A figure or account the user can correct on the form."""


@dataclass(frozen=True)
class AccountTotal:
    code: str
    name: str
    account_type: str
    debit: Decimal
    credit: Decimal

    @property
    def balance(self) -> Decimal:
        return normal_balance(self.account_type, self.debit, self.credit)


def parse_amount(raw) -> Decimal:
    text = str(raw or "").strip().replace(",", "")
    if not text:
        raise FinanceError("Enter an amount.")
    try:
        amount = Decimal(text)
    except InvalidOperation as exc:
        raise FinanceError("The amount must be a number.") from exc
    if amount != amount.quantize(CENT):
        raise FinanceError("Use at most two decimal places.")
    if amount <= 0:
        raise FinanceError("The amount must be greater than zero.")
    return amount.quantize(CENT)


def clean_currency(raw) -> str:
    code = str(raw or "USD").strip().upper()
    if len(code) != 3 or not code.isalpha():
        raise FinanceError("The currency must be three letters, such as USD.")
    return code


def parse_when(raw) -> datetime:
    text = str(raw or "").strip()
    if not text:
        return timezone.now()
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError as exc:
        raise FinanceError("Enter the date and time as they appear on the form.") from exc
    if timezone.is_naive(parsed):
        parsed = timezone.make_aware(parsed, timezone.get_current_timezone())
    return parsed


def normal_balance(account_type: str, debit, credit) -> Decimal:
    """Positive means the account sits on its usual side."""
    debit = Decimal(debit)
    credit = Decimal(credit)
    if NORMAL_BALANCE[account_type] == "debit":
        return (debit - credit).quantize(CENT)
    return (credit - debit).quantize(CENT)


def present_columns(normal: str, balance: Decimal) -> tuple[Decimal, Decimal]:
    """Put a normal balance in its own column and an abnormal one on the other."""
    balance = Decimal(balance).quantize(CENT)
    if balance >= 0:
        if normal == "debit":
            return balance, Decimal("0.00")
        return Decimal("0.00"), balance
    amount = -balance
    if normal == "debit":
        return Decimal("0.00"), amount
    return amount, Decimal("0.00")


def trial_balance(accounts: list[AccountTotal]) -> dict:
    debit_total = sum((account.debit for account in accounts), Decimal("0.00"))
    credit_total = sum((account.credit for account in accounts), Decimal("0.00"))
    return {
        "rows": accounts,
        "debit_total": debit_total.quantize(CENT),
        "credit_total": credit_total.quantize(CENT),
        "balanced": debit_total.quantize(CENT) == credit_total.quantize(CENT),
    }


def balance_sheet(accounts: list[AccountTotal]) -> dict:
    """Fold income and expenses into the surplus so the sheet can balance."""
    grouped = {"asset": [], "liability": [], "equity": []}
    income_net = Decimal("0.00")
    expense_net = Decimal("0.00")
    for account in accounts:
        if account.account_type == "income":
            income_net += account.balance
        elif account.account_type == "expense":
            expense_net += account.balance
        elif account.balance != 0:
            grouped[account.account_type].append(account)
    surplus = (income_net - expense_net).quantize(CENT)

    def lines_for(items, normal):
        prepared = []
        for item in items:
            debit, credit = present_columns(normal, item.balance)
            prepared.append(
                {"account": item, "debit": debit, "credit": credit, "balance": item.balance}
            )
        return prepared

    assets = lines_for(grouped["asset"], "debit")
    liabilities = lines_for(grouped["liability"], "credit")
    equity = lines_for(grouped["equity"], "credit")
    surplus_debit, surplus_credit = present_columns("credit", surplus)
    debit_total = (
        sum((line["debit"] for line in assets), Decimal("0.00"))
        + sum((line["debit"] for line in liabilities), Decimal("0.00"))
        + sum((line["debit"] for line in equity), Decimal("0.00"))
        + surplus_debit
    )
    credit_total = (
        sum((line["credit"] for line in assets), Decimal("0.00"))
        + sum((line["credit"] for line in liabilities), Decimal("0.00"))
        + sum((line["credit"] for line in equity), Decimal("0.00"))
        + surplus_credit
    )
    net_assets = sum((line["balance"] for line in assets), Decimal("0.00")).quantize(CENT)
    net_claims = (
        sum((line["balance"] for line in liabilities), Decimal("0.00"))
        + sum((line["balance"] for line in equity), Decimal("0.00"))
        + surplus
    ).quantize(CENT)
    return {
        "assets": assets,
        "liabilities": liabilities,
        "equity": equity,
        "income": income_net.quantize(CENT),
        "expenses": expense_net.quantize(CENT),
        "surplus": surplus,
        "surplus_debit": surplus_debit,
        "surplus_credit": surplus_credit,
        "debit_total": debit_total.quantize(CENT),
        "credit_total": credit_total.quantize(CENT),
        "balanced": debit_total.quantize(CENT) == credit_total.quantize(CENT),
        "net_assets": net_assets,
        "net_claims": net_claims,
        "equation_ok": net_assets == net_claims,
    }


def budget_figures(allocated, spent, pending) -> dict:
    allocated = Decimal(allocated).quantize(CENT)
    spent = Decimal(spent).quantize(CENT)
    pending = Decimal(pending).quantize(CENT)
    return {
        "allocated": allocated,
        "spent": spent,
        "pending": pending,
        "available": (allocated - spent - pending).quantize(CENT),
    }


def format_money(amount, currency: str = "USD") -> str:
    quantized = Decimal(amount).quantize(CENT)
    sign = "-" if quantized < 0 else ""
    return f"{sign}{currency} {abs(quantized):,.2f}"


def render_receipt_pdf(receipt: dict) -> bytes:
    """A one-page receipt: number, date and time, person, and amount."""
    from reportlab.lib.pagesizes import A4
    from reportlab.pdfgen import canvas

    buffer = BytesIO()
    pdf = canvas.Canvas(buffer, pagesize=A4, pageCompression=0)
    width, height = A4
    pdf.setFillColorRGB(0.055, 0.141, 0.098)
    pdf.rect(0, height - 92, width, 92, fill=1, stroke=0)
    pdf.setFillColorRGB(0.953, 0.933, 0.894)
    pdf.setFont("Times-Bold", 22)
    pdf.drawString(48, height - 48, "ARPMS")
    pdf.setFont("Times-Roman", 11)
    pdf.drawString(48, height - 68, "Agricultural research  ·  Official receipt")

    pdf.setFillColorRGB(0.09, 0.13, 0.11)
    pdf.setFont("Times-Bold", 16)
    pdf.drawString(48, height - 130, receipt["number"])
    pdf.setFont("Times-Roman", 11)
    pdf.drawString(48, height - 148, f"Issued {receipt['issued_at']}")

    pdf.setFillColorRGB(0.953, 0.933, 0.894)
    pdf.roundRect(48, height - 240, width - 96, 72, 8, fill=1, stroke=0)
    pdf.setFillColorRGB(0.09, 0.13, 0.11)
    pdf.setFont("Times-Roman", 11)
    pdf.drawString(64, height - 196, "Person")
    pdf.drawString(280, height - 196, "Amount")
    pdf.setFont("Times-Bold", 14)
    pdf.drawString(64, height - 218, str(receipt["person"])[:42])
    pdf.setFont("Times-Bold", 16)
    pdf.drawString(280, height - 218, receipt["amount"])

    rows = [
        ("Date and time", receipt["issued_at"]),
        ("Description", receipt["description"]),
        ("Project", receipt.get("project") or "—"),
        ("Debit", receipt["debit_account"]),
        ("Credit", receipt["credit_account"]),
        ("Journal entry", receipt["entry_no"]),
        ("Issued by", receipt.get("issued_by") or "—"),
    ]
    top = height - 280
    for label, value in rows:
        pdf.setFont("Times-Bold", 11)
        pdf.drawString(48, top, label)
        pdf.setFont("Times-Roman", 11)
        pdf.drawString(180, top, str(value)[:80])
        top -= 22

    pdf.setStrokeColorRGB(0.65, 0.52, 0.34)
    pdf.line(48, 120, 260, 120)
    pdf.setFont("Times-Roman", 10)
    pdf.setFillColorRGB(0.36, 0.4, 0.37)
    pdf.drawString(48, 104, "Signature")
    pdf.drawString(48, 72, "This receipt records one balanced debit and credit.")
    pdf.showPage()
    pdf.save()
    return buffer.getvalue()


_ledger_ready = False


def ensure_ledger() -> None:
    """Create the ledger tables when they are not in the database yet."""
    global _ledger_ready
    if _ledger_ready:
        return
    path = Path(__file__).resolve().parent.parent / "sql" / "007_finance_ledger.sql"
    text = "\n".join(
        line for line in path.read_text(encoding="utf-8").splitlines() if not line.strip().startswith("--")
    )
    statements = [part.strip() for part in text.split(";") if part.strip()]
    with connection.cursor() as cursor:
        for statement in statements:
            cursor.execute(statement)
    _ledger_ready = True


def _next_number(kind: str, prefix: str) -> str:
    year = timezone.localdate().year
    key = f"{kind}-{year}"
    with connection.cursor() as cursor:
        cursor.execute(
            """
            INSERT INTO research.finance_counters AS counter (counter_key, last_value)
            VALUES (%s, 1)
            ON CONFLICT (counter_key) DO UPDATE
                SET last_value = counter.last_value + 1
            RETURNING last_value
            """,
            [key],
        )
        number = cursor.fetchone()[0]
    return f"{prefix}-{year}-{number:04d}"


def post_transaction(
    *,
    actor,
    kind: str,
    debit,
    credit,
    amount: Decimal,
    currency: str,
    description: str,
    person: str,
    when: datetime,
    project,
    budget,
) -> FinanceReceipt:
    """Post one debit and one credit, then issue the receipt for that amount."""
    if actor is None:
        raise FinanceError("This login is not linked to a research account.")
    if debit.account_id == credit.account_id:
        raise FinanceError("Choose two different accounts. One is debited and the other is credited.")
    if not debit.is_active or not credit.is_active:
        raise FinanceError("Choose accounts that are still in use.")
    description = description.strip()
    person = person.strip()
    if not description:
        raise FinanceError("Describe the transaction.")
    if len(description) > 300:
        raise FinanceError("The description must be 300 characters or fewer.")
    if not person:
        raise FinanceError("Enter the person this receipt is for.")
    if len(person) > 200:
        raise FinanceError("The person name must be 200 characters or fewer.")
    if kind == "payment" and budget is None:
        raise FinanceError("Choose the budget line this payment comes from.")
    if budget is not None and project is not None and budget.project_id != project.project_id:
        raise FinanceError("That budget line belongs to a different project.")
    if budget is not None:
        project = budget.project
        if currency != budget.currency:
            raise FinanceError(f"This budget line is in {budget.currency}. Use that currency.")

    def operation():
        entry_no = _next_number("journal", "JRN")
        receipt_no = _next_number("receipt", "RCP")
        expense = None
        if kind == "payment":
            expense = Expense.objects.create(
                budget=budget,
                description=description,
                vendor=person,
                receipt_no=receipt_no,
                amount=amount,
                expense_date=timezone.localtime(when).date(),
                status=Expense.Status.PAID,
                approved_by=actor,
                approved_at=when,
            )
        entry = JournalEntry.objects.create(
            entry_no=entry_no,
            entry_at=when,
            description=description,
            currency=currency,
            project=project,
            budget=budget,
            expense=expense,
            created_by=actor,
        )
        JournalLine.objects.create(entry=entry, account=debit, debit=amount, credit=Decimal("0.00"))
        JournalLine.objects.create(entry=entry, account=credit, debit=Decimal("0.00"), credit=amount)
        return FinanceReceipt.objects.create(
            receipt_no=receipt_no,
            issued_at=when,
            person_name=person,
            amount=amount,
            currency=currency,
            description=description,
            debit_account=f"{debit.code} {debit.name}",
            credit_account=f"{credit.code} {credit.name}",
            project=project,
            entry=entry,
            issued_by=actor,
        )

    try:
        with transaction.atomic():
            return operation()
    except DatabaseError as exc:
        if "exceeds remaining budget" in str(exc):
            raise FinanceError(
                "That payment is more than the amount still available on this budget line."
            ) from exc
        raise
