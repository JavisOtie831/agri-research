import secrets

from django.conf import settings
from django.core.mail import send_mail

from core.models import AccountAccess, User

_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"


def temporary_password():
    return "".join(secrets.choice(_ALPHABET) for _ in range(10))


def mark_password_temporary(account):
    AccountAccess.objects.update_or_create(
        account=account,
        defaults={"must_change_password": True},
    )


def clear_password_gate(account):
    AccountAccess.objects.filter(account=account).update(must_change_password=False)


def must_change_password(django_user):
    if not getattr(django_user, "is_authenticated", False):
        return False
    return AccountAccess.objects.filter(
        account__username__iexact=django_user.get_username(),
        must_change_password=True,
    ).exists()


def research_account_for(django_user):
    return User.objects.filter(username__iexact=django_user.get_username()).first()


def send_welcome(account, raw_password, login_url):
    send_mail(
        subject="Your GARMP account",
        message=(
            "A research desk account has been created for you.\n\n"
            f"Username: {account.username}\n"
            f"Temporary password: {raw_password}\n\n"
            f"Sign in at {login_url}\n\n"
            "You must change this password before the rest of the system opens. "
            "After you choose a new password, the dashboard and the other pages are available.\n"
        ),
        from_email=settings.DEFAULT_FROM_EMAIL,
        recipient_list=[account.email],
        fail_silently=False,
    )
