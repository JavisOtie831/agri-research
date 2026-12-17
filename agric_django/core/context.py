from core.desk import MODULES, NAV_GROUPS
from core.models import Notification
from core.permissions import role_names


def desk(request):
    groups = []
    for name in NAV_GROUPS:
        items = [
            {"slug": slug, "title": spec["title"], "icon": spec["icon"]}
            for slug, spec in MODULES.items()
            if spec["group"] == name
        ]
        if name == "Research":
            items.insert(0, {"slug": "papers", "title": "Papers", "icon": "bi-file-earmark-arrow-up"})
            items.insert(1, {"slug": "progress", "title": "Progress", "icon": "bi-activity"})
            items.insert(2, {"slug": "data", "title": "Field data", "icon": "bi-geo-alt"})
        if items:
            groups.append({"name": name, "items": items})
    unread = 0
    user = getattr(request, "user", None)
    if getattr(user, "is_authenticated", False):
        unread = Notification.objects.filter(
            user__username__iexact=user.get_username(),
            is_read=False,
        ).count()
    return {
        "desk_roles": role_names(request.user),
        "desk_nav": groups,
        "unread_notifications": unread,
    }
