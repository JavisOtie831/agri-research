"""Flexible agricultural observations: validation, import, summaries, and maps.

Readings are stored against a parameter dictionary, so the same tables hold
crop yield, milk, soil pH, income, or an imagery index.
"""

from __future__ import annotations

import csv
import io
from collections import defaultdict
from datetime import date, datetime
from decimal import Decimal, InvalidOperation

from django.db import IntegrityError, transaction

from core.models import (
    DatasetVersion,
    FieldSite,
    Observation,
    ObservationUnit,
    Parameter,
    UnitConversion,
)

UNIT_TYPES = ("plot", "animal", "tree", "soil_sample", "household", "farm", "pond")


class RowIssue(Exception):
    def __init__(self, messages: list[str]):
        self.messages = messages
        super().__init__("; ".join(messages))


def parse_table(filename: str, content: bytes) -> list[dict]:
    """Read a CSV, or the first sheet of an xlsx file, into row dicts."""
    if filename.lower().endswith(".xlsx"):
        return _parse_xlsx(content)
    text = content.decode("utf-8-sig")
    return list(csv.DictReader(io.StringIO(text)))


def review_rows(raw_rows: list[dict]) -> tuple[list[dict], list[dict]]:
    """Split a file into accepted rows and rows with an error report."""
    parameters = {item.code: item for item in Parameter.objects.select_related("unit")}
    existing = set(
        Observation.objects.values_list("observation_unit__code", "parameter__code", "measured_on")
    )
    seen: set[tuple] = set()
    accepted, rejected = [], []
    for index, raw in enumerate(raw_rows, start=2):
        try:
            accepted.append(clean_row(raw, parameters, seen, existing))
        except RowIssue as exc:
            rejected.append({"line": index, "errors": exc.messages, "raw": raw})
    return accepted, rejected


def clean_row(raw: dict, parameters: dict, seen: set, existing: set) -> dict:
    """Check one reading against the parameter dictionary."""
    errors = []
    code = _cell(raw, "parameter_code")
    parameter = parameters.get(code)
    if parameter is None:
        errors.append(f"Unknown parameter '{code}'.")
    unit_code = _cell(raw, "unit_code")
    if not unit_code:
        errors.append("unit_code is required.")
    unit_type = _cell(raw, "unit_type") or "plot"
    if unit_type not in UNIT_TYPES:
        errors.append(f"unit_type must be one of {', '.join(UNIT_TYPES)}.")
    measured = _date(_cell(raw, "measured_on"))
    if measured is None:
        errors.append("measured_on must be a date like 2026-03-01.")
    latitude = _optional_number(_cell(raw, "latitude"), "latitude", -90, 90, errors)
    longitude = _optional_number(_cell(raw, "longitude"), "longitude", -180, 180, errors)
    if (latitude is None) != (longitude is None):
        errors.append("Latitude and longitude must be supplied together.")
    value_numeric = None
    value_text = None
    if parameter is not None and parameter.data_type == "numeric":
        value_numeric = _required_number(_cell(raw, "value"), errors)
        if value_numeric is not None:
            if parameter.min_value is not None and value_numeric < parameter.min_value:
                errors.append(f"Value is below the minimum {parameter.min_value}.")
            if parameter.max_value is not None and value_numeric > parameter.max_value:
                errors.append(f"Value is above the maximum {parameter.max_value}.")
    elif parameter is not None:
        value_text = _cell(raw, "value")
        if not value_text:
            errors.append("value is required.")
    if unit_code and code and measured is not None:
        key = (unit_code, code, measured)
        if key in seen or key in existing:
            errors.append("This unit, parameter, and date is already recorded.")
        seen.add(key)
    if errors:
        raise RowIssue(errors)
    return {
        "unit_code": unit_code,
        "unit_name": _cell(raw, "unit_name") or unit_code,
        "unit_type": unit_type,
        "parameter": parameter,
        "value_numeric": value_numeric,
        "value_text": value_text,
        "measured_on": measured,
        "latitude": latitude,
        "longitude": longitude,
    }


def store_rows(rows: list[dict], user, source: str = "csv") -> int:
    """Save accepted readings and flag values far from the parameter mean."""
    created = 0
    with transaction.atomic():
        for row in rows:
            unit, _ = ObservationUnit.objects.get_or_create(
                code=row["unit_code"],
                defaults={
                    "name": row["unit_name"],
                    "unit_type": row["unit_type"],
                    "latitude": row["latitude"],
                    "longitude": row["longitude"],
                    "custom_attributes": {},
                },
            )
            if row["latitude"] is not None:
                unit.latitude = row["latitude"]
                unit.longitude = row["longitude"]
                unit.save(update_fields=["latitude", "longitude", "updated_at"])
            try:
                Observation.objects.create(
                    observation_unit=unit,
                    parameter=row["parameter"],
                    value_numeric=row["value_numeric"],
                    value_text=row["value_text"],
                    measured_on=row["measured_on"],
                    latitude=row["latitude"],
                    longitude=row["longitude"],
                    source=source,
                    recorded_by=user,
                    qc_status=Observation.QcStatus.RAW,
                )
            except IntegrityError:
                continue
            created += 1
        _flag_outliers()
    return created


