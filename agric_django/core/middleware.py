from django.db import connection
from django.shortcuts import redirect
from django.urls import Resolver404, resolve

from core.access import must_change_password
from core.models import User


class AuditContextMiddleware:
    """Record the signed-in research user for the database audit trigger.

    set_config is cleared on the way out so a pooled connection cannot carry
    the previous request's identity into the next one.
    """

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        user_id = ""
        if getattr(request.user, "is_authenticated", False):
            match = (
                User.objects.filter(username__iexact=request.user.get_username())
                .only("user_id")
                .first()
            )
            if match is not None:
                user_id = str(match.user_id)
        forwarded = request.META.get("HTTP_X_FORWARDED_FOR", "")
        ip = forwarded.split(",")[0].strip() if forwarded else request.META.get("REMOTE_ADDR", "")
        self._set(user_id, ip or "")
        try:
            return self.get_response(request)
        finally:
            self._set("", "")

    def _set(self, user_id, ip):
        with connection.cursor() as cursor:
            cursor.execute("SELECT set_config('app.current_user_id', %s, false)", [user_id])
            cursor.execute("SELECT set_config('app.client_ip', %s, false)", [ip])


class TemporaryPasswordMiddleware:
    """Keep a temporary-password sign-in on the password page."""

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        if must_change_password(request.user):
            try:
                match = resolve(request.path_info)
            except Resolver404:
                match = None
            if match is None or match.url_name not in {"password_first", "logout"}:
                return redirect("password_first")
        return self.get_response(request)
