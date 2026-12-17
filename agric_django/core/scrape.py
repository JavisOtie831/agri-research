"""Collect tables and labeled facts from one public web page.

The desk stores what the page actually contains. It does not invent measures,
and it does not read private networks or pages a site has disallowed.
"""

from __future__ import annotations

import ipaddress
import socket
import urllib.error
import urllib.request
from html.parser import HTMLParser
from urllib.parse import urlparse, urlunparse

from bs4 import BeautifulSoup

USER_AGENT = "ARPMS-ResearchDesk/1.0 (public page collection for agricultural research)"
MAX_BYTES = 1_000_000


class ScrapeError(Exception):
    pass


class _RedirectGuard(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        ensure_public_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def ensure_public_url(url: str) -> str:
    """Accept only an http(s) address that resolves to a public IP."""
    parsed = urlparse((url or "").strip())
    host = (parsed.hostname or "").lower().rstrip(".")
    if parsed.scheme not in {"http", "https"} or not host:
        raise ScrapeError("Enter a public http or https address.")
    if host in {"localhost", "localhost.localdomain"} or host.endswith(".local") or host.endswith(".internal"):
        raise ScrapeError("That address is not a public website.")
    try:
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror as exc:
        raise ScrapeError("That website could not be found.") from exc
    if not infos:
        raise ScrapeError("That website could not be found.")
    for info in infos:
        address = ipaddress.ip_address(info[4][0])
        if not address.is_global:
            raise ScrapeError("That address is not a public website.")
    return urlunparse((parsed.scheme, parsed.netloc, parsed.path or "/", parsed.params, parsed.query, ""))


def fetch_page(url: str) -> tuple[str, str]:
    """Download one public HTML page and return its final address and text."""
    target = ensure_public_url(url)
    _respect_robots(target)
    opener = urllib.request.build_opener(_RedirectGuard)
    request = urllib.request.Request(
        target,
        headers={"User-Agent": USER_AGENT, "Accept": "text/html,application/xhtml+xml"},
    )
    try:
        with opener.open(request, timeout=15) as response:
            final = ensure_public_url(response.geturl())
            content_type = response.headers.get("Content-Type", "")
            if content_type and "html" not in content_type.lower():
                raise ScrapeError("That page is not an HTML document.")
            charset = response.headers.get_content_charset() or "utf-8"
            raw = response.read(MAX_BYTES + 1)
    except ScrapeError:
        raise
    except urllib.error.HTTPError as exc:
        raise ScrapeError(f"The website returned status {exc.code}.") from exc
    except (urllib.error.URLError, TimeoutError, socket.timeout) as exc:
        raise ScrapeError("The website could not be reached.") from exc
    if len(raw) > MAX_BYTES:
        raise ScrapeError("That page is too large to collect.")
    return final, raw.decode(charset, errors="replace")


def organize_html(html: str, page_url: str) -> dict:
    """Turn a page into a title, short sections, labeled facts, and tables."""
    soup = BeautifulSoup(html or "", "html.parser")
    for tag in soup(["script", "style", "noscript", "svg", "form"]):
        tag.decompose()
    title = _clip(_text(soup.title), 300) if soup.title else ""
    description = ""
    meta = soup.find("meta", attrs={"name": "description"}) or soup.find("meta", attrs={"property": "og:description"})
    if meta and meta.get("content"):
        description = _clip(meta["content"], 500)
    facts: list[dict] = []
    for term in soup.find_all("dt"):
        value = term.find_next_sibling("dd")
        label = _clip(term.get_text(" ", strip=True), 120)
        if value and label:
            facts.append({"label": label, "value": _clip(value.get_text(" ", strip=True), 300)})
    tables = []
    for table in soup.find_all("table"):
        organized = _table(table)
        if organized is None:
            continue
        tables.append(organized)
        if _looks_like_facts(organized):
            for row in organized["rows"]:
                if len(row) >= 2 and row[0] and row[1]:
                    facts.append({"label": row[0], "value": row[1]})
    sections = []
    for heading in soup.find_all(["h1", "h2", "h3"]):
        name = _clip(heading.get_text(" ", strip=True), 160)
        parts = []
        for sibling in heading.find_next_siblings():
            if sibling.name in {"h1", "h2", "h3"}:
                break
            if sibling.name == "p":
                paragraph = sibling.get_text(" ", strip=True)
                if paragraph:
                    parts.append(paragraph)
            if len(parts) >= 2:
                break
        if name and parts:
            sections.append({"heading": name, "text": _clip(" ".join(parts), 500)})
    sections = _unique_sections(sections)
    if not sections and not facts and not tables:
        paragraphs = [
            _clip(node.get_text(" ", strip=True), 500)
            for node in soup.find_all("p")
            if len(node.get_text(" ", strip=True)) > 40
        ]
        if paragraphs:
            sections.append({"heading": title or "Page", "text": paragraphs[0]})
    return {
        "title": title,
        "url": page_url,
        "description": description,
        "sections": sections[:12],
        "facts": _unique_facts(facts)[:80],
        "tables": tables[:12],
    }


def accept_organized(payload: dict, page_url: str) -> dict:
    """Keep only the organized fields, clipped again, for a page the user confirmed."""
    if not isinstance(payload, dict):
        raise ScrapeError("The collected page could not be read.")
    sections = []
    for item in payload.get("sections") or []:
        if isinstance(item, dict) and item.get("heading") and item.get("text"):
            sections.append({"heading": _clip(str(item["heading"]), 160), "text": _clip(str(item["text"]), 500)})
    facts = []
    for item in payload.get("facts") or []:
        if isinstance(item, dict) and item.get("label") and item.get("value"):
            facts.append({"label": _clip(str(item["label"]), 120), "value": _clip(str(item["value"]), 300)})
    tables = []
    for item in payload.get("tables") or []:
        if not isinstance(item, dict):
            continue
        headers = [_clip(str(cell), 80) for cell in (item.get("headers") or [])[:12]]
        rows = []
        for row in (item.get("rows") or [])[:100]:
            if isinstance(row, list):
                rows.append([_clip(str(cell), 240) for cell in row[:12]])
        if headers and rows:
            tables.append({"caption": _clip(str(item.get("caption") or ""), 160), "headers": headers, "rows": rows})
    return {
        "title": _clip(str(payload.get("title") or ""), 300),
        "url": page_url,
        "description": _clip(str(payload.get("description") or ""), 500),
        "sections": sections[:12],
        "facts": facts[:80],
        "tables": tables[:12],
    }


def _respect_robots(url: str) -> None:
    parsed = urlparse(url)
    robots_url = f"{parsed.scheme}://{parsed.netloc}/robots.txt"
    request = urllib.request.Request(robots_url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(request, timeout=8) as response:
            if response.geturl() and urlparse(response.geturl()).netloc != parsed.netloc:
                return
            text = response.read(100_000).decode("utf-8", errors="replace")
    except (urllib.error.URLError, TimeoutError, socket.timeout, OSError):
        return
    parser = _Robot()
    parser.feed(text)
    if not parser.allowed(USER_AGENT, parsed.path or "/"):
        raise ScrapeError("That site asks collectors not to read this page.")


class _Robot(HTMLParser):
    """A tiny robots.txt reader for User-agent and Disallow lines."""

    def __init__(self):
        super().__init__()
        self._lines: list[str] = []

    def feed(self, data: str):
        self._lines = data.splitlines()

    def allowed(self, agent: str, path: str) -> bool:
        groups = self._groups()
        rules = groups.get(agent.lower()) or groups.get("*") or []
        decision = True
        matched = 0
        for allow, rule in rules:
            if path.startswith(rule) and len(rule) >= matched:
                matched = len(rule)
                decision = allow
        return decision

    def _groups(self) -> dict[str, list[tuple[bool, str]]]:
        groups: dict[str, list[tuple[bool, str]]] = {}
        agents: list[str] = []
        collecting = False
        for raw in self._lines:
            line = raw.split("#", 1)[0].strip()
            if not line or ":" not in line:
                continue
            key, value = [part.strip() for part in line.split(":", 1)]
            lowered = key.lower()
            if lowered == "user-agent":
                if not collecting:
                    agents = []
                    collecting = True
                agents.append(value.lower())
                groups.setdefault(value.lower(), [])
            elif lowered in {"allow", "disallow"} and agents:
                collecting = False
                if lowered == "disallow" and value == "":
                    continue
                for agent in agents:
                    groups.setdefault(agent, []).append((lowered == "allow", value))
        return groups


def _table(table) -> dict | None:
    caption = _clip(table.caption.get_text(" ", strip=True), 160) if table.caption else ""
    rows = []
    for tr in table.find_all("tr"):
        cells = [_clip(cell.get_text(" ", strip=True), 240) for cell in tr.find_all(["th", "td"])]
        if any(cells):
            rows.append(cells[:12])
    if len(rows) < 2:
        return None
    width = max(len(row) for row in rows)
    headers = rows[0]
    if len(headers) < width:
        headers = headers + [f"Column {index}" for index in range(len(headers) + 1, width + 1)]
    body = [row + [""] * (width - len(row)) for row in rows[1:101]]
    return {"caption": caption, "headers": [_clip(cell, 80) for cell in headers], "rows": body}


def _looks_like_facts(table: dict) -> bool:
    if len(table["headers"]) != 2 or len(table["rows"]) > 15:
        return False
    return all(len(row[0]) <= 60 for row in table["rows"] if row)


def _unique_facts(facts: list[dict]) -> list[dict]:
    seen = set()
    unique = []
    for item in facts:
        key = (item["label"].lower(), item["value"].lower())
        if not item["label"] or not item["value"] or key in seen:
            continue
        seen.add(key)
        unique.append(item)
    return unique


def _unique_sections(sections: list[dict]) -> list[dict]:
    seen = set()
    unique = []
    for item in sections:
        if item["heading"].lower() in seen:
            continue
        seen.add(item["heading"].lower())
        unique.append(item)
    return unique


def _text(node) -> str:
    return "" if node is None else node.get_text(" ", strip=True)


def _clip(value: str, limit: int) -> str:
    text = " ".join(str(value or "").split())
    if len(text) <= limit:
        return text
    return text[: limit - 1].rstrip() + "…"
