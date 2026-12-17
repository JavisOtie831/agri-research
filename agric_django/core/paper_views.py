"""Pages for uploading a paper and recording approval or rejection."""

from __future__ import annotations

import uuid
from smtplib import SMTPException

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.core.exceptions import PermissionDenied
from django.core.mail import BadHeaderError
from django.db.models import Q
from django.http import FileResponse, Http404
from django.shortcuts import get_object_or_404, redirect, render
from django.urls import reverse
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.models import PaperSubmission, Role, User, UserRole
from core.papers import (
    EXTRA_EXTENSIONS,
    STANDARD_EXTENSIONS,
    PaperConflict,
    PaperError,
    active_policy,
    decide_submission,
    parse_extensions,
    read_upload,
    save_policy,
    save_submission,
    stored_file,
)
from core.permissions import (
    REVIEW_ROLES,
    can_review_paper,
    can_set_upload_policy,
    can_submit_paper,
    role_names,
)

ROLE_LABELS = {
    "super_admin": "Super admin",
    "research_director": "Research director / committee",
    "supervisor": "Supervisor",
    "principal_investigator": "Principal investigator",
    "researcher": "Researcher",
    "finance_officer": "Finance officer",
    "ethics_reviewer": "Ethics reviewer",
    "report_reviewer": "Reviewer",
    "external_collaborator": "External collaborator",
}


def role_choices():
    roles = list(Role.objects.order_by("role_name"))
    for role in roles:
        role.label = ROLE_LABELS.get(role.role_name, role.role_name)
    return roles


def assigned_role_names(account) -> set[str]:
    return set(
        UserRole.objects.filter(user=account).values_list("role__role_name", flat=True)
    )


@login_required
@require_http_methods(["GET", "POST"])
def paper_list(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    policy = _policy_or_none()
    upload_error = ""
    policy_error = ""
    if request.method == "POST" and account is not None:
        action = request.POST.get("action")
        if action == "policy":
            policy_error = _save_policy(request, account, roles)
            policy = _policy_or_none()
        elif action == "upload":
            upload_error = _save_upload(request, account, roles)
            if upload_error is None:
                return redirect("papers")
    return render(
        request,
        "core/paper_list.html",
        {
            "account": account,
            "roles": roles,
            "policy": policy,
            "standard_extensions": STANDARD_EXTENSIONS,
            "extra_extensions": EXTRA_EXTENSIONS,
            "can_submit": account is not None and _may_upload(roles),
            "can_review": account is not None and can_review_paper(roles=roles, is_owner=False),
            "can_set_policy": account is not None and can_set_upload_policy(roles=roles),
            "submissions": _visible(account, roles),
            "upload_error": upload_error,
            "policy_error": policy_error,
            "client_token": request.POST.get("client_token") or uuid.uuid4(),
            "draft_title": request.POST.get("title", ""),
            "draft_summary": request.POST.get("summary", ""),
        },
    )


@login_required
@require_http_methods(["GET", "POST"])
def paper_detail(request, submission_id):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    submission = _visible_one(account, roles, submission_id)
    review_error = ""
    is_owner = account is not None and submission.submitted_by_id == account.user_id
    can_decide = account is not None and bool(roles & REVIEW_ROLES) and submission.status == PaperSubmission.Status.SUBMITTED
    if request.method == "POST":
        if not can_decide:
            raise PermissionDenied
        feedback_user = None
        feedback_id = request.POST.get("feedback_user")
        if feedback_id:
            feedback_user = get_object_or_404(User, pk=feedback_id, is_active=True)
        try:
            review = decide_submission(
                submission_id=submission.submission_id,
                reviewer=account,
                roles=roles,
                decision=request.POST.get("decision", ""),
                comments=request.POST.get("comments", ""),
                corrections=request.POST.get("corrections", ""),
                row_version=int(request.POST.get("row_version") or 0),
                detail_url=request.build_absolute_uri(
                    reverse("paper_detail", args=[submission.submission_id])
                ),
                feedback_user=feedback_user,
            )
        except PaperConflict as exc:
            return render(
                request,
                "core/conflict.html",
                {"submission": exc.submission},
                status=409,
            )
        except (PaperError, ValueError) as exc:
            review_error = str(exc)
        except (OSError, SMTPException, BadHeaderError):
            review_error = "The decision was not saved because the message could not be sent."
        else:
            messages.success(
                request,
                f"The status was saved and sent to {review.feedback_user.email}.",
            )
            return redirect("paper_detail", submission_id=submission.submission_id)
        submission.refresh_from_db()
    return render(
        request,
        "core/paper_detail.html",
        {
            "submission": submission,
            "reviews": submission.reviews.select_related("reviewer", "feedback_user"),
            "can_decide": can_decide,
            "is_owner": is_owner,
            "recipients": User.objects.filter(is_active=True).exclude(pk=account.user_id).order_by("username") if account else [],
            "review_error": review_error,
        },
    )


@login_required
def paper_download(request, submission_id):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    submission = _visible_one(account, roles, submission_id)
    path = stored_file(submission)
    if not path.is_file():
        raise Http404("The file is no longer stored.")
    return FileResponse(path.open("rb"), as_attachment=True, filename=submission.file_name)


def _save_policy(request, account, roles) -> str:
    if not can_set_upload_policy(roles=roles):
        return "Your role cannot change the upload rule."
    try:
        extensions = parse_extensions(request.POST.getlist("extensions"), request.POST.get("extra", ""))
        save_policy(
            extensions=extensions,
            max_size_mb=int(request.POST.get("max_size_mb") or 0),
            editor=account,
        )
    except (PaperError, ValueError) as exc:
        return str(exc)
    messages.success(request, "The upload rule was saved. New papers must follow it.")
    return ""


def _may_upload(roles: set[str]) -> bool:
    """Researchers upload. An account with no role yet can upload too."""
    if can_submit_paper(roles=roles):
        return True
    return not roles


def _save_upload(request, account, roles):
    if not _may_upload(roles):
        return "Your role cannot upload a research paper."
    uploaded = request.FILES.get("paper")
    if uploaded is None:
        return "Choose a file to upload."
    try:
        token = uuid.UUID(request.POST.get("client_token", ""))
        policy = active_policy()
        content = read_upload(uploaded, policy.max_size_mb * 1024 * 1024)
        saved = save_submission(
            title=request.POST.get("title", ""),
            summary=request.POST.get("summary", ""),
            filename=uploaded.name,
            content=content,
            submitter=account,
            client_token=token,
        )
    except (PaperError, ValueError) as exc:
        return str(exc)
    messages.success(request, f'"{saved.title}" was uploaded and is waiting for review.')
    return None


def _policy_or_none():
    try:
        return active_policy()
    except PaperError:
        return None


def _visible(account, roles):
    if account is None:
        return PaperSubmission.objects.none()
    query = PaperSubmission.objects.select_related("submitted_by")
    if can_set_upload_policy(roles=roles) or can_review_paper(roles=roles, is_owner=False):
        if roles & {"super_admin", "research_director"}:
            return query
        return query.filter(
            Q(status=PaperSubmission.Status.SUBMITTED)
            | Q(submitted_by=account)
            | Q(reviews__reviewer=account)
            | Q(reviews__feedback_user=account)
        ).distinct()
    if _may_upload(roles):
        return query.filter(Q(submitted_by=account) | Q(reviews__feedback_user=account)).distinct()
    return query.none()


def _visible_one(account, roles, submission_id) -> PaperSubmission:
    submission = get_object_or_404(_visible(account, roles), pk=submission_id)
    return submission
