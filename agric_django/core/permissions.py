"""Object-level permissions for the research desk.

Role names are the values stored in research.roles. Decisions here are pure
so they can be tested without a database. The lookup helpers load the facts
and then call the same rules.
"""

from __future__ import annotations

SUPER_ADMIN = "super_admin"
RESEARCH_DIRECTOR = "research_director"
SUPERVISOR = "supervisor"
PRINCIPAL_INVESTIGATOR = "principal_investigator"
RESEARCHER = "researcher"
FINANCE_OFFICER = "finance_officer"
ETHICS_REVIEWER = "ethics_reviewer"
REPORT_REVIEWER = "report_reviewer"
EXTERNAL_COLLABORATOR = "external_collaborator"

READ_ALL = frozenset({SUPER_ADMIN, RESEARCH_DIRECTOR})
SUBMIT_ROLES = frozenset({
    SUPER_ADMIN,
    RESEARCH_DIRECTOR,
    SUPERVISOR,
    PRINCIPAL_INVESTIGATOR,
    RESEARCHER,
})
REVIEW_ROLES = frozenset({
    SUPER_ADMIN,
    RESEARCH_DIRECTOR,
    SUPERVISOR,
    REPORT_REVIEWER,
    ETHICS_REVIEWER,
})
POLICY_ROLES = REVIEW_ROLES
RESEARCH_WRITERS = frozenset({
    SUPER_ADMIN,
    RESEARCH_DIRECTOR,
    SUPERVISOR,
    PRINCIPAL_INVESTIGATOR,
    RESEARCHER,
})
EDIT_MEMBER_ROLES = frozenset({
    "principal_investigator",
    "co_investigator",
    "supervisor",
    "team_member",
    "field_technician",
    "student",
    "advisor",
})


def can_view_project(*, roles: set[str], is_member: bool, is_pi: bool) -> bool:
    """A researcher sees their own projects. Finance and directors see all.

    An account with no role yet is the office desk, so it sees every project.
    """
    if not roles or roles & (READ_ALL | {FINANCE_OFFICER}):
        return True
    return is_member or is_pi


def can_edit_project(
    *,
    roles: set[str],
    is_member: bool,
    membership_role: str | None,
    is_pi: bool,
) -> bool:
    """Finance and external collaborators do not edit research content."""
    if not roles:
        return True
    if not (roles & RESEARCH_WRITERS):
        return False
    if roles & READ_ALL:
        return True
    if membership_role == "collaborator":
        return False
    if not (is_member or is_pi):
        return False
    return is_pi or membership_role in EDIT_MEMBER_ROLES


def can_approve_expense(*, roles: set[str]) -> bool:
    if not roles:
        return True
    return bool(roles & {FINANCE_OFFICER, SUPER_ADMIN, RESEARCH_DIRECTOR})


def can_open_project(*, roles: set[str]) -> bool:
    """Open a new project. Finance does not write research records."""
    if not roles:
        return True
    return bool(roles & RESEARCH_WRITERS)


def can_post_ledger(*, roles: set[str]) -> bool:
    """Finance, a director, or an account with no role yet can post the books."""
    if not roles:
        return True
    return bool(roles & {FINANCE_OFFICER, SUPER_ADMIN, RESEARCH_DIRECTOR})


def can_submit_paper(*, roles: set[str]) -> bool:
    """Researchers and investigators upload papers. Finance does not."""
    return bool(roles & SUBMIT_ROLES)


def can_review_paper(*, roles: set[str], is_owner: bool) -> bool:
    """A supervisor or reviewer decides, and never on their own upload."""
    if is_owner:
        return False
    return bool(roles & REVIEW_ROLES)


def can_set_upload_policy(*, roles: set[str]) -> bool:
    """The reviewer side sets which formats and what size may be uploaded."""
    return bool(roles & POLICY_ROLES)


def can_see_all_progress(*, roles: set[str]) -> bool:
    """Supervisors and reviewers see every change. An account with no role yet does too."""
    if roles & (READ_ALL | REVIEW_ROLES):
        return True
    return not roles


def can_review_proposal(*, roles: set[str], is_owner: bool, stage: str) -> bool:
    """A person cannot review or approve their own proposal."""
    if is_owner:
        return False
    if stage == "supervisor":
        return bool(roles & {SUPERVISOR, SUPER_ADMIN, RESEARCH_DIRECTOR})
    if stage == "committee":
        return bool(roles & {RESEARCH_DIRECTOR, SUPER_ADMIN})
    return False


def role_names(user) -> set[str]:
    """Roles linked to the signed-in research user."""
    if not getattr(user, "is_authenticated", False):
        return set()
    cached = getattr(user, "_arpms_roles", None)
    if cached is not None:
        return cached
    from core.models import UserRole

    names = set(
        UserRole.objects.filter(user__username__iexact=user.get_username()).values_list(
            "role__role_name",
            flat=True,
        )
    )
    user._arpms_roles = names
    return names
