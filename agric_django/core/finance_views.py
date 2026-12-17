"""Budgets, the double-entry books, and printable receipts."""

from decimal import Decimal

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.db import IntegrityError
from django.db.models import Q, Sum
from django.http import Http404, HttpResponse
from django.shortcuts import get_object_or_404, redirect, render
from django.utils import timezone
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.finance import (
    AccountTotal,
    FinanceError,
    balance_sheet,
    budget_figures,
    clean_currency,
    ensure_ledger,
    format_money,
    parse_amount,
    parse_when,
    post_transaction,
    render_receipt_pdf,
    trial_balance,
)
from core.models import Budget, BudgetCategory, Expense, FinanceReceipt, JournalEntry, JournalLine, LedgerAccount
from core.permissions import can_post_ledger, can_view_project, role_names
from core.projects import visible_projects
from core.rates import RateError, convert, cross_rate, currency_choices, latest_rates
from core.views import staff_required


def _books(currency: str):
    catalog = list(LedgerAccount.objects.filter(is_active=True).order_by("code"))
    summed = {
        row["account_id"]: (row["debit"] or Decimal("0"), row["credit"] or Decimal("0"))
        for row in JournalLine.objects.filter(entry__currency=currency)
        .values("account_id")
        .annotate(debit=Sum("debit"), credit=Sum("credit"))
    }
    totals = []
    for account in catalog:
        debit, credit = summed.get(account.account_id, (Decimal("0"), Decimal("0")))
        totals.append(
            AccountTotal(
                account.code,
                account.name,
                account.account_type,
                Decimal(debit),
                Decimal(credit),
            )
        )
    return trial_balance(totals), balance_sheet(totals)


def _line_rows(budgets):
    totals = {}
    if budgets:
        for row in (
            Expense.objects.filter(budget__in=budgets).values("budget_id", "status").annotate(total=Sum("amount"))
        ):
            totals.setdefault(row["budget_id"], {})[row["status"]] = row["total"] or Decimal("0")
    prepared = []
    totals_by_currency = {}
    for budget in budgets:
        by_status = totals.get(budget.budget_id, {})
        spent = by_status.get(Expense.Status.PAID, Decimal("0")) + by_status.get(Expense.Status.APPROVED, Decimal("0"))
        pending = by_status.get(Expense.Status.PENDING, Decimal("0"))
        figures = budget_figures(budget.allocated_amount, spent, pending)
        prepared.append(
            {
                "budget": budget,
                "allocated": format_money(figures["allocated"], budget.currency),
                "spent": format_money(figures["spent"], budget.currency),
                "pending": format_money(figures["pending"], budget.currency),
                "available": format_money(figures["available"], budget.currency),
                "available_amount": figures["available"],
                "currency_code": budget.currency,
            }
        )
        bucket = totals_by_currency.setdefault(
            budget.currency,
            {"allocated": Decimal("0"), "spent": Decimal("0"), "pending": Decimal("0"), "available": Decimal("0")},
        )
        for key in bucket:
            bucket[key] += figures[key]
    return prepared, totals_by_currency


@login_required
@staff_required
def budget_home(request):
    ensure_ledger()
    account = research_account_for(request.user)
    roles = role_names(request.user)
    projects = visible_projects(account, roles)
    budgets = list(
        Budget.objects.select_related("project", "budget_category")
        .filter(project__in=projects)
        .order_by("-fiscal_year", "project__project_code")
    )
    lines, totals_by_currency = _line_rows(budgets)
    sees_books = can_view_project(roles=roles, is_member=False, is_pi=False)
    receipts = FinanceReceipt.objects.select_related("project", "entry").order_by("-issued_at")
    if sees_books:
        receipts = receipts.filter(Q(project__in=projects) | Q(project__isnull=True))
    else:
        receipts = receipts.filter(project__in=projects)
    rate_table, rate_error = _rate_table()
    _attach_shillings(lines, rate_table)
    book_currencies = sorted(set(JournalEntry.objects.values_list("currency", flat=True))) or ["USD"]
    book_cards = []
    for currency in book_currencies:
        trial, sheet = _books(currency)
        book_cards.append(
            {
                "currency": currency,
                "cash": format_money(_cash(sheet), currency),
                "surplus": format_money(sheet["surplus"], currency),
                "balanced": trial["balanced"] and sheet["equation_ok"],
            }
        )
    return render(
        request,
        "core/budget_home.html",
        {
            "lines": lines,
            "receipts": receipts[:12],
            "can_post": can_post_ledger(roles=roles),
            "sees_books": sees_books,
            "book_cards": book_cards,
            "currency_totals": [
                {
                    "currency": currency,
                    "allocated": format_money(figures["allocated"], currency),
                    "spent": format_money(figures["spent"], currency),
                    "available": format_money(figures["available"], currency),
                    "in_shillings": _shillings(figures["available"], currency, rate_table),
                }
                for currency, figures in sorted(totals_by_currency.items())
            ],
            **_converter(request, rate_table, rate_error),
        },
    )


