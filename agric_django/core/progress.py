"""Recent changes a supervisor or reviewer can watch."""

from __future__ import annotations

from django.db.models import Q

from core.models import (
    PaperReview,
    PaperSubmission,
    Project,
    ProjectStatusHistory,
    TaskHistory,
    UserRole,
)
from core.permissions import can_see_all_progress


def recent_changes(account, roles: set[str], limit: int = 30) -> list[dict]:
    """Uploads, reviews, project progress, task updates, and role grants."""
    see_all = can_see_all_progress(roles=roles)
    events: list[dict] = []
    events.extend(_papers(account, see_all, limit))
    events.extend(_reviews(account, see_all, limit))
    if see_all:
        events.extend(_projects(limit))
        events.extend(_project_status(limit))
        events.extend(_tasks(limit))
        events.extend(_grants(limit))
    elif account is not None:
        events.extend(_grants(limit, user_id=account.user_id))
    events.sort(key=lambda item: item["when"], reverse=True)
    return events[:limit]


def _papers(account, see_all: bool, limit: int) -> list[dict]:
    query = PaperSubmission.objects.select_related("submitted_by")
    if not see_all:
        if account is None:
            return []
        query = query.filter(submitted_by=account)
    rows = []
    for paper in query.order_by("-created_at")[:limit]:
        rows.append(
            {
                "when": paper.created_at,
                "kind": "upload",
                "title": f'{paper.submitted_by.username} uploaded "{paper.title}"',
                "detail": f"Status: {paper.status.replace('_', ' ')}",
                "href_name": "paper_detail",
                "href_arg": paper.submission_id,
            }
        )
    return rows


def _reviews(account, see_all: bool, limit: int) -> list[dict]:
    query = PaperReview.objects.select_related("reviewer", "submission")
    if not see_all:
        if account is None:
            return []
        query = query.filter(Q(submission__submitted_by=account) | Q(reviewer=account))
    rows = []
    for review in query.order_by("-decided_at")[:limit]:
        verdict = "accepted" if review.decision == "approved" else "rejected"
        detail = review.comments
        if review.corrections:
            detail = f"Where to correct: {review.corrections}"
        rows.append(
            {
                "when": review.decided_at,
                "kind": "review",
                "title": f'{review.reviewer.username} marked "{review.submission.title}" {verdict}',
                "detail": detail,
                "href_name": "paper_detail",
                "href_arg": review.submission_id,
            }
        )
    return rows


def _projects(limit: int) -> list[dict]:
    rows = []
    for project in Project.objects.order_by("-updated_at")[:limit]:
        rows.append(
            {
                "when": project.updated_at,
                "kind": "project",
                "title": f"{project.project_code} · {project.title}",
                "detail": f"{project.status.replace('_', ' ')} · {project.progress_percent}% complete",
                "href_name": "projects",
                "href_arg": None,
            }
        )
    return rows


def _project_status(limit: int) -> list[dict]:
    rows = []
    history = ProjectStatusHistory.objects.select_related("project", "changed_by").order_by("-changed_at")[:limit]
    for row in history:
        actor = row.changed_by.username if row.changed_by_id else "The system"
        rows.append(
            {
                "when": row.changed_at,
                "kind": "project",
                "title": f"{actor} moved {row.project.project_code} to {row.to_status.replace('_', ' ')}",
                "detail": row.reason or "",
                "href_name": "projects",
                "href_arg": None,
            }
        )
    return rows


def _tasks(limit: int) -> list[dict]:
    rows = []
    history = TaskHistory.objects.select_related("activity", "changed_by").order_by("-created_at")[:limit]
    for row in history:
        actor = row.changed_by.username if row.changed_by_id else "Someone"
        progress = f"{row.progress_percent}%" if row.progress_percent is not None else row.new_status
        rows.append(
            {
                "when": row.created_at,
                "kind": "task",
                "title": f"{actor} updated “{row.activity.title}”",
                "detail": f"{row.new_status.replace('_', ' ')} · {progress}",
                "href_name": "tasks",
                "href_arg": None,
            }
        )
    return rows


def _grants(limit: int, user_id: int | None = None) -> list[dict]:
    query = UserRole.objects.select_related("user", "role", "assigned_by")
    if user_id is not None:
        query = query.filter(user_id=user_id)
    rows = []
    for grant in query.order_by("-assigned_at")[:limit]:
        actor = grant.assigned_by.username if grant.assigned_by_id else "An administrator"
        label = grant.role.role_name.replace("_", " ")
        rows.append(
            {
                "when": grant.assigned_at,
                "kind": "access",
                "title": f"{actor} granted {label} to {grant.user.username}",
                "detail": "This account can use the rights for that role.",
                "href_name": "access",
                "href_arg": None,
            }
        )
    return rows
