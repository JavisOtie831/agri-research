"""Experiment codes and the series behind the measurement charts."""

from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal


def next_experiment_code(year: int | None = None, taken: list[str] | None = None) -> str:
    """Return the next experiment code for the year, such as EXP-2026-0001."""
    year = year or date.today().year
    prefix = f"EXP-{year}-"
    used = []
    for value in taken or []:
        tail = str(value or "")[len(prefix) :]
        if str(value or "").upper().startswith(prefix) and tail.isdigit():
            used.append(int(tail))
    return f"{prefix}{(max(used) if used else 0) + 1:04d}"


def _moment_label(moment) -> str:
    if isinstance(moment, datetime):
        return moment.strftime("%Y-%m-%d %H:%M")
    if isinstance(moment, date):
        return moment.isoformat()
    return str(moment)


def measurement_charts(readings: list[dict]) -> list[dict]:
    """Group numeric readings into one chart per parameter.

    A reading needs ``parameter``, ``measured_at``, and ``value``. ``treatment``
    and ``unit`` are optional. Readings of the same treatment at the same time
    are averaged. Text-only readings are left out of the charts.
    """
    buckets: dict[str, list] = {}
    order: list[str] = []
    for reading in readings:
        value = reading.get("value")
        if value is None:
            continue
        parameter = str(reading.get("parameter") or "").strip() or "Measurement"
        if parameter not in buckets:
            order.append(parameter)
            buckets[parameter] = []
        buckets[parameter].append(reading)

    charts = []
    for parameter in order:
        rows = buckets[parameter]
        cells: dict[tuple[str, str], list[Decimal]] = {}
        treatments: list[str] = []
        for row in rows:
            treatment = str(row.get("treatment") or "").strip() or "Whole experiment"
            label = _moment_label(row["measured_at"])
            cells.setdefault((treatment, label), []).append(Decimal(row["value"]))
            if treatment not in treatments:
                treatments.append(treatment)
        labels = sorted({label for _, label in cells})
        datasets = []
        averages = []
        all_values: list[Decimal] = []
        for treatment in treatments:
            data = []
            collected: list[Decimal] = []
            for label in labels:
                values = cells.get((treatment, label))
                if not values:
                    data.append(None)
                    continue
                mean = sum(values, Decimal("0")) / len(values)
                data.append(mean)
                collected.extend(values)
            datasets.append({"label": treatment, "data": data})
            if collected:
                averages.append({"label": treatment, "value": sum(collected, Decimal("0")) / len(collected)})
                all_values.extend(collected)
        unit = next((str(row.get("unit") or "").strip() for row in rows if str(row.get("unit") or "").strip()), "")
        charts.append(
            {
                "parameter": parameter,
                "unit": unit,
                "labels": labels,
                "datasets": datasets,
                "averages": averages,
                "count": len(all_values),
                "mean": sum(all_values, Decimal("0")) / len(all_values),
                "minimum": min(all_values),
                "maximum": max(all_values),
            }
        )
    return charts
