from django.test import SimpleTestCase

import zipfile
from io import BytesIO

from datetime import date, datetime
from decimal import Decimal

from core.agdata import RowIssue, clean_row, parse_table
from core.experiments import measurement_charts, next_experiment_code
from core.finance import (
    AccountTotal,
    FinanceError,
    balance_sheet,
    budget_figures,
    format_money,
    parse_amount,
    render_receipt_pdf,
    trial_balance,
)
from core.projects import _from_taken
from core.rates import CACHE_SECONDS, RateError, convert, cross_rate, currency_choices, latest_rates, parse_rate_payload
from core.researchers import next_staff_number
from core.scrape import ScrapeError, ensure_public_url, organize_html
from core.papers import PaperError, inspect_upload
from core.permissions import (
    EXTERNAL_COLLABORATOR,
    FINANCE_OFFICER,
    PRINCIPAL_INVESTIGATOR,
    REPORT_REVIEWER,
    RESEARCH_DIRECTOR,
    RESEARCHER,
    SUPERVISOR,
    can_approve_expense,
    can_edit_project,
    can_open_project,
    can_post_ledger,
    can_review_paper,
    can_review_proposal,
    can_see_all_progress,
    can_set_upload_policy,
    can_submit_paper,
    can_view_project,
)


class PermissionTests(SimpleTestCase):
    def test_researcher_sees_only_member_projects(self):
        roles = {RESEARCHER}
        self.assertTrue(can_view_project(roles=roles, is_member=True, is_pi=False))
        self.assertFalse(can_view_project(roles=roles, is_member=False, is_pi=False))

    def test_supervisor_sees_supervised_membership_only(self):
        roles = {SUPERVISOR}
        self.assertTrue(can_view_project(roles=roles, is_member=True, is_pi=False))
        self.assertFalse(can_view_project(roles=roles, is_member=False, is_pi=False))

    def test_finance_can_view_but_not_edit_research(self):
        roles = {FINANCE_OFFICER}
        self.assertTrue(can_view_project(roles=roles, is_member=False, is_pi=False))
        self.assertFalse(
            can_edit_project(roles=roles, is_member=True, membership_role="team_member", is_pi=False)
        )
        self.assertTrue(can_approve_expense(roles=roles))

    def test_collaborator_is_read_only_on_the_assigned_project(self):
        roles = {EXTERNAL_COLLABORATOR, RESEARCHER}
        self.assertTrue(can_view_project(roles=roles, is_member=True, is_pi=False))
        self.assertFalse(
            can_edit_project(roles=roles, is_member=True, membership_role="collaborator", is_pi=False)
        )

    def test_principal_investigator_can_edit_their_project(self):
        roles = {PRINCIPAL_INVESTIGATOR}
        self.assertTrue(
            can_edit_project(roles=roles, is_member=True, membership_role="principal_investigator", is_pi=True)
        )

    def test_owner_cannot_review_their_own_proposal(self):
        roles = {SUPERVISOR, RESEARCH_DIRECTOR}
        self.assertFalse(can_review_proposal(roles=roles, is_owner=True, stage="supervisor"))
        self.assertFalse(can_review_proposal(roles=roles, is_owner=True, stage="committee"))

    def test_supervisor_recommends_and_committee_approves(self):
        self.assertTrue(can_review_proposal(roles={SUPERVISOR}, is_owner=False, stage="supervisor"))
        self.assertFalse(can_review_proposal(roles={SUPERVISOR}, is_owner=False, stage="committee"))
        self.assertTrue(can_review_proposal(roles={RESEARCH_DIRECTOR}, is_owner=False, stage="committee"))
        self.assertFalse(can_review_proposal(roles={RESEARCHER}, is_owner=False, stage="supervisor"))

    def test_paper_upload_follows_the_assigned_role(self):
        self.assertTrue(can_submit_paper(roles={RESEARCHER}))
        self.assertFalse(can_submit_paper(roles={FINANCE_OFFICER}))
        self.assertFalse(can_submit_paper(roles={EXTERNAL_COLLABORATOR}))
        self.assertTrue(can_review_paper(roles={SUPERVISOR}, is_owner=False))
        self.assertTrue(can_review_paper(roles={REPORT_REVIEWER}, is_owner=False))
        self.assertFalse(can_review_paper(roles={SUPERVISOR}, is_owner=True))
        self.assertFalse(can_review_paper(roles={RESEARCHER}, is_owner=False))
        self.assertTrue(can_set_upload_policy(roles={REPORT_REVIEWER}))
        self.assertFalse(can_set_upload_policy(roles={RESEARCHER}))
        self.assertTrue(can_see_all_progress(roles={SUPERVISOR}))
        self.assertTrue(can_see_all_progress(roles={REPORT_REVIEWER}))
        self.assertTrue(can_see_all_progress(roles=set()))
        self.assertFalse(can_see_all_progress(roles={RESEARCHER}))
        self.assertFalse(can_see_all_progress(roles={FINANCE_OFFICER}))

    def test_an_account_with_no_role_can_run_the_desk(self):
        roles = set()
        self.assertTrue(can_view_project(roles=roles, is_member=False, is_pi=False))
        self.assertTrue(can_edit_project(roles=roles, is_member=False, membership_role=None, is_pi=False))
        self.assertTrue(can_open_project(roles=roles))
        self.assertTrue(can_post_ledger(roles=roles))

    def test_finance_posts_the_books_and_a_researcher_does_not(self):
        self.assertTrue(can_post_ledger(roles={FINANCE_OFFICER}))
        self.assertFalse(can_post_ledger(roles={RESEARCHER}))
        self.assertFalse(can_open_project(roles={FINANCE_OFFICER}))
        self.assertTrue(can_open_project(roles={RESEARCHER}))


