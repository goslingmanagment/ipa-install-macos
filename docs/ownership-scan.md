# Ownership checks and request budget

The recovery workflow answers a narrow question: **is a removed App Store ID licensed to the
currently signed-in Apple ID?** It never acquires a new license and never keeps the throwaway IPA.

## Preferred path: check one ID

When the numeric App Store ID is already known, use **Lists → Check ID** (or
`tools/scan_owned.py --ids ID`). The workflow performs:

1. zero or one public iTunes Lookup request (zero when the 24-hour cache is fresh);
2. zero authenticated requests if the app is still in the store;
3. exactly one aborted download probe if the app is confirmed removed.

This is the lowest-request way to recover a specific app.

## Incremental catalog scan

The full scan is resumable and has two independent caches:

- `Lists/Store_availability_<country>.json` stores successful public lookup answers per ID for
  24 hours. IDs are requested in batches of 100. A network or parsing failure becomes `unknown`,
  not `removed`, and therefore cannot trigger an accidental account probe.
- `Lists/Owned_scan_v2_<16 hex chars>.json` stores account results. The suffix comes from the
  normalized email's SHA-256 digest; the raw email is not written to the filename or JSON. Each
  Apple ID gets a separate file. The old global `Owned_scan.json` is intentionally ignored.

Only removed IDs with no cached answer, plus prior `error` results, reach the account. `owned` and
`notOwned` answers are reused on later runs. The cache is written after every probe, so cancelling or
closing the app does not discard completed work. A fully cached repeat makes **zero authenticated
requests**.

Results are tri-state:

- `owned` — a transfer began, so the account has a license;
- `notOwned` — ipatool returned its explicit license-required response;
- `error` — timeout, authentication, network, or an unrecognized backend failure. Errors are shown
  separately and retried later; they are never reported as "not owned".

Authenticated probes remain sequential with a pause. Do not parallelize them.

## Why there is no bulk purchase-history request

The bundled pinned ipatool backend, and the upstream ipatool command surface it follows, do not expose
a supported command for listing the complete iOS purchase history. Apple has private store endpoints
used by its own clients, but depending on an undocumented endpoint would be brittle and could increase
account risk. This project deliberately uses the supported backend operations plus the local
incremental cache as the safe fallback.

If the backend gains a tested purchase-history command later, it can populate `owned` entries in the
same v2 cache. The per-ID probe should remain as a fallback for removed apps omitted by that history.
