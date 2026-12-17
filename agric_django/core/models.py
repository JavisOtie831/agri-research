"""
Unmanaged models for the GARMP schema ``research`` in database ``agric``.

The SQL script owns the tables, triggers, indexes, views, and functions.
These models map that schema so the ORM can read and write it. Django
migrations do not create or alter these tables.
"""

import re
from datetime import date
from decimal import Decimal
from typing import Any, cast

from django.contrib.postgres.fields import ArrayField
from django.core.validators import MaxValueValidator, MinValueValidator, RegexValidator
from django.db import models
from django.db.models import Q, Value
from django.db.models.functions import Coalesce, Lower
from django.utils import timezone
from django.utils.tree import Node

PERCENT = [MinValueValidator(0), MaxValueValidator(100)]
LATITUDE = [MinValueValidator(-90), MaxValueValidator(90)]
LONGITUDE = [MinValueValidator(-180), MaxValueValidator(180)]
NON_NEGATIVE = [MinValueValidator(0)]
POSITIVE_MONEY = [MinValueValidator(Decimal("0.01"))]
POSITIVE_INT = [MinValueValidator(1)]
ORCID_VALIDATOR = RegexValidator(r"^\d{4}-\d{4}-\d{4}-\d{3}[\dX]$")
ISSN_VALIDATOR = RegexValidator(r"^\d{4}-\d{3}[\dX]$")
EMAIL_VALIDATOR = RegexValidator(
    r"^[^@\s]+@[^@\s]+\.[^@\s]+$",
    flags=re.IGNORECASE,
    message="Enter a valid email address.",
)



def _text_choice(value: str, label: str) -> str:
    """Django stores (value, label); TextChoices members are typed as str."""
    return cast(str, (value, label))


def _q_or(*parts: Node) -> Q:
    """OR Q nodes. Chained | is typed as Node, which has no | operator."""
    return Q(*parts, _connector=Q.OR)


def _as_default(value: object) -> Any:
    """Field.default is typed as NOT_PROVIDED; the runtime value is unchanged."""
    return value


class User(models.Model):
    """Login account in research.users. This is separate from Django's auth user."""

    user_id = models.BigAutoField(primary_key=True)
    username = models.CharField(max_length=50)
    email = models.CharField(max_length=255, validators=[EMAIL_VALIDATOR])
    password_hash = models.TextField()
    is_active = models.BooleanField(default=_as_default(True))
    failed_login_attempts = models.SmallIntegerField(default=_as_default(0))
    locked_until = models.DateTimeField(null=True, blank=True)
    last_login_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."users"'
        constraints = [
            models.UniqueConstraint(Lower("email"), name="uq_users_email_lower"),
            models.UniqueConstraint(Lower("username"), name="uq_users_username_lower"),
            models.CheckConstraint(
                condition=Q(email__iregex=r"^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$"),
                name="ck_users_email",
            ),
        ]

    def __str__(self):
        return str(self.username)


class Role(models.Model):
    role_id = models.SmallAutoField(primary_key=True)
    role_name = models.CharField(max_length=50, unique=True)
    description = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."roles"'
        ordering = ["role_name"]

    def __str__(self):
        return str(self.role_name)


class UserRole(models.Model):
    pk = models.CompositePrimaryKey("user", "role")
    user = models.ForeignKey("User", on_delete=models.CASCADE, related_name="user_roles")
    role = models.ForeignKey("Role", on_delete=models.RESTRICT, related_name="user_roles")
    assigned_by = models.ForeignKey(
        "User",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="assigned_by",
        related_name="assigned_user_roles",
    )
    assigned_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."user_roles"'

    def __str__(self):
        return f"{self.user}:{self.role}"


class AuditLog(models.Model):
    class Action(models.TextChoices):
        INSERT = _text_choice("INSERT", "Insert")
        UPDATE = _text_choice("UPDATE", "Update")
        DELETE = _text_choice("DELETE", "Delete")

    audit_id = models.BigAutoField(primary_key=True)
    table_name = models.CharField(max_length=100)
    record_id = models.TextField(null=True, blank=True)
    action = models.CharField(max_length=10, choices=Action.choices)
    old_data = models.JSONField(null=True, blank=True)
    new_data = models.JSONField(null=True, blank=True)
    changed_fields = models.JSONField(null=True, blank=True)
    # No foreign key: audit rows must survive user deletion.
    user_id = models.BigIntegerField(null=True, blank=True)
    ip_address = models.GenericIPAddressField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."audit_logs"'
        ordering = ["-created_at"]

    def __str__(self):
        return f"{self.action} {self.table_name} {self.record_id}"


class Notification(models.Model):
    notification_id = models.BigAutoField(primary_key=True)
    user = models.ForeignKey("User", on_delete=models.CASCADE, related_name="notifications")
    title = models.CharField(max_length=200)
    message = models.TextField()
    notification_type = models.CharField(max_length=50, default="general")
    entity_type = models.CharField(max_length=50, null=True, blank=True)
    entity_id = models.BigIntegerField(null=True, blank=True)
    is_read = models.BooleanField(default=_as_default(False))
    read_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."notifications"'
        ordering = ["-created_at"]

    def __str__(self):
        return str(self.title)


class Institution(models.Model):
    class InstitutionType(models.TextChoices):
        UNIVERSITY = _text_choice("university", "University")
        RESEARCH_INSTITUTE = _text_choice("research_institute", "Research institute")
        NGO = _text_choice("ngo", "NGO")
        GOVERNMENT = _text_choice("government", "Government")
        PRIVATE = _text_choice("private", "Private")
        INTERNATIONAL_ORG = _text_choice("international_org", "International organization")

    institution_id = models.BigAutoField(primary_key=True)
    name = models.CharField(max_length=255)
    institution_type = models.CharField(
        max_length=30,
        choices=InstitutionType.choices,
        default=InstitutionType.UNIVERSITY,
    )
    country_code = models.CharField(max_length=2)
    city = models.CharField(max_length=100, null=True, blank=True)
    website = models.CharField(max_length=255, null=True, blank=True)
    contact_email = models.CharField(max_length=255, null=True, blank=True)
    is_home_institution = models.BooleanField(default=_as_default(False))
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."institutions"'
        ordering = ["name"]
        constraints = [
            models.UniqueConstraint(
                fields=["name", "country_code"],
                name="uq_institutions_name_country",
            ),
            models.UniqueConstraint(
                fields=["is_home_institution"],
                condition=Q(is_home_institution=True),
                name="uq_institutions_home",
            ),
        ]

    def __str__(self):
        return str(self.name)


class Department(models.Model):
    department_id = models.BigAutoField(primary_key=True)
    institution = models.ForeignKey(
        Institution,
        on_delete=models.CASCADE,
        related_name="departments",
    )
    name = models.CharField(max_length=200)
    code = models.CharField(max_length=20, null=True, blank=True)
    head_researcher = models.ForeignKey(
        "Researcher",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="headed_departments",
    )
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."departments"'
        ordering = ["name"]
        constraints = [
            models.UniqueConstraint(
                fields=["institution", "name"],
                name="uq_departments_inst_name",
            ),
        ]

    def __str__(self):
        return str(self.name)