def _rate_table():
    try:
        return latest_rates(), ""
    except RateError as exc:
        return None, str(exc)


def _shillings(amount, currency, table):
    if table is None:
        return ""
    try:
        return format_money(convert(amount, currency, "KES", table), "KES")
    except RateError:
        return ""


def _attach_shillings(lines, table):
    for line in lines:
        line["in_shillings"] = _shillings(line["available_amount"], line["currency_code"], table)


def _converter(request, table, rate_error):
    source = (request.GET.get("from") or "USD").upper()
    target = (request.GET.get("to") or "KES").upper()
    amount_text = request.GET.get("amount") or ""
    context = {
        "rate_table": table,
        "rate_error": rate_error,
        "rate_date": "" if table is None else table["date"],
        "rate_source": "" if table is None else table["source"],
        "currencies": [] if table is None else currency_choices(table),
        "convert_from": source,
        "convert_to": target,
        "convert_amount": amount_text,
        "conversion": None,
    }
    if table is None or amount_text == "":
        return context
    try:
        amount = parse_amount(amount_text)
        source = clean_currency(source)
        target = clean_currency(target)
        result = convert(amount, source, target, table)
        context["conversion"] = {
            "result": format_money(result, target),
            "rate": f"{cross_rate(source, target, table):.6f}".rstrip("0").rstrip("."),
            "source": source,
            "target": target,
            "amount": format_money(amount, source),
        }
    except (FinanceError, RateError) as exc:
        context["rate_error"] = str(exc)
    return context


def _cash(sheet) -> Decimal:
    for line in sheet["assets"]:
        if line["account"].code == "1000":
            return line["balance"]
    return Decimal("0.00")


@login_required
@staff_required
def budget_sheet(request):
    ensure_ledger()
    roles = role_names(request.user)
    if not can_view_project(roles=roles, is_member=False, is_pi=False):
        messages.error(request, "The institution balance sheet is open to finance and directors.")
        return redirect("budgets")
    currencies = list(dict.fromkeys(JournalLine.objects.values_list("entry__currency", flat=True))) or ["USD"]
    currency = request.GET.get("currency") or currencies[0]
    if currency not in currencies:
        currency = currencies[0]
    trial, sheet = _books(currency)
    return render(
        request,
        "core/budget_sheet.html",
        {
            "currency": currency,
            "currencies": currencies,
            "trial": _present_trial(trial, currency),
            "sheet": _present_sheet(sheet, currency),
            "as_of": timezone.now(),
        },
    )


def _present_trial(trial, currency):
    return {
        "rows": [
            {
                "code": row.code,
                "name": row.name,
                "account_type": row.account_type,
                "debit": format_money(row.debit, currency),
                "credit": format_money(row.credit, currency),
            }
            for row in trial["rows"]
        ],
        "debit_total": format_money(trial["debit_total"], currency),
        "credit_total": format_money(trial["credit_total"], currency),
        "balanced": trial["balanced"],
    }


