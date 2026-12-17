"""Navigation and read-only registers for the research desk."""

from core.models import (
    Activity,
    AuditLog,
    Budget,
    Experiment,
    Notification,
    Project,
    Publication,
    Report,
    Researcher,
)

PROPOSAL_STATUSES = (
    "draft",
    "submitted",
    "under_review",
    "returned",
    "approved",
    "rejected",
)


def _label(value):
    return str(value or "—").replace("_", " ")


def _cells(record, fields):
    return [field(record) for field in fields]


MODULES = {
    "researchers": {
        "title": "Researchers",
        "group": "Research",
        "icon": "bi-person-badge",
        "summary": "Profiles, staff numbers, departments, and specializations.",
        "columns": ["Name", "Email", "Staff number", "Position"],
        "queryset": lambda: Researcher.objects.order_by("last_name", "first_name"),
        "row": lambda record: [
            f"{record.first_name} {record.last_name}",
            record.email,
            record.staff_number or "—",
            record.position or "—",
        ],
    },
    "projects": {
        "title": "Projects",
        "group": "Research",
        "icon": "bi-folder2-open",
        "summary": "Registered projects, codes, status, and progress.",
        "columns": ["Code", "Title", "Status", "Progress"],
        "queryset": lambda: Project.objects.order_by("-updated_at"),
        "row": lambda record: [
            record.project_code,
            record.title,
            _label(record.status),
            f"{record.progress_percent}%",
        ],
    },
    "proposals": {
        "title": "Proposals",
        "group": "Research",
        "icon": "bi-file-earmark-text",
        "summary": "Drafts, submissions, and committee decisions.",
        "columns": ["Code", "Title", "Status"],
        "queryset": lambda: Project.objects.filter(status__in=PROPOSAL_STATUSES).order_by("-updated_at"),
        "row": lambda record: [record.project_code, record.title, _label(record.status)],
    },
    "tasks": {
        "title": "Tasks",
        "group": "Research",
        "icon": "bi-check2-square",
        "summary": "Assigned work, priority, and deadlines.",
        "columns": ["Task", "Status", "Priority", "Due"],
        "queryset": lambda: Activity.objects.order_by("end_date", "title"),
        "row": lambda record: [
            record.title,
            _label(record.status),
            _label(record.priority),
            record.end_date.isoformat() if record.end_date else "—",
        ],
    },
    "experiments": {
        "title": "Experiments",
        "group": "Research",
        "icon": "bi-clipboard-data",
        "summary": "Field and lab experiments and their status.",
        "columns": ["Code", "Title", "Status"],
        "queryset": lambda: Experiment.objects.order_by("-created_at"),
        "row": lambda record: [record.experiment_code, record.title, _label(record.status)],
    },
    "budgets": {
        "title": "Budgets",
        "group": "Finance",
        "icon": "bi-cash-stack",
        "summary": "Allocations, debits, credits, the balance sheet, and receipts.",
        "columns": ["Year", "Amount", "Currency"],
        "queryset": lambda: Budget.objects.select_related("project").order_by("-fiscal_year"),
        "row": lambda record: [
            str(record.fiscal_year),
            f"{record.allocated_amount:,.2f}",
            record.currency,
        ],
    },
    "reports": {
        "title": "Reports",
        "group": "Outputs",
        "icon": "bi-journal-text",
        "summary": "Progress, financial, and technical reports.",
        "columns": ["Title", "Type", "Status"],
        "queryset": lambda: Report.objects.order_by("-created_at"),
        "row": lambda record: [record.title, _label(record.report_type), _label(record.status)],
    },
    "publications": {
        "title": "Publications",
        "group": "Outputs",
        "icon": "bi-book",
        "summary": "Papers and other outputs linked to projects.",
        "columns": ["Title", "Status", "Published"],
        "queryset": lambda: Publication.objects.order_by("-created_at"),
        "row": lambda record: [
            record.title,
            _label(record.status),
            record.publication_date.isoformat() if record.publication_date else "—",
        ],
    },
    "notifications": {
        "title": "Notifications",
        "group": "Desk",
        "icon": "bi-bell",
        "summary": "Decisions and reminders for signed-in accounts.",
        "columns": ["Title", "Type", "Read"],
        "queryset": lambda: Notification.objects.order_by("-created_at"),
        "row": lambda record: [record.title, _label(record.notification_type), "Read" if record.is_read else "Unread"],
    },
    "audit": {
        "title": "Audit log",
        "group": "Desk",
        "icon": "bi-shield-check",
        "summary": "Database changes recorded for accountability.",
        "columns": ["When", "Action", "Table"],
        "queryset": lambda: AuditLog.objects.order_by("-created_at"),
        "row": lambda record: [
            record.created_at.strftime("%Y-%m-%d %H:%M") if record.created_at else "—",
            record.action,
            record.table_name,
        ],
    },
}

NAV_GROUPS = ("Research", "Finance", "Outputs", "Desk")