class Researcher(models.Model):
    researcher_id = models.BigAutoField(primary_key=True)
    user = models.OneToOneField(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="researcher",
    )
    institution = models.ForeignKey(
        Institution,
        on_delete=models.RESTRICT,
        related_name="researchers",
    )
    department = models.ForeignKey(
        Department,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="researchers",
    )
    title = models.CharField(max_length=20, null=True, blank=True)
    first_name = models.CharField(max_length=100)
    last_name = models.CharField(max_length=100)
    email = models.CharField(max_length=255, validators=[EMAIL_VALIDATOR])
    phone = models.CharField(max_length=30, null=True, blank=True)
    orcid = models.CharField(
        max_length=19,
        null=True,
        blank=True,
        validators=[ORCID_VALIDATOR],
    )
    staff_number = models.CharField(max_length=40, null=True, blank=True)
    position = models.CharField(max_length=100, null=True, blank=True)
    bio = models.TextField(null=True, blank=True)
    is_external = models.BooleanField(default=_as_default(False))
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."researchers"'
        ordering = ["last_name", "first_name"]
        constraints = [
            models.UniqueConstraint(Lower("email"), name="uq_researchers_email"),
            models.UniqueConstraint(
                fields=["orcid"],
                condition=Q(orcid__isnull=False),
                name="uq_researchers_orcid",
            ),
            models.UniqueConstraint(
                Lower("staff_number"),
                condition=Q(staff_number__isnull=False),
                name="uq_researchers_staff_number",
            ),
        ]

    def __str__(self):
        return f"{self.first_name} {self.last_name}"


class ResearchArea(models.Model):
    research_area_id = models.BigAutoField(primary_key=True)
    name = models.CharField(max_length=150, unique=True)
    description = models.TextField(null=True, blank=True)
    parent_area = models.ForeignKey(
        "self",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="child_areas",
    )
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."research_areas"'
        ordering = ["name"]

    def __str__(self):
        return str(self.name)


class ResearcherResearchArea(models.Model):
    pk = models.CompositePrimaryKey("researcher", "research_area")
    researcher = models.ForeignKey(
        Researcher,
        on_delete=models.CASCADE,
        related_name="research_area_links",
    )
    research_area = models.ForeignKey(
        ResearchArea,
        on_delete=models.CASCADE,
        related_name="researcher_links",
    )
    is_primary = models.BooleanField(default=_as_default(False))

    class Meta:
        managed = False
        db_table = '"research"."researcher_research_areas"'

    def __str__(self):
        return f"{self.researcher}:{self.research_area}"


class Project(models.Model):
    class Status(models.TextChoices):
        DRAFT = _text_choice("draft", "Draft")
        SUBMITTED = _text_choice("submitted", "Submitted")
        UNDER_REVIEW = _text_choice("under_review", "Under review")
        RETURNED = _text_choice("returned", "Returned")
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")
        ONGOING = _text_choice("ongoing", "Ongoing")
        COMPLETED = _text_choice("completed", "Completed")
        SUSPENDED = _text_choice("suspended", "Suspended")

    class Priority(models.TextChoices):
        LOW = _text_choice("low", "Low")
        MEDIUM = _text_choice("medium", "Medium")
        HIGH = _text_choice("high", "High")
        CRITICAL = _text_choice("critical", "Critical")

    project_id = models.BigAutoField(primary_key=True)
    project_code = models.CharField(max_length=30, unique=True)
    title = models.CharField(max_length=300)
    abstract = models.TextField(null=True, blank=True)
    objectives = models.TextField(null=True, blank=True)
    status = models.CharField(max_length=20, choices=Status.choices, default=Status.DRAFT)
    priority = models.CharField(
        max_length=10,
        choices=Priority.choices,
        default=Priority.MEDIUM,
    )
    principal_investigator = models.ForeignKey(
        Researcher,
        on_delete=models.RESTRICT,
        related_name="led_projects",
    )
    department = models.ForeignKey(
        Department,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="projects",
    )
    research_area = models.ForeignKey(
        ResearchArea,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="projects",
    )
    research_category = models.ForeignKey(
        "ResearchCategory",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="research_category_id",
        related_name="projects",
    )
    start_date = models.DateField(null=True, blank=True)
    end_date = models.DateField(null=True, blank=True)
    actual_end_date = models.DateField(null=True, blank=True)
    progress_percent = models.DecimalField(
        max_digits=5,
        decimal_places=2,
        default=_as_default(0),
        validators=PERCENT,
    )
    keywords = ArrayField(models.TextField(), default=list, blank=True)
    created_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="created_by",
        related_name="created_projects",
    )
    custom_attributes = models.JSONField(default=dict, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."projects"'
        ordering = ["project_code"]
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(end_date__isnull=True),
                    Q(start_date__isnull=True),
                    Q(end_date__gte=models.F("start_date")),
                ),
                name="ck_projects_dates",
            ),
        ]

    def __str__(self):
        return f"{self.project_code}: {self.title}"


class ProjectMember(models.Model):
    class MemberRole(models.TextChoices):
        PRINCIPAL_INVESTIGATOR = _text_choice("principal_investigator", "Principal investigator")
        CO_INVESTIGATOR = _text_choice("co_investigator", "Co-investigator")
        SUPERVISOR = _text_choice("supervisor", "Supervisor")
        TEAM_MEMBER = _text_choice("team_member", "Team member")
        FIELD_TECHNICIAN = _text_choice("field_technician", "Field technician")
        STUDENT = _text_choice("student", "Student")
        ADVISOR = _text_choice("advisor", "Advisor")
        COLLABORATOR = _text_choice("collaborator", "Collaborator")

    project_member_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="members")
    researcher = models.ForeignKey(
        Researcher,
        on_delete=models.RESTRICT,
        related_name="project_memberships",
    )
    member_role = models.CharField(
        max_length=30,
        choices=MemberRole.choices,
        default=MemberRole.TEAM_MEMBER,
    )
    time_commitment = models.DecimalField(
        max_digits=5,
        decimal_places=2,
        null=True,
        blank=True,
        validators=PERCENT,
    )
    responsibility = models.TextField(null=True, blank=True)
    joined_on = models.DateField(default=date.today)
    left_on = models.DateField(null=True, blank=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."project_members"'
        constraints = [
            models.UniqueConstraint(
                fields=["project", "researcher"],
                name="uq_project_members",
            ),
            models.CheckConstraint(
                condition=_q_or(
                    Q(left_on__isnull=True),
                    Q(left_on__gte=models.F("joined_on")),
                ),
                name="ck_project_members_dates",
            ),
        ]

    def __str__(self):
        return f"{self.researcher} on {self.project}"


class ProjectPartner(models.Model):
    class PartnerRole(models.TextChoices):
        LEAD = _text_choice("lead", "Lead")
        CO_LEAD = _text_choice("co_lead", "Co-lead")
        COLLABORATOR = _text_choice("collaborator", "Collaborator")
        DATA_PROVIDER = _text_choice("data_provider", "Data provider")
        FUNDER_PARTNER = _text_choice("funder_partner", "Funder partner")
        HOST_SITE = _text_choice("host_site", "Host site")

    project_partner_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="partners")
    institution = models.ForeignKey(
        Institution,
        on_delete=models.RESTRICT,
        related_name="project_partnerships",
    )
    partner_role = models.CharField(
        max_length=30,
        choices=PartnerRole.choices,
        default=PartnerRole.COLLABORATOR,
    )
    agreement_ref = models.CharField(max_length=100, null=True, blank=True)
    agreement_start = models.DateField(null=True, blank=True)
    agreement_end = models.DateField(null=True, blank=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."project_partners"'
        constraints = [
            models.UniqueConstraint(
                fields=["project", "institution"],
                name="uq_project_partners",
            ),
            models.CheckConstraint(
                condition=_q_or(
                    Q(agreement_end__isnull=True),
                    Q(agreement_start__isnull=True),
                    Q(agreement_end__gte=models.F("agreement_start")),
                ),
                name="ck_project_partners_dates",
            ),
        ]

    def __str__(self):
        return f"{self.institution} on {self.project}"


class ProjectMilestone(models.Model):
    class Status(models.TextChoices):
        PENDING = _text_choice("pending", "Pending")
        ACHIEVED = _text_choice("achieved", "Achieved")
        MISSED = _text_choice("missed", "Missed")
        CANCELLED = _text_choice("cancelled", "Cancelled")

    milestone_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="milestones")
    title = models.CharField(max_length=200)
    description = models.TextField(null=True, blank=True)
    due_date = models.DateField()
    completed_on = models.DateField(null=True, blank=True)
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.PENDING)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."project_milestones"'
        ordering = ["due_date"]

    def __str__(self):
        return str(self.title)


