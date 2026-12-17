"""Upload a research paper and record a supervisor or reviewer decision.

The active upload policy (formats and megabyte limit) is the rule a reviewer
sets. File type is checked from the bytes, not from the file name alone.
The database trigger research.fn_apply_paper_review moves the submission from
submitted to approved or rejected. This module sends the feedback email.
"""

from __future__ import annotations

import hashlib
import re
import uuid
import zipfile
from io import BytesIO
from pathlib import Path

from django.conf import settings
from django.core.mail import send_mail
from django.db import DatabaseError, IntegrityError
from django.utils import timezone

from core.models import Notification, PaperReview, PaperSubmission, UploadPolicy, User
from core.permissions import ETHICS_REVIEWER, REPORT_REVIEWER, REVIEW_ROLES, SUPERVISOR

STANDARD_EXTENSIONS = ("pdf", "doc", "docx", "xls", "xlsx", "csv")
EXTRA_EXTENSIONS = ("txt", "png", "jpg", "jpeg", "ppt", "pptx", "zip")
ALLOWED_EXTENSIONS = STANDARD_EXTENSIONS + EXTRA_EXTENSIONS

_EXT_RE = re.compile(r"^[a-z0-9]{2,8}$")
_OLE = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"
_MIME = {
    "pdf": "application/pdf",
    "doc": "application/msword",
    "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls": "application/vnd.ms-excel",
    "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "csv": "text/csv",
    "txt": "text/plain",
    "png": "image/png",
    "jpg": "image/jpeg",
    "jpeg": "image/jpeg",
    "ppt": "application/vnd.ms-powerpoint",
    "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "zip": "application/zip",
}


class PaperError(Exception):
    """A rule the user can correct on the form."""


class PaperConflict(Exception):
    """Someone else updated the submission before this decision was saved."""

    def __init__(self, submission: PaperSubmission):
        self.submission = submission
        super().__init__("Someone else just updated this submission.")


def active_policy() -> UploadPolicy:
    policy = UploadPolicy.objects.filter(is_active=True).order_by("-policy_id").first()
    if policy is None:
        raise PaperError("No upload rule is active. A supervisor or reviewer needs to set one.")
    return policy


def parse_extensions(selected: list[str], extra: str) -> list[str]:
    """Keep only known extensions, in a stable order."""
    found: set[str] = set()
    for item in list(selected) + re.split(r"[\s,]+", extra.lower()):
        token = item.strip().lstrip(".")
        if token in ALLOWED_EXTENSIONS:
            found.add(token)
    if not found:
        raise PaperError("Choose at least one file format.")
    return [ext for ext in ALLOWED_EXTENSIONS if ext in found]


def inspect_upload(filename: str, content: bytes, *, allowed: set[str], max_bytes: int) -> dict:
    """Reject a file whose extension, size, or contents break the active rule."""
    if not content:
        raise PaperError("The file is empty.")
    if len(content) > max_bytes:
        raise PaperError(f"The file is larger than the {max_bytes // (1024 * 1024)} MB limit.")
    extension = _extension(filename)
    if extension not in allowed:
        allowed_list = ", ".join(sorted(allowed))
        raise PaperError(f"That format is not accepted. Allowed formats: {allowed_list}.")
    if not _matches(extension, content):
        raise PaperError(
            f"The file contents are not a {extension} document. The name and the contents must agree."
        )
    return {
        "file_name": _safe_name(filename),
        "mime_type": _MIME[extension],
        "file_size_bytes": len(content),
        "checksum_sha256": hashlib.sha256(content).hexdigest(),
        "extension": extension,
    }


def read_upload(uploaded, max_bytes: int) -> bytes:
    total = 0
    chunks: list[bytes] = []
    for chunk in uploaded.chunks():
        total += len(chunk)
        if total > max_bytes:
            raise PaperError(f"The file is larger than the {max_bytes // (1024 * 1024)} MB limit.")
        chunks.append(chunk)
    return b"".join(chunks)


def save_policy(*, extensions: list[str], max_size_mb: int, editor: User | None) -> UploadPolicy:
    if not 1 <= max_size_mb <= 100:
        raise PaperError("The size limit must be between 1 and 100 MB.")
    policy = active_policy()

    def operation():
        locked = UploadPolicy.objects.select_for_update().get(pk=policy.pk)
        locked.allowed_extensions = extensions
        locked.max_size_mb = max_size_mb
        locked.set_by = editor
        locked.save(update_fields=["allowed_extensions", "max_size_mb", "set_by", "updated_at"])
        return locked

    return _commit(operation, editor)


