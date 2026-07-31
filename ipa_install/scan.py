"""Low-request ownership checks for apps removed from the App Store.

The public iTunes Lookup API first classifies catalog IDs as available, removed,
or unknown. Successful public answers are cached for 24 hours. Only confirmed
removed IDs are checked against the signed-in account, and confirmed ownership
answers are cached under a one-way hash of that Apple ID.

An ownership check is still a real, aborted download request. Callers must keep
the confirmation UI and the delay between authenticated requests.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from enum import Enum
from pathlib import Path

from . import config

PROBE_SECS = 6.0
DELAY = 0.7
STORE_CACHE_TTL = 24 * 60 * 60
STORE_BATCH_SIZE = 100


class OwnershipState(str, Enum):
    OWNED = "owned"
    NOT_OWNED = "notOwned"
    ERROR = "error"


@dataclass(frozen=True)
class OwnershipProbeResult:
    state: OwnershipState
    message: str | None = None


@dataclass(frozen=True)
class StoreAvailabilityResult:
    available: set[str]
    removed: set[str]
    unknown: set[str]
    cached_count: int
    request_count: int


def account_key(email: str) -> str:
    """Stable, non-reversible cache key; the email never appears in a filename."""
    normalized = email.strip().lower().encode("utf-8")
    return hashlib.sha256(normalized).hexdigest()


def ownership_cache_path(email: str) -> Path:
    return config.LISTS_DIR / f"Owned_scan_v2_{account_key(email)[:16]}.json"


def _write_json_atomic(path: Path, data: dict) -> None:
    """Write a small cache without leaving a half-written JSON file after a crash."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True), encoding="utf-8")
        tmp.replace(path)
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def _empty_ownership_cache(email: str, country: str) -> dict:
    return {
        "schemaVersion": 2,
        "accountKey": account_key(email),
        "country": country,
        "updatedAt": 0,
        "removedAppIDs": [],
        "entries": {},
    }


