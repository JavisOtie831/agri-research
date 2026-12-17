from django import forms
from django.contrib.auth.hashers import make_password
from django.core.exceptions import NON_FIELD_ERRORS
from django.forms.utils import ErrorList

from core.models import User


class PasswordCodeForm(forms.Form):
    code = forms.CharField(
        max_length=6,
        min_length=6,
        label="Email code",
        widget=forms.TextInput(attrs={"class": "form-control", "inputmode": "numeric", "autocomplete": "one-time-code"}),
    )
    new_password = forms.CharField(
        widget=forms.PasswordInput(attrs={"class": "form-control", "autocomplete": "new-password"}),
    )
    confirm_password = forms.CharField(
        label="Confirm password",
        widget=forms.PasswordInput(attrs={"class": "form-control", "autocomplete": "new-password"}),
    )

    def clean_new_password(self):
        password = self.cleaned_data["new_password"]
        if len(password) < 8:
            raise forms.ValidationError("Password must be at least 8 characters.")
        return password

    def clean(self):
        cleaned = super().clean()
        password = cleaned.get("new_password")
        confirm = cleaned.get("confirm_password")
        if password and confirm and password != confirm:
            self.add_error("confirm_password", "Passwords do not match.")
        return cleaned


class SetPasswordForm(forms.Form):
    new_password = forms.CharField(
        label="New password",
        widget=forms.PasswordInput(attrs={"class": "form-control", "autocomplete": "new-password"}),
    )
    confirm_password = forms.CharField(
        label="Confirm password",
        widget=forms.PasswordInput(attrs={"class": "form-control", "autocomplete": "new-password"}),
    )

    def clean_new_password(self):
        password = self.cleaned_data["new_password"]
        if len(password) < 8:
            raise forms.ValidationError("Password must be at least 8 characters.")
        return password

    def clean(self):
        cleaned = super().clean()
        password = cleaned.get("new_password")
        confirm = cleaned.get("confirm_password")
        if password and confirm and password != confirm:
            self.add_error("confirm_password", "Passwords do not match.")
        return cleaned


class ResearchUserForm(forms.ModelForm):
    password = forms.CharField(
        required=False,
        widget=forms.PasswordInput(render_value=False),
        help_text="At least 8 characters.",
    )

    class Meta:
        model = User
        fields = ["username", "email", "is_active"]
        widgets = {
            "username": forms.TextInput(attrs={"autocomplete": "off", "maxlength": 50}),
            "email": forms.EmailInput(attrs={"autocomplete": "off"}),
        }

    def __init__(self, *args, invite=False, **kwargs):
        self.invite = invite
        super().__init__(*args, **kwargs)
        creating = self.instance.pk is None
        if invite:
            self.fields.pop("password")
        else:
            self.fields["password"].required = creating
            if not creating:
                self.fields["password"].help_text = "Leave blank to keep the current password."
        for name, field in self.fields.items():
            css = "form-check-input" if name == "is_active" else "form-control"
            field.widget.attrs["class"] = css

    def _taken(self, field, value):
        matches = User.objects.filter(**{f"{field}__iexact": value})
        if self.instance.pk:
            matches = matches.exclude(pk=self.instance.pk)
        return matches.exists()

    def clean_username(self):
        username = self.cleaned_data["username"].strip()
        if not username:
            raise forms.ValidationError("Enter a username.")
        if self._taken("username", username):
            raise forms.ValidationError("That username is already in use.")
        return username

    def clean_email(self):
        email = self.cleaned_data["email"].strip().lower()
        if self._taken("email", email):
            raise forms.ValidationError("That email is already in use.")
        return email

    def _post_clean(self):
        super()._post_clean()
        non_field = self._errors.get(NON_FIELD_ERRORS)
        if not non_field:
            return
        kept = [
            error
            for error in non_field
            if "uq_users_email_lower" not in str(error) and "uq_users_username_lower" not in str(error)
        ]
        if kept:
            self._errors[NON_FIELD_ERRORS] = ErrorList(kept)
        else:
            del self._errors[NON_FIELD_ERRORS]

    def clean_password(self):
        password = self.cleaned_data.get("password") or ""
        if password and len(password) < 8:
            raise forms.ValidationError("Password must be at least 8 characters.")
        if self.instance.pk is None and not password:
            raise forms.ValidationError("Enter a password.")
        return password

    def apply(self, user):
        user.username = self.cleaned_data["username"]
        user.email = self.cleaned_data["email"]
        user.is_active = self.cleaned_data["is_active"]
        password = self.cleaned_data.get("password")
        if password:
            user.password_hash = make_password(password)
        return user
