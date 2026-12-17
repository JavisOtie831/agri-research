from django.contrib.auth import get_user_model
from django.contrib.auth.hashers import check_password

from core.models import User


def sync_django_user(account, raw_password=None, previous_username=None):
    """Keep a Django login in step with a research user."""
    AuthUser = get_user_model()
    django_user = None
    if previous_username:
        django_user = AuthUser.objects.filter(username=previous_username).first()
    if django_user is None:
        django_user = AuthUser.objects.filter(username=account.username).first()
    if django_user is None:
        django_user = AuthUser(username=account.username)
    django_user.username = account.username
    django_user.email = account.email
    django_user.is_active = account.is_active
    django_user.is_staff = True
    if raw_password:
        django_user.set_password(raw_password)
    elif not django_user.password:
        django_user.set_unusable_password()
    django_user.save()
    return django_user


class ResearchUserBackend:
    """Sign in with research.users, the accounts created on the Users screen."""

    def authenticate(self, request, username=None, password=None, **kwargs):
        if not username or password is None:
            return None
        account = User.objects.filter(username__iexact=username).first()
        if account is None or not account.is_active:
            return None
        if not check_password(password, account.password_hash):
            return None
        return sync_django_user(account, password)

    def get_user(self, user_id):
        return get_user_model().objects.filter(pk=user_id).first()
