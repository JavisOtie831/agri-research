import secrets
from datetime import timedelta

from django.conf import settings
from django.contrib.auth.hashers import check_password, make_password
from django.core.mail import send_mail
from django.utils import timezone

from core.models import EmailOTP

PURPOSE_RESET = "reset"
PURPOSE_CHANGE = "change"


class OTPError(Exception):
    pass


def issue_otp(account, purpose):
    code = f"{secrets.randbelow(1_000_000):06d}"
    now = timezone.now()
    EmailOTP.objects.filter(
        account=account,
        purpose=purpose,
        consumed_at__isnull=True,
    ).update(consumed_at=now)
    row = EmailOTP.objects.create(
        account=account,
        purpose=purpose,
        code_hash=make_password(code),
        expires_at=now + timedelta(minutes=10),
    )
    try:
        send_mail(
            subject="Your GARMP code",
            message=(
                f"Your GARMP code is {code}.\n\n"
                "It expires in 10 minutes. If you did not ask for this, ignore this email."
            ),
            from_email=settings.DEFAULT_FROM_EMAIL,
            recipient_list=[account.email],
            fail_silently=False,
        )
    except Exception:
        row.delete()
        raise
    return row


def consume_otp(account, purpose, code):
    row = (
        EmailOTP.objects.select_for_update()
        .filter(
            account=account,
            purpose=purpose,
            consumed_at__isnull=True,
            expires_at__gt=timezone.now(),
        )
        .order_by("-created_at")
        .first()
    )
    if row is None or not check_password(code, row.code_hash):
        return False
    row.consumed_at = timezone.now()
    row.save(update_fields=["consumed_at"])
    return True
