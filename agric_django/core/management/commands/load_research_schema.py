"""Load the research database structure on an empty host database."""

from pathlib import Path

from django.conf import settings
from django.core.management.base import BaseCommand
from django.db import connection
from psycopg.pq import ExecStatus


class Command(BaseCommand):
    help = "Create the research and django_app schemas when they are not there yet."

    def handle(self, *args, **options):
        with connection.cursor() as cursor:
            cursor.execute("SELECT to_regclass('research.users')")
            has_users = cursor.fetchone()[0] is not None
            cursor.execute(
                """
                SELECT 1
                FROM pg_indexes
                WHERE schemaname = 'research'
                  AND indexname = 'trgm_projects_title'
                """
            )
            has_search_index = cursor.fetchone() is not None
            if has_users and has_search_index:
                self.stdout.write("Research schema is already loaded.")
                return
            if has_users or has_search_index:
                cursor.execute("DROP SCHEMA IF EXISTS research CASCADE")
                cursor.execute("DROP SCHEMA IF EXISTS django_app CASCADE")

        sql_path = Path(settings.BASE_DIR) / "sql" / "000_baseline.sql"
        script = sql_path.read_text(encoding="utf-8")
        pgconn = connection.connection.pgconn
        result = pgconn.exec_(script.encode("utf-8"))
        while result is not None:
            status = result.status
            if status not in (ExecStatus.COMMAND_OK, ExecStatus.TUPLES_OK, ExecStatus.EMPTY_QUERY):
                detail = pgconn.error_message.decode("utf-8", errors="replace")
                raise RuntimeError(detail.strip() or "Could not load the research schema.")
            result = pgconn.get_result()
        self.stdout.write(self.style.SUCCESS("Loaded the research schema."))