class PaperFileTests(SimpleTestCase):
    def test_pdf_and_word_and_csv_match_their_contents(self):
        allowed = {"pdf", "docx", "csv", "xlsx"}
        limit = 20 * 1024 * 1024
        pdf = inspect_upload("study.pdf", b"%PDF-1.4\ntrailer\n%%EOF", allowed=allowed, max_bytes=limit)
        self.assertEqual(pdf["mime_type"], "application/pdf")
        self.assertEqual(len(pdf["checksum_sha256"]), 64)
        document = _zip("word/document.xml")
        word = inspect_upload("form.docx", document, allowed=allowed, max_bytes=limit)
        self.assertTrue(word["mime_type"].endswith("wordprocessingml.document"))
        sheet = inspect_upload("study.csv", b"crop,yield\nmaize,4\n", allowed=allowed, max_bytes=limit)
        self.assertEqual(sheet["mime_type"], "text/csv")

    def test_a_pdf_renamed_to_csv_is_rejected(self):
        with self.assertRaises(PaperError):
            inspect_upload(
                "study.csv",
                b"%PDF-1.4\ntrailer\n%%EOF",
                allowed={"csv", "pdf"},
                max_bytes=1024,
            )

    def test_oversize_and_unlisted_formats_are_rejected(self):
        with self.assertRaises(PaperError):
            inspect_upload("study.pdf", b"%PDF-1.4\n", allowed={"pdf"}, max_bytes=4)
        with self.assertRaises(PaperError):
            inspect_upload("notes.txt", b"hello", allowed={"pdf"}, max_bytes=1024)


class FlexibleReadingTests(SimpleTestCase):
    def test_a_located_numeric_reading_is_accepted(self):
        row = clean_row(
            {
                "unit_code": "PLOT-A",
                "unit_name": "North plot",
                "unit_type": "plot",
                "parameter_code": "soil_ph",
                "value": "6.2",
                "measured_on": "2026-02-10",
                "latitude": "-1.292",
                "longitude": "36.822",
            },
            {"soil_ph": _parameter()},
            set(),
            set(),
        )
        self.assertEqual(row["value_numeric"], Decimal("6.2"))
        self.assertEqual(row["latitude"], Decimal("-1.292"))

    def test_out_of_range_unknown_and_duplicate_rows_are_rejected(self):
        parameter = _parameter()
        with self.assertRaises(RowIssue) as high:
            clean_row(_reading("20"), {"soil_ph": parameter}, set(), set())
        self.assertIn("maximum", high.exception.messages[0])
        with self.assertRaises(RowIssue) as unknown:
            clean_row(_reading("6"), {}, set(), set())
        self.assertIn("Unknown parameter", unknown.exception.messages[0])
        seen = {("SOIL-1", "soil_ph", date(2026, 2, 10))}
        with self.assertRaises(RowIssue) as duplicate:
            clean_row(_reading("6.2"), {"soil_ph": parameter}, seen, set())
        self.assertIn("already recorded", duplicate.exception.messages[0])

    def test_latitude_without_longitude_is_rejected(self):
        raw = _reading("6.2")
        raw["latitude"] = "1.2"
        with self.assertRaises(RowIssue) as caught:
            clean_row(raw, {"soil_ph": _parameter()}, set(), set())
        self.assertIn("together", caught.exception.messages[0])

    def test_csv_rows_keep_coordinates(self):
        rows = parse_table(
            "readings.csv",
            b"unit_code,parameter_code,value,measured_on,latitude,longitude\nPLOT-A,ndvi,0.42,2026-04-01,-1.29,36.82\n",
        )
        self.assertEqual(rows[0]["latitude"], "-1.29")
        self.assertEqual(rows[0]["parameter_code"], "ndvi")