def _present_sheet(sheet, currency):
    def side(lines):
        return [
            {
                "code": line["account"].code,
                "name": line["account"].name,
                "debit": format_money(line["debit"], currency),
                "credit": format_money(line["credit"], currency),
            }
            for line in lines
        ]

    return {
        "assets": side(sheet["assets"]),
        "liabilities": side(sheet["liabilities"]),
        "equity": side(sheet["equity"]),
        "income": format_money(sheet["income"], currency),
        "expenses": format_money(sheet["expenses"], currency),
        "surplus": format_money(sheet["surplus"], currency),
        "surplus_name": "Surplus" if sheet["surplus"] >= 0 else "Deficit",
        "surplus_debit": format_money(sheet["surplus_debit"], currency),
        "surplus_credit": format_money(sheet["surplus_credit"], currency),
        "debit_total": format_money(sheet["debit_total"], currency),
        "credit_total": format_money(sheet["credit_total"], currency),
        "balanced": sheet["balanced"],
        "equation_ok": sheet["equation_ok"],
        "net_assets": format_money(sheet["net_assets"], currency),
        "net_claims": format_money(sheet["net_claims"], currency),
    }


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def budget_line(request):
    ensure_ledger()
    account = research_account_for(request.user)
    roles = role_names(request.user)
    if not can_post_ledger(roles=roles):
        messages.error(request, "Your role cannot allocate a budget.")
        return redirect("budgets")
    projects = visible_projects(account, roles)
    error = ""
    if request.method == "POST":
        try:
            project = projects.filter(pk=request.POST.get("project") or 0).first()
            name = request.POST.get("category", "").strip()
            year = int(request.POST.get("fiscal_year") or 0)
            amount = parse_amount(request.POST.get("amount"))
            currency = clean_currency(request.POST.get("currency"))
            if project is None:
                raise FinanceError("Choose a project.")
            if not name:
                raise FinanceError("Name the budget category, such as field work or laboratory.")
            if year < 2000 or year > 2100:
                raise FinanceError("The fiscal year must be between 2000 and 2100.")
            category = BudgetCategory.objects.filter(name__iexact=name).first()
            if category is None:
                category = BudgetCategory.objects.create(name=name[:100])
            Budget.objects.create(
                project=project,
                budget_category=category,
                fiscal_year=year,
                allocated_amount=amount,
                currency=currency,
                notes=request.POST.get("notes", "").strip() or None,
            )
        except (FinanceError, ValueError) as exc:
            error = str(exc)
        except IntegrityError:
            error = "That project already has this category for the same year and funding line."
        else:
            messages.success(request, f"{currency} {amount:,.2f} is allocated to {project.project_code}.")
            return redirect("budgets")
    return render(
        request,
        "core/budget_line.html",
        {
            "projects": projects,
            "categories": BudgetCategory.objects.order_by("name"),
            "error": error,
            "posted": request.POST if request.method == "POST" else None,
            "selected_project": request.GET.get("project", ""),
            "year": timezone.localdate().year,
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def budget_entry(request):
    ensure_ledger()
    account = research_account_for(request.user)
    roles = role_names(request.user)
    if not can_post_ledger(roles=roles):
        messages.error(request, "Your role cannot post to the books.")
        return redirect("budgets")
    projects = visible_projects(account, roles)
    budgets = Budget.objects.select_related("project", "budget_category").filter(project__in=projects)
    accounts = LedgerAccount.objects.filter(is_active=True)
    error = ""
    if request.method == "POST":
        try:
            kind = request.POST.get("kind") or "payment"
            if kind not in {"payment", "receipt", "transfer"}:
                raise FinanceError("Choose a payment, a receipt of funds, or a transfer.")
            debit = accounts.filter(pk=request.POST.get("debit") or 0).first()
            credit = accounts.filter(pk=request.POST.get("credit") or 0).first()
            budget = budgets.filter(pk=request.POST.get("budget") or 0).first()
            project = projects.filter(pk=request.POST.get("project") or 0).first()
            if debit is None or credit is None:
                raise FinanceError("Choose the account to debit and the account to credit.")
            currency = budget.currency if budget is not None else clean_currency(request.POST.get("currency"))
            receipt = post_transaction(
                actor=account,
                kind=kind,
                debit=debit,
                credit=credit,
                amount=parse_amount(request.POST.get("amount")),
                currency=currency,
                description=request.POST.get("description", ""),
                person=request.POST.get("person", ""),
                when=parse_when(request.POST.get("issued_at")),
                project=project,
                budget=budget,
            )
        except FinanceError as exc:
            error = str(exc)
        else:
            messages.success(request, f"Receipt {receipt.receipt_no} is ready to print or download.")
            return redirect("budget_receipt", receipt_id=receipt.receipt_id)
    return render(
        request,
        "core/budget_entry.html",
        {
            "accounts": accounts,
            "projects": projects,
            "budgets": budgets,
            "error": error,
            "posted": request.POST if request.method == "POST" else None,
            "now_value": timezone.localtime().strftime("%Y-%m-%dT%H:%M"),
        },
    )


@login_required
@staff_required
def budget_receipt(request, receipt_id):
    receipt = _visible_receipt(request, receipt_id)
    return render(
        request,
        "core/budget_receipt.html",
        {"receipt": receipt, "amount": format_money(receipt.amount, receipt.currency)},
    )


@login_required
@staff_required
def budget_receipt_pdf(request, receipt_id):
    receipt = _visible_receipt(request, receipt_id)
    issued = timezone.localtime(receipt.issued_at)
    payload = {
        "number": receipt.receipt_no,
        "issued_at": issued.strftime("%Y-%m-%d %H:%M %Z").strip(),
        "person": receipt.person_name,
        "amount": format_money(receipt.amount, receipt.currency),
        "description": receipt.description,
        "project": f"{receipt.project.project_code} {receipt.project.title}" if receipt.project_id else "",
        "debit_account": receipt.debit_account,
        "credit_account": receipt.credit_account,
        "entry_no": receipt.entry.entry_no if receipt.entry_id else "—",
        "issued_by": receipt.issued_by.username if receipt.issued_by_id else "",
    }
    response = HttpResponse(render_receipt_pdf(payload), content_type="application/pdf")
    response["Content-Disposition"] = f'attachment; filename="{receipt.receipt_no}.pdf"'
    return response


def _visible_receipt(request, receipt_id):
    ensure_ledger()
    receipt = get_object_or_404(
        FinanceReceipt.objects.select_related("project", "entry", "issued_by"),
        pk=receipt_id,
    )
    account = research_account_for(request.user)
    roles = role_names(request.user)
    if receipt.project_id is None:
        if not can_view_project(roles=roles, is_member=False, is_pi=False):
            raise Http404
        return receipt
    if not visible_projects(account, roles).filter(pk=receipt.project_id).exists():
        raise Http404
    return receipt