def save_submission(
    *,
    title: str,
    summary: str,
    filename: str,
    content: bytes,
    submitter: User,
    client_token: uuid.UUID,
) -> PaperSubmission:
    title = title.strip()
    if not title:
        raise PaperError("Give the paper a title.")
    if len(title) > 300:
        raise PaperError("The title must be 300 characters or fewer.")
    existing = PaperSubmission.objects.filter(client_token=client_token).first()
    if existing is not None:
        return existing
    policy = active_policy()
    checked = inspect_upload(
        filename,
        content,
        allowed=set(policy.allowed_extensions),
        max_bytes=policy.max_size_mb * 1024 * 1024,
    )
    relative, created_new = _write_file(checked["checksum_sha256"], checked["file_name"], content)

    def operation():
        again = PaperSubmission.objects.filter(client_token=client_token).first()
        if again is not None:
            return again
        version = (
            PaperSubmission.objects.filter(submitted_by=submitter, title__iexact=title).count() + 1
        )
        return PaperSubmission.objects.create(
            title=title,
            summary=summary.strip() or None,
            status=PaperSubmission.Status.SUBMITTED,
            version_no=version,
            file_name=checked["file_name"],
            stored_path=relative,
            mime_type=checked["mime_type"],
            file_size_bytes=checked["file_size_bytes"],
            checksum_sha256=checked["checksum_sha256"],
            client_token=client_token,
            submitted_by=submitter,
            policy=policy,
        )

    try:
        return _commit(operation, submitter)
    except IntegrityError:
        if created_new:
            _delete_file(relative)
        existing = PaperSubmission.objects.filter(client_token=client_token).first()
        if existing is not None:
            return existing
        raise
    except Exception:
        if created_new:
            _delete_file(relative)
        raise


def decide_submission(
    *,
    submission_id: int,
    reviewer: User,
    roles: set[str],
    decision: str,
    comments: str,
    corrections: str,
    row_version: int,
    detail_url: str,
    feedback_user: User | None = None,
) -> PaperReview:
    """Accept or reject a paper and email the status plus where to correct."""
    comments = comments.strip()
    corrections = corrections.strip()
    if decision not in {PaperReview.Decision.APPROVED, PaperReview.Decision.REJECTED}:
        raise PaperError("Choose accept or reject.")
    if not comments:
        raise PaperError("Write the feedback the other person should read.")
    if len(comments) > 4000 or len(corrections) > 4000:
        raise PaperError("Feedback and corrections must each be 4000 characters or fewer.")
    if decision == PaperReview.Decision.REJECTED and not corrections:
        raise PaperError("Write where the other person should correct the paper.")
    if not (roles & REVIEW_ROLES):
        raise PaperError("Your role cannot accept or reject a paper.")
    if SUPERVISOR in roles and REPORT_REVIEWER not in roles and ETHICS_REVIEWER not in roles:
        reviewer_role = PaperReview.ReviewerRole.SUPERVISOR
    else:
        reviewer_role = PaperReview.ReviewerRole.REVIEWER

    def operation():
        locked = PaperSubmission.objects.select_for_update().select_related("submitted_by").get(pk=submission_id)
        if locked.row_version != row_version:
            raise PaperConflict(locked)
        if locked.status != PaperSubmission.Status.SUBMITTED:
            raise PaperError(f"This submission is already {locked.status}.")
        if locked.submitted_by_id == reviewer.user_id:
            if feedback_user is None or feedback_user.user_id == reviewer.user_id:
                raise PaperError("Choose the other person who should see this decision and where to correct.")
            recipient = feedback_user
        else:
            recipient = locked.submitted_by
        review = PaperReview.objects.create(
            submission=locked,
            reviewer=reviewer,
            reviewer_role=reviewer_role,
            decision=decision,
            comments=comments,
            corrections=corrections or None,
            feedback_user=recipient,
            email_sent_at=timezone.now(),
        )
        verdict = "accepted" if decision == PaperReview.Decision.APPROVED else "rejected"
        note = corrections or comments
        Notification.objects.create(
            user=recipient,
            title=f"Paper {verdict}",
            message=f'"{locked.title}" was {verdict}. Where to correct: {note[:500]}',
            notification_type="paper_review",
            entity_type="paper_submission",
            entity_id=locked.submission_id,
        )
        send_feedback(
            submission=locked,
            reviewer=reviewer,
            reviewer_role=reviewer_role,
            decision=decision,
            comments=comments,
            corrections=corrections,
            recipient=recipient,
            detail_url=detail_url,
        )
        return review

    try:
        return _commit(operation, reviewer)
    except PaperSubmission.DoesNotExist as exc:
        raise PaperError("That submission no longer exists.") from exc
    except DatabaseError as exc:
        text = str(exc)
        if "already" in text:
            raise PaperError(text.split("\n", 1)[0]) from exc
        raise


