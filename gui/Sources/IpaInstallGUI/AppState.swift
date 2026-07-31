// AppState.swift — the observable view-model. All backend calls run on a detached
// task (Process blocks) and results are published back on the main actor.
//
// This view-model covers the same 15 actions as the terminal menu:
//   search/by-ID/list → purchase · download latest · download version  (1-9)
//   min-iOS table + install                                            (10-11)
//   clear data · log out · GitHub page · language                      (12-15)

import AppKit
import Foundation
import SwiftUI

// Which collection the Lists tab is showing (covers the original menus 7-9 sub-menus).
enum ListSource: String, CaseIterable, Identifiable {
    case catalog
    case savedDownloaded
    case savedPurchased
    case notDownloaded
    case notPurchased
    case recoverable       // scan result: removed from the store AND owned → re-downloadable
    case removedNotOwned   // scan result: removed from the store but NOT owned
    case ownershipErrors   // transient/auth/network failures — never treated as "not owned"

    var id: String { rawValue }
    var labelKey: String {
        switch self {
        case .catalog:         return "DownloadedListMenu1"   // Full apps list (catalog)
        case .savedDownloaded: return "DownloadedListMenu2"   // Downloaded apps list
        case .savedPurchased:  return "PurchasedListMenu2"    // Purchased apps list
        case .notDownloaded:   return "DownloadedListMenu3"   // Not downloaded apps list
        case .notPurchased:    return "PurchasedListMenu3"    // Not purchased apps list
        case .recoverable:     return "RecoverableSource"
        case .removedNotOwned: return "RemovedNotOwnedSource"
        case .ownershipErrors: return "OwnershipErrorsSource"
        }
    }
    var isScanResult: Bool {
        self == .recoverable || self == .removedNotOwned || self == .ownershipErrors
    }
}

// Sendable work units for the batch runner (cross the actor boundary into a detached task).
private struct DLItem: Sendable { let id: String; let name: String?; let vid: String?; let purchase: Bool }
private struct PurchaseItem: Sendable { let id: String; let name: String }

@MainActor
final class AppState: ObservableObject {
    let backend: Backend
    let paths: AppPaths
    let catalogCount: Int

    // Language (persisted to Lang_Config.txt, shared with the TUI)
    @Published var lang: Lang = .ru

    // Session
    @Published var loggedIn = false
    @Published var account: AccountInfo?

    // Login form
    @Published var email = ""
    @Published var password = ""
    @Published var authCode = ""
    @Published var needsTwoFactor = false

    // Global UI state
    @Published var busy = false
    @Published var status = ""
    @Published var statusIsError = false

    // Store
    @Published var searchTerm = ""
    @Published var searchLimit = 20
    @Published var directAppID = ""
    @Published var results: [StoreApp] = []
    @Published var selectedResultIDs: Set<StoreApp.ID> = []

    // Version sheet
    @Published var showVersionSheet = false
    @Published var versionAppID = ""
    @Published var versionAppName = ""
    @Published var versions: [VersionRow] = []
    @Published var selectedVersionIDs: Set<VersionRow.ID> = []
    @Published var loadingVersions = false
    @Published var versionCount = 15   // how many newest versions to fetch (user-adjustable, like AskVerCount)
    @Published var versionTotal = 0    // total versions the app has (caps the count)

    // Lists tab (catalog / saved lists)
    @Published var listSource: ListSource = .catalog
    @Published var listEntries: [CatalogEntry] = []
    @Published var selectedListIDs: Set<String> = []

    // Ownership scan
    @Published var scanning = false
    @Published var scanDone = 0
    @Published var scanTotal = 0
    @Published var scanResultExists = false
    @Published var showScanWarning = false
    @Published var ownershipAppID = ""
    private var cancelScan = false

    // Device / library
    @Published var devices: [String] = []
    @Published var selectedDevice: String?
    @Published var apps: [IpaFile] = []
    @Published var selectedAppPaths: Set<IpaFile.ID> = []

    init() {
        let p = AppPaths.discover()
        p.ensureDirs()
        self.paths = p
        self.backend = Backend(paths: p)
        self.lang = backend.loadLang()
        self.scanResultExists = false   // account-scoped; set only after authInfo succeeds
        self.catalogCount = backend.githubCatalog().count
        refreshSession()
    }

    // ── Localization ──
    func S(_ key: String, _ args: String...) -> String { L10n.t(key, lang, args) }

