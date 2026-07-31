#!/usr/bin/env python3
"""CLI wrapper around the account-scoped incremental ownership scan.

  python3 tools/scan_owned.py            # full catalog
  python3 tools/scan_owned.py --limit 5  # first 5 (mechanism check)
  python3 tools/scan_owned.py --ids 6749261529,686449807
"""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from ipa_install import ipatool, library, scan  # noqa: E402


def main() -> int:
    args = sys.argv[1:]
    limit = int(args[args.index("--limit") + 1]) if "--limit" in args else None
    ids = args[args.index("--ids") + 1].split(",") if "--ids" in args else None

    catalog = [(e["Id"], e["Name"]) for e in library.github_list()]
    if ids:
        names = {a: n for a, n in catalog}
        entries = [(i, names.get(i, "")) for i in ids]
    else:
        entries = catalog[:limit] if limit else catalog

    info = ipatool.auth_info()
    email = str(info.get("email", "")).strip()
    if not email:
        print("Not logged in.", file=sys.stderr)
        return 1

    def on_progress(i, total, app_id, name, result):
        print(f"[{i}/{total}] {result.state.value:8} {app_id}  {name}", flush=True)

    res = scan.scan_catalog(entries, account_email=email, on_progress=on_progress)

    print(f"\nremoved: {res['removed_total']} | recoverable: {len(res['removed_owned'])} | "
          f"errors: {len(res['errors'])} | account requests: {res['scanned']}/{res['pending_total']}")
    print(f"\n=== OWNED but REMOVED from the App Store ({len(res['removed_owned'])}) ===")
    for e in res["removed_owned"]:
        print(f"  {e['appid']}  {e['name']}")
    print(f"\nsaved → {scan.ownership_cache_path(email)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