class EthicsApproval(models.Model):
    class ApprovalType(models.TextChoices):
        ETHICS = _text_choice("ethics", "Ethics")
        BIOSAFETY = _text_choice("biosafety", "Biosafety")
        ANIMAL_WELFARE = _text_choice("animal_welfare", "Animal welfare")
        ENVIRONMENTAL = _text_choice("environmental", "Environmental")
        EXPORT_PERMIT = _text_choice("export_permit", "Export permit")

    class Status(models.TextChoices):
        PENDING = _text_choice("pending", "Pending")
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")
        EXPIRED = _text_choice("expired", "Expired")
        SUSPENDED = _text_choice("suspended", "Suspended")

    ethics_approval_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(
        Project,
        on_delete=models.CASCADE,
        related_name="ethics_approvals",
    )
    approval_type = models.CharField(
        max_length=30,
        choices=ApprovalType.choices,
        default=ApprovalType.ETHICS,
    )
    reference_no = models.CharField(max_length=100)
    issuing_body = models.CharField(max_length=200, null=True, blank=True)
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.PENDING)
    reviewer = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="ethics_reviews",
    )
    issued_date = models.DateField(null=True, blank=True)
    expiry_date = models.DateField(null=True, blank=True)
    notes = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."ethics_approvals"'
        constraints = [
            models.UniqueConstraint(fields=["reference_no"], name="uq_ethics_reference"),
            models.CheckConstraint(
                condition=_q_or(
                    Q(expiry_date__isnull=True),
                    Q(issued_date__isnull=True),
                    Q(expiry_date__gte=models.F("issued_date")),
                ),
                name="ck_ethics_dates",
            ),
        ]

    def __str__(self):
        return str(self.reference_no)


class Activity(models.Model):
    class Status(models.TextChoices):
        NOT_STARTED = _text_choice("not_started", "Not started")
        IN_PROGRESS = _text_choice("in_progress", "In progress")
        COMPLETED = _text_choice("completed", "Completed")
        DELAYED = _text_choice("delayed", "Delayed")
        CANCELLED = _text_choice("cancelled", "Cancelled")

    class Priority(models.TextChoices):
        LOW = _text_choice("low", "Low")
        MEDIUM = _text_choice("medium", "Medium")
        HIGH = _text_choice("high", "High")
        URGENT = _text_choice("urgent", "Urgent")

    activity_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="activities")
    milestone = models.ForeignKey(
        ProjectMilestone,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="activities",
    )
    title = models.CharField(max_length=250)
    description = models.TextField(null=True, blank=True)
    assigned_to = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="assigned_to",
        related_name="assigned_activities",
    )
    start_date = models.DateField(null=True, blank=True)
    end_date = models.DateField(null=True, blank=True)
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.NOT_STARTED)
    priority = models.CharField(
        max_length=10,
        choices=Priority.choices,
        default=Priority.MEDIUM,
    )
    progress_percent = models.DecimalField(
        max_digits=5,
        decimal_places=2,
        default=_as_default(0),
        validators=PERCENT,
    )
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."activities"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(end_date__isnull=True),
                    Q(start_date__isnull=True),
                    Q(end_date__gte=models.F("start_date")),
                ),
                name="ck_activities_dates",
            ),
        ]

    def __str__(self):
        return str(self.title)


class FieldSite(models.Model):
    class SiteType(models.TextChoices):
        FIELD = _text_choice("field", "Field")
        GREENHOUSE = _text_choice("greenhouse", "Greenhouse")
        LABORATORY = _text_choice("laboratory", "Laboratory")
        SCREENHOUSE = _text_choice("screenhouse", "Screenhouse")
        FARM = _text_choice("farm", "Farm")
        PLOT = _text_choice("plot", "Plot")

    site_id = models.BigAutoField(primary_key=True)
    institution = models.ForeignKey(
        Institution,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="field_sites",
    )
    name = models.CharField(max_length=200)
    site_type = models.CharField(max_length=20, choices=SiteType.choices, default=SiteType.FIELD)
    country_code = models.CharField(max_length=2)
    region = models.CharField(max_length=150, null=True, blank=True)
    latitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        null=True,
        blank=True,
        validators=LATITUDE,
    )
    longitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        null=True,
        blank=True,
        validators=LONGITUDE,
    )
    altitude_m = models.DecimalField(max_digits=7, decimal_places=2, null=True, blank=True)
    soil_type = models.CharField(max_length=100, null=True, blank=True)
    climate_zone = models.CharField(max_length=100, null=True, blank=True)
    area_hectares = models.DecimalField(
        max_digits=10,
        decimal_places=2,
        null=True,
        blank=True,
        validators=NON_NEGATIVE,
    )
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."field_sites"'
        ordering = ["name"]
        constraints = [
            models.UniqueConstraint(fields=["name", "country_code"], name="uq_field_sites"),
        ]

    def __str__(self):
        return str(self.name)


