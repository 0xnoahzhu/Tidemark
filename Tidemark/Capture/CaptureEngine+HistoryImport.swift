import Foundation
import os

/// A newly monitored app's history import: its past requests are attributed to it and its inventory rebuilt
/// (`TidemarkDatabase.backfill`), in the background, so adding an app never waits for it.
///
/// The Mac that adds the app imports it, keeps it in `Preferences.pendingHistoryImports` until it is done and resumes it
/// after a relaunch (the backfill picks up where it stopped). `apps.history_import_pending` tells every Mac it is not
/// done: until it is, they hold the app's first contacts back (its whole history would look new), and once it is, they
/// load its inventory. An import pending longer than `historyImportTakeover` is taken over by any Mac (running it twice
/// is harmless, only slower).
extension CaptureEngine {
    /// Starts importing the app's history here, unless it already runs.
    func startHistoryImport(_ app: MonitoredApp) {
        guard historyImports[app.id] == nil else { return }
        if !model.preferences.pendingHistoryImports.contains(app.id) { model.preferences.pendingHistoryImports.append(app.id) }
        if model.catalog.importProgress[app.id] == nil { model.catalog.importProgress[app.id] = 0 }
        let (id, path, name) = (app.id, app.path, app.name)
        historyImports[id] = Task(name: "History import of \(name)") { [weak self] in
            await self?.runHistoryImport(id: id, path: path, name: name)
        }
    }

    /// Stops importing the app's history here (it was deleted).
    func cancelHistoryImport(_ id: AppID) {
        historyImports.removeValue(forKey: id)?.cancel()
        model.catalog.importProgress[id] = nil
        model.preferences.pendingHistoryImports.removeAll { $0 == id }
    }

    /// Starts the imports this Mac owns or takes over, holds back the first contacts of apps another Mac imports, and
    /// loads the inventory of apps whose import finished elsewhere (`wasImporting`: those pending before `apps`).
    func syncHistoryImports(_ apps: [MonitoredApp], wasImporting: Set<AppID>, now: Date) async {
        for app in apps where app.importingHistory && historyImports[app.id] == nil {
            let overdue = now.timeIntervalSince(app.createdAt) > historyImportTakeover
            if model.preferences.pendingHistoryImports.contains(app.id) || overdue {
                await pipeline.awaitInventory(for: app.id, loadingAfter: .distantFuture, until: now.addingTimeInterval(localImportGate))
                startHistoryImport(app)
            } else {
                // Until the import finishes, or another Mac may take it over.
                let until = max(now.addingTimeInterval(120), app.createdAt.addingTimeInterval(historyImportTakeover + 600))
                await pipeline.awaitInventory(for: app.id, loadingAfter: .distantFuture, until: until)
            }
        }
        for app in apps where wasImporting.contains(app.id) && !app.importingHistory && historyImports[app.id] == nil {
            await pipeline.awaitInventory(for: app.id, loadingAfter: now)
            scheduleInventoryLoad(for: app.id, at: now, now: now)
        }
        // Imports of apps that are gone, or that another Mac finished.
        let pending = Set(apps.filter(\.importingHistory).map(\.id))
        let stale = model.preferences.pendingHistoryImports.filter { !pending.contains($0) && historyImports[$0] == nil }
        if !stale.isEmpty { model.preferences.pendingHistoryImports.removeAll { stale.contains($0) } }
    }

    /// Imports until done, retrying after a failure (backing off up to 10 minutes) while the app exists; then marks it
    /// imported, loads its inventory and lets its first contacts through.
    private func runHistoryImport(id: AppID, path: String, name: String) async {
        let model = self.model
        var attempt = 0
        while true {
            guard !Task.isCancelled, model.catalog.app(id) != nil else { return }
            do {
                let rows = try await database.backfill(appID: id, bundlePath: path) { fraction in
                    Task { @MainActor in
                        if let done = model.catalog.importProgress[id], fraction > done { model.catalog.importProgress[id] = fraction }
                    }
                }
                try await database.finishHistoryImport(id)
                Self.log.info("Imported the history of \(name, privacy: .public): \(rows) requests")
                break
            } catch {
                guard !Task.isCancelled else { return }
                attempt += 1
                let delay = historyImportRetryDelay(attempt)
                Self.log.error("Importing the history of \(name, privacy: .public) failed; trying again in \(delay, privacy: .public): \(error.localizedDescription, privacy: .public)")
                try? await Task.sleep(for: delay)
            }
        }
        guard !Task.isCancelled, model.catalog.app(id) != nil else { return }
        model.preferences.pendingHistoryImports.removeAll { $0 == id }
        if let index = model.catalog.apps.firstIndex(where: { $0.id == id }) { model.catalog.apps[index].importingHistory = false }
        await pipeline.awaitInventory(for: id, loadingAfter: .now)
        do {
            try await pipeline.loadKnownHosts()
        } catch {
            Self.log.error("Loading the inventory of \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        model.catalog.importProgress[id] = nil
        historyImports[id] = nil
        await refreshStats()
    }
}
