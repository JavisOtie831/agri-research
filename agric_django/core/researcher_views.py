"""Researcher profiles, departments, specializations, and the signed-in profile."""

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.db.models import Q
from django.http import HttpResponse
from django.shortcuts import get_object_or_404, redirect, render
from django.template.loader import render_to_string
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.models import Department, Institution, ResearchArea, Researcher, User
from core.researchers import ProfileError, next_staff_number, save_area, save_department, save_institution, save_profile
from core.views import staff_required


@login_required
@staff_required
def researcher_list(request):
    people = Researcher.objects.select_related("department", "institution", "user").order_by("last_name", "first_name")
    return render(request, "core/researcher_list.html", {"people": people})


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def researcher_form(request, researcher_id=None):
    researcher = get_object_or_404(Researcher, pk=researcher_id) if researcher_id else None
    error = ""
    posted = request.POST if request.method == "POST" else None
    if request.method == "POST" and request.POST.get("action") == "generate":
        generated = next_staff_number()
    else:
        generated = researcher.staff_number if researcher else ""
    if request.method == "POST" and request.POST.get("action") != "generate":
        department = Department.objects.filter(pk=request.POST.get("department") or 0).first()
        account = User.objects.filter(pk=request.POST.get("user") or 0).first()
        if department is None:
            error = "Choose a department. Add one first if the list is empty."
        elif account is None:
            error = "Choose the user this profile belongs to."
        elif not request.POST.get("first_name", "").strip() or not request.POST.get("last_name", "").strip():
            error = "First name and last name are required."
        else:
            try:
                saved = save_profile(
                    researcher=researcher,
                    user=account,
                    department=department,
                    first_name=request.POST.get("first_name", ""),
                    last_name=request.POST.get("last_name", ""),
                    email=request.POST.get("email", "").strip() or account.email,
                    staff_number=request.POST.get("staff_number", ""),
                    position=request.POST.get("position", ""),
                    title=request.POST.get("title", ""),
                    area_ids=[int(value) for value in request.POST.getlist("areas") if value.isdigit()],
                )
            except ProfileError as exc:
                error = str(exc)
            else:
                messages.success(request, f"{saved.first_name} {saved.last_name} can now see this profile after signing in.")
                return redirect("researcher_profile", researcher_id=saved.researcher_id)
    selected_areas = set(request.POST.getlist("areas")) if posted else set()
    if researcher and not posted:
        selected_areas = {str(link.research_area_id) for link in researcher.research_area_links.all()}
    return render(
        request,
        "core/researcher_form.html",
        {
            "researcher": researcher,
            "error": error,
            "departments": Department.objects.select_related("institution").filter(is_active=True),
            "areas": ResearchArea.objects.all(),
            "accounts": _available_users(researcher),
            "staff_number": request.POST.get("staff_number", generated) if posted and request.POST.get("action") != "generate" else generated,
            "selected_areas": selected_areas,
            "posted": posted,
        },
    )


@login_required
@staff_required
def researcher_profile(request, researcher_id):
    person = _person(researcher_id)
    return render(request, "core/researcher_profile.html", {"person": person, "areas": _areas(person), "own": False})


@login_required
@staff_required
def my_profile(request):
    account = research_account_for(request.user)
    person = Researcher.objects.filter(user=account).select_related("department", "institution", "user").first() if account else None
    return render(
        request,
        "core/researcher_profile.html",
        {"person": person, "areas": _areas(person) if person else [], "own": True},
    )


@login_required
@staff_required
def researcher_card(request, researcher_id):
    return _card_download(_person(researcher_id))


@login_required
@staff_required
def my_staff_card(request):
    account = research_account_for(request.user)
    person = Researcher.objects.filter(user=account).select_related("department", "institution").first() if account else None
    if person is None or not person.staff_number:
        messages.error(request, "A staff ID has not been issued for this account yet.")
        return redirect("my_profile")
    return _card_download(person)


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def researcher_departments(request):
    error = ""
    if request.method == "POST":
        name = request.POST.get("name", "").strip()
        institution = Institution.objects.filter(pk=request.POST.get("institution") or 0).first()
        new_name = request.POST.get("institution_name", "").strip()
        try:
            if new_name:
                institution = save_institution(new_name, request.POST.get("country_code", ""))
            if institution is None:
                error = "Choose an institution, or enter a new institution name and country code."
            elif not name:
                error = "The department name is required."
            else:
                save_department(name, request.POST.get("code", ""), institution)
                messages.success(request, f"{name} is now available on researcher profiles.")
                return redirect("researcher_departments")
        except ProfileError as exc:
            error = str(exc)
    return render(
        request,
        "core/researcher_departments.html",
        {
            "departments": Department.objects.select_related("institution").order_by("name"),
            "institutions": Institution.objects.filter(is_active=True),
            "error": error,
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def researcher_areas(request):
    error = ""
    if request.method == "POST":
        name = request.POST.get("name", "").strip()
        if not name:
            error = "The specialization name is required."
        else:
            try:
                save_area(name, request.POST.get("description", ""))
            except ProfileError as exc:
                error = str(exc)
            else:
                messages.success(request, f"{name} can now be selected on a profile.")
                return redirect("researcher_areas")
    return render(
        request,
        "core/researcher_areas.html",
        {"areas": ResearchArea.objects.all(), "error": error},
    )


def _person(researcher_id):
    return get_object_or_404(
        Researcher.objects.select_related("department", "institution", "user"),
        pk=researcher_id,
    )


def _areas(person):
    return [link.research_area for link in person.research_area_links.select_related("research_area").order_by("-is_primary", "research_area__name")]


def _available_users(researcher):
    linked = Researcher.objects.exclude(user__isnull=True).values_list("user_id", flat=True)
    if researcher and researcher.user_id:
        return User.objects.filter(Q(pk=researcher.user_id) | ~Q(pk__in=linked)).order_by("username")
    return User.objects.exclude(pk__in=linked).order_by("username")


def _card_download(person):
    areas = _areas(person)
    html = render_to_string("core/staff_card_file.html", {"person": person, "areas": areas})
    number = person.staff_number or str(person.researcher_id)
    response = HttpResponse(html, content_type="text/html; charset=utf-8")
    response["Content-Disposition"] = f'attachment; filename="staff-id-{number}.html"'
    return response