class Crop(models.Model):
    class CropType(models.TextChoices):
        CEREAL = _text_choice("cereal", "Cereal")
        LEGUME = _text_choice("legume", "Legume")
        VEGETABLE = _text_choice("vegetable", "Vegetable")
        FRUIT = _text_choice("fruit", "Fruit")
        ROOT_TUBER = _text_choice("root_tuber", "Root or tuber")
        OILSEED = _text_choice("oilseed", "Oilseed")
        FODDER = _text_choice("fodder", "Fodder")
        CASH_CROP = _text_choice("cash_crop", "Cash crop")
        OTHER = _text_choice("other", "Other")

    crop_id = models.BigAutoField(primary_key=True)
    common_name = models.CharField(max_length=100)
    scientific_name = models.CharField(max_length=150, null=True, blank=True)
    variety = models.CharField(max_length=100, default="", blank=True)
    crop_type = models.CharField(max_length=30, choices=CropType.choices, null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."crops"'
        ordering = ["common_name", "variety"]
        constraints = [
            models.UniqueConstraint(fields=["common_name", "variety"], name="uq_crops"),
        ]

    def __str__(self):
        return f"{self.common_name} {self.variety}".strip()


class Equipment(models.Model):
    class Category(models.TextChoices):
        FIELD = _text_choice("field", "Field")
        LABORATORY = _text_choice("laboratory", "Laboratory")
        SENSOR = _text_choice("sensor", "Sensor")
        VEHICLE = _text_choice("vehicle", "Vehicle")
        COMPUTING = _text_choice("computing", "Computing")
        IRRIGATION = _text_choice("irrigation", "Irrigation")
        OTHER = _text_choice("other", "Other")

    class Status(models.TextChoices):
        AVAILABLE = _text_choice("available", "Available")
        IN_USE = _text_choice("in_use", "In use")
        MAINTENANCE = _text_choice("maintenance", "Maintenance")
        RETIRED = _text_choice("retired", "Retired")
        LOST = _text_choice("lost", "Lost")

    equipment_id = models.BigAutoField(primary_key=True)
    institution = models.ForeignKey(
        Institution,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="equipment",
    )
    name = models.CharField(max_length=200)
    category = models.CharField(max_length=30, choices=Category.choices, default=Category.FIELD)
    serial_number = models.CharField(max_length=100, null=True, blank=True)
    status = models.CharField(max_length=20, choices=Status.choices, default=Status.AVAILABLE)
    purchase_date = models.DateField(null=True, blank=True)
    purchase_cost = models.DecimalField(
        max_digits=14,
        decimal_places=2,
        null=True,
        blank=True,
        validators=NON_NEGATIVE,
    )
    last_calibrated_on = models.DateField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."equipment"'
        verbose_name_plural = "equipment"
        constraints = [
            models.UniqueConstraint(
                fields=["serial_number"],
                condition=Q(serial_number__isnull=False),
                name="uq_equipment_serial",
            ),
        ]

    def __str__(self):
        return str(self.name)


class Experiment(models.Model):
    class Status(models.TextChoices):
        PLANNED = _text_choice("planned", "Planned")
        ONGOING = _text_choice("ongoing", "Ongoing")
        COMPLETED = _text_choice("completed", "Completed")
        ABORTED = _text_choice("aborted", "Aborted")

    experiment_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="experiments")
    activity = models.ForeignKey(
        Activity,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="experiments",
    )
    site = models.ForeignKey(FieldSite, on_delete=models.RESTRICT, related_name="experiments")
    crop = models.ForeignKey(
        Crop,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="experiments",
    )
    lead_researcher = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="led_experiments",
    )
    experiment_code = models.CharField(max_length=40, unique=True)
    title = models.CharField(max_length=300)
    hypothesis = models.TextField(null=True, blank=True)
    experimental_design = models.CharField(max_length=40, null=True, blank=True)
    season = models.CharField(max_length=40, null=True, blank=True)
    replications = models.SmallIntegerField(null=True, blank=True, validators=POSITIVE_INT)
    start_date = models.DateField(null=True, blank=True)
    end_date = models.DateField(null=True, blank=True)
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.PLANNED)
    conclusions = models.TextField(null=True, blank=True)
    custom_attributes = models.JSONField(default=dict, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."experiments"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(end_date__isnull=True),
                    Q(start_date__isnull=True),
                    Q(end_date__gte=models.F("start_date")),
                ),
                name="ck_experiments_dates",
            ),
        ]

    def __str__(self):
        return f"{self.experiment_code}: {self.title}"


class ExperimentTreatment(models.Model):
    treatment_id = models.BigAutoField(primary_key=True)
    experiment = models.ForeignKey(
        Experiment,
        on_delete=models.CASCADE,
        related_name="treatments",
    )
    treatment_code = models.CharField(max_length=30)
    name = models.CharField(max_length=200)
    description = models.TextField(null=True, blank=True)
    factor = models.CharField(max_length=100, null=True, blank=True)
    factor_level = models.CharField(max_length=100, null=True, blank=True)
    is_control = models.BooleanField(default=_as_default(False))
    replication_count = models.SmallIntegerField(null=True, blank=True, validators=POSITIVE_INT)
    plot_size_m2 = models.DecimalField(
        max_digits=10,
        decimal_places=2,
        null=True,
        blank=True,
        validators=[MinValueValidator(Decimal("0.01"))],
    )
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."experiment_treatments"'
        constraints = [
            models.UniqueConstraint(
                fields=["experiment", "treatment_code"],
                name="uq_treatments",
            ),
        ]

    def __str__(self):
        return str(self.name)


class ExperimentMeasurement(models.Model):
    measurement_id = models.BigAutoField(primary_key=True)
    experiment = models.ForeignKey(
        Experiment,
        on_delete=models.CASCADE,
        related_name="measurements",
    )
    treatment = models.ForeignKey(
        ExperimentTreatment,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="measurements",
    )
    replication_no = models.SmallIntegerField(null=True, blank=True)
    plot_code = models.CharField(max_length=30, null=True, blank=True)
    parameter = models.CharField(max_length=100)
    parameter_ref = models.ForeignKey(
        "Parameter",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="parameter_id",
        related_name="legacy_measurements",
    )
    observation_unit = models.ForeignKey(
        "ObservationUnit",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="observation_unit_id",
        related_name="legacy_measurements",
    )
    qc_status = models.CharField(max_length=20, default="raw")
    value_numeric = models.DecimalField(
        max_digits=18,
        decimal_places=6,
        null=True,
        blank=True,
    )
    value_text = models.TextField(null=True, blank=True)
    unit = models.CharField(max_length=30, null=True, blank=True)
    growth_stage = models.CharField(max_length=50, null=True, blank=True)
    measured_at = models.DateTimeField(default=timezone.now)
    recorded_by = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="recorded_by",
        related_name="recorded_measurements",
    )
    equipment = models.ForeignKey(
        Equipment,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="measurements",
    )
    remarks = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."experiment_measurements"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(value_numeric__isnull=False),
                    Q(value_text__isnull=False),
                ),
                name="ck_measurement_value",
            ),
        ]

    def __str__(self):
        return f"{self.parameter} @ {self.measured_at}"


class FundingSource(models.Model):
    class SourceType(models.TextChoices):
        GOVERNMENT = _text_choice("government", "Government")
        GRANT_AGENCY = _text_choice("grant_agency", "Grant agency")
        FOUNDATION = _text_choice("foundation", "Foundation")
        INTERNATIONAL_ORG = _text_choice("international_org", "International organization")
        INDUSTRY = _text_choice("industry", "Industry")
        UNIVERSITY = _text_choice("university", "University")
        OTHER = _text_choice("other", "Other")

    funding_source_id = models.BigAutoField(primary_key=True)
    name = models.CharField(max_length=255)
    source_type = models.CharField(
        max_length=30,
        choices=SourceType.choices,
        default=SourceType.GRANT_AGENCY,
    )
    country_code = models.CharField(max_length=2, null=True, blank=True)
    contact_person = models.CharField(max_length=150, null=True, blank=True)
    contact_email = models.CharField(max_length=255, null=True, blank=True)
    website = models.CharField(max_length=255, null=True, blank=True)
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."funding_sources"'
        ordering = ["name"]
        constraints = [
            models.UniqueConstraint(fields=["name"], name="uq_funding_sources"),
        ]

    def __str__(self):
        return str(self.name)


