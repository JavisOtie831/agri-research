"""Grant research roles and show the changes those roles can review."""

from django.contrib import messages
from django.contrib.auth.decorators import login_required
from django.shortcuts import get_object_or_404, redirect, render
from django.views.decorators.http import require_http_methods

from core.access import research_account_for
from core.models import User
from core.paper_views import ROLE_LABELS, assigned_role_names, role_choices
from core.papers import replace_roles
from core.permissions import REVIEW_ROLES, can_review_paper, can_see_all_progress, role_names
from core.progress import recent_changes
from core.transactions import run_in_transaction
from core.views import staff_required


def _actor_id(request):
    account = research_account_for(request.user)
    return None if account is None else account.user_id


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def access_page(request):
    actor = research_account_for(request.user)
    if request.method == "POST":
        target = get_object_or_404(User, pk=request.POST.get("user_id"))
        names = request.POST.getlist("roles")
        if request.POST.get("grant_review") == "1" and actor is not None:
            target = actor
            names = sorted(assigned_role_names(actor) | {"supervisor", "report_reviewer"})

        def operation():
            replace_roles(target, names, _actor_id(request))
            return target

        saved = run_in_transaction(operation, audit_user_id=_actor_id(request))
        if hasattr(request.user, "_arpms_roles"):
            del request.user._arpms_roles
        labels = ", ".join(ROLE_LABELS.get(name, name) for name in names) or "no roles"
        messages.success(request, f"Rights for {saved.username} are now: {labels}.")
        return redirect("access")
    accounts = []
    for account in User.objects.order_by("username"):
        accounts.append({"account": account, "roles": assigned_role_names(account)})
    roles = role_names(request.user)
    return render(
        request,
        "core/access.html",
        {
            "accounts": accounts,
            "role_choices": role_choices(),
            "actor": actor,
            "can_review": actor is not None and can_review_paper(roles=roles, is_owner=False),
            "sees_all": can_see_all_progress(roles=roles),
        },
    )


@login_required
@staff_required
def progress_page(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    return render(
        request,
        "core/progress.html",
        {
            "changes": recent_changes(account, roles),
            "sees_all": can_see_all_progress(roles=roles),
            "can_review": account is not None and bool(roles & REVIEW_ROLES),
        },
    )


@login_required
@staff_required
def progress_feed(request):
    account = research_account_for(request.user)
    roles = role_names(request.user)
    return render(
        request,
        "core/progress_feed.html",
        {"changes": recent_changes(account, roles)},
    )
