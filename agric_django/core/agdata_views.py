"""Screens for flexible agricultural data entry, import, maps, and summaries."""

import json

from decimal import Decimal, InvalidOperation

from django.db import IntegrityError
from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.http import HttpResponse
from django.shortcuts import get_object_or_404, redirect, render
from django.views.decorators.http import require_http_methods, require_POST

from core.access import research_account_for
from core.agdata import UNIT_TYPES, freeze_dataset, map_points, parse_table, review_rows, store_rows, summaries
from core.models import DatasetVersion, Observation, Parameter, Publication, ResearchTemplate, Unit, UnitConversion, WebExtract
from core.scrape import ScrapeError, accept_organized, ensure_public_url, fetch_page, organize_html
from core.views import staff_required

SAMPLE = "unit_code,unit_name,unit_type,parameter_code,value,measured_on,latitude,longitude\n"


@login_required
@staff_required
def data_home(request):
    stats = summaries()
    points = map_points()
    return render(
        request,
        "core/data_home.html",
        {
            "templates": ResearchTemplate.objects.all(),
            "parameters": Parameter.objects.select_related("unit"),
            "stats": stats,
            "chart": {"labels": [row["name"] for row in stats], "values": [row["mean_number"] for row in stats]},
            "points": points,
            "observations": Observation.objects.select_related("observation_unit", "parameter").order_by("-observation_id")[:30],
            "versions": DatasetVersion.objects.select_related("publication").order_by("-frozen_at")[:8],
            "publications": Publication.objects.order_by("-publication_id")[:40],
            "extracts": WebExtract.objects.order_by("-retrieved_at")[:5],
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_entry(request):
    template = None
    code = request.GET.get("template") or request.POST.get("template")
    if code:
        template = ResearchTemplate.objects.filter(code=code).first()
    parameters = _template_parameters(template)
    error = ""
    if request.method == "POST":
        raw_rows = []
        for parameter in parameters:
            value = request.POST.get(f"value_{parameter.code}", "").strip()
            if not value:
                continue
            raw_rows.append(
                {
                    "unit_code": request.POST.get("unit_code", ""),
                    "unit_name": request.POST.get("unit_name", ""),
                    "unit_type": request.POST.get("unit_type", ""),
                    "parameter_code": parameter.code,
                    "value": value,
                    "measured_on": request.POST.get("measured_on", ""),
                    "latitude": request.POST.get("latitude", ""),
                    "longitude": request.POST.get("longitude", ""),
                }
            )
        accepted, rejected = review_rows(raw_rows)
        if not raw_rows:
            error = "Enter at least one measurement."
        elif rejected:
            error = " ".join(item["errors"][0] for item in rejected)
        else:
            store_rows(accepted, research_account_for(request.user), source="manual")
            messages.success(request, f"Saved {len(accepted)} reading(s).")
            return redirect("data")
    return render(
        request,
        "core/data_entry.html",
        {
            "templates": ResearchTemplate.objects.all(),
            "template": template,
            "parameters": parameters,
            "unit_types": UNIT_TYPES,
            "error": error,
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_import(request):
    accepted, rejected = [], []
    if request.method == "POST" and request.POST.get("action") == "commit":
        try:
            payload = json.loads(request.POST.get("accepted_json") or "[]")
        except json.JSONDecodeError:
            payload = []
        raw_rows = [
            {
                "unit_code": item.get("unit_code", ""),
                "unit_name": item.get("unit_name", ""),
                "unit_type": item.get("unit_type", ""),
                "parameter_code": item.get("parameter_code", ""),
                "value": item.get("value_numeric") or item.get("value_text") or "",
                "measured_on": item.get("measured_on", ""),
                "latitude": item.get("latitude", ""),
                "longitude": item.get("longitude", ""),
            }
            for item in payload
        ]
        accepted, rejected = review_rows(raw_rows)
        if rejected or not accepted:
            messages.error(request, "Nothing was imported. Check the rows and try the preview again.")
        else:
            saved = store_rows(accepted, research_account_for(request.user), source="csv")
            messages.success(request, f"Imported {saved} reading(s). Locations in the file are on the map.")
            return redirect("data")
    elif request.method == "POST":
        upload = request.FILES.get("table")
        if upload is None:
            rejected = [{"line": 0, "errors": ["Choose a CSV or Excel file."], "raw": {}}]
        else:
            try:
                accepted, rejected = review_rows(parse_table(upload.name, upload.read()))
            except ImportError:
                rejected = [{"line": 0, "errors": ["Excel needs the openpyxl package. Use a CSV file instead."], "raw": {}}]
            except (OSError, ValueError, KeyError):
                rejected = [{"line": 0, "errors": ["That file could not be read. Use a CSV or an Excel workbook with the sample columns."], "raw": {}}]
    return render(
        request,
        "core/data_import.html",
        {"accepted": accepted, "rejected": rejected, "accepted_json": _pack(accepted)},
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_parameter(request):
    error = ""
    if request.method == "POST":
        unit = Unit.objects.filter(code=request.POST.get("unit", "")).first()
        code = request.POST.get("code", "").strip().lower()
        name = request.POST.get("name", "").strip()
        try:
            low = _restore_decimal(request.POST.get("min_value"))
            high = _restore_decimal(request.POST.get("max_value"))
        except InvalidOperation:
            error = "Minimum and maximum must be numbers."
            low = high = None
        if error:
            pass
        elif not code or not name:
            error = "Code and name are required."
        elif low is not None and high is not None and high < low:
            error = "The maximum must be at least the minimum."
        else:
            try:
                Parameter.objects.create(
                    code=code,
                    name=name,
                    category=request.POST.get("category", "").strip() or "other",
                    data_type=request.POST.get("data_type") or "numeric",
                    unit=unit,
                    min_value=low,
                    max_value=high,
                    description=request.POST.get("description", "").strip() or None,
                )
            except IntegrityError:
                error = "That parameter code is already in use."
            else:
                messages.success(request, "The parameter was added to the dictionary.")
                return redirect("data")
    return render(
        request,
        "core/data_parameter.html",
        {"units": Unit.objects.all(), "error": error},
    )


@login_required
@staff_required
@require_POST
def data_qc(request, observation_id):
    row = get_object_or_404(Observation, pk=observation_id)
    status = request.POST.get("qc_status")
    if status in {"raw", "validated", "flagged", "rejected"}:
        row.qc_status = status
        row.save(update_fields=["qc_status", "updated_at"])
        messages.success(request, f"{row.observation_unit.code} is now {status}.")
    return redirect("data")


@login_required
@staff_required
@require_POST
def data_freeze(request):
    publication = None
    chosen = request.POST.get("publication")
    if chosen:
        publication = Publication.objects.filter(pk=chosen).first()
    freeze_dataset(
        request.POST.get("title", ""),
        request.POST.get("notes", ""),
        research_account_for(request.user),
        publication=publication,
    )
    messages.success(request, "A frozen copy of the current summaries was saved.")
    return redirect("data")


@login_required
@staff_required
def data_sample(request):
    return HttpResponse(SAMPLE, content_type="text/csv", headers={"Content-Disposition": "attachment; filename=readings-template.csv"})


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_unit(request):
    error = ""
    if request.method == "POST" and request.POST.get("action") == "conversion":
        origin = Unit.objects.filter(code=request.POST.get("from_unit", "")).first()
        target = Unit.objects.filter(code=request.POST.get("to_unit", "")).first()
        try:
            factor = _restore_decimal(request.POST.get("factor"))
        except InvalidOperation:
            factor = None
        if origin is None or target is None or origin.pk == getattr(target, "pk", None):
            error = "Choose two different units you have already saved."
        elif factor is None or factor <= 0:
            error = "The conversion factor must be a number above zero."
        else:
            try:
                UnitConversion.objects.create(from_unit=origin, to_unit=target, factor=factor)
            except IntegrityError:
                error = "That conversion is already saved."
            else:
                messages.success(request, f"1 {origin.code} is now recorded as {factor} {target.code}.")
                return redirect("data_unit")
    elif request.method == "POST":
        code = request.POST.get("code", "").strip()
        name = request.POST.get("name", "").strip()
        if not code or not name:
            error = "Code and name are required."
        else:
            try:
                Unit.objects.create(
                    code=code,
                    name=name,
                    dimension=request.POST.get("dimension", "").strip() or "other",
                )
            except IntegrityError:
                error = "That unit code is already in use."
            else:
                messages.success(request, "The unit was added.")
                return redirect("data_unit")
    return render(
        request,
        "core/data_unit.html",
        {"units": Unit.objects.all(), "conversions": UnitConversion.objects.select_related("from_unit", "to_unit"), "error": error},
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_template(request):
    error = ""
    parameters = list(Parameter.objects.all())
    if request.method == "POST":
        code = request.POST.get("code", "").strip().lower()
        name = request.POST.get("name", "").strip()
        unit_type = request.POST.get("unit_type", "")
        chosen = [item for item in request.POST.getlist("parameters") if Parameter.objects.filter(code=item).exists()]
        if not code or not name:
            error = "Code and name are required."
        elif unit_type not in UNIT_TYPES:
            error = "Choose what this research type observes."
        elif not chosen:
            error = "Select at least one parameter you have already defined."
        else:
            try:
                ResearchTemplate.objects.create(
                    code=code,
                    name=name,
                    summary=request.POST.get("summary", "").strip() or None,
                    definition={"unit_type": unit_type, "parameters": chosen},
                )
            except IntegrityError:
                error = "That research type code is already in use."
            else:
                messages.success(request, "The research type was added.")
                return redirect("data")
    return render(
        request,
        "core/data_template.html",
        {"parameters": parameters, "unit_types": UNIT_TYPES, "templates": ResearchTemplate.objects.all(), "error": error},
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_scrape(request):
    preview = None
    error = ""
    if request.method == "POST" and request.POST.get("action") == "save":
        try:
            page_url = ensure_public_url(request.POST.get("source_url", ""))
            organized = accept_organized(json.loads(request.POST.get("organized_json") or "{}"), page_url)
        except (ScrapeError, json.JSONDecodeError):
            error = "The collected page could not be saved. Fetch it again."
        else:
            if not organized["facts"] and not organized["tables"] and not organized["sections"]:
                error = "That page had no tables, facts, or sections to keep."
            else:
                saved = WebExtract.objects.create(
                    source_url=page_url,
                    page_title=organized["title"] or page_url[:300],
                    summary=organized["description"] or None,
                    content=organized,
                    recorded_by=research_account_for(request.user),
                )
                messages.success(request, "The page was organized and saved.")
                return redirect("data_extract", extract_id=saved.extract_id)
    elif request.method == "POST":
        try:
            final, html = fetch_page(request.POST.get("source_url", ""))
            preview = organize_html(html, final)
        except ScrapeError as exc:
            error = str(exc)
        if preview and not preview["facts"] and not preview["tables"] and not preview["sections"]:
            error = "That page did not contain a table, a labeled fact, or a headed section."
            preview = None
    return render(
        request,
        "core/data_scrape.html",
        {
            "preview": preview,
            "preview_json": json.dumps(preview) if preview else "",
            "error": error,
            "extracts": WebExtract.objects.order_by("-retrieved_at")[:20],
            "source_url": request.POST.get("source_url", ""),
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def data_extract(request, extract_id):
    item = get_object_or_404(WebExtract, pk=extract_id)
    error = ""
    if request.method == "POST" and request.POST.get("action") == "delete":
        item.delete()
        messages.success(request, "The collected page was removed.")
        return redirect("data_scrape")
    if request.method == "POST":
        raw = {
            "unit_code": request.POST.get("unit_code", ""),
            "unit_name": request.POST.get("unit_name", ""),
            "unit_type": request.POST.get("unit_type", ""),
            "parameter_code": request.POST.get("parameter_code", ""),
            "value": request.POST.get("value", ""),
            "measured_on": request.POST.get("measured_on", ""),
            "latitude": request.POST.get("latitude", ""),
            "longitude": request.POST.get("longitude", ""),
        }
        accepted, rejected = review_rows([raw])
        if rejected:
            error = " ".join(rejected[0]["errors"])
        else:
            store_rows(accepted, research_account_for(request.user), source="web")
            messages.success(request, "That value is now a field reading, and it will appear on the map if it has coordinates.")
            return redirect("data")
    return render(
        request,
        "core/data_extract.html",
        {
            "item": item,
            "content": item.content or {},
            "parameters": Parameter.objects.select_related("unit"),
            "unit_types": UNIT_TYPES,
            "error": error,
        },
    )


def _template_parameters(template):
    if template is None:
        return list(Parameter.objects.select_related("unit"))
    codes = template.definition.get("parameters", [])
    found = {item.code: item for item in Parameter.objects.select_related("unit").filter(code__in=codes)}
    return [found[code] for code in codes if code in found]


def _pack(rows: list[dict]) -> str:
    packed = []
    for row in rows:
        packed.append(
            {
                "unit_code": row["unit_code"],
                "unit_name": row["unit_name"],
                "unit_type": row["unit_type"],
                "parameter_code": row["parameter"].code,
                "value_numeric": "" if row["value_numeric"] is None else str(row["value_numeric"]),
                "value_text": row["value_text"],
                "measured_on": row["measured_on"].isoformat(),
                "latitude": "" if row["latitude"] is None else str(row["latitude"]),
                "longitude": "" if row["longitude"] is None else str(row["longitude"]),
            }
        )
    return json.dumps(packed)


def _restore_decimal(value):
    if value in (None, ""):
        return None
    return Decimal(str(value).strip())
