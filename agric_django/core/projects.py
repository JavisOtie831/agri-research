"""Project codes and the first membership for a new project."""

from __future__ import annotations

from datetime import date

from django.db import IntegrityError, ProgrammingError, connection, transaction
from django.db.models import Q

from core.models import Project, ProjectMember, Researcher
from core.permissions import can_edit_project, can_view_project


class ProjectError(Exception):
    pass


def allocate_project_code(year: int | None = None, taken: list[str] | None = None) -> str:
    """Use the database counter when it exists, otherwise the next local code."""
    if taken is not None:
        return _from_taken(year or date.today().year, taken)
    try:
        with transaction.atomic():
            with connection.cursor() as cursor:
                cursor.execute("SELECT research.fn_next_project_code()")
                return cursor.fetchone()[0]
    except ProgrammingError:
        prefix = f"ARP-{date.today().year}-"
        existing = list(
            Project.objects.filter(project_code__istartswith=prefix).values_list("project_code", flat=True)
        )
        return _from_taken(date.today().year, existing)


def _from_taken(year: int, taken: list[str]) -> str:
    prefix = f"ARP-{year}-"
    used = []
    for value in taken:
        tail = str(value or "")[len(prefix) :]
        if str(value or "").upper().startswith(prefix) and tail.isdigit():
            used.append(int(tail))
    return f"{prefix}{(max(used) if used else 0) + 1:04d}"


def save_project(
    *,
    actor,
    code: str,
    title: str,
    abstract: str,
    objectives: str,
    investigator,
    department,
    research_area,
    priority: str,
    start_date,
    end_date,
) -> Project:
    title = title.strip()
    if not title:
        raise ProjectError("The project title is required.")
    if len(title) > 300:
        raise ProjectError("The title must be 300 characters or fewer.")
    if investigator is None:
        raise ProjectError("Choose the principal investigator.")
    if start_date and end_date and end_date < start_date:
        raise ProjectError("The end date cannot be earlier than the start date.")
    if priority not in {choice for choice, _label in Project.Priority.choices}:
        priority = Project.Priority.MEDIUM
    try:
        with transaction.atomic():
            project = Project.objects.create(
                project_code=code,
                title=title,
                abstract=abstract.strip() or None,
                objectives=objectives.strip() or None,
                status=Project.Status.DRAFT,
                priority=priority,
                principal_investigator=investigator,
                department=department or investigator.department,
                research_area=research_area,
                start_date=start_date,
                end_date=end_date,
                progress_percent=0,
                keywords=[],
                created_by=actor,
                custom_attributes={},
            )
            ProjectMember.objects.create(
                project=project,
                researcher=investigator,
                member_role=ProjectMember.MemberRole.PRINCIPAL_INVESTIGATOR,
                responsibility="Principal investigator",
            )
    except IntegrityError as exc:
        raise ProjectError("That project could not be saved. Check the dates and try again.") from exc
    return project


def visible_projects(account, roles):
    """Projects this account is allowed to open."""
    records = Project.objects.select_related("principal_investigator", "department").order_by("-updated_at")
    if can_view_project(roles=roles, is_member=False, is_pi=False):
        return records
    if account is None:
        return records.none()
    return records.filter(
        Q(principal_investigator__user=account) | Q(members__researcher__user=account)
    ).distinct()


def project_access(project, account, roles) -> dict:
    researcher = Researcher.objects.filter(user=account).first() if account else None
    is_pi = bool(researcher and project.principal_investigator_id == researcher.researcher_id)
    membership = None
    if researcher is not None:
        membership = ProjectMember.objects.filter(project=project, researcher=researcher).first()
    is_member = membership is not None or is_pi
    membership_role = membership.member_role if membership is not None else None
    return {
        "researcher": researcher,
        "can_view": can_view_project(roles=roles, is_member=is_member, is_pi=is_pi),
        "can_edit": can_edit_project(
            roles=roles,
            is_member=is_member,
            membership_role=membership_role,
            is_pi=is_pi,
        ),
    }