    // Translate a raw ipatool/device error into a clearer, localized hint where we can.
    private func friendlyError(_ raw: String) -> String {
        let low = raw.lowercased()
        if low.contains("license") && low.contains("required") { return S("ErrLicenseRequired") }
        if low.contains("temporarily unavailable") { return S("ErrUnavailable") }
        if low.contains("app not found") { return S("ErrAppNotFound") }
        return raw
    }

    func setStatus(_ text: String, error: Bool = false) {
        status = text
        statusIsError = error
    }

    // ── Generic sequential batch runner ──
    // Runs `run` over every item in a single detached task (downloads/installs must be
    // serial, same as the original loop), then posts a localized summary on the main actor.
    // `run` returns nil on success or an error message; the last error is fed to `summary`
    // so a partial/total failure can explain *why*.
    private func batch<T: Sendable>(
        _ startStatus: String,
        _ items: [T],
        run: @escaping @Sendable (T) -> String?,
        summaryKey: String,
        refreshAppsAfter: Bool = false
    ) {
        guard !items.isEmpty else { return }
        busy = true; status = startStatus; statusIsError = false
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (Int, String?) in
                var ok = 0; var lastErr: String? = nil
                for it in items {
                    if let e = run(it) { lastErr = e } else { ok += 1 }
                }
                return (ok, lastErr)
            }.value
            self.busy = false
            let (ok, err) = result
            var msg = self.S(summaryKey, "\(ok)", "\(items.count)")
            if ok < items.count, let err = err { msg += " — " + self.friendlyError(err) }
            self.setStatus(msg, error: ok < items.count)
            if refreshAppsAfter { self.refreshApps() }
        }
    }

    private func downloadBatch(_ items: [DLItem]) {
        let b = backend
        batch(S("StatusDownloading"), items, run: { it in
            do {
                let saved = try b.download(appID: it.id, externalVersionID: it.vid, purchase: it.purchase)
                // Rename to the friendly <Name>_<version>_iOS_<min>+.ipa form (like the TUI).
                let (_, name) = b.finalizeDownload(saved, fallbackName: it.name, appID: it.id)
                b.saveToList(appID: it.id, name: name, purchased: false)
                return nil
            } catch { return error.localizedDescription }
        }, summaryKey: "StatusDownloadedN", refreshAppsAfter: true)
    }

    private func purchaseBatch(_ items: [PurchaseItem]) {
        let b = backend
        let label = items.count == 1 ? items[0].name : "\(items.count)"
        batch(S("StatusPurchasing", label), items, run: { it in
            // The original always records the purchase, even when the app is already
            // licensed (ipatool exits non-zero with "license already exists"). Save
            // regardless, and treat an already-owned app as a success.
            var err: String? = nil
            do { try b.purchase(appID: it.id) }
            catch let BackendError.message(m) { if !m.lowercased().contains("already") { err = m } }
            catch { err = error.localizedDescription }
            b.saveToList(appID: it.id, name: it.name, purchased: true)
            return err
        }, summaryKey: "StatusPurchasedN")
    }

    // ── Session ──
    func refreshSession() {
        loggedIn = backend.isLoggedIn
        if loggedIn {
            let b = backend
            Task {
                let info = try? await Task.detached { try b.authInfo() }.value
                self.account = info
                self.scanResultExists = info.map { b.loadOwnedScan(accountEmail: $0.email) != nil } ?? false
                if self.listSource.isScanResult { self.reloadListEntriesQuiet() }
            }
            refreshDevices()
            refreshApps()
        }
    }

    func login() {
        let b = backend
        let e = email, p = password
        let code = needsTwoFactor ? authCode : nil
        busy = true; status = S("StatusSigningIn"); statusIsError = false
        Task {
            do {
                let outcome = try await Task.detached { try b.authLogin(email: e, password: p, authCode: code) }.value
                self.busy = false
                switch outcome {
                case .twoFactorRequired:
                    self.needsTwoFactor = true
                    self.setStatus(self.S("StatusTwoFactor"))
                case .success(let info):
                    self.account = info
                    self.loggedIn = true
                    self.scanResultExists = b.loadOwnedScan(accountEmail: info.email) != nil
                    self.password = ""; self.authCode = ""; self.needsTwoFactor = false
                    self.setStatus(self.S("StatusSignedInAs", info.email))
                    self.refreshDevices(); self.refreshApps()
                }
            } catch {
                self.busy = false
                self.setStatus(error.localizedDescription, error: true)
            }
        }
    }

    func logout() {
        let b = backend
        busy = true; status = S("StatusSigningOut"); statusIsError = false
        Task {
            await Task.detached { b.authRevoke() }.value
            self.busy = false
            self.loggedIn = false
            self.account = nil
            self.scanResultExists = false
            self.results = []
            self.selectedResultIDs = []
            if self.listSource.isScanResult {
                self.listEntries = []
                self.selectedListIDs = []
            }
            self.setStatus(self.S("StatusSignedOut"))
        }
    }

    // ── Store: search ──
    func runSearch() {
        guard !busy else { return }   // the search field's onCommit isn't gated by .disabled
        let b = backend
        let term = searchTerm.trimmingCharacters(in: .whitespaces)
        let limit = searchLimit
        guard !term.isEmpty else { setStatus(S("StatusEnterTerm"), error: true); return }
        busy = true; status = S("StatusSearching"); statusIsError = false
        Task {
            do {
                let r = try await Task.detached { try b.search(term, limit: limit) }.value
                self.busy = false
                self.results = r
                self.selectedResultIDs = []
                self.setStatus(r.isEmpty ? self.S("StatusNoneFound") : self.S("StatusFoundApps", "\(r.count)"),
                               error: r.isEmpty)
            } catch {
                self.busy = false
                self.setStatus(error.localizedDescription, error: true)
            }
        }
    }

    private func selectedApps() -> [StoreApp] { results.filter { selectedResultIDs.contains($0.id) } }

    // 1 · purchase the selected search result(s)
    func purchaseSelected() {
        let sel = selectedApps()
        guard !sel.isEmpty else { setStatus(S("StatusSelectApp"), error: true); return }
        purchaseBatch(sel.map { PurchaseItem(id: $0.id, name: $0.name) })
    }

    // 2 · download latest of the selected search result(s)
    func downloadLatestSelected() {
        let sel = selectedApps()
        guard !sel.isEmpty else { setStatus(S("StatusSelectApp"), error: true); return }
        downloadBatch(sel.map { DLItem(id: $0.id, name: $0.name, vid: nil, purchase: true) })
    }

    // 3 · download a chosen version of the (first) selected search result
    func openVersions() {
        guard let app = selectedApps().first else { setStatus(S("StatusSelectApp"), error: true); return }
        openVersionSheet(appID: app.id, name: app.name)
    }

    // ── Store: by numeric ID ──
    private func parseIDs(_ raw: String) -> [String]? {
        let parts = raw.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" || $0 == "\t" })
            .map(String.init).filter { !$0.isEmpty }
        // ASCII decimal digits only (matches the original ^\d+$; rejects ½, ², Roman, etc.)
        if parts.isEmpty || !parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) { return nil }
        return parts
    }

    // 4 · purchase by ID
    func purchaseByID() {
        guard let ids = parseIDs(directAppID) else { setStatus(S("StatusEnterIDs"), error: true); return }
        let b = backend
        purchaseBatch(ids.map { PurchaseItem(id: $0, name: b.githubName(appID: $0) ?? "Unknown") })
    }

    // 5 · download latest by ID
    func downloadByID() {
        guard let ids = parseIDs(directAppID) else { setStatus(S("StatusEnterIDs"), error: true); return }
        let b = backend
        downloadBatch(ids.map { DLItem(id: $0, name: b.githubName(appID: $0), vid: nil, purchase: true) })
    }

    // 6 · download by ID with version selection (first ID)
    func openVersionsByID() {
        guard let ids = parseIDs(directAppID), let first = ids.first else {
            setStatus(S("StatusEnterIDs"), error: true); return
        }
        openVersionSheet(appID: first, name: backend.githubName(appID: first) ?? "")
    }

    // ── Version sheet ──
    func openVersionSheet(appID: String, name: String) {
        versionAppID = appID
        versionAppName = name.isEmpty ? appID : name
        versions = []
        selectedVersionIDs = []
        versionTotal = 0
        // versionCount is kept across opens (a remembered preference); the Stepper's
        // onChange reloads only on real user changes, so opening never double-loads.
        showVersionSheet = true
        loadVersions()
    }

    func loadVersions() {
        let b = backend
        let appID = versionAppID
        let count = versionCount
        loadingVersions = true
        Task {
            do {
                let ids = try await Task.detached { try b.listVersions(appID: appID) }.value
                self.versionTotal = ids.count
                // newest first; show as many as the user asked for (AskVerCount), capped at what exists
                let latest = Array(ids.reversed().prefix(max(1, min(count, ids.count))))
                let rows = await Task.detached { () -> [VersionRow] in
                    latest.map { vid in
                        (try? b.versionMetadata(appID: appID, versionID: vid))
                            ?? VersionRow(id: vid, displayVersion: "NA", releaseDate: "")
                    }
                }.value
                self.loadingVersions = false
                self.versions = rows
            } catch {
                self.loadingVersions = false
                self.setStatus(self.friendlyError(error.localizedDescription), error: true)
                self.showVersionSheet = false
            }
        }
    }

    func downloadSelectedVersions() {
        let sel = versions.filter { selectedVersionIDs.contains($0.id) }
        guard !sel.isEmpty else { return }
        showVersionSheet = false
        let appID = versionAppID, name = versionAppName
        // Version downloads do not auto-purchase (matches the original behavior).
        downloadBatch(sel.map { DLItem(id: appID, name: name, vid: $0.id, purchase: false) })
    }

    // ── Lists tab (menus 7-9) ──
    nonisolated static func entries(for src: ListSource, backend b: Backend,
                                    accountEmail: String?) -> [CatalogEntry] {
        switch src {
        case .catalog:         return b.githubCatalog()
        case .savedDownloaded: return b.loadSavedList(purchased: false)
        case .savedPurchased:  return b.loadSavedList(purchased: true)
        case .notDownloaded:
            let saved = Set(b.loadSavedList(purchased: false).map { $0.id })
            return b.githubCatalog().filter { !saved.contains($0.id) }
        case .notPurchased:
            let saved = Set(b.loadSavedList(purchased: true).map { $0.id })
            return b.githubCatalog().filter { !saved.contains($0.id) }
        case .recoverable:
            guard let email = accountEmail else { return [] }
            return b.loadOwnedScan(accountEmail: email)?.removedOwned ?? []
        case .removedNotOwned:
            guard let email = accountEmail else { return [] }
            return b.loadOwnedScan(accountEmail: email)?.removedNotOwned ?? []
        case .ownershipErrors:
            guard let email = accountEmail else { return [] }
            return b.loadOwnedScan(accountEmail: email)?.errors ?? []
        }
    }

    func loadListSource() {
        let b = backend; let src = listSource; let email = account?.email
        busy = true; status = ""; statusIsError = false
        Task {
            let entries = await Task.detached {
                AppState.entries(for: src, backend: b, accountEmail: email)
            }.value
            self.busy = false
            self.listEntries = entries
            self.selectedListIDs = []
            if entries.isEmpty {
                switch src {
                case .savedDownloaded: self.setStatus(self.S("ErrorHistoryEmpty"), error: true)
                case .savedPurchased:  self.setStatus(self.S("ErrorPurchasedEmpty"), error: true)
                case .recoverable, .removedNotOwned: self.setStatus(self.S("OwnedEmptyHint"))
                case .ownershipErrors: self.setStatus(self.S("OwnershipErrorsEmptyHint"))
                default:               self.setStatus(self.S("ErrorNoAppsFound"), error: true)
                }
            }
        }
    }

    // Recompute the visible list entries off the main actor (catalog parse / file reads),
    // without disturbing the current status line. Used after a clear-data action.
    private func reloadListEntriesQuiet() {
        let b = backend; let src = listSource; let email = account?.email
        Task {
            let e = await Task.detached {
                AppState.entries(for: src, backend: b, accountEmail: email)
            }.value
            self.listEntries = e
            self.selectedListIDs = self.selectedListIDs.intersection(Set(e.map { $0.id }))
        }
    }

    private func selectedListEntries() -> [CatalogEntry] { listEntries.filter { selectedListIDs.contains($0.id) } }

    // 7 · purchase from the list selection
    func purchaseFromList() {
        let sel = selectedListEntries()
        guard !sel.isEmpty else { setStatus(S("StatusSelectApp"), error: true); return }
        purchaseBatch(sel.map { PurchaseItem(id: $0.id, name: $0.name) })
    }

    // 8 · download latest from the list selection
    func downloadLatestFromList() {
        let sel = selectedListEntries()
        guard !sel.isEmpty else { setStatus(S("StatusSelectApp"), error: true); return }
        downloadBatch(sel.map { DLItem(id: $0.id, name: $0.name, vid: nil, purchase: true) })
    }

    // 9 · download with version selection from the list (first selected)
    func downloadVersionFromList() {
        guard let first = selectedListEntries().first else { setStatus(S("StatusSelectApp"), error: true); return }
        openVersionSheet(appID: first.id, name: first.name)
    }

    // ── Ownership scan ──
    // Publicly filter the catalog, then probe only removed apps not already known
    // for this Apple ID. Confirmed results are stable and reused; transient errors
    // are retried and never silently converted to "not owned".
    func requestOwnershipScan() {
        guard !scanning else { return }
        guard account?.email.isEmpty == false else {
            setStatus(S("StatusNotSignedIn"), error: true)
            return
        }
        showScanWarning = true
    }

    func startOwnershipScan() {
        guard !scanning else { return }
        guard let email = account?.email, !email.isEmpty else {
            setStatus(S("StatusNotSignedIn"), error: true)
            return
        }
        let b = backend
        let catalog = b.githubCatalog()
        scanning = true
        cancelScan = false
        scanDone = 0
        scanTotal = 0
        statusIsError = false
        status = S("ScanFiltering")
        Task {
            // Phase 1 (public): cached per app for 24h. A failed lookup is unknown,
            // never "removed", so it cannot accidentally trigger an account probe.
            let availability = await Task.detached {
                b.storeAvailability(appIDs: catalog.map { $0.id })
            }.value

            // Phase 2 (account): only new items and previous transient errors.
            var cache = b.loadOwnershipCache(accountEmail: email)
            let previouslyRemoved = Set(cache.removedAppIDs)
            let catalogIDs = Set(catalog.map { $0.id })
            let visibleRemovedIDs = availability.removed.union(
                previouslyRemoved.intersection(availability.unknown)
            )
            let visibleRemoved = catalog.filter { visibleRemovedIDs.contains($0.id) }
            let confirmedRemoved = catalog.filter { availability.removed.contains($0.id) }
            // Keep targeted checks for IDs outside the bundled catalog; a catalog
            // refresh must not erase them from this account's recoverable list.
            cache.removedAppIDs = Array(visibleRemovedIDs.union(
                previouslyRemoved.subtracting(catalogIDs)
            )).sorted()
            for e in visibleRemoved {
                if var old = cache.entries[e.id] {
                    old.name = e.name
                    cache.entries[e.id] = old
                }
            }
            let pending = confirmedRemoved.filter {
                guard let old = cache.entries[$0.id] else { return true }
                return old.state == .error
            }
            b.saveOwnershipCache(cache)

            self.scanTotal = pending.count
            self.status = self.S("ScanRunning", "0", "\(pending.count)")
            for (i, e) in pending.enumerated() {
                if self.cancelScan { break }
                let result = await Task.detached { b.probeOwnership(appID: e.id) }.value
                cache.entries[e.id] = OwnershipCacheEntry(
                    appid: e.id, name: e.name, state: result.state,
                    checkedAt: Date().timeIntervalSince1970, message: result.message
                )
                b.saveOwnershipCache(cache)   // resumable after cancel/crash
                self.scanDone = i + 1
                self.status = self.S("ScanRunning", "\(i + 1)", "\(pending.count)")
                if i + 1 < pending.count {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
            }
            let cancelled = self.cancelScan
            let snapshot = b.loadOwnedScan(accountEmail: email)
                ?? OwnedScanSnapshot(removedOwned: [], removedNotOwned: [], errors: [])
            self.scanResultExists = true
            self.scanning = false
            if cancelled {
                self.setStatus(self.S("ScanCancelledMsg", "\(self.scanDone)", "\(self.scanTotal)"))
            } else {
                var message = self.S("ScanDoneMsg", "\(visibleRemoved.count)",
                                     "\(snapshot.removedOwned.count)", "\(pending.count)",
                                     "\(snapshot.errors.count)")
                if !availability.unknown.isEmpty {
                    message += " " + self.S("ScanUnknownStore", "\(availability.unknown.count)")
                }
                self.setStatus(message, error: !availability.unknown.isEmpty || !snapshot.errors.isEmpty)
            }
            if self.listSource.isScanResult { self.reloadListEntriesQuiet() }
        }
    }

    func cancelOwnershipScan() { cancelScan = true }

    // One public lookup plus at most one authenticated probe. This is the preferred
    // path when the user already knows an App Store ID (for example, a removed bank app).
    func checkOwnershipByID() {
        guard !busy && !scanning else { return }
        let id = ownershipAppID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else {
            setStatus(S("OwnershipInvalidID"), error: true)
            return
        }
        guard let email = account?.email, !email.isEmpty else {
            setStatus(S("StatusNotSignedIn"), error: true)
            return
        }
        let b = backend
        let name = b.githubName(appID: id) ?? "App \(id)"
        busy = true; status = S("OwnershipCheckingStore", id); statusIsError = false
        Task {
            let availability = await Task.detached { b.storeAvailability(appIDs: [id]) }.value
            if availability.available.contains(id) {
                if b.loadOwnedScan(accountEmail: email) != nil {
                    var cache = b.loadOwnershipCache(accountEmail: email)
                    cache.removedAppIDs.removeAll { $0 == id }
                    b.saveOwnershipCache(cache)
                }
                self.busy = false
                self.setStatus(self.S("OwnershipAvailable", id))
                if self.listSource.isScanResult { self.reloadListEntriesQuiet() }
                return
            }
            guard availability.removed.contains(id) else {
                self.busy = false
                self.setStatus(self.S("OwnershipStoreUnknown", id), error: true)
                return
            }

            self.status = self.S("OwnershipCheckingAccount", id)
            let result = await Task.detached { b.probeOwnership(appID: id) }.value
            var cache = b.loadOwnershipCache(accountEmail: email)
            if !cache.removedAppIDs.contains(id) { cache.removedAppIDs.append(id) }
            cache.entries[id] = OwnershipCacheEntry(
                appid: id, name: name, state: result.state,
                checkedAt: Date().timeIntervalSince1970, message: result.message
            )
            b.saveOwnershipCache(cache)
            self.scanResultExists = true
            self.busy = false
            switch result.state {
            case .owned: self.setStatus(self.S("OwnershipOwnedRemoved", name, id))
            case .notOwned: self.setStatus(self.S("OwnershipNotOwnedRemoved", name, id))
            case .error:
                self.setStatus(self.S("OwnershipCheckError", id, result.message ?? ""), error: true)
            }
            if self.listSource.isScanResult { self.reloadListEntriesQuiet() }
        }
    }

    // ── Device / library ──
    func refreshDevices() {
        let b = backend
        Task {
            let d = (try? await Task.detached { try b.listDevices() }.value) ?? []
            self.devices = d
            if self.selectedDevice == nil || !(d.contains(self.selectedDevice ?? "")) {
                self.selectedDevice = d.first
            }
        }
    }

    func refreshApps() {
        let b = backend
        Task {
            let a = await Task.detached { b.listApps() }.value
            self.apps = a
            self.selectedAppPaths = self.selectedAppPaths.intersection(Set(a.map { $0.id }))
        }
    }

    func pairDevice() {
        let b = backend; let udid = selectedDevice
        busy = true; status = S("StatusPairing"); statusIsError = false
        Task {
            let r = await Task.detached { b.pair(udid: udid) }.value
            self.busy = false
            if r.ok { self.setStatus(self.S("StatusPaired")); self.refreshDevices() }
            else { self.setStatus(self.S("StatusPairFailed", r.output), error: true) }
        }
    }

    // 11 · install the selected IPA(s) to the device
    func installSelected() {
        let sel = apps.filter { selectedAppPaths.contains($0.id) }
        guard !sel.isEmpty else { setStatus(S("StatusSelectInstall"), error: true); return }
        guard !devices.isEmpty else { setStatus(S("NoDevice"), error: true); return }
        let b = backend; let udid = selectedDevice
        let label = sel.count == 1 ? sel[0].fileName : "\(sel.count)"
        batch(S("StatusInstalling", label), sel, run: { ipa in
            let r = b.install(ipa: ipa.url, udid: udid)
            return r.ok ? nil : (r.output.isEmpty ? "install failed" : r.output)
        }, summaryKey: "StatusInstalledN")
    }

    // ── 12 · clear data ──
    func clearDownloadedList() {
        backend.clearList(purchased: false)
        reloadListEntriesQuiet()
        setStatus(S("DownloadedListCleared"))
    }

    func clearPurchasedList() {
        backend.clearList(purchased: true)
        reloadListEntriesQuiet()
        setStatus(S("PurchasedListCleared"))
    }

    func clearAppsFolder() {
        let removed = backend.clearApps()
        refreshApps()
        setStatus(removed ? S("AppsCleared") : S("ErrorNoApps"), error: !removed)
    }

    // ── 14 · GitHub page ──
    func openGitHub() {
        if let url = URL(string: "https://github.com/kda2495/IPA_Downloader") {
            NSWorkspace.shared.open(url)
        }
    }

    // ── 15 · language ──
    func toggleLanguage() { setLanguage(lang.other) }

    func setLanguage(_ new: Lang) {
        guard new != lang else { return }
        lang = new
        backend.saveLang(new)
        setStatus(S("LangChanged"))
    }
}
