"""Convert budget amounts with the latest published reference rates.

Rates come from the European Central Bank and Banca d'Italia. They are
published once each working day, and Kenyan shillings are in that list.
The desk keeps a copy for half an hour so the page does not ask again on
every refresh.
"""

from __future__ import annotations

import json
import time
from decimal import Decimal, ROUND_HALF_UP
from urllib.error import URLError
from urllib.request import Request, urlopen

CENT = Decimal("0.01")
RATE_PLACES = Decimal("0.000001")
RATE_URL = "https://theratesapi.com/api/latest?base=USD"
CACHE_SECONDS = 30 * 60
SOURCE = "European Central Bank and Banca d'Italia"

NAMES = {
    "KES": "Kenyan shilling",
    "USD": "US dollar",
    "EUR": "Euro",
    "GBP": "British pound",
    "CHF": "Swiss franc",
    "JPY": "Japanese yen",
    "CNY": "Chinese yuan",
    "INR": "Indian rupee",
    "ZAR": "South African rand",
    "UGX": "Ugandan shilling",
    "TZS": "Tanzanian shilling",
    "RWF": "Rwandan franc",
    "ETB": "Ethiopian birr",
    "NGN": "Nigerian naira",
    "GHS": "Ghanaian cedi",
    "CAD": "Canadian dollar",
    "AUD": "Australian dollar",
}

_store = {"fetched_at": None, "table": None}


class RateError(Exception):
    """The rate list could not be read, or it does not include that currency."""


def quote(table: dict, code: str) -> Decimal:
    code = code.upper()
    if code == table["base"]:
        return Decimal("1")
    rate = table["rates"].get(code)
    if rate is None:
        raise RateError(f"{code} is not in the latest rate list.")
    return rate


def cross_rate(source: str, target: str, table: dict) -> Decimal:
    """How many units of target one unit of source buys, to six decimal places."""
    source = source.upper()
    target = target.upper()
    if source == target:
        return Decimal("1")
    return (quote(table, target) / quote(table, source)).quantize(RATE_PLACES, ROUND_HALF_UP)


def convert(amount, source: str, target: str, table: dict) -> Decimal:
    """Turn an amount into the target currency and round it to cents."""
    amount = Decimal(amount)
    if source.upper() == target.upper():
        return amount.quantize(CENT)
    value = amount * quote(table, target) / quote(table, source)
    return value.quantize(CENT, ROUND_HALF_UP)


def currency_choices(table: dict) -> list[dict]:
    codes = set(table["rates"]) | {table["base"]}
    ordered = sorted(codes, key=lambda code: (code != "KES", code != "USD", code))
    return [{"code": code, "label": NAMES.get(code, code)} for code in ordered]


def parse_rate_payload(payload: dict) -> dict:
    base = str(payload.get("base") or "").upper()
    published = str(payload.get("date") or "")
    raw_rates = payload.get("rates")
    if len(base) != 3 or not published or not isinstance(raw_rates, dict):
        raise RateError("The rate list did not include a date and a table of currencies.")
    rates = {}
    for code, value in raw_rates.items():
        key = str(code).upper()
        if len(key) == 3 and key.isalpha():
            rates[key] = Decimal(str(value))
    if "KES" not in rates and base != "KES":
        raise RateError("The latest rate list does not include Kenyan shillings.")
    return {"base": base, "date": published, "rates": rates, "source": SOURCE}


def latest_rates(loader=None, now=None, store=None) -> dict:
    """Return the cached table, or load a new one when the copy is older than half an hour."""
    store = _store if store is None else store
    moment = time.monotonic() if now is None else now
    cached = store.get("table")
    fetched_at = store.get("fetched_at")
    if cached is not None and fetched_at is not None and moment - fetched_at < CACHE_SECONDS:
        return cached
    try:
        payload = _fetch() if loader is None else loader()
    except (URLError, TimeoutError, OSError, json.JSONDecodeError) as exc:
        raise RateError("The latest rates could not be loaded. Try again in a moment.") from exc
    table = parse_rate_payload(payload)
    store["table"] = table
    store["fetched_at"] = moment
    return table


def _fetch() -> dict:
    request = Request(RATE_URL, headers={"Accept": "application/json", "User-Agent": "ARPMS budget desk"})
    with urlopen(request, timeout=8) as response:
        return json.loads(response.read().decode("utf-8"), parse_float=Decimal)
