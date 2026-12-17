from django.contrib import messages
from django.contrib.auth import get_user_model, login, logout, update_session_auth_hash
from django.contrib.auth.decorators import login_required, user_passes_test
from django.contrib.auth.forms import AuthenticationForm
from django.contrib.auth.hashers import make_password
from django.core.mail import BadHeaderError
from django.core.paginator import Paginator
from django.db import IntegrityError
from django.db.models import Count, Q
from django.shortcuts import get_object_or_404, redirect, render
from django.urls import reverse
from django.views.decorators.http import require_http_methods, require_POST
from smtplib import SMTPException

from core.access import (
    clear_password_gate,
    mark_password_temporary,
    must_change_password,
    research_account_for,
    send_welcome,
    temporary_password,
)
from core.auth_backend import sync_django_user
from core.desk import MODULES
from core.forms import PasswordCodeForm, ResearchUserForm, SetPasswordForm
from core.paper_views import assigned_role_names, role_choices
from core.papers import replace_roles
from core.masking import mask_email
from core.models import (
    Activity,
    Budget,
    Experiment,
    PaperSubmission,
    Project,
    Publication,
    Report,
    Researcher,
    User,
)
from core.permissions import REVIEW_ROLES, can_see_all_progress, role_names
from core.progress import recent_changes
from core.otp import PURPOSE_CHANGE, PURPOSE_RESET, consume_otp, issue_otp
from core.transactions import run_in_transaction

staff_required = user_passes_test(lambda user: user.is_authenticated and user.is_staff)


def _client_ip(request):
    forwarded = request.META.get("HTTP_X_FORWARDED_FOR")
    if forwarded:
        return forwarded.split(",")[0].strip()
    return request.META.get("REMOTE_ADDR")


def _audit_user_id(request):
    match = (
        User.objects.filter(username__iexact=request.user.get_username())
        .only("user_id")
        .first()
    )
    return None if match is None else match.user_id


def _write(request, operation):
    return run_in_transaction(
        operation,
        audit_user_id=_audit_user_id(request),
        client_ip=_client_ip(request),
    )


def _account_taken(form, exc):
    text = str(exc)
    if "uq_users_email_lower" in text:
        form.add_error("email", "That email is already in use.")
    elif "uq_users_username_lower" in text:
        form.add_error("username", "That username is already in use.")
    else:
        form.add_error(None, "That username or email is already in use.")


def _home_for(user):
    if must_change_password(user):
        return redirect("password_first")
    return redirect("dashboard")


@require_http_methods(["GET", "POST"])
def login_view(request):
    if request.user.is_authenticated and request.user.is_staff:
        return _home_for(request.user)
    form = AuthenticationForm(request, data=request.POST or None)
    if request.method == "POST" and form.is_valid():
        user = form.get_user()
        if not user.is_staff:
            form.add_error(None, "This account cannot open the dashboard.")
        else:
            login(request, user)
            return _home_for(user)
    return render(request, "core/login.html", {"form": form})


@require_POST
def logout_view(request):
    logout(request)
    return redirect("login")


def _status_chart(model, choices):
    tallies = {
        row["status"]: row["total"]
        for row in model.objects.values("status").annotate(total=Count("pk"))
    }
    labels = [str(label) for _value, label in choices]
    values = [tallies.get(value, 0) for value, _label in choices]
    if sum(values) == 0:
        return {"labels": ["Nothing recorded yet"], "values": [1], "empty": True}
    return {"labels": labels, "values": values, "empty": False}


@login_required
@staff_required
def dashboard(request):
    recent_users = User.objects.order_by("-created_at")[:6]
    account = research_account_for(request.user)
    roles = role_names(request.user)
    user_count = User.objects.count()
    active_user_count = User.objects.filter(is_active=True).count()
    researcher_count = Researcher.objects.count()
    project_count = Project.objects.count()
    experiment_count = Experiment.objects.count()
    task_count = Activity.objects.count()
    budget_count = Budget.objects.count()
    report_count = Report.objects.count()
    publication_count = Publication.objects.count()
    proposal_count = Project.objects.filter(
        status__in=("draft", "submitted", "under_review", "returned", "approved", "rejected")
    ).count()
    paper_count = PaperSubmission.objects.count()
    context = {
        "user_count": user_count,
        "active_user_count": active_user_count,
        "researcher_count": researcher_count,
        "project_count": project_count,
        "experiment_count": experiment_count,
        "task_count": task_count,
        "budget_count": budget_count,
        "report_count": report_count,
        "publication_count": publication_count,
        "proposal_count": proposal_count,
        "paper_count": paper_count,
        "recent_users": recent_users,
        "changes": recent_changes(account, roles, limit=8),
        "sees_all": can_see_all_progress(roles=roles),
        "can_review": account is not None and bool(roles & REVIEW_ROLES),
        "chart_projects": _status_chart(Project, Project.Status.choices),
        "chart_experiments": _status_chart(Experiment, Experiment.Status.choices),
        "chart_registers": {
            "labels": [
                "Researchers",
                "Projects",
                "Proposals",
                "Experiments",
                "Tasks",
                "Papers",
                "Budgets",
                "Reports",
                "Publications",
            ],
            "values": [
                researcher_count,
                project_count,
                proposal_count,
                experiment_count,
                task_count,
                paper_count,
                budget_count,
                report_count,
                publication_count,
            ],
        },
        "active_share": round((active_user_count / user_count) * 100) if user_count else 0,
    }
    return render(request, "core/dashboard.html", context)


