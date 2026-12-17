def mask_email(value):
    """Hide most of an email while leaving enough to recognize the inbox."""
    email = "" if value is None else str(value).strip()
    if "@" not in email:
        return "••••"
    local, domain = email.split("@", 1)
    if len(local) <= 1:
        masked_local = "•"
    elif len(local) == 2:
        masked_local = local[0] + "•"
    else:
        masked_local = local[0] + ("•" * min(len(local) - 2, 6)) + local[-1]
    labels = domain.split(".")
    host = labels[0] if labels else ""
    if not host:
        masked_host = "••••"
    elif len(host) == 1:
        masked_host = host + "•••"
    else:
        masked_host = host[0] + ("•" * min(len(host) - 1, 4))
    tail = "." + ".".join(labels[1:]) if len(labels) > 1 else ""
    return f"{masked_local}@{masked_host}{tail}"