class StaffNumberTests(SimpleTestCase):
    def test_the_first_id_of_a_year_starts_at_one(self):
        self.assertEqual(next_staff_number(year=2026, taken=[]), "ARP-2026-0001")

    def test_the_next_id_follows_the_highest_issued_number(self):
        taken = ["ARP-2026-0002", "ARP-2026-0010", "ARP-2025-0099"]
        self.assertEqual(next_staff_number(year=2026, taken=taken), "ARP-2026-0011")


class WebCollectionTests(SimpleTestCase):
    def test_a_page_is_split_into_sections_facts_and_tables(self):
        page = """
        <html><head><title>Valley station</title>
        <meta name="description" content="Rain recorded at the station.">
        </head><body>
        <h2>Season</h2><p>Rain was recorded beside the plots.</p>
        <dl><dt>Station</dt><dd>Valley</dd></dl>
        <table><tr><th>Month</th><th>Rain</th></tr><tr><td>March</td><td>120</td></tr></table>
        <table><tr><th>Plot</th><th>Yield</th><th>Year</th></tr><tr><td>North</td><td>4.2</td><td>2024</td></tr></table>
        </body></html>
        """
        organized = organize_html(page, "https://example.test/rain")
        self.assertEqual(organized["title"], "Valley station")
        self.assertEqual(organized["sections"][0]["heading"], "Season")
        labels = {item["label"] for item in organized["facts"]}
        self.assertIn("Station", labels)
        self.assertIn("March", labels)
        self.assertEqual(len(organized["tables"]), 2)
        self.assertEqual(organized["tables"][1]["headers"], ["Plot", "Yield", "Year"])

    def test_a_page_of_prose_is_kept_under_its_title(self):
        page = (
            "<html><head><title>Station notes</title></head><body>"
            "<p>Rainfall beside the trial plots was written up for the season report and shared with the station.</p>"
            "</body></html>"
        )
        organized = organize_html(page, "https://example.test/notes")
        self.assertEqual(organized["sections"][0]["heading"], "Station notes")
        self.assertIn("Rainfall", organized["sections"][0]["text"])

    def test_private_and_local_addresses_are_refused(self):
        for address in ("http://127.0.0.1/secret", "http://10.1.2.3/data", "http://169.254.169.254/", "http://localhost/admin", "file:///c:/notes.html"):
            with self.assertRaises(ScrapeError):
                ensure_public_url(address)


class LedgerTests(SimpleTestCase):
    def test_a_payment_and_a_grant_keep_the_sheet_in_balance(self):
        accounts = [
            AccountTotal("1000", "Cash", "asset", Decimal("1000.00"), Decimal("250.00")),
            AccountTotal("4000", "Grant income", "income", Decimal("0.00"), Decimal("1000.00")),
            AccountTotal("5000", "Research expenses", "expense", Decimal("250.00"), Decimal("0.00")),
        ]
        trial = trial_balance(accounts)
        sheet = balance_sheet(accounts)
        self.assertTrue(trial["balanced"])
        self.assertEqual(trial["debit_total"], Decimal("1250.00"))
        self.assertTrue(sheet["equation_ok"])
        self.assertEqual(sheet["net_assets"], Decimal("750.00"))
        self.assertEqual(sheet["surplus"], Decimal("750.00"))
        self.assertEqual(sheet["debit_total"], sheet["credit_total"])

    def test_a_deficit_still_balances_the_columns(self):
        accounts = [
            AccountTotal("1000", "Cash", "asset", Decimal("0.00"), Decimal("100.00")),
            AccountTotal("5000", "Research expenses", "expense", Decimal("100.00"), Decimal("0.00")),
        ]
        sheet = balance_sheet(accounts)
        self.assertEqual(sheet["surplus"], Decimal("-100.00"))
        self.assertTrue(sheet["balanced"])
        self.assertTrue(sheet["equation_ok"])
        self.assertEqual(sheet["net_assets"], Decimal("-100.00"))

    def test_amount_rules_and_budget_availability(self):
        self.assertEqual(parse_amount("1,250.50"), Decimal("1250.50"))
        with self.assertRaises(FinanceError):
            parse_amount("10.999")
        with self.assertRaises(FinanceError):
            parse_amount("0")
        figures = budget_figures("1000", "250.00", "100")
        self.assertEqual(figures["available"], Decimal("650.00"))
        self.assertEqual(format_money(Decimal("-20"), "KES"), "-KES 20.00")

    def test_the_receipt_pdf_names_the_person_and_the_amount(self):
        pdf = render_receipt_pdf(
            {
                "number": "RCP-2026-0001",
                "issued_at": "2026-12-17 18:45 UTC",
                "person": "Jane Achieng",
                "amount": "USD 250.00",
                "description": "Field labour",
                "project": "ARP-2026-0001 Maize",
                "debit_account": "5000 Research expenses",
                "credit_account": "1000 Cash",
                "entry_no": "JRN-2026-0004",
                "issued_by": "finance",
            }
        )
        self.assertTrue(pdf.startswith(b"%PDF-"))
        self.assertIn(b"Jane Achieng", pdf)
        self.assertIn(b"USD 250.00", pdf)
        self.assertIn(b"2026-12-17 18:45 UTC", pdf)


