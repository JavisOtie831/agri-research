"""Project list, draft creation, and the project page."""

from datetime import datetime

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.http import Http404
from django.shortcuts import get_object_or_404, redirect, render
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.models import Budget, Experiment, Project, ResearchArea, Researcher
from core.permissions import can_open_project, can_post_ledger, role_names
from core.projects import ProjectError, allocate_project_code, project_access, save_project, visible_projects
from core.views import staff_required


@login_required
@staff_required
def project_list(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    return render(
        request,
        "core/project_list.html",
        {
            "projects": visible_projects(account, roles),
            "can_open": can_open_project(roles=roles),
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def project_form(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    if not can_open_project(roles=roles):
        messages.error(request, "Your role cannot open a project.")
        return redirect("projects")
    error = ""
    if request.method == "POST":
        investigator = Researcher.objects.filter(pk=request.POST.get("investigator") or 0).first()
        area = ResearchArea.objects.filter(pk=request.POST.get("research_area") or 0).first()
        try:
            project = save_project(
                actor=account,
                code=allocate_project_code(),
                title=request.POST.get("title", ""),
                abstract=request.POST.get("abstract", ""),
                objectives=request.POST.get("objectives", ""),
                investigator=investigator,
                department=investigator.department if investigator else None,
                research_area=area,
                priority=request.POST.get("priority") or Project.Priority.MEDIUM,
                start_date=_date(request.POST.get("start_date")),
                end_date=_date(request.POST.get("end_date")),
            )
        except ProjectError as exc:
            error = str(exc)
        else:
            messages.success(request, f"{project.project_code} is open as a draft.")
            return redirect("project_detail", project_id=project.project_id)
    return render(
        request,
        "core/project_form.html",
        {
            "error": error,
            "posted": request.POST if request.method == "POST" else None,
            "investigators": Researcher.objects.select_related("department").order_by("last_name", "first_name"),
            "areas": ResearchArea.objects.order_by("name"),
            "priorities": Project.Priority.choices,
        },
    )


@login_required
@staff_required
def project_detail(request, project_id):
    project = get_object_or_404(
        Project.objects.select_related("principal_investigator", "department", "research_area"),
        pk=project_id,
    )
    account = research_account_for(request.user)
    roles = role_names(request.user)
    access = project_access(project, account, roles)
    if not access["can_view"]:
        raise Http404
    return render(
        request,
        "core/project_detail.html",
        {
            "project": project,
            "can_edit": access["can_edit"],
            "can_post": can_post_ledger(roles=roles),
            "experiments": Experiment.objects.filter(project=project).order_by("-created_at"),
            "budgets": Budget.objects.select_related("budget_category").filter(project=project),
            "members": project.members.select_related("researcher"),
        },
    )


def _date(value):
    text = (value or "").strip()
    if not text:
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%d").date()
    except ValueError as exc:
        raise ProjectError("Use a real start or end date.") from exc