class ProjectFunding(models.Model):
    class ReportingFrequency(models.TextChoices):
        MONTHLY = _text_choice("monthly", "Monthly")
        QUARTERLY = _text_choice("quarterly", "Quarterly")
        BIANNUAL = _text_choice("biannual", "Biannual")
        ANNUAL = _text_choice("annual", "Annual")
        ON_COMPLETION = _text_choice("on_completion", "On completion")

    class Status(models.TextChoices):
        PENDING = _text_choice("pending", "Pending")
        AWARDED = _text_choice("awarded", "Awarded")
        ACTIVE = _text_choice("active", "Active")
        CLOSED = _text_choice("closed", "Closed")
        TERMINATED = _text_choice("terminated", "Terminated")

    project_funding_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="funding")
    funding_source = models.ForeignKey(
        FundingSource,
        on_delete=models.RESTRICT,
        related_name="project_funding",
    )
    grant_number = models.CharField(max_length=100, null=True, blank=True)
    amount = models.DecimalField(max_digits=15, decimal_places=2, validators=POSITIVE_MONEY)
    currency = models.CharField(max_length=3, default="USD")
    start_date = models.DateField(null=True, blank=True)
    end_date = models.DateField(null=True, blank=True)
    reporting_frequency = models.CharField(
        max_length=15,
        choices=ReportingFrequency.choices,
        default=ReportingFrequency.QUARTERLY,
    )
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.PENDING)
    conditions = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."project_funding"'
        constraints = [
            models.UniqueConstraint(
                fields=["funding_source", "grant_number"],
                condition=Q(grant_number__isnull=False),
                name="uq_project_funding_grant",
            ),
            models.CheckConstraint(
                condition=_q_or(
                    Q(end_date__isnull=True),
                    Q(start_date__isnull=True),
                    Q(end_date__gte=models.F("start_date")),
                ),
                name="ck_project_funding_dates",
            ),
        ]

    def __str__(self):
        return str(self.grant_number or f"Funding {self.pk}")


class BudgetCategory(models.Model):
    budget_category_id = models.SmallAutoField(primary_key=True)
    name = models.CharField(max_length=100, unique=True)
    description = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."budget_categories"'
        verbose_name_plural = "budget categories"
        ordering = ["name"]

    def __str__(self):
        return str(self.name)


class Budget(models.Model):
    budget_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="budgets")
    project_funding = models.ForeignKey(
        ProjectFunding,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="budgets",
    )
    budget_category = models.ForeignKey(
        BudgetCategory,
        on_delete=models.RESTRICT,
        related_name="budgets",
    )
    fiscal_year = models.SmallIntegerField(
        validators=[MinValueValidator(2000), MaxValueValidator(2100)],
    )
    allocated_amount = models.DecimalField(
        max_digits=15,
        decimal_places=2,
        validators=NON_NEGATIVE,
    )
    currency = models.CharField(max_length=3, default="USD")
    notes = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."budgets"'
        constraints = [
            models.UniqueConstraint(
                "project",
                "budget_category",
                "fiscal_year",
                Coalesce("project_funding", Value(0)),
                name="uq_budgets_line",
            ),
        ]

    def __str__(self):
        return f"{self.project} {self.fiscal_year} {self.budget_category}"


class Expense(models.Model):
    class Status(models.TextChoices):
        PENDING = _text_choice("pending", "Pending")
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")
        PAID = _text_choice("paid", "Paid")
        CANCELLED = _text_choice("cancelled", "Cancelled")

    expense_id = models.BigAutoField(primary_key=True)
    budget = models.ForeignKey(Budget, on_delete=models.RESTRICT, related_name="expenses")
    description = models.CharField(max_length=300)
    vendor = models.CharField(max_length=200, null=True, blank=True)
    receipt_no = models.CharField(max_length=100, null=True, blank=True)
    amount = models.DecimalField(max_digits=15, decimal_places=2, validators=POSITIVE_MONEY)
    expense_date = models.DateField(default=date.today)
    status = models.CharField(max_length=15, choices=Status.choices, default=Status.PENDING)
    submitted_by = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="submitted_by",
        related_name="submitted_expenses",
    )
    approved_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="approved_by",
        related_name="approved_expenses",
    )
    approved_at = models.DateTimeField(null=True, blank=True)
    rejection_reason = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."expenses"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    ~Q(status__in=["approved", "paid"]),
                    Q(approved_by__isnull=False),
                ),
                name="ck_expense_approver",
            ),
        ]

    def __str__(self):
        return str(self.description)


class Report(models.Model):
    class ReportType(models.TextChoices):
        PROGRESS = _text_choice("progress", "Progress")
        FINANCIAL = _text_choice("financial", "Financial")
        DONOR = _text_choice("donor", "Donor")
        TECHNICAL = _text_choice("technical", "Technical")
        FINAL = _text_choice("final", "Final")
        ETHICS = _text_choice("ethics", "Ethics")

    class Status(models.TextChoices):
        DRAFT = _text_choice("draft", "Draft")
        SUBMITTED = _text_choice("submitted", "Submitted")
        UNDER_REVIEW = _text_choice("under_review", "Under review")
        REVISION_REQUESTED = _text_choice("revision_requested", "Revision requested")
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")

    report_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="reports")
    project_funding = models.ForeignKey(
        ProjectFunding,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="reports",
    )
    report_type = models.CharField(max_length=20, choices=ReportType.choices)
    title = models.CharField(max_length=300)
    period_start = models.DateField(null=True, blank=True)
    period_end = models.DateField(null=True, blank=True)
    summary = models.TextField(null=True, blank=True)
    status = models.CharField(max_length=20, choices=Status.choices, default=Status.DRAFT)
    due_date = models.DateField(null=True, blank=True)
    submitted_by = models.ForeignKey(
        Researcher,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="submitted_by",
        related_name="submitted_reports",
    )
    submitted_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."reports"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(period_end__isnull=True),
                    Q(period_start__isnull=True),
                    Q(period_end__gte=models.F("period_start")),
                ),
                name="ck_reports_period",
            ),
        ]

    def __str__(self):
        return str(self.title)


class ReportReview(models.Model):
    class Decision(models.TextChoices):
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")
        REVISION_REQUESTED = _text_choice("revision_requested", "Revision requested")
        COMMENTED = _text_choice("commented", "Commented")

    review_id = models.BigAutoField(primary_key=True)
    report = models.ForeignKey(Report, on_delete=models.CASCADE, related_name="reviews")
    reviewer = models.ForeignKey(
        Researcher,
        on_delete=models.RESTRICT,
        related_name="report_reviews",
    )
    decision = models.CharField(max_length=20, choices=Decision.choices)
    comments = models.TextField(null=True, blank=True)
    reviewed_at = models.DateTimeField(default=timezone.now)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."report_reviews"'

    def __str__(self):
        return f"{self.decision} on {self.report}"


class PublicationVenue(models.Model):
    class VenueType(models.TextChoices):
        JOURNAL = _text_choice("journal", "Journal")
        CONFERENCE = _text_choice("conference", "Conference")
        BOOK = _text_choice("book", "Book")
        REPOSITORY = _text_choice("repository", "Repository")
        REPORT_SERIES = _text_choice("report_series", "Report series")

    venue_id = models.BigAutoField(primary_key=True)
    name = models.CharField(max_length=300)
    venue_type = models.CharField(
        max_length=20,
        choices=VenueType.choices,
        default=VenueType.JOURNAL,
    )
    issn = models.CharField(max_length=9, null=True, blank=True, validators=[ISSN_VALIDATOR])
    publisher = models.CharField(max_length=200, null=True, blank=True)
    impact_factor = models.DecimalField(
        max_digits=6,
        decimal_places=3,
        null=True,
        blank=True,
        validators=NON_NEGATIVE,
    )
    country_code = models.CharField(max_length=2, null=True, blank=True)
    is_open_access = models.BooleanField(default=_as_default(False))
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."publication_venues"'
        constraints = [
            models.UniqueConstraint(fields=["name", "venue_type"], name="uq_venues"),
        ]

    def __str__(self):
        return str(self.name)


