"""Experiments, treatments, measurements, and the charts drawn from them."""

from datetime import datetime
from decimal import Decimal, InvalidOperation

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.db import IntegrityError
from django.http import Http404
from django.shortcuts import get_object_or_404, redirect, render
from django.utils import timezone
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.experiments import measurement_charts, next_experiment_code
from core.models import Crop, Experiment, ExperimentMeasurement, ExperimentTreatment, FieldSite
from core.permissions import can_open_project, role_names
from core.projects import project_access, visible_projects
from core.views import staff_required


class ExperimentError(Exception):
    pass


@login_required
@staff_required
def experiment_list(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    projects = visible_projects(account, roles)
    experiments = (
        Experiment.objects.select_related("project", "site", "crop")
        .filter(project__in=projects)
        .order_by("-created_at")
    )
    return render(
        request,
        "core/experiment_list.html",
        {"experiments": experiments, "can_add": can_open_project(roles=roles)},
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def experiment_form(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    projects = [
        project
        for project in visible_projects(account, roles)
        if project_access(project, account, roles)["can_edit"]
    ]
    error = ""
    if request.method == "POST":
        project = next((item for item in projects if str(item.project_id) == request.POST.get("project")), None)
        access = project_access(project, account, roles) if project else None
        try:
            if project is None or not access["can_edit"]:
                raise ExperimentError("Choose a project you can edit.")
            site = _site_from_post(request.POST)
            crop = _crop_from_post(request.POST)
            start = _date(request.POST.get("start_date"))
            end = _date(request.POST.get("end_date"))
            if start and end and end < start:
                raise ExperimentError("The end date cannot be earlier than the start date.")
            title = request.POST.get("title", "").strip()
            if not title:
                raise ExperimentError("The experiment title is required.")
            taken = list(Experiment.objects.values_list("experiment_code", flat=True))
            design = request.POST.get("design", "").strip()[:40]
            experiment = Experiment.objects.create(
                project=project,
                site=site,
                crop=crop,
                lead_researcher=project.principal_investigator,
                experiment_code=next_experiment_code(taken=taken),
                title=title[:300],
                hypothesis=request.POST.get("hypothesis", "").strip() or None,
                experimental_design=design or None,
                season=request.POST.get("season", "").strip()[:40] or None,
                start_date=start,
                end_date=end,
                status=Experiment.Status.PLANNED,
                custom_attributes={},
            )
        except ExperimentError as exc:
            error = str(exc)
        except IntegrityError:
            error = "That experiment could not be saved. Check the site and the dates."
        else:
            messages.success(request, f"{experiment.experiment_code} is ready for measurements.")
            return redirect("experiment_detail", experiment_id=experiment.experiment_id)
    return render(
        request,
        "core/experiment_form.html",
        {
            "error": error,
            "posted": request.POST if request.method == "POST" else None,
            "projects": projects,
            "sites": FieldSite.objects.filter(is_active=True).order_by("name"),
            "crops": Crop.objects.order_by("common_name"),
            "site_types": FieldSite.SiteType.choices,
            "selected_project": request.GET.get("project", ""),
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def experiment_detail(request, experiment_id):
    experiment = get_object_or_404(
        Experiment.objects.select_related("project", "site", "crop", "lead_researcher"),
        pk=experiment_id,
    )
    account = research_account_for(request.user)
    roles = role_names(request.user)
    access = project_access(experiment.project, account, roles)
    if not access["can_view"]:
        raise Http404
    error = ""
    if request.method == "POST":
        if not access["can_edit"]:
            error = "Your role cannot add measurements to this experiment."
        else:
            try:
                if request.POST.get("action") == "treatment":
                    _add_treatment(experiment, request.POST)
                    messages.success(request, "The treatment is on this experiment.")
                    return redirect("experiment_detail", experiment_id=experiment.experiment_id)
                _add_measurement(experiment, request.POST, access["researcher"])
                messages.success(request, "The measurement is on the chart.")
                return redirect("experiment_detail", experiment_id=experiment.experiment_id)
            except ExperimentError as exc:
                error = str(exc)
    measurements = list(
        experiment.measurements.select_related("treatment").order_by("measured_at", "parameter")
    )
    charts = measurement_charts(
        [
            {
                "parameter": row.parameter,
                "unit": row.unit,
                "treatment": row.treatment.name if row.treatment_id else "",
                "measured_at": row.measured_at,
                "value": row.value_numeric,
            }
            for row in measurements
        ]
    )
    return render(
        request,
        "core/experiment_detail.html",
        {
            "experiment": experiment,
            "can_edit": access["can_edit"],
            "error": error,
            "measurements": measurements,
            "treatments": experiment.treatments.order_by("treatment_code"),
            "charts": [_chart_json(chart) for chart in charts],
            "chart_summaries": charts,
            "now_value": timezone.localtime().strftime("%Y-%m-%dT%H:%M"),
        },
    )


def _chart_json(chart):
    return {
        "parameter": chart["parameter"],
        "unit": chart["unit"],
        "labels": chart["labels"],
        "datasets": [
            {
                "label": dataset["label"],
                "data": [None if value is None else float(value) for value in dataset["data"]],
            }
            for dataset in chart["datasets"]
        ],
        "averages": [
            {"label": item["label"], "value": float(item["value"])} for item in chart["averages"]
        ],
    }


def _add_measurement(experiment, posted, researcher):
    parameter = posted.get("parameter", "").strip()
    if not parameter:
        raise ExperimentError("Name the parameter, such as yield or plant height.")
    try:
        value = Decimal(str(posted.get("value", "")).strip())
    except (InvalidOperation, AttributeError) as exc:
        raise ExperimentError("Enter a numeric measurement.") from exc
    treatment = None
    if posted.get("treatment"):
        treatment = experiment.treatments.filter(pk=posted.get("treatment")).first()
    new_name = posted.get("new_treatment", "").strip()
    if new_name:
        treatment = _add_treatment(experiment, {"name": new_name, "is_control": posted.get("is_control")})
    when = _when(posted.get("measured_at"))
    ExperimentMeasurement.objects.create(
        experiment=experiment,
        treatment=treatment,
        parameter=parameter[:100],
        value_numeric=value,
        unit=(posted.get("unit") or "").strip()[:30] or None,
        measured_at=when,
        recorded_by=researcher,
        remarks=(posted.get("remarks") or "").strip() or None,
        qc_status="raw",
    )


def _add_treatment(experiment, posted):
    name = (posted.get("name") or posted.get("new_treatment") or "").strip()
    if not name:
        raise ExperimentError("Name the treatment.")
    count = experiment.treatments.count() + 1
    code = f"T{count:02d}"
    while experiment.treatments.filter(treatment_code=code).exists():
        count += 1
        code = f"T{count:02d}"
    return ExperimentTreatment.objects.create(
        experiment=experiment,
        treatment_code=code,
        name=name[:200],
        is_control=bool(posted.get("is_control")),
    )


def _site_from_post(posted):
    name = posted.get("site_name", "").strip()
    if name:
        country = posted.get("country_code", "").strip().upper()
        if len(country) != 2 or not country.isalpha():
            raise ExperimentError("The site country code must be two letters, such as KE.")
        site_type = posted.get("site_type") or FieldSite.SiteType.FIELD
        if site_type not in {choice for choice, _label in FieldSite.SiteType.choices}:
            site_type = FieldSite.SiteType.FIELD
        existing = FieldSite.objects.filter(name__iexact=name, country_code=country).first()
        if existing:
            return existing
        try:
            return FieldSite.objects.create(name=name[:200], country_code=country, site_type=site_type, is_active=True)
        except IntegrityError as exc:
            raise ExperimentError("That site is already recorded for this country.") from exc
    site = FieldSite.objects.filter(pk=posted.get("site") or 0, is_active=True).first()
    if site is None:
        raise ExperimentError("Choose a field site, or enter a new site name and country.")
    return site


def _crop_from_post(posted):
    name = posted.get("crop_name", "").strip()
    if not name:
        return Crop.objects.filter(pk=posted.get("crop") or 0).first()
    variety = posted.get("variety", "").strip()
    existing = Crop.objects.filter(common_name__iexact=name, variety=variety).first()
    if existing:
        return existing
    try:
        return Crop.objects.create(common_name=name[:100], variety=variety[:100])
    except IntegrityError:
        return Crop.objects.filter(common_name=name, variety=variety).first()


def _date(value):
    text = (value or "").strip()
    if not text:
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%d").date()
    except ValueError as exc:
        raise ExperimentError("Use a real start or end date.") from exc


def _when(value):
    text = (value or "").strip()
    if not text:
        return timezone.now()
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError as exc:
        raise ExperimentError("Enter the date and time of the measurement.") from exc
    if timezone.is_naive(parsed):
        parsed = timezone.make_aware(parsed, timezone.get_current_timezone())
    return parsed
