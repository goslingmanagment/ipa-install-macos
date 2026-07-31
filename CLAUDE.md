# CLAUDE.md — operating guide for the next AI‑coder session

> This file orients an AI coding agent picking up this project. Read it fully before acting.
> Then read [plan.md](plan.md). Reference docs live in [docs/](docs/).

## What this project is

A **macOS port** of the Windows tool [IPA_Downloader](https://github.com/kda2495/IPA_Downloader):
download App Store apps with an Apple ID and **install them onto a connected iPhone/iPad over USB**.
It is a thin wrapper around two binaries — `ipatool` (download) and `ideviceinstaller` (install).
The end goal is **install‑to‑device**, not just downloading.

## Current state snapshot (2026‑07‑30)

**Done**
- Reverse‑engineered the original: PowerShell menu + two bundled binaries.
  - `ipatool.exe` = **[Sorvigolova/ipatool](https://github.com/Sorvigolova/ipatool)** (C++ "ipatool‑cpp")
  - `ideviceinstaller.exe` = **libimobiledevice**
  - Install is literally `ideviceinstaller install <file>.ipa` (`IPA_Downloader.ps1:981`)
- Toolchain installed & verified (Apple Silicon, `/opt/homebrew`, Darwin 25.5 / macOS Tahoe).
- **ipatool‑cpp built** → `bin/ipatool` (4.8 MB arm64; static OpenSSL, `-Dexplicit_bzero=bzero`).
  `bin/ideviceinstaller` symlinks Homebrew's 1.2.0. Smoke tests pass.
- **Full Python TUI implemented** in `ipa_install/` (stdlib only): `config.py i18n.py ipatool.py
  device.py library.py tui.py __main__.py`. All 15 menu items + sub‑flows ported faithfully.
  JSON shapes pinned from `ipatool-cpp/main.cpp` (see [docs/ipatool-cpp-reference.md](docs/ipatool-cpp-reference.md)).
- **Verified offline** with `tests/run_checks.py` (53 checks vs a fake backend, all green) and
  `python3 -m py_compile`. `python3 -m ipa_install` launches and gates on login.
- **SwiftUI GUI at full 15‑item parity** in `gui/` (SwiftPM, no Xcode): `Localization.swift` (RU/EN,
  mirrors `i18n.py`), `Backend.swift` (mirrors `ipatool.py`/`device.py`/`library.py`), `AppState.swift`,
  `Views.swift` (Account/Store/Lists/Device tabs + top bar: language/clear‑data/GitHub), `SelfTest.swift`.
  `swift build` clean; `--selftest` 18 checks green; `build_app.sh` → `IpaInstall.app`.
- **Low-request ownership scan (macOS extra)**: public availability is cached per ID for 24h and
  batched by 100; authenticated checks run only for new confirmed-removed IDs and prior errors.
  Results are tri-state (`owned` / `notOwned` / `error`) and cached separately per SHA-256 account key
  in `Lists/Owned_scan_v2_*.json`; legacy global `Owned_scan.json` is ignored. GUI also supports a
  targeted ID check (at most one account request). See `docs/ownership-scan.md`.
- Reference repos (not kept locally — re‑clone if needed): `kda2495/IPA_Downloader` (orig `446a038`),
  `Sorvigolova/ipatool` (`74f4247`).
- **Phase 1 validated on real hardware** (2026‑07): the user downloaded apps and installed them onto
  a physical device — the port works end‑to‑end.
- **Shipped (2026‑07‑05):** public repo https://github.com/goslingmanagment/ipa-install-macos,
  Release v0.1.0 (standalone `IpaInstall.app` + `ipatool` binary as assets). Release‑prep hardening:
  download via private temp subdir (no mtime races), `.app` runs standalone (bundled engine; data in
  `~/Library/Application Support/IpaInstall`,
  downloads in `~/Downloads/IPA`).
- **GUI login compatibility fix (2026-07-30):** the bundled C++ ipatool rejects password prompts when
  launched by the GUI, even with a synthetic PTY. The GUI now passes `-p`/`--auth-code` on argv and
  clearly warns that same-user local processes can briefly observe those arguments. Secrets are not
  stored or logged by this app.

**Not done yet**
- No notarization (users clear quarantine with `xattr -cr`); needs an Apple Developer account.
- arm64‑only release binaries (Intel users build from source).
- No GUI screenshot in the README.

## How to continue

1. Keep `main` releasable: run `python3 tests/run_checks.py` + `gui/build_app.sh` + `--selftest`
   before pushing; tag releases `vX.Y.Z` and attach a fresh `IpaInstall.app.zip`.
2. Candidate next steps: README screenshot, Developer ID signing + notarization, Intel build.

Architecture & module contracts: [docs/architecture.md](docs/architecture.md) and
[docs/impl-spec.md](docs/impl-spec.md). Keep [plan.md](plan.md) checkboxes current.

## Conventions

- **Language:** Python 3, **stdlib only** (no pip). Entry point `python3 -m ipa_install`.
- **Backends are subprocesses.** Always call `ipatool` with `--format json` and parse JSON — never
  scrape human text. Confirm exact JSON keys at runtime with `--debug` / by inspecting output.
- **Paths (mirror the original):**
  - `~/.ipatool/` — ipatool session (`account`, `cookies`). Managed by ipatool itself.
  - `Apps/` (project‑relative) — downloaded `.ipa` files.
  - `Lists/` — saved app‑ID lists as JSON (`Purchased_IDs.json`, `Downloaded_IDs.json`).
- **Binaries:** prefer a project‑local `bin/` (`bin/ipatool`, `bin/ideviceinstaller` symlink or copy),
  fall back to `PATH`. Resolve once in `config.py`.
- **Localization:** RU + EN, default RU (the original defaults to `RU`). Labels are in
  [docs/original-tool-analysis.md](docs/original-tool-analysis.md).

## Guardrails (important)

- **Apple ID safety:** Apple may flag/lock accounts used with these tools. Use a **disposable/test
  Apple ID** for development. **Never** hardcode, log, or commit Apple ID credentials, the
  `--keychain-passphrase`, `~/.ipatool/*`, cookies, or any `.ipa`/`iTunesMetadata.plist`.
- **Do not commit secrets or large/binary artifacts.** Add `.gitignore` for `bin/`, `Apps/`,
  `Lists/`, `~/.ipatool` is outside the tree anyway. `.ipa` files and account data must never be committed.
- **Legal:** only operate on apps the signed‑in account is licensed for. This is not a piracy tool.
- **Don't re‑sign or strip DRM.** ipatool already produces an install‑ready, account‑licensed IPA.
- **Verify before asserting.** Treat JSON shapes / iOS install behavior as "confirm at runtime"
  until you've actually run it. Mark assumptions clearly.

## Command cheat sheet

```sh
# Download engine (ipatool-cpp) — always add --format json for machine parsing
ipatool --format json auth login -e EMAIL -p PASSWORD   # 2FA prompted if no --auth-code
ipatool --format json auth info
ipatool auth revoke
ipatool --format json search "TERM" -l 20
ipatool --format json purchase -i APP_ID
ipatool --format json download -i APP_ID --purchase -o Apps/
ipatool --format json list-versions -i APP_ID
ipatool --format json get-version-metadata -i APP_ID --external-version-id VID

# Device side (libimobiledevice)
idevice_id -l                 # list connected device UDIDs
ideviceinfo                   # device details (needs pairing/trust)
idevicepair pair              # pair (unlock device, tap "Trust")
ideviceinstaller list         # apps on device
ideviceinstaller install Apps/<file>.ipa
```

## Where things live

| Path | What |
|---|---|
| `/Users/dmitriy/code/ipa-install-macos/` | this project (GitHub: goslingmanagment/ipa-install-macos) |
| `~/.ipatool/` | ipatool session/credentials (do not commit) |

The reference repos are not kept locally. When needed, re‑clone:
`git clone https://github.com/kda2495/IPA_Downloader` (orig `446a038`) and
`git clone https://github.com/Sorvigolova/ipatool` (`74f4247`) — pin to these commits for
reproducibility.