@login_required
@staff_required
def module_page(request, slug):
    spec = MODULES[slug]
    records = spec["queryset"]()
    page = Paginator(records, 10).get_page(request.GET.get("page"))
    rows = [spec["row"](record) for record in page.object_list]
    return render(
        request,
        "core/module.html",
        {
            "module": spec,
            "slug": slug,
            "page": page,
            "rows": rows,
            "total": page.paginator.count,
        },
    )


@login_required
@staff_required
def user_list(request):
    query = (request.GET.get("q") or "").strip()
    users = User.objects.all().order_by("username")
    if query:
        users = users.filter(Q(username__icontains=query) | Q(email__icontains=query))
    page = Paginator(users, 10).get_page(request.GET.get("page"))
    return render(
        request,
        "core/user_list.html",
        {"page": page, "query": query},
    )


@login_required
@staff_required
def user_detail(request, user_id):
    account = get_object_or_404(User, pk=user_id)
    return render(
        request,
        "core/user_detail.html",
        {"account": account, "assigned_roles": assigned_role_names(account), "role_labels": role_choices()},
    )


def _role_form_context(request, account):
    if request.method == "POST":
        selected = set(request.POST.getlist("roles"))
    elif account is not None:
        selected = assigned_role_names(account)
    else:
        selected = set()
    return {"role_choices": role_choices(), "assigned_roles": selected}


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def user_create(request):
    form = ResearchUserForm(request.POST or None, invite=True)
    if request.method == "POST" and form.is_valid():
        account = User()
        temporary = temporary_password()
        login_url = request.build_absolute_uri(reverse("login"))

        def operation():
            form.apply(account)
            account.password_hash = make_password(temporary)
            account.save()
            sync_django_user(account, temporary)
            mark_password_temporary(account)
            replace_roles(account, request.POST.getlist("roles"), _audit_user_id(request))
            send_welcome(account, temporary, login_url)
            return account

        try:
            saved = _write(request, operation)
        except IntegrityError as exc:
            _account_taken(form, exc)
        except (OSError, SMTPException, BadHeaderError):
            form.add_error(
                None,
                "The account was not created because the welcome email could not be sent.",
            )
        else:
            messages.success(
                request,
                (
                    f"An email has been sent to {mask_email(saved.email)}. "
                    f"It includes the username {saved.username} and a temporary password. "
                    "They can sign in with those details, and they must change that password "
                    "before the rest of the system opens."
                ),
            )
            return redirect("user_detail", user_id=saved.user_id)
    return render(
        request,
        "core/user_form.html",
        {
            "form": form,
            "heading": "Add user",
            "submit_label": "Create user and send email",
            "invite": True,
            **_role_form_context(request, None),
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def user_update(request, user_id):
    account = get_object_or_404(User, pk=user_id)
    form = ResearchUserForm(request.POST or None, instance=account)
    if request.method == "POST" and form.is_valid():

        def operation():
            locked = User.objects.select_for_update().get(pk=user_id)
            previous_username = locked.username
            form.apply(locked)
            locked.save()
            replace_roles(locked, request.POST.getlist("roles"), _audit_user_id(request))
            sync_django_user(
                locked,
                form.cleaned_data.get("password") or None,
                previous_username=previous_username,
            )
            return locked

        try:
            saved = _write(request, operation)
        except IntegrityError as exc:
            _account_taken(form, exc)
        except User.DoesNotExist:
            messages.error(request, "That user no longer exists.")
            return redirect("user_list")
        else:
            messages.success(request, f"User {saved.username} was updated.")
            return redirect("user_detail", user_id=saved.user_id)
    return render(
        request,
        "core/user_form.html",
        {
            "form": form,
            "account": account,
            "heading": "Edit user",
            "submit_label": "Save changes",
            **_role_form_context(request, account),
        },
    )


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def user_delete(request, user_id):
    account = get_object_or_404(User, pk=user_id)
    if request.method == "POST":

        def operation():
            locked = User.objects.select_for_update().get(pk=user_id)
            username = locked.username
            locked.delete()
            get_user_model().objects.filter(username=username).delete()
            return username

        try:
            username = _write(request, operation)
        except User.DoesNotExist:
            messages.error(request, "That user was already removed.")
        except IntegrityError:
            messages.error(request, "This user cannot be deleted while other records still require it.")
            return redirect("user_detail", user_id=user_id)
        else:
            messages.success(request, f"User {username} was deleted.")
        return redirect("user_list")
    return render(request, "core/user_confirm_delete.html", {"account": account})


def _find_account(identifier):
    identifier = (identifier or "").strip()
    if not identifier:
        return None
    return User.objects.filter(
        Q(username__iexact=identifier) | Q(email__iexact=identifier)
    ).first()


def _send_code(request, account, purpose):
    try:
        issue_otp(account, purpose)
    except Exception:
        messages.error(request, "The code could not be emailed. Check the mail settings and try again.")
        return False
    messages.success(request, f"A 6-digit code was sent to {mask_email(account.email)}. It expires in 10 minutes.")
    return True


def _save_new_password(request, account, code, new_password, purpose):
    def operation():
        locked = User.objects.select_for_update().get(pk=account.pk)
        if not consume_otp(locked, purpose, code):
            return None
        locked.password_hash = make_password(new_password)
        locked.failed_login_attempts = 0
        locked.locked_until = None
        locked.save(update_fields=["password_hash", "failed_login_attempts", "locked_until", "updated_at"])
        sync_django_user(locked, new_password)
        clear_password_gate(locked)
        return locked

    try:
        return _write(request, operation)
    except User.DoesNotExist:
        return None


@require_http_methods(["GET", "POST"])
def password_forgot(request):
    identifier = ""
    if request.method == "POST" and request.POST.get("step") == "request":
        identifier = request.POST.get("identifier", "")
        account = _find_account(identifier)
        if account is None or not account.is_active:
            messages.error(request, "No active user has that username or email.")
        elif _send_code(request, account, PURPOSE_RESET):
            request.session["password_reset_user_id"] = account.user_id
            return redirect("password_reset")
    return render(request, "core/password_forgot.html", {"identifier": identifier})


@require_http_methods(["GET", "POST"])
def password_reset(request):
    user_id = request.session.get("password_reset_user_id")
    account = User.objects.filter(pk=user_id, is_active=True).first() if user_id else None
    if account is None:
        messages.error(request, "Request a new code first.")
        return redirect("password_forgot")
    form = PasswordCodeForm(request.POST or None)
    if request.method == "POST" and form.is_valid():
        saved = _save_new_password(
            request,
            account,
            form.cleaned_data["code"],
            form.cleaned_data["new_password"],
            PURPOSE_RESET,
        )
        if saved is None:
            form.add_error("code", "That code is wrong or expired.")
        else:
            request.session.pop("password_reset_user_id", None)
            messages.success(request, "Password updated. Sign in with the new password.")
            return redirect("login")
    return render(request, "core/password_reset.html", {"form": form, "account": account})


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def password_first(request):
    account = research_account_for(request.user)
    if account is None or not must_change_password(request.user):
        return redirect("dashboard")
    form = SetPasswordForm(request.POST or None)
    if request.method == "POST" and form.is_valid():
        new_password = form.cleaned_data["new_password"]

        def operation():
            locked = User.objects.select_for_update().get(pk=account.pk)
            locked.password_hash = make_password(new_password)
            locked.failed_login_attempts = 0
            locked.locked_until = None
            locked.save(update_fields=["password_hash", "failed_login_attempts", "locked_until", "updated_at"])
            django_user = sync_django_user(locked, new_password)
            clear_password_gate(locked)
            return django_user

        django_user = _write(request, operation)
        update_session_auth_hash(request, django_user)
        messages.success(request, "Your password was changed. The research desk is now open.")
        return redirect("dashboard")
    return render(request, "core/password_first.html", {"form": form, "account": account})


@login_required
@staff_required
@require_http_methods(["GET", "POST"])
def password_change(request):
    account = User.objects.filter(username__iexact=request.user.get_username()).first()
    if account is None:
        messages.error(request, "This sign-in is not linked to a research user.")
        return redirect("dashboard")
    form = PasswordCodeForm(request.POST or None)
    if request.method == "POST" and request.POST.get("step") == "send":
        _send_code(request, account, PURPOSE_CHANGE)
    elif request.method == "POST" and form.is_valid():
        saved = _save_new_password(
            request,
            account,
            form.cleaned_data["code"],
            form.cleaned_data["new_password"],
            PURPOSE_CHANGE,
        )
        if saved is None:
            form.add_error("code", "That code is wrong or expired.")
        else:
            messages.success(request, "Your password was changed.")
            return redirect("dashboard")
    return render(request, "core/password_change.html", {"form": form, "account": account})