class Publication(models.Model):
    class Status(models.TextChoices):
        DRAFT = _text_choice("draft", "Draft")
        INTERNAL_REVIEW = _text_choice("internal_review", "Internal review")
        SUBMITTED = _text_choice("submitted", "Submitted")
        UNDER_REVIEW = _text_choice("under_review", "Under review")
        REVISION = _text_choice("revision", "Revision")
        ACCEPTED = _text_choice("accepted", "Accepted")
        PUBLISHED = _text_choice("published", "Published")
        REJECTED = _text_choice("rejected", "Rejected")
        WITHDRAWN = _text_choice("withdrawn", "Withdrawn")

    publication_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(
        Project,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="publications",
    )
    experiment = models.ForeignKey(
        Experiment,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="publications",
    )
    venue = models.ForeignKey(
        PublicationVenue,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="publications",
    )
    title = models.CharField(max_length=500)
    abstract = models.TextField(null=True, blank=True)
    doi = models.CharField(max_length=255, unique=True, null=True, blank=True)
    status = models.CharField(max_length=20, choices=Status.choices, default=Status.DRAFT)
    submission_date = models.DateField(null=True, blank=True)
    publication_date = models.DateField(null=True, blank=True)
    volume = models.CharField(max_length=20, null=True, blank=True)
    issue = models.CharField(max_length=20, null=True, blank=True)
    pages = models.CharField(max_length=30, null=True, blank=True)
    citation_count = models.PositiveIntegerField(default=_as_default(0))
    is_open_access = models.BooleanField(default=_as_default(False))
    keywords = ArrayField(models.TextField(), default=list, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."publications"'

    def __str__(self):
        return str(self.title)


class PublicationAuthor(models.Model):
    publication_author_id = models.BigAutoField(primary_key=True)
    publication = models.ForeignKey(
        Publication,
        on_delete=models.CASCADE,
        related_name="authors",
    )
    researcher = models.ForeignKey(
        Researcher,
        on_delete=models.RESTRICT,
        related_name="publication_credits",
    )
    author_order = models.PositiveSmallIntegerField(validators=POSITIVE_INT)
    is_corresponding = models.BooleanField(default=_as_default(False))
    affiliation_institution = models.ForeignKey(
        Institution,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="affiliated_publications",
    )
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."publication_authors"'
        ordering = ["publication", "author_order"]
        constraints = [
            models.UniqueConstraint(
                fields=["publication", "researcher"],
                name="uq_pub_author_person",
            ),
            models.UniqueConstraint(
                fields=["publication", "author_order"],
                name="uq_pub_author_order",
                deferrable=models.Deferrable.DEFERRED,
            ),
            models.UniqueConstraint(
                fields=["publication"],
                condition=Q(is_corresponding=True),
                name="uq_pub_corresponding",
            ),
        ]

    def __str__(self):
        return f"{self.researcher} #{self.author_order}"


class Document(models.Model):
    class DocumentType(models.TextChoices):
        PROPOSAL = _text_choice("proposal", "Proposal")
        ETHICS_CERTIFICATE = _text_choice("ethics_certificate", "Ethics certificate")
        DATASET = _text_choice("dataset", "Dataset")
        RECEIPT = _text_choice("receipt", "Receipt")
        MANUSCRIPT = _text_choice("manuscript", "Manuscript")
        REPORT = _text_choice("report", "Report")
        AGREEMENT = _text_choice("agreement", "Agreement")
        IMAGE = _text_choice("image", "Image")
        OTHER = _text_choice("other", "Other")

    document_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(
        Project,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="documents",
    )
    experiment = models.ForeignKey(
        Experiment,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="documents",
    )
    report = models.ForeignKey(
        Report,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="documents",
    )
    expense = models.ForeignKey(
        Expense,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="documents",
    )
    publication = models.ForeignKey(
        Publication,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="documents",
    )
    document_type = models.CharField(
        max_length=30,
        choices=DocumentType.choices,
        default=DocumentType.OTHER,
    )
    file_name = models.CharField(max_length=255)
    file_path = models.TextField()
    mime_type = models.CharField(max_length=100, null=True, blank=True)
    file_size_bytes = models.PositiveBigIntegerField(null=True, blank=True)
    checksum_sha256 = models.CharField(max_length=64, null=True, blank=True)
    version_no = models.PositiveIntegerField(default=_as_default(1), validators=POSITIVE_INT)
    is_confidential = models.BooleanField(default=_as_default(False))
    uploaded_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="uploaded_by",
        related_name="uploaded_documents",
    )
    created_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."documents"'
        constraints = [
            models.CheckConstraint(
                condition=_q_or(
                    Q(project__isnull=False),
                    Q(experiment__isnull=False),
                    Q(report__isnull=False),
                    Q(expense__isnull=False),
                    Q(publication__isnull=False),
                ),
                name="ck_documents_parent",
            ),
        ]

    def __str__(self):
        return str(self.file_name)


class EmailOTP(models.Model):
    """One-time code for a password reset or password change."""

    email_otp_id = models.BigAutoField(primary_key=True)
    account = models.ForeignKey(User, on_delete=models.CASCADE, related_name="email_otps")
    purpose = models.CharField(max_length=10)
    code_hash = models.CharField(max_length=128)
    expires_at = models.DateTimeField()
    consumed_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        db_table = '"django_app"."email_otp"'

    def __str__(self):
        return f"{self.purpose} for {self.account_id}"


class AccountAccess(models.Model):
    """Tracks whether a research user must replace a temporary password."""

    account_access_id = models.BigAutoField(primary_key=True)
    account = models.OneToOneField(User, on_delete=models.CASCADE, related_name="access")
    must_change_password = models.BooleanField(default=_as_default(True))

    class Meta:
        db_table = '"django_app"."account_access"'

    def __str__(self):
        return f"access for {self.account_id}"