def load_ownership_cache(email: str, country: str = "ru") -> dict:
    empty = _empty_ownership_cache(email, country)
    try:
        data = json.loads(ownership_cache_path(email).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return empty
    if not isinstance(data, dict) or data.get("schemaVersion") != 2:
        return empty
    if data.get("accountKey") != empty["accountKey"] or data.get("country") != country:
        return empty
    if not isinstance(data.get("entries"), dict) or not isinstance(data.get("removedAppIDs"), list):
        return empty
    return data


def save_ownership_cache(cache: dict) -> None:
    try:
        cache["updatedAt"] = time.time()
        key = str(cache.get("accountKey", ""))
        if len(key) != 64:
            return
        path = config.LISTS_DIR / f"Owned_scan_v2_{key[:16]}.json"
        _write_json_atomic(path, cache)
    except OSError:
        pass


def load_owned_scan(email: str, country: str = "ru") -> dict | None:
    """Return account-scoped display lists, ignoring legacy ``Owned_scan.json``."""
    if not ownership_cache_path(email).exists():
        return None
    cache = load_ownership_cache(email, country)
    removed = {str(x) for x in cache.get("removedAppIDs", [])}
    out = {"removedOwned": [], "removedNotOwned": [], "errors": []}
    buckets = {
        OwnershipState.OWNED.value: "removedOwned",
        OwnershipState.NOT_OWNED.value: "removedNotOwned",
        OwnershipState.ERROR.value: "errors",
    }
    for app_id, raw in cache.get("entries", {}).items():
        if app_id not in removed or not isinstance(raw, dict):
            continue
        bucket = buckets.get(raw.get("state"))
        if bucket:
            out[bucket].append({"appid": app_id, "name": str(raw.get("name", ""))})
    for rows in out.values():
        rows.sort(key=lambda row: row["name"].casefold())
    return out


def probe_ownership(app_id: str) -> OwnershipProbeResult:
    """Classify one ID without acquiring a license or retaining an IPA."""
    base = Path(tempfile.mkdtemp(prefix="ipa_probe_"))
    outdir = base / "out"
    outdir.mkdir(parents=True, exist_ok=True)
    stdout_path = base / "stdout.log"
    stderr_path = base / "stderr.log"
    try:
        with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
            try:
                proc = subprocess.Popen(
                    [config.IPATOOL, "--format", "json", "download", "-i", str(app_id), "-o", str(outdir)],
                    stdout=stdout, stderr=stderr, stdin=subprocess.DEVNULL,
                )
            except OSError as exc:
                return OwnershipProbeResult(OwnershipState.ERROR, str(exc))

            transfer_started = False
            started = time.time()
            while proc.poll() is None and time.time() - started < PROBE_SECS:
                try:
                    if any(outdir.iterdir()):
                        transfer_started = True
                        break
                except OSError:
                    pass
                time.sleep(0.15)

            timed_out = proc.poll() is None and not transfer_started
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            if not transfer_started:
                try:
                    transfer_started = any(outdir.iterdir())
                except OSError:
                    pass

        if transfer_started:
            return OwnershipProbeResult(OwnershipState.OWNED)

        stdout_text = stdout_path.read_text(encoding="utf-8", errors="replace")
        stderr_text = stderr_path.read_text(encoding="utf-8", errors="replace")
        blob = (stderr_text + "\n" + stdout_text).strip()
        lower = blob.lower()
        not_owned_markers = (
            "must purchase this app first", "license is required",
            "license required", "license not found",
        )
        if any(marker in lower for marker in not_owned_markers):
            return OwnershipProbeResult(OwnershipState.NOT_OWNED)
        if timed_out:
            return OwnershipProbeResult(OwnershipState.ERROR, "ownership probe timed out before a transfer started")
        detail = blob[-600:] if blob else f"ownership probe failed (exit {proc.returncode})"
        return OwnershipProbeResult(OwnershipState.ERROR, detail)
    finally:
        shutil.rmtree(base, ignore_errors=True)


def _store_cache_path(country: str) -> Path:
    safe = "".join(ch for ch in country.lower() if ch.isalnum()) or "default"
    return config.LISTS_DIR / f"Store_availability_{safe}.json"


def _load_store_cache(country: str) -> dict:
    empty = {"schemaVersion": 1, "country": country, "entries": {}}
    try:
        data = json.loads(_store_cache_path(country).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return empty
    if (not isinstance(data, dict) or data.get("schemaVersion") != 1
            or data.get("country") != country or not isinstance(data.get("entries"), dict)):
        return empty
    return data


def store_availability(ids, country: str = "ru",
                       cache_ttl: float = STORE_CACHE_TTL) -> StoreAvailabilityResult:
    """Classify public availability; failures remain ``unknown`` and are retried later."""
    all_ids = sorted({str(i) for i in ids if str(i)})
    cache = _load_store_cache(country)
    now = time.time()
    available: set[str] = set()
    removed: set[str] = set()
    pending: list[str] = []
    cached_count = 0
    for app_id in all_ids:
        entry = cache["entries"].get(app_id)
        try:
            age = now - float(entry.get("checkedAt", 0)) if isinstance(entry, dict) else cache_ttl
        except (TypeError, ValueError):
            age = cache_ttl
        fresh = (isinstance(entry, dict) and entry.get("state") in {"available", "removed"}
                 and age < cache_ttl)
        if fresh:
            cached_count += 1
            (available if entry["state"] == "available" else removed).add(app_id)
        else:
            pending.append(app_id)

    request_count = 0
    for start in range(0, len(pending), STORE_BATCH_SIZE):
        chunk = pending[start:start + STORE_BATCH_SIZE]
        url = "https://itunes.apple.com/lookup?" + urllib.parse.urlencode(
            {"id": ",".join(chunk), "country": country}
        )
        request_count += 1
        try:
            with urllib.request.urlopen(url, timeout=20) as response:
                data = json.load(response)
            results = data["results"]
            if not isinstance(results, list):
                raise ValueError("invalid iTunes Lookup response")
            found = {str(row.get("trackId", "")) for row in results if isinstance(row, dict)}
            found.discard("")
            for app_id in chunk:
                state = "available" if app_id in found else "removed"
                cache["entries"][app_id] = {"state": state, "checkedAt": now}
                (available if state == "available" else removed).add(app_id)
        except Exception:
            # Deliberately do not cache unknown: the next run should retry it.
            pass
        if start + STORE_BATCH_SIZE < len(pending):
            time.sleep(0.3)

    try:
        _write_json_atomic(_store_cache_path(country), cache)
    except OSError:
        pass
    known = available | removed
    return StoreAvailabilityResult(available, removed, set(all_ids) - known,
                                   cached_count, request_count)


def scan_catalog(entries, account_email: str, on_progress=None, should_cancel=None,
                 delay: float = DELAY, country: str = "ru") -> dict:
    """Incrementally scan only confirmed-removed IDs not already known for this account."""
    normalized = [(str(app_id), name) for app_id, name in entries]
    availability = store_availability((app_id for app_id, _ in normalized), country=country)
    removed_entries = [(app_id, name) for app_id, name in normalized if app_id in availability.removed]

    cache = load_ownership_cache(account_email, country)
    previously_removed = {str(app_id) for app_id in cache.get("removedAppIDs", [])}
    catalog_ids = {app_id for app_id, _ in normalized}
    visible_removed_ids = availability.removed | (previously_removed & availability.unknown)
    visible_removed_entries = [
        (app_id, name) for app_id, name in normalized if app_id in visible_removed_ids
    ]
    cache["removedAppIDs"] = sorted(visible_removed_ids | (previously_removed - catalog_ids))
    for app_id, name in visible_removed_entries:
        old = cache["entries"].get(app_id)
        if isinstance(old, dict):
            old["name"] = name
    pending = [
        (app_id, name) for app_id, name in removed_entries
        if not isinstance(cache["entries"].get(app_id), dict)
        or cache["entries"][app_id].get("state") == OwnershipState.ERROR.value
    ]
    save_ownership_cache(cache)

    scanned = 0
    cancelled = False
    for index, (app_id, name) in enumerate(pending, 1):
        if should_cancel and should_cancel():
            cancelled = True
            break
        try:
            result = probe_ownership(app_id)
        except Exception as exc:
            result = OwnershipProbeResult(OwnershipState.ERROR, str(exc))
        cache["entries"][app_id] = {
            "appid": app_id, "name": name, "state": result.state.value,
            "checkedAt": time.time(), "message": result.message,
        }
        save_ownership_cache(cache)
        scanned = index
        if on_progress:
            on_progress(index, len(pending), app_id, name, result)
        if index < len(pending):
            time.sleep(delay)

    snapshot = load_owned_scan(account_email, country) or {
        "removedOwned": [], "removedNotOwned": [], "errors": [],
    }
    return {
        "removed_owned": snapshot["removedOwned"],
        "removed_not_owned": snapshot["removedNotOwned"],
        "errors": snapshot["errors"],
        "removed_total": len(visible_removed_entries),
        "in_store_count": len(availability.available),
        "store_unknown": len(availability.unknown),
        "pending_total": len(pending),
        "cached_total": len(removed_entries) - len(pending),
        "scanned": scanned,
        "cancelled": cancelled,
    }
