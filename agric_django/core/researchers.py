"""Researcher profiles: staff numbers, departments, and specializations."""

from __future__ import annotations

from datetime import date

from django.db import IntegrityError, transaction

from core.models import Department, Institution, ResearchArea, Researcher, ResearcherResearchArea


class ProfileError(Exception):
    pass


def next_staff_number(year: int | None = None, taken: list[str] | None = None) -> str:
    """Return the next staff ID for the year, such as ARP-2026-0001."""
    year = year or date.today().year
    prefix = f"ARP-{year}-"
    if taken is None:
        taken = list(
            Researcher.objects.filter(staff_number__istartswith=prefix).values_list("staff_number", flat=True)
        )
    used = []
    for value in taken:
        tail = str(value or "")[len(prefix) :]
        if str(value or "").upper().startswith(prefix) and tail.isdigit():
            used.append(int(tail))
    return f"{prefix}{(max(used) if used else 0) + 1:04d}"


def save_profile(
    *,
    researcher: Researcher | None,
    user,
    department: Department,
    first_name: str,
    last_name: str,
    email: str,
    staff_number: str,
    position: str,
    title: str,
    area_ids: list[int],
) -> Researcher:
    """Create or update a profile and replace its specialization list."""
    staff_number = staff_number.strip().upper()
    if not staff_number:
        staff_number = next_staff_number()
    areas = list(ResearchArea.objects.filter(pk__in=area_ids))
    try:
        with transaction.atomic():
            if researcher is None:
                researcher = Researcher(
                    user=user,
                    institution=department.institution,
                    is_external=False,
                    is_active=True,
                )
            researcher.user = user
            researcher.institution = department.institution
            researcher.department = department
            researcher.first_name = first_name.strip()
            researcher.last_name = last_name.strip()
            researcher.email = email.strip()
            researcher.staff_number = staff_number
            researcher.position = position.strip() or None
            researcher.title = title.strip() or None
            researcher.save()
            ResearcherResearchArea.objects.filter(researcher=researcher).delete()
            for index, area in enumerate(areas):
                ResearcherResearchArea.objects.create(
                    researcher=researcher,
                    research_area=area,
                    is_primary=index == 0,
                )
    except IntegrityError as exc:
        message = str(exc).lower()
        if "staff_number" in message:
            raise ProfileError("That staff ID is already issued.") from exc
        if "email" in message:
            raise ProfileError("That email is already on another profile.") from exc
        if "user" in message:
            raise ProfileError("That account already has a profile.") from exc
        raise ProfileError("The profile could not be saved.") from exc
    return researcher


def save_department(name: str, code: str, institution: Institution) -> Department:
    try:
        return Department.objects.create(
            institution=institution,
            name=name.strip(),
            code=code.strip() or None,
            is_active=True,
        )
    except IntegrityError as exc:
        raise ProfileError("That department already exists for this institution.") from exc


def save_institution(name: str, country_code: str) -> Institution:
    country_code = country_code.strip().upper()
    if len(country_code) != 2 or not country_code.isalpha():
        raise ProfileError("The country code must be two letters, such as KE.")
    try:
        return Institution.objects.create(
            name=name.strip(),
            country_code=country_code,
            institution_type=Institution.InstitutionType.UNIVERSITY,
            is_active=True,
        )
    except IntegrityError as exc:
        raise ProfileError("That institution is already recorded for this country.") from exc


def save_area(name: str, description: str) -> ResearchArea:
    try:
        return ResearchArea.objects.create(name=name.strip(), description=description.strip() or None)
    except IntegrityError as exc:
        raise ProfileError("That specialization is already in the list.") from exc