class ResearchCategory(models.Model):
    research_category_id = models.SmallAutoField(primary_key=True)
    name = models.CharField(max_length=80, unique=True)
    description = models.TextField(null=True, blank=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."research_categories"'
        ordering = ["name"]

    def __str__(self):
        return str(self.name)


class ResearcherQualification(models.Model):
    class DegreeLevel(models.TextChoices):
        CERTIFICATE = _text_choice("certificate", "Certificate")
        DIPLOMA = _text_choice("diploma", "Diploma")
        BACHELOR = _text_choice("bachelor", "Bachelor")
        MASTER = _text_choice("master", "Master")
        DOCTORATE = _text_choice("doctorate", "Doctorate")
        OTHER = _text_choice("other", "Other")

    qualification_id = models.BigAutoField(primary_key=True)
    researcher = models.ForeignKey(
        Researcher,
        on_delete=models.CASCADE,
        related_name="qualifications",
    )
    degree_level = models.CharField(max_length=20, choices=DegreeLevel.choices)
    field_of_study = models.CharField(max_length=200)
    institution = models.CharField(max_length=200)
    year_awarded = models.SmallIntegerField()
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."researcher_qualifications"'
        ordering = ["-year_awarded"]

    def __str__(self):
        return f"{self.degree_level} in {self.field_of_study}"


class ProposalReview(models.Model):
    class Stage(models.TextChoices):
        SUPERVISOR = _text_choice("supervisor", "Supervisor")
        COMMITTEE = _text_choice("committee", "Committee")

    class Decision(models.TextChoices):
        RECOMMEND = _text_choice("recommend", "Recommend")
        RETURN = _text_choice("return", "Return")
        APPROVE = _text_choice("approve", "Approve")
        REJECT = _text_choice("reject", "Reject")

    proposal_review_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="proposal_reviews")
    submission_no = models.PositiveIntegerField()
    review_stage = models.CharField(max_length=20, choices=Stage.choices)
    reviewer = models.ForeignKey(
        User,
        on_delete=models.RESTRICT,
        db_column="reviewer_id",
        related_name="proposal_reviews",
    )
    decision = models.CharField(max_length=20, choices=Decision.choices)
    comments = models.TextField(null=True, blank=True)
    decided_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."proposal_reviews"'
        ordering = ["-decided_at"]

    def __str__(self):
        return f"{self.review_stage} {self.decision} on {self.project_id}"


class ProjectStatusHistory(models.Model):
    project_status_history_id = models.BigAutoField(primary_key=True)
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="status_history")
    from_status = models.CharField(max_length=20, null=True, blank=True)
    to_status = models.CharField(max_length=20)
    changed_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="changed_by",
        related_name="project_status_changes",
    )
    reason = models.TextField(null=True, blank=True)
    changed_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."project_status_history"'
        ordering = ["-changed_at"]

    def __str__(self):
        return f"{self.from_status} -> {self.to_status}"


class TaskHistory(models.Model):
    task_history_id = models.BigAutoField(primary_key=True)
    activity = models.ForeignKey(Activity, on_delete=models.CASCADE, related_name="history")
    changed_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="changed_by",
        related_name="task_changes",
    )
    old_status = models.CharField(max_length=15, null=True, blank=True)
    new_status = models.CharField(max_length=15)
    progress_percent = models.DecimalField(max_digits=5, decimal_places=2, null=True, blank=True)
    note = models.TextField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."task_history"'
        ordering = ["-created_at"]

    def __str__(self):
        return f"{self.old_status} -> {self.new_status}"


class UploadPolicy(models.Model):
    """Allowed paper formats and the maximum upload size, set by a reviewer."""

    policy_id = models.SmallAutoField(primary_key=True)
    allowed_extensions = ArrayField(models.TextField())
    max_size_mb = models.PositiveSmallIntegerField()
    set_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="set_by",
        related_name="upload_policies",
    )
    is_active = models.BooleanField(default=_as_default(True))
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."upload_policies"'

    def __str__(self):
        return f"{self.max_size_mb} MB: {', '.join(self.allowed_extensions)}"


class PaperSubmission(models.Model):
    class Status(models.TextChoices):
        SUBMITTED = _text_choice("submitted", "Submitted")
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")

    submission_id = models.BigAutoField(primary_key=True)
    title = models.CharField(max_length=300)
    summary = models.TextField(null=True, blank=True)
    status = models.CharField(max_length=20, choices=Status.choices, default=Status.SUBMITTED)
    version_no = models.PositiveIntegerField(default=_as_default(1))
    file_name = models.CharField(max_length=255)
    stored_path = models.TextField()
    mime_type = models.CharField(max_length=120)
    file_size_bytes = models.BigIntegerField()
    checksum_sha256 = models.CharField(max_length=64)
    client_token = models.UUIDField(unique=True)
    submitted_by = models.ForeignKey(
        User,
        on_delete=models.RESTRICT,
        db_column="submitted_by",
        related_name="paper_submissions",
    )
    policy = models.ForeignKey(
        UploadPolicy,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="policy_id",
        related_name="submissions",
    )
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."paper_submissions"'
        ordering = ["-created_at"]

    def __str__(self):
        return str(self.title)