def send_feedback(*, submission, reviewer, reviewer_role, decision, comments, corrections, recipient, detail_url) -> None:
    verdict = "accepted" if decision == "approved" else "rejected"
    role_label = "supervisor" if reviewer_role == "supervisor" else "reviewer"
    correction_block = f"Where to correct:\n{corrections}\n\n" if corrections else ""
    send_mail(
        subject=f'"{submission.title}" was {verdict}',
        message=(
            f'"{submission.title}" was {verdict} by {reviewer.username} ({role_label}).\n\n'
            f"{correction_block}"
            f"Feedback:\n{comments}\n\n"
            f"Open the paper to see the status: {detail_url}\n"
        ),
        from_email=settings.DEFAULT_FROM_EMAIL,
        recipient_list=[recipient.email],
        fail_silently=False,
    )


def stored_file(submission: PaperSubmission) -> Path:
    root = Path(settings.MEDIA_ROOT).resolve()
    path = (root / submission.stored_path).resolve()
    if not path.is_relative_to(root):
        raise PaperError("The stored file path is not valid.")
    return path


def _commit(operation, actor: User | None):
    from core.transactions import run_in_transaction

    user_id = None if actor is None else actor.user_id
    try:
        return run_in_transaction(operation, audit_user_id=user_id)
    except PaperError:
        raise
    except PaperConflict:
        raise


def _extension(filename: str) -> str:
    name = _safe_name(filename).lower()
    if "." not in name:
        raise PaperError("The file needs an extension such as .pdf or .docx.")
    extension = name.rsplit(".", 1)[1]
    if not _EXT_RE.match(extension):
        raise PaperError("That file extension is not recognised.")
    return extension


def _safe_name(filename: str) -> str:
    base = Path(filename.replace("\x00", "")).name
    cleaned = re.sub(r"[^A-Za-z0-9._ -]", "_", base).strip("._ ")
    return (cleaned or "upload")[:180]


def _matches(extension: str, content: bytes) -> bool:
    if content.startswith(b"MZ") or content.startswith(b"\x7fELF"):
        return False
    if extension == "pdf":
        return content.startswith(b"%PDF-")
    if extension in {"doc", "xls", "ppt"}:
        return content.startswith(_OLE)
    if extension == "docx":
        return _zip_has(content, "word/")
    if extension == "xlsx":
        return _zip_has(content, "xl/")
    if extension == "pptx":
        return _zip_has(content, "ppt/")
    if extension == "png":
        return content.startswith(b"\x89PNG\r\n\x1a\n")
    if extension in {"jpg", "jpeg"}:
        return content.startswith(b"\xff\xd8\xff")
    if extension == "zip":
        return content.startswith(b"PK\x03\x04")
    if extension in {"csv", "txt"}:
        return _looks_like_text(content) and not _known_binary(content)
    return False


def _known_binary(content: bytes) -> bool:
    return content.startswith((b"%PDF-", _OLE, b"PK\x03\x04", b"\x89PNG", b"\xff\xd8\xff"))


def _looks_like_text(content: bytes) -> bool:
    sample = content[:8192]
    if b"\x00" in sample:
        return False
    try:
        sample.decode("utf-8")
    except UnicodeDecodeError:
        try:
            sample.decode("latin-1")
        except UnicodeDecodeError:
            return False
    return True


def _zip_has(content: bytes, marker: str) -> bool:
    if not content.startswith(b"PK\x03\x04"):
        return False
    try:
        with zipfile.ZipFile(BytesIO(content)) as archive:
            return any(marker in name for name in archive.namelist())
    except zipfile.BadZipFile:
        return False


def _write_file(checksum: str, file_name: str, content: bytes) -> tuple[str, bool]:
    relative = Path("papers") / checksum[:2] / f"{checksum}_{file_name}"
    path = Path(settings.MEDIA_ROOT) / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    created_new = not path.exists()
    path.write_bytes(content)
    return relative.as_posix(), created_new


def _delete_file(relative: str) -> None:
    path = Path(settings.MEDIA_ROOT) / relative
    if path.is_file():
        path.unlink()


def replace_roles(account: User, names: list[str], assigned_by_id: int | None) -> None:
    """Replace the research roles on an account with the checked set."""
    from core.models import Role, UserRole

    wanted = list(Role.objects.filter(role_name__in=names))
    wanted_ids = {role.role_id for role in wanted}
    UserRole.objects.filter(user=account).exclude(role_id__in=wanted_ids).delete()
    current = set(UserRole.objects.filter(user=account).values_list("role_id", flat=True))
    for role in wanted:
        if role.role_id not in current:
            UserRole.objects.create(
                user=account,
                role=role,
                assigned_by_id=assigned_by_id,
            )
