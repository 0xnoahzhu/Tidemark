import Foundation
import Testing
@preconcurrency import UserNotifications
@testable import Tidemark

/// A newly monitored app's history import (`CaptureEngine+HistoryImport`).
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct CaptureHistoryImportTests {
    let temp = CaptureTempDirectory()
    let scratch = TestDefaults()

    func makeEngine(database: CaptureFakeDatabase) -> (CaptureEngine, AppModel) {
        let model = AppModel(preferences: Preferences(defaults: scratch.make()))
        model.database = database
        let engine = CaptureEngine(model: model, surge: CaptureFakeSurge(), database: database, processes: CaptureFakeProcesses(),
                                   classifier: CaptureFakeClassifier(), spool: CaptureSpool(directory: temp.url, limit: 1000))
        engine.settingsDatabaseURL = { "postgresql://tide@db-a.invalid/tidemark" }
        engine.notifier.deliver = { _ in }
        engine.notifier.delivered = { [] }
        engine.notifier.withdraw = { _ in }
        engine.historyImportRetryDelay = { _ in .milliseconds(10) }
        model.capture = engine
        return (engine, model)
    }

    func eventually(_ timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// Adding an app returns once it is saved; its past requests are imported in the background, and its first
    /// contacts wait until then, whatever else loads the inventory meanwhile.
    @Test func addsAnAppAtOnceAndImportsItsHistoryInTheBackground() async throws {
        let database = CaptureFakeDatabase()
        let (engine, model) = makeEngine(database: database)
        #expect(await engine.connectDatabase())
        await database.setHoldingBackfills(true)

        let adding = Task {
            try await engine.monitorApp(path: "/Applications/Imaginary Tool.app", includeChildren: true, alertOnDomain: true,
                                        alertOnIP: true, backfill: true)
        }
        #expect(await CaptureWait.finishes(within: .seconds(2)) { _ = await adding.result }, "adding does not wait for the import")
        let app = try await adding.value
        #expect(model.catalog.app(app.id)?.importingHistory == true)
        #expect(await database.appList.first?.importingHistory == true, "every Mac learns the import is pending")
        #expect(model.preferences.pendingHistoryImports == [app.id])
        #expect(await engine.pipeline.isMonitoring(app.id), "its requests are attributed meanwhile")
        #expect(await eventually { model.catalog.importProgress[app.id] == 0.5 })

        try await engine.pipeline.loadKnownHosts()
        #expect(await engine.pipeline.awaitingInventory[app.id] != nil, "an unrelated inventory load does not end the wait")

        await database.setHoldingBackfills(false)
        #expect(await eventually { engine.historyImports.isEmpty })
        #expect(model.catalog.app(app.id)?.importingHistory == false)
        #expect(await database.appList.first?.importingHistory == false)
        #expect(model.preferences.pendingHistoryImports.isEmpty)
        #expect(model.catalog.importProgress[app.id] == nil)
        #expect(await engine.pipeline.awaitingInventory[app.id] == nil, "its first contacts are detected again")
    }

    @Test func retriesAFailedImport() async throws {
        let database = CaptureFakeDatabase()
        let (engine, model) = makeEngine(database: database)
        #expect(await engine.connectDatabase())
        await database.setFailingBackfills(2)
        let app = try await engine.monitorApp(path: "/Applications/Imaginary Tool.app", includeChildren: true, alertOnDomain: true,
                                              alertOnIP: true, backfill: true)
        #expect(await eventually { model.catalog.app(app.id)?.importingHistory == false })
        #expect(await database.backfills == [app.id, app.id, app.id])
    }

    /// An import this Mac started resumes when Tidemark opens again.
    @Test func resumesAfterARelaunch() async throws {
        let database = CaptureFakeDatabase()
        var app = CaptureFixtures.app("Cursor", path: "/Applications/Cursor.app", createdAt: .now)
        app.importingHistory = true
        await database.setApps([app])
        let (engine, model) = makeEngine(database: database)
        model.preferences.pendingHistoryImports = [app.id]
        #expect(await engine.connectDatabase())
        #expect(await eventually { model.catalog.app(app.id)?.importingHistory == false })
        #expect(await database.backfills == [app.id])
        #expect(model.preferences.pendingHistoryImports.isEmpty)
    }

    /// Another Mac's import is left to it: this Mac holds the app's first contacts back until it finishes, then loads
    /// the inventory it rebuilt.
    @Test func waitsForAnotherMacsImport() async throws {
        let database = CaptureFakeDatabase()
        var app = CaptureFixtures.app("Cursor", path: "/Applications/Cursor.app", createdAt: .now)
        app.importingHistory = true
        await database.setApps([app])
        let (engine, model) = makeEngine(database: database)
        #expect(await engine.connectDatabase())
        #expect(model.catalog.app(app.id)?.importingHistory == true)
        #expect(await engine.pipeline.awaitingInventory[app.id] != nil)
        #expect(await engine.pipeline.inventoryLoadAfter[app.id] == .distantFuture)

        app.importingHistory = false
        await database.setApps([app])
        await engine.refreshSharedState()
        #expect(await eventually { await engine.pipeline.awaitingInventory[app.id] == nil })
        #expect(await database.backfills.isEmpty, "nothing is imported twice")
    }

    /// An import pending far longer than any import takes is taken over: the Mac that started it may be gone.
    @Test func takesOverAStalledImport() async throws {
        let database = CaptureFakeDatabase()
        var app = CaptureFixtures.app("Cursor", path: "/Applications/Cursor.app", createdAt: .now.addingTimeInterval(-7 * 3600))
        app.importingHistory = true
        await database.setApps([app])
        let (engine, model) = makeEngine(database: database)
        #expect(await engine.connectDatabase())
        #expect(await eventually { model.catalog.app(app.id)?.importingHistory == false })
        #expect(await database.backfills == [app.id])
    }

    @Test func deletingAnAppStopsItsImport() async throws {
        let database = CaptureFakeDatabase()
        let (engine, model) = makeEngine(database: database)
        #expect(await engine.connectDatabase())
        await database.setHoldingBackfills(true)
        let app = try await engine.monitorApp(path: "/Applications/Imaginary Tool.app", includeChildren: true, alertOnDomain: true,
                                              alertOnIP: true, backfill: true)
        #expect(await eventually { await database.backfills == [app.id] })
        try await engine.deleteApp(app.id)
        #expect(engine.historyImports.isEmpty)
        #expect(model.preferences.pendingHistoryImports.isEmpty)
        #expect(model.catalog.importProgress[app.id] == nil)
        await database.setHoldingBackfills(false)
    }

    /// Snapshots saved before the flag existed decode as imported.
    @Test func decodesAppsSavedBeforeTheFlag() throws {
        let app = CaptureFixtures.app("Cursor", path: "/Applications/Cursor.app")
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(app)) as? [String: Any])
        object["importingHistory"] = nil
        let decoded = try JSONDecoder().decode(MonitoredApp.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded == app && !decoded.importingHistory)
        var importing = app
        importing.importingHistory = true
        #expect(try JSONDecoder().decode(MonitoredApp.self, from: JSONEncoder().encode(importing)).importingHistory)
    }
}
