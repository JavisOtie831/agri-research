"""Database transactions that BEGIN, then COMMIT or ROLLBACK."""

from django.db import connection, transaction


def run_in_transaction(operation, audit_user_id=None, client_ip=None):
    """
    Start a transaction with BEGIN.

    ``operation`` runs inside that transaction. A normal return COMMITs.
    Any exception ROLLBACKs and is raised again.
    """
    transaction.set_autocommit(False)
    try:
        try:
            with connection.cursor() as cursor:
                cursor.execute("BEGIN")
                cursor.execute(
                    "SELECT set_config('app.current_user_id', %s, true)",
                    ["" if audit_user_id is None else str(audit_user_id)],
                )
                cursor.execute(
                    "SELECT set_config('app.client_ip', %s, true)",
                    ["" if not client_ip else str(client_ip)],
                )
            result = operation()
            transaction.commit()
            return result
        except Exception:
            transaction.rollback()
            raise
    finally:
        transaction.set_autocommit(True)