class RateTests(SimpleTestCase):
    def test_dollars_and_euros_convert_into_shillings(self):
        table = parse_rate_payload(
            {
                "date": "2026-12-16",
                "base": "USD",
                "rates": {"KES": "130.268965", "EUR": "0.93423"},
            }
        )
        self.assertEqual(table["date"], "2026-12-16")
        self.assertEqual(convert(Decimal("10"), "USD", "KES", table), Decimal("1302.69"))
        self.assertEqual(convert(Decimal("100"), "EUR", "KES", table), Decimal("13943.99"))
        self.assertEqual(cross_rate("USD", "KES", table), Decimal("130.268965"))
        self.assertEqual(convert(Decimal("5"), "KES", "KES", table), Decimal("5.00"))
        self.assertEqual([item["code"] for item in currency_choices(table)][:2], ["KES", "USD"])
        with self.assertRaises(RateError):
            convert(Decimal("1"), "USD", "XXX", table)

    def test_a_loaded_table_is_reused_until_it_is_half_an_hour_old(self):
        calls = []

        def loader():
            calls.append(1)
            return {"date": "2026-12-16", "base": "USD", "rates": {"KES": "130.268965"}}

        store = {}
        latest_rates(loader=loader, now=0, store=store)
        latest_rates(loader=loader, now=10, store=store)
        self.assertEqual(len(calls), 1)
        latest_rates(loader=loader, now=CACHE_SECONDS, store=store)
        self.assertEqual(len(calls), 2)


class ExperimentChartTests(SimpleTestCase):
    def test_codes_and_charts_follow_the_readings(self):
        self.assertEqual(next_experiment_code(year=2026, taken=[]), "EXP-2026-0001")
        self.assertEqual(next_experiment_code(year=2026, taken=["EXP-2026-0003"]), "EXP-2026-0004")
        self.assertEqual(_from_taken(2026, ["ARP-2026-0002"]), "ARP-2026-0003")
        charts = measurement_charts(
            [
                {"parameter": "Yield", "unit": "t/ha", "treatment": "Control", "measured_at": datetime(2026, 3, 1, 9, 0), "value": Decimal("1.0")},
                {"parameter": "Yield", "unit": "t/ha", "treatment": "Control", "measured_at": datetime(2026, 3, 1, 9, 0), "value": Decimal("3.0")},
                {"parameter": "Yield", "unit": "t/ha", "treatment": "Fertilizer", "measured_at": datetime(2026, 4, 1, 9, 0), "value": Decimal("4.0")},
                {"parameter": "Height", "unit": "cm", "treatment": "", "measured_at": date(2026, 3, 2), "value": None},
            ]
        )
        self.assertEqual(len(charts), 1)
        self.assertEqual(charts[0]["parameter"], "Yield")
        self.assertEqual(charts[0]["labels"], ["2026-03-01 09:00", "2026-04-01 09:00"])
        control = charts[0]["datasets"][0]
        self.assertEqual(control["label"], "Control")
        self.assertEqual(control["data"][0], Decimal("2"))
        self.assertIsNone(control["data"][1])
        self.assertEqual(charts[0]["count"], 3)
        self.assertEqual(charts[0]["minimum"], Decimal("1.0"))
        self.assertEqual(charts[0]["maximum"], Decimal("4.0"))


def _parameter():
    class Parameter:
        code = "soil_ph"
        data_type = "numeric"
        min_value = Decimal("0")
        max_value = Decimal("14")

    return Parameter()


def _reading(value):
    return {
        "unit_code": "SOIL-1",
        "unit_type": "soil_sample",
        "parameter_code": "soil_ph",
        "value": value,
        "measured_on": "2026-02-10",
        "latitude": "",
        "longitude": "",
    }


def _zip(member: str) -> bytes:
    buffer = BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr(member, "<document/>")
    return buffer.getvalue()