class PaperReview(models.Model):
    class ReviewerRole(models.TextChoices):
        SUPERVISOR = _text_choice("supervisor", "Supervisor")
        REVIEWER = _text_choice("reviewer", "Reviewer")

    class Decision(models.TextChoices):
        APPROVED = _text_choice("approved", "Approved")
        REJECTED = _text_choice("rejected", "Rejected")

    review_id = models.BigAutoField(primary_key=True)
    submission = models.ForeignKey(
        PaperSubmission,
        on_delete=models.CASCADE,
        related_name="reviews",
    )
    reviewer = models.ForeignKey(
        User,
        on_delete=models.RESTRICT,
        db_column="reviewer_id",
        related_name="paper_reviews",
    )
    reviewer_role = models.CharField(max_length=20, choices=ReviewerRole.choices)
    decision = models.CharField(max_length=20, choices=Decision.choices)
    comments = models.TextField()
    corrections = models.TextField(null=True, blank=True)
    feedback_user = models.ForeignKey(
        User,
        on_delete=models.RESTRICT,
        null=True,
        blank=True,
        db_column="feedback_user_id",
        related_name="paper_feedback",
    )
    email_sent_at = models.DateTimeField(null=True, blank=True)
    decided_at = models.DateTimeField(auto_now_add=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."paper_reviews"'
        ordering = ["-decided_at"]

    def __str__(self):
        return f"{self.decision} on {self.submission_id}"


class Unit(models.Model):
    unit_id = models.SmallAutoField(primary_key=True)
    code = models.CharField(max_length=30, unique=True)
    name = models.CharField(max_length=80)
    dimension = models.CharField(max_length=40, default="other")
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."units"'
        ordering = ["code"]

    def __str__(self):
        return str(self.code)


class UnitConversion(models.Model):
    conversion_id = models.SmallAutoField(primary_key=True)
    from_unit = models.ForeignKey(Unit, on_delete=models.CASCADE, related_name="conversions_from")
    to_unit = models.ForeignKey(Unit, on_delete=models.CASCADE, related_name="conversions_to")
    factor = models.DecimalField(max_digits=18, decimal_places=8)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."unit_conversions"'

    def __str__(self):
        return f"{self.from_unit_id} to {self.to_unit_id}"


class Parameter(models.Model):
    class DataType(models.TextChoices):
        NUMERIC = _text_choice("numeric", "Numeric")
        TEXT = _text_choice("text", "Text")
        DATE = _text_choice("date", "Date")
        BOOLEAN = _text_choice("boolean", "Boolean")

    parameter_id = models.SmallAutoField(primary_key=True)
    code = models.CharField(max_length=40, unique=True)
    name = models.CharField(max_length=120)
    category = models.CharField(max_length=40)
    data_type = models.CharField(max_length=20, choices=DataType.choices, default=DataType.NUMERIC)
    unit = models.ForeignKey(Unit, on_delete=models.SET_NULL, null=True, blank=True, related_name="parameters")
    min_value = models.DecimalField(max_digits=18, decimal_places=6, null=True, blank=True)
    max_value = models.DecimalField(max_digits=18, decimal_places=6, null=True, blank=True)
    description = models.TextField(null=True, blank=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."parameters"'
        ordering = ["category", "name"]

    def __str__(self):
        return str(self.name)


class ResearchTemplate(models.Model):
    template_id = models.SmallAutoField(primary_key=True)
    code = models.CharField(max_length=40, unique=True)
    name = models.CharField(max_length=120)
    summary = models.TextField(null=True, blank=True)
    definition = models.JSONField(default=dict)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."research_templates"'
        ordering = ["name"]

    def __str__(self):
        return str(self.name)


class ObservationUnit(models.Model):
    class UnitType(models.TextChoices):
        PLOT = _text_choice("plot", "Plot")
        ANIMAL = _text_choice("animal", "Animal")
        TREE = _text_choice("tree", "Tree")
        SOIL_SAMPLE = _text_choice("soil_sample", "Soil sample")
        HOUSEHOLD = _text_choice("household", "Household")
        FARM = _text_choice("farm", "Farm")
        POND = _text_choice("pond", "Pond")

    observation_unit_id = models.BigAutoField(primary_key=True)
    code = models.CharField(max_length=40, unique=True)
    name = models.CharField(max_length=160)
    unit_type = models.CharField(max_length=30, choices=UnitType.choices)
    experiment = models.ForeignKey(
        Experiment,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="observation_units",
    )
    treatment = models.ForeignKey(
        ExperimentTreatment,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="observation_units",
    )
    latitude = models.DecimalField(max_digits=9, decimal_places=6, null=True, blank=True)
    longitude = models.DecimalField(max_digits=9, decimal_places=6, null=True, blank=True)
    custom_attributes = models.JSONField(default=dict, blank=True)
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."observation_units"'
        ordering = ["code"]

    def __str__(self):
        return str(self.code)


class Observation(models.Model):
    class QcStatus(models.TextChoices):
        RAW = _text_choice("raw", "Raw")
        VALIDATED = _text_choice("validated", "Validated")
        FLAGGED = _text_choice("flagged", "Flagged")
        REJECTED = _text_choice("rejected", "Rejected")

    observation_id = models.BigAutoField(primary_key=True)
    observation_unit = models.ForeignKey(ObservationUnit, on_delete=models.CASCADE, related_name="observations")
    parameter = models.ForeignKey(Parameter, on_delete=models.RESTRICT, related_name="observations")
    value_numeric = models.DecimalField(max_digits=18, decimal_places=6, null=True, blank=True)
    value_text = models.TextField(null=True, blank=True)
    qc_status = models.CharField(max_length=20, choices=QcStatus.choices, default=QcStatus.RAW)
    measured_on = models.DateField()
    latitude = models.DecimalField(max_digits=9, decimal_places=6, null=True, blank=True)
    longitude = models.DecimalField(max_digits=9, decimal_places=6, null=True, blank=True)
    source = models.CharField(max_length=20, default="manual")
    remarks = models.TextField(null=True, blank=True)
    recorded_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="recorded_by",
        related_name="recorded_observations",
    )
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."observations"'
        ordering = ["-measured_on", "-observation_id"]

    def __str__(self):
        return f"{self.parameter_id} on {self.measured_on}"


class DatasetVersion(models.Model):
    dataset_version_id = models.BigAutoField(primary_key=True)
    title = models.CharField(max_length=200)
    notes = models.TextField(null=True, blank=True)
    snapshot = models.JSONField()
    publication = models.ForeignKey(
        "Publication",
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="dataset_versions",
    )
    frozen_at = models.DateTimeField(auto_now_add=True)
    created_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="created_by",
        related_name="frozen_datasets",
    )

    class Meta:
        managed = False
        db_table = '"research"."dataset_versions"'
        ordering = ["-frozen_at"]

    def __str__(self):
        return str(self.title)


class WebExtract(models.Model):
    extract_id = models.BigAutoField(primary_key=True)
    source_url = models.TextField()
    page_title = models.CharField(max_length=300, null=True, blank=True)
    summary = models.TextField(null=True, blank=True)
    content = models.JSONField()
    retrieved_at = models.DateTimeField(auto_now_add=True)
    recorded_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="recorded_by",
        related_name="web_extracts",
    )
    row_version = models.IntegerField(default=_as_default(1))
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        managed = False
        db_table = '"research"."web_extracts"'
        ordering = ["-retrieved_at"]

    def __str__(self):
        return str(self.page_title or self.source_url)


class LedgerAccount(models.Model):
    class AccountType(models.TextChoices):
        ASSET = _text_choice("asset", "Asset")
        LIABILITY = _text_choice("liability", "Liability")
        EQUITY = _text_choice("equity", "Equity")
        INCOME = _text_choice("income", "Income")
        EXPENSE = _text_choice("expense", "Expense")

    account_id = models.SmallAutoField(primary_key=True)
    code = models.CharField(max_length=10, unique=True)
    name = models.CharField(max_length=120)
    account_type = models.CharField(max_length=20, choices=AccountType.choices)
    is_active = models.BooleanField(default=_as_default(True))
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."ledger_accounts"'
        ordering = ["code"]

    def __str__(self):
        return f"{self.code} {self.name}"


class JournalEntry(models.Model):
    entry_id = models.BigAutoField(primary_key=True)
    entry_no = models.CharField(max_length=30, unique=True)
    entry_at = models.DateTimeField()
    description = models.CharField(max_length=300)
    currency = models.CharField(max_length=3, default="USD")
    project = models.ForeignKey(
        Project,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="ledger_entries",
    )
    budget = models.ForeignKey(
        Budget,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="ledger_entries",
    )
    expense = models.ForeignKey(
        Expense,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="ledger_entries",
    )
    created_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="created_by",
        related_name="journal_entries",
    )
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."journal_entries"'
        ordering = ["-entry_at"]

    def __str__(self):
        return str(self.entry_no)


class JournalLine(models.Model):
    line_id = models.BigAutoField(primary_key=True)
    entry = models.ForeignKey(JournalEntry, on_delete=models.CASCADE, related_name="lines")
    account = models.ForeignKey(LedgerAccount, on_delete=models.RESTRICT, related_name="lines")
    debit = models.DecimalField(max_digits=15, decimal_places=2, default=_as_default(0))
    credit = models.DecimalField(max_digits=15, decimal_places=2, default=_as_default(0))

    class Meta:
        managed = False
        db_table = '"research"."journal_lines"'

    def __str__(self):
        return f"{self.account} {self.debit} / {self.credit}"


class FinanceReceipt(models.Model):
    receipt_id = models.BigAutoField(primary_key=True)
    receipt_no = models.CharField(max_length=40, unique=True)
    issued_at = models.DateTimeField()
    person_name = models.CharField(max_length=200)
    amount = models.DecimalField(max_digits=15, decimal_places=2, validators=POSITIVE_MONEY)
    currency = models.CharField(max_length=3, default="USD")
    description = models.CharField(max_length=300)
    debit_account = models.CharField(max_length=160)
    credit_account = models.CharField(max_length=160)
    project = models.ForeignKey(
        Project,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="finance_receipts",
    )
    entry = models.ForeignKey(
        JournalEntry,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="receipts",
    )
    issued_by = models.ForeignKey(
        User,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        db_column="issued_by",
        related_name="issued_receipts",
    )
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        managed = False
        db_table = '"research"."finance_receipts"'
        ordering = ["-issued_at"]

    def __str__(self):
        return str(self.receipt_no)