def summaries() -> list[dict]:
    """Mean, standard deviation, and coefficient of variation per parameter."""
    grouped: dict[int, list[Decimal]] = defaultdict(list)
    names = {}
    units = {}
    for row in Observation.objects.exclude(qc_status="rejected").select_related("parameter__unit"):
        if row.value_numeric is None:
            continue
        grouped[row.parameter_id].append(row.value_numeric)
        names[row.parameter_id] = row.parameter.name
        units[row.parameter_id] = row.parameter.unit.code if row.parameter.unit_id else ""
    factors = {
        (item.from_unit_id, item.to_unit.code): item.factor
        for item in UnitConversion.objects.select_related("to_unit")
    }
    unit_ids = {item.parameter_id: item.unit_id for item in Parameter.objects.all()}
    results = []
    for parameter_id, values in grouped.items():
        count, mean, deviation, cv = _stats(values)
        converted = None
        for (origin, target), factor in factors.items():
            if origin == unit_ids.get(parameter_id):
                converted = f"{_plain(mean * factor)} {target}"
                break
        results.append(
            {
                "name": names[parameter_id],
                "unit": units[parameter_id],
                "count": count,
                "mean": _plain(mean),
                "sd": _plain(deviation),
                "cv": "" if cv is None else f"{cv:.1f}%",
                "converted": converted or "",
                "mean_number": float(mean),
            }
        )
    return results


def map_points() -> list[dict]:
    """Locations from readings and from the units themselves."""
    points = []
    rows = Observation.objects.exclude(latitude__isnull=True).exclude(longitude__isnull=True).select_related(
        "observation_unit", "parameter"
    )
    for row in rows:
        points.append(
            {
                "lat": float(row.latitude),
                "lng": float(row.longitude),
                "label": f"{row.observation_unit.code}: {row.parameter.name} {_plain(row.value_numeric) if row.value_numeric is not None else row.value_text}",
            }
        )
    located = {item["label"].split(":", 1)[0] for item in points}
    for unit in ObservationUnit.objects.exclude(latitude__isnull=True).exclude(longitude__isnull=True):
        if unit.code in located:
            continue
        points.append(
            {
                "lat": float(unit.latitude),
                "lng": float(unit.longitude),
                "label": f"{unit.code} ({unit.unit_type})",
            }
        )
    for site in FieldSite.objects.exclude(latitude__isnull=True).exclude(longitude__isnull=True):
        points.append(
            {
                "lat": float(site.latitude),
                "lng": float(site.longitude),
                "label": f"Site: {site.name}",
            }
        )
    return points


def freeze_dataset(title: str, notes: str, user, publication=None) -> DatasetVersion:
    snapshot = {
        "summaries": summaries(),
        "observation_count": Observation.objects.count(),
        "spatial_count": len(map_points()),
    }
    return DatasetVersion.objects.create(
        title=title.strip() or "Frozen dataset",
        notes=notes.strip() or None,
        snapshot=snapshot,
        publication=publication,
        created_by=user,
    )


def _flag_outliers() -> None:
    grouped: dict[int, list[Observation]] = defaultdict(list)
    for row in Observation.objects.exclude(qc_status="rejected"):
        if row.value_numeric is not None:
            grouped[row.parameter_id].append(row)
    for rows in grouped.values():
        if len(rows) < 5:
            continue
        values = [item.value_numeric for item in rows]
        _, mean, deviation, _ = _stats(values)
        if deviation == 0:
            continue
        for item in rows:
            if abs(item.value_numeric - mean) > deviation * 2 and item.qc_status == "raw":
                item.qc_status = Observation.QcStatus.FLAGGED
                item.save(update_fields=["qc_status", "updated_at"])


def _stats(values: list[Decimal]) -> tuple[int, Decimal, Decimal, Decimal | None]:
    count = len(values)
    mean = sum(values, Decimal("0")) / count
    variance = sum((value - mean) ** 2 for value in values) / count
    deviation = variance.sqrt()
    cv = None if mean == 0 else (deviation / abs(mean)) * 100
    return count, mean, deviation, cv


def _plain(number: Decimal) -> str:
    text = f"{number:.3f}".rstrip("0").rstrip(".")
    return text or "0"


def _cell(raw: dict, name: str) -> str:
    for key, value in raw.items():
        if key and key.strip().lower() == name:
            return "" if value is None else str(value).strip()
    return ""


def _date(value: str) -> date | None:
    if not value:
        return None
    for pattern in ("%Y-%m-%d", "%d/%m/%Y", "%m/%d/%Y"):
        try:
            return datetime.strptime(value, pattern).date()
        except ValueError:
            continue
    return None


def _required_number(value: str, errors: list[str]) -> Decimal | None:
    if value == "":
        errors.append("value is required.")
        return None
    try:
        return Decimal(value)
    except InvalidOperation:
        errors.append("value must be a number.")
        return None


def _optional_number(value: str, label: str, low: int, high: int, errors: list[str]) -> Decimal | None:
    if value == "":
        return None
    try:
        number = Decimal(value)
    except InvalidOperation:
        errors.append(f"{label} must be a number.")
        return None
    if number < low or number > high:
        errors.append(f"{label} is outside {low} to {high}.")
    return number


def _parse_xlsx(content: bytes) -> list[dict]:
    from openpyxl import load_workbook

    book = load_workbook(io.BytesIO(content), read_only=True, data_only=True)
    sheet = book.active
    rows = list(sheet.iter_rows(values_only=True))
    if not rows:
        return []
    headers = [str(cell).strip() if cell is not None else "" for cell in rows[0]]
    parsed = []
    for row in rows[1:]:
        if not any(cell not in (None, "") for cell in row):
            continue
        parsed.append({headers[index]: "" if cell is None else cell for index, cell in enumerate(row)})
    return parsed
