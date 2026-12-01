import Foundation
import PostgresNIO
import Synchronization
import Testing
@testable import Tidemark

/// Live tests against the PostgreSQL server in `TIDEMARK_TEST_DATABASE_URL` (skipped when unset).
///
/// Every test migrates a fresh `tm_test_<8 hex>` schema and drops it afterwards, also on failure.
/// Nothing outside that schema is written, except that the first migration on a database installs
/// the `pg_trgm` extension into `public` when it is missing (production needs it there too).
@Suite(.serialized, .enabled(if: liveDatabaseURL != nil, "Set TIDEMARK_TEST_DATABASE_URL to run"), .timeLimit(.minutes(1)))
struct DatabaseLiveTests {
    static var databaseURL: String? { liveDatabaseURL }

    // MARK: - Schema & connection

    @Test func migrateIsIdempotent() async throws {
        try await withTestDatabase { db in
            #expect(try await db.schemaVersion() == Schema.latestVersion)
            #expect(try await db.migrate() == Schema.latestVersion)
            #expect(try await db.migrate() == Schema.latestVersion)
            let applied = try await db.rows("SELECT count(*) AS n FROM schema_migrations").first.map { try PostgresRowReader($0)("n", as: Int.self) }
            #expect(applied == Schema.migrations.count)

            let tables = try await db.tableNames()
            for table in ["devices", "apps", "app_installs", "processes", "requests", "app_hosts", "host_sources", "ip_info",
                          "alerts", "mutes", "probe_sessions", "probe_hosts", "host_insights", "egress_checks", "egress_changes",
                          "dns_answers", "proxy_errors", "app_host_sources"] {
                #expect(tables.contains(table), "missing table \(table)")
            }
            #expect(!tables.contains("schema_migrations"))
            // `mutes` stays as schema v1 made it, though Tidemark no longer reads or writes it.
            let patterns = try await db.rows("SELECT pattern FROM mutes ORDER BY pattern").map { try PostgresRowReader($0)("pattern", as: String.self) }
            #expect(patterns == ["*.apple.com", "*.icloud.com", "*.mzstatic.com"])
            let requires = try await db.rows("SELECT version, requires_version FROM schema_migrations ORDER BY version").map { row in
                let read = PostgresRowReader(row)
                return "\(try read("version", as: Int.self)):\(try read("requires_version", as: Int?.self).map(String.init) ?? "-")"
            }
            #expect(requires == ["1:-", "2:1", "3:1", "4:1", "5:1", "6:1"])

            // Every index step is in effect.
            let built = try await indexes(db)
            for name in ["requests_active_idx", "requests_updated_brin_idx", "requests_search_trgm_idx", "requests_host_started_idx",
                         "requests_remote_ip_started_idx", "dns_answers_domain_idx", "proxy_errors_target_idx", "requests_ended_error_idx"] {
                #expect(built[name] == true, "\(name)")
            }
            #expect(try await indexOptions(db, "requests_updated_brin_idx") == ["pages_per_range=16", "autosummarize=on"])
        }
    }

    @Test func poolsRunWithSessionLimits() async throws {
        try await withTestDatabase { db in
            func settings(on pool: PostgresDatabase.Pool) async throws -> [String] {
                try await db.withConnection(on: pool) { connection in
                    var values: [String] = []
                    for name in ["statement_timeout", "lock_timeout", "idle_in_transaction_session_timeout", "application_name"] {
                        let rows = try await connection.query(PostgresQuery(unsafeSQL: "SHOW \(name)"), logger: PostgresDatabase.logger).collect()
                        values.append(try rows.first.map { try $0.makeRandomAccess()[0].decode(String.self) } ?? "")
                    }
                    return values
                }
            }
            // The migration's session settings were reset before its connection went back to the pool.
            for _ in 0..<PostgresDatabase.mainPoolSize {
                #expect(try await settings(on: .main) == ["30s", "10s", "1min", "Tidemark"])
            }
            #expect(try await settings(on: .writer) == ["15s", "5s", "15s", "Tidemark writer"])

            // A transaction can lift the statement timeout for itself only.
            let lifted = try await db.withTransaction(statementTimeout: PostgresDatabase.maintenanceTimeout) { connection in
                try await connection.query("SHOW statement_timeout", logger: PostgresDatabase.logger).collect().first
                    .map { try $0.makeRandomAccess()[0].decode(String.self) }
            }
            #expect(lifted == "10min")
            #expect(try await settings(on: .main).first == "30s")
            let longRead = try await db.rows("SHOW statement_timeout", statementTimeout: PostgresDatabase.longReadTimeout).first
                .map { try $0.makeRandomAccess()[0].decode(String.self) }
            #expect(longRead == "5min")

            // A statement over its time limit is reported as timed out (retry later), not as bad data.
            do {
                try await db.withTransaction(statementTimeout: .milliseconds(50)) { connection in
                    _ = try await connection.query("SELECT pg_sleep(1)", logger: PostgresDatabase.logger).collect()
                }
                Issue.record("pg_sleep outlived its statement timeout")
            } catch let error as DatabaseError {
                #expect(error == .timedOut(.statement(.milliseconds(50))))
                #expect(error.errorDescription == "PostgreSQL query timed out: The server cancelled it after 50 ms (statement timeout).")
            }
            // A statement cancelled from elsewhere (here by its own session) did not time out.
            do {
                _ = try await db.rows("SELECT pg_cancel_backend(pg_backend_pid()), pg_sleep(1)")
                Issue.record("pg_cancel_backend did not cancel the statement")
            } catch let error as DatabaseError {
                guard case .unreachable = error else {
                    Issue.record("Expected .unreachable, got \(error)")
                    return
                }
            }
        }
    }

    @Test func callsThatOutliveTheirLimitGiveTheirConnectionBack() async throws {
        try await withTestDatabase { db in
            // A server that stops answering: the call gives up after its client-side limit.
            let clock = ContinuousClock()
            let start = clock.now
            let expired = try await DatabaseWait.result {
                try await db.withConnection(limit: .client(.milliseconds(300))) { connection in
                    try await connection.query("SELECT pg_sleep(3)", logger: PostgresDatabase.logger).collect()
                }
            }
            #expect(throws: DatabaseError.timedOut(.noReply(target: db.endpoint?.redacted, within: .milliseconds(300)))) {
                try expired.get()
            }
            #expect(start.duration(to: clock.now) < .seconds(2))

            // Capture gave up on a write: the transaction rolls back and the writer connection is free at once.
            let write = Task {
                try await db.withTransaction(on: .writer) { connection in
                    _ = try await connection.query("INSERT INTO ip_info (ip) VALUES ('192.0.2.1')", logger: PostgresDatabase.logger).collect()
                    _ = try await connection.query("SELECT pg_sleep(3)", logger: PostgresDatabase.logger).collect()
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            let cancelledAt = clock.now
            write.cancel()
            switch try await DatabaseWait.result({ try await write.value }) {
            case .success: Issue.record("A cancelled writer transaction committed")
            case .failure(let error): #expect(error is CancellationError, "\(error)")
            }
            #expect(cancelledAt.duration(to: clock.now) < .seconds(1))
            for _ in 0..<(2 * PostgresDatabase.writerPoolSize) { _ = try await DatabaseWait.result { try await db.ping() }.get() }
            #expect(try await db.ipInfo("192.0.2.1") == nil)
            try await Task.sleep(for: .seconds(3))
            #expect(try await db.ipInfo("192.0.2.1") == nil)
        }
    }

    @Test func aConnectionClosedUnderItsCallIsNotLeasedAgain() async throws {
        try await withTestDatabase { db in
            // A call cancelled or past its limit fails as soon as its connection is closed under it, a moment before
            // NIO tears the channel down. Leased again meanwhile, the connection would never answer the next call.
            for _ in 0..<40 {
                let write = Task {
                    try await db.withTransaction(on: .writer) { connection in
                        _ = try await connection.query("SELECT pg_sleep(0.5)", logger: PostgresDatabase.logger).collect()
                    }
                }
                try await Task.sleep(for: .milliseconds(30))
                write.cancel()
                _ = try await DatabaseWait.result { try await write.value }
                _ = try await DatabaseWait.result { try await db.ping() }.get()

                _ = try await DatabaseWait.result {
                    try await db.withConnection(on: .writer, limit: .client(.milliseconds(30))) { connection in
                        try await connection.query("SELECT pg_sleep(0.5)", logger: PostgresDatabase.logger).collect()
                    }
                }
                _ = try await DatabaseWait.result { try await db.ping() }.get()
            }
        }
    }

    @Test func callsReturnWhenTheirConnectionClosesBetweenStatements() async throws {
        try await withTestDatabase { db in
            // PostgresNIO never answers a statement written to a connection that was torn down, so a call whose
            // connection closed while it worked between two statements must not wait for its next one.
            let clock = ContinuousClock()

            // Cancelled (capture gave up on it): the transaction's COMMIT goes to the closed connection.
            let write = Task {
                try await db.withTransaction(on: .writer) { connection in
                    _ = try await connection.query("INSERT INTO ip_info (ip) VALUES ('192.0.2.1')", logger: PostgresDatabase.logger).collect()
                    await busy(milliseconds: 300)
                }
            }
            try await Task.sleep(for: .milliseconds(100))
            var start = clock.now
            write.cancel()
            switch try await DatabaseWait.result({ try await write.value }) {
            case .success: Issue.record("A cancelled writer transaction committed")
            case .failure(let error): #expect(error is CancellationError, "\(error)")
            }
            #expect(start.duration(to: clock.now) < .seconds(5))
            #expect(try await db.ipInfo("192.0.2.1") == nil)

            // Past its limit: the next statement goes to the closed connection.
            start = clock.now
            let expired = try await DatabaseWait.result {
                try await db.withConnection(limit: .client(.milliseconds(200))) { connection in
                    _ = try await connection.query("SELECT 1", logger: PostgresDatabase.logger).collect()
                    try await Task.sleep(for: .milliseconds(400))
                    return try await connection.query("SELECT 2", logger: PostgresDatabase.logger).collect().count
                }
            }
            #expect(throws: DatabaseError.timedOut(.noReply(target: db.endpoint?.redacted, within: .milliseconds(200)))) {
                try expired.get()
            }
            #expect(start.duration(to: clock.now) < .seconds(5))

            // Closed by the server or the network instead: the same once Tidemark notices.
            start = clock.now
            let lost = try await DatabaseWait.result {
                try await db.withConnection { connection in
                    try await connection.close()
                    try await Task.sleep(for: .milliseconds(200))
                    return try await connection.query("SELECT 1", logger: PostgresDatabase.logger).collect().count
                }
            }
            #expect(throws: DatabaseError.unreachable(.connectionClosed(target: db.endpoint?.redacted))) { try lost.get() }
            #expect(start.duration(to: clock.now) < .seconds(5))

            // No pool kept a closed connection.
            for _ in 0..<(2 * PostgresDatabase.writerPoolSize) { _ = try await DatabaseWait.result { try await db.ping() }.get() }
            for _ in 0..<(2 * PostgresDatabase.mainPoolSize) { _ = try await DatabaseWait.result { try await db.ipInfo("192.0.2.1") }.get() }
        }
    }

    @Test func callsEndOnceTheirConnectionIsClosedEvenWhenTheBodyIsStuck() async throws {
        try await withTestDatabase { db in
            // PostgresNIO never answers a statement sent after its connection finished closing. These bodies carry
            // on past the close (in a cancellation shield, like a rollback) and get stuck on such a statement for
            // good; the calls end anyway.
            let clock = ContinuousClock()
            let start = clock.now
            let expired = await Self.failure(within: .seconds(10)) {
                _ = try await db.withConnection(limit: .client(.milliseconds(300))) { connection in
                    await withTaskCancellationShield { try? await Task.sleep(for: .milliseconds(600)) }
                    _ = try await connection.query("SELECT 1", logger: PostgresDatabase.logger).collect()
                }
            }
            guard case .timedOut(.noReply(_, let limit))? = expired as? DatabaseError else {
                Issue.record("Expected .timedOut(.noReply), got \(String(describing: expired))")
                return
            }
            #expect(limit == .milliseconds(300))
            #expect(start.duration(to: clock.now) < .seconds(2))

            // Capture gave up on a writer call: it ends as soon as its connection is closed.
            let write = Task {
                try await db.withConnection(on: .writer) { connection in
                    await withTaskCancellationShield { try? await Task.sleep(for: .milliseconds(600)) }
                    _ = try await connection.query("SELECT 1", logger: PostgresDatabase.logger).collect()
                }
            }
            try await Task.sleep(for: .milliseconds(200))
            let cancelledAt = clock.now
            write.cancel()
            let cancelled = await Self.failure(within: .seconds(10)) { try await write.value }
            #expect(cancelled is CancellationError, "\(String(describing: cancelled))")
            #expect(cancelledAt.duration(to: clock.now) < .seconds(1))

            // The pools replaced the closed connections.
            for _ in 0..<(2 * PostgresDatabase.writerPoolSize) { _ = try await db.ping() }
            for _ in 0..<PostgresDatabase.mainPoolSize { _ = try await db.ipInfo("192.0.2.1") }
        }
    }

    @Test func aTransactionWhoseConnectionClosedSendsNoRollback() async throws {
        try await withTestDatabase { db in
            // The connection closed under the transaction (the server, the network, a call limit): the transaction
            // ended with it, and a ROLLBACK sent now would never be answered.
            struct ConnectionLost: Error {}
            let failure = await Self.failure(within: .seconds(10)) {
                try await db.withTransaction(on: .writer) { connection in
                    _ = try await connection.query("INSERT INTO ip_info (ip) VALUES ('192.0.2.2')", logger: PostgresDatabase.logger).collect()
                    try await connection.close()
                    throw ConnectionLost()
                }
            }
            #expect(failure is DatabaseError, "\(String(describing: failure))")
            #expect(try await db.ipInfo("192.0.2.2") == nil)
            for _ in 0..<(2 * PostgresDatabase.writerPoolSize) { _ = try await db.ping() }
        }
    }

    @Test func callsEndSoonAfterSomethingElseClosedTheirConnection() async throws {
        try await withTestDatabase { db in
            // The body closes its connection itself, as the server, the network or the pool shutting down would,
            // then sends a statement that is never answered: the call fails within about two checks, not at its limit.
            let clock = ContinuousClock()
            for pool in [PostgresDatabase.Pool.main, .writer] {
                let start = clock.now
                let failure = await Self.failure(within: .seconds(20)) {
                    _ = try await db.withConnection(on: pool, limit: .client(.seconds(30))) { connection in
                        try await connection.close()
                        _ = try await connection.query("SELECT 1", logger: PostgresDatabase.logger).collect()
                    }
                }
                guard case .unreachable(.connectionClosed)? = failure as? DatabaseError else {
                    Issue.record("Expected .unreachable(.connectionClosed), got \(String(describing: failure))")
                    return
                }
                #expect(start.duration(to: clock.now) < PostgresDatabase.closedConnectionCheck * 2 + .seconds(2))
            }

            // The pools replaced the closed connections.
            for _ in 0..<(2 * PostgresDatabase.writerPoolSize) { _ = try await db.ping() }
            for _ in 0..<PostgresDatabase.mainPoolSize { _ = try await db.ipInfo("192.0.2.1") }
        }
    }

    @Test func aConnectionItsCallClosedIsNeverLeasedAgain() async throws {
        try await withTestDatabase { db in
            // A call that closed its connection hands it back once the close completed, when the pool (which watches
            // the same close) has dropped it. Handed back earlier, the connection could be leased again at once, and
            // the next call would fail or wait for a reply that never comes.
            final class Flag: Sendable {
                private let value = Atomic(false)
                var isSet: Bool { value.load(ordering: .acquiring) }
                func set() { value.store(true, ordering: .releasing) }
            }
            for _ in 0..<20 {
                let closed = Flag()
                let expired = await Self.failure(within: .seconds(10)) {
                    _ = try await db.withConnection(on: .writer, limit: .client(.milliseconds(200))) { connection in
                        connection.closeFuture.whenComplete { _ in closed.set() }
                        _ = try await connection.query("SELECT pg_sleep(2)", logger: PostgresDatabase.logger).collect()
                    }
                }
                guard case .timedOut(.noReply)? = expired as? DatabaseError else {
                    Issue.record("Expected .timedOut(.noReply), got \(String(describing: expired))")
                    return
                }
                #expect(closed.isSet, "The call returned before its connection finished closing")
                let ping = await Self.failure(within: .seconds(10)) { _ = try await db.ping() }
                #expect(ping == nil, "\(String(describing: ping))")
            }
        }
    }

    @Test func pingReportsServerVersion() async throws {
        try await withTestDatabase { db in
            let ping = try await db.ping()
            print("DatabaseLiveTests: \(ping.serverVersion), round trip \(ping.roundTrip)")
            #expect(ping.serverVersion.first?.isNumber == true)
            #expect(!ping.serverVersion.contains(" "))
            #expect(ping.roundTrip < .seconds(2))
        }
    }

    @Test func concurrentCallsShareThePoolAndShutdownStopsIt() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<40 {
                    group.addTask {
                        if index.isMultiple(of: 2) {
                            try await db.upsertRequests([Fixture.request(device: device.id, id: Int64(index))])
                        } else {
                            _ = try await db.queryRequests(RequestQuery(range: .all, search: "github"))
                        }
                    }
                }
                try await group.waitForAll()
            }
            #expect(try await db.devices().first?.rowCount == 20)

            // A second client on the same schema: after shutdown every call fails fast.
            let url = try #require(Self.databaseURL)
            let other = PostgresDatabase(url: url, schema: db.schema)
            try await other.connect()
            #expect(try await other.schemaVersion() == Schema.latestVersion)
            await other.shutdown()
            await #expect(throws: DatabaseError.self) { _ = try await other.devices() }
            await #expect(throws: DatabaseError.self) { try await other.connect() }
        }
    }

    @Test func wrongPasswordIsReportedAsUnreachable() async throws {
        let url = try #require(Self.databaseURL)
        var components = try #require(URLComponents(string: url))
        components.password = "definitely-not-the-password"
        let db = PostgresDatabase(url: try #require(components.string), schema: "tm_test_00000000")
        await #expect(throws: DatabaseError.self) { try await db.connect() }
        await db.shutdown()
    }

    // MARK: - Devices & apps

    @Test func devicesKeepRowCountAcrossUpserts() async throws {
        try await withTestDatabase { db in
            var device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            try await db.upsertRequests([Fixture.request(device: device.id, id: 1), Fixture.request(device: device.id, id: 2)])

            device.model = "MacBook Pro · M5"
            device.hue = 120.5
            try await db.upsertDevice(device)
            let stored = try #require(try await db.devices().first)
            #expect(stored.rowCount == 2)
            #expect(stored.model == "MacBook Pro · M5")
            #expect(abs(stored.hue - 120.5) < 0.001)
            #expect(stored.lastWriteAt != nil)

            try await db.renameDevice(device.id, name: "Mac mini (Office)")
            let renamed = try #require(try await db.devices().first)
            #expect(renamed.name == "Mac mini (Office)")
            #expect(renamed.shortName == "mini")
        }
    }

    @Test func appsCRUDAndInstalls() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)

            var app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            await #expect(throws: DatabaseError.self) { try await db.insertApp(Fixture.app("Dup", path: app.path)) }

            app.alertRule = .site
            app.includeChildren = false
            app.archivedAt = Fixture.now
            app.name = "Cursor ✨"
            try await db.updateApp(app)
            let stored = try #require(try await db.apps().first)
            #expect(stored.name == "Cursor ✨")
            #expect(stored.alertRule == .site)
            #expect(!stored.includeChildren)
            #expect(stored.isArchived)
            #expect(abs(stored.tileHue - app.tileHue) < 0.01)
            #expect(abs(stored.createdAt.timeIntervalSince(app.createdAt)) < 0.001)

            try await db.setInstalled(appID: app.id, deviceID: mac.id, installed: true)
            try await db.setInstalled(appID: app.id, deviceID: mini.id, installed: false)
            try await db.setInstalled(appID: app.id, deviceID: mini.id, installed: true)
            #expect(try await db.installs() == [app.id: [mac.id: true, mini.id: true]])

            var request = Fixture.request(device: mac.id, id: 1)
            request.appID = app.id
            try await db.upsertRequests([request])
            _ = try await db.insertAppHosts([Fixture.host(app: app.id, "api2.cursor.sh")])
            _ = try await db.insertAlerts([Fixture.alert(device: mac.id, app: app.id, value: "api2.cursor.sh")])

            try await db.deleteApp(app.id)
            #expect(try await db.apps().isEmpty)
            #expect(try await db.installs().isEmpty)
            #expect(try await db.knownHosts().isEmpty)
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10).isEmpty)
            let kept = try await db.queryRequests(RequestQuery(range: .all))
            #expect(kept.rows.count == 1)
            #expect(kept.rows.first?.appID == nil)
        }
    }

    // MARK: - Requests

    @Test func upsertRoundTripsEveryField() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let app = Fixture.app("微信 WeChat", path: "/Applications/WeChat.app")
            try await db.insertApp(app)
            let probe = UUID()

            var full = Fixture.request(device: device.id, id: 42, host: "例子.测试")
            full.setupCompletedAt = full.startedAt.addingTimeInterval(0.25)
            full.completedAt = full.startedAt.addingTimeInterval(1.5)
            full.method = "HTTPS"
            full.port = 443
            full.url = "https://例子.测试/路径?q=🙂"
            full.remoteIP = "2001:db8::1"
            full.remoteAddress = "23.254.139.175 (Proxy)"
            full.geo = GeoInfo(countryCode: "HK", asn: 9009, organization: "M247 Europe SRL")
            full.policyPath = ["AI", "AT&T-RackNerd-Hysteria2"]
            full.rule = "DOMAIN-SUFFIX,测试"
            full.state = .completed
            full.inBytes = 15_770
            full.outBytes = 1_140
            full.pid = 4242
            full.processPath = "/Applications/WeChat.app/Contents/MacOS/WeChat"
            full.bundlePath = "/Applications/WeChat.app"
            full.chain = [
                ProcessLink(name: "WeChat", pid: 4000, path: "/Applications/WeChat.app/Contents/MacOS/WeChat", startTime: Fixture.now.addingTimeInterval(-60)),
                ProcessLink(name: "helper \"quoted\"", pid: 4242, path: nil, startTime: nil),
            ]
            full.appID = app.id
            full.localAddress = "192.168.1.20:51234"
            full.interface = "en0"
            full.notes = ["12:07:22.102428 [TLS] TLS Client Hello SNI: 例子.测试", "{\"json\": [1, 2]}", ""]
            full.isNew = true
            full.probeSessionID = probe
            full.timing = [RequestTimingRecord(name: "DNS Lookup", duration: 0.318429), RequestTimingRecord(name: "Rule Evaluating", duration: 0.000407)]
            full.entryMode = 40
            full.originalPolicy = "AT&T-RackNerd-SNELL"
            full.modified = false
            full.endReason = "TCP error: Connection reset"
            full.remoteIPSource = .ruleDNS
            full.remoteIPResolvedAt = full.startedAt.addingTimeInterval(0.319)

            let empty = Fixture.request(device: device.id, id: 43, host: "149.154.175.60")
            let ids = try await db.upsertRequests([full, empty])
            #expect(ids.count == 2)
            #expect(Set(ids.values).count == 2)

            let page = try await db.queryRequests(RequestQuery(range: .all))
            let stored = try #require(page.rows.first { $0.key == full.key })
            #expect(stored.rowID == ids[full.key])
            #expect(stored.host == full.host)
            #expect(stored.url == full.url)
            #expect(stored.port == 443)
            #expect(stored.remoteIP == "2001:db8::1")
            #expect(stored.remoteAddress == full.remoteAddress)
            #expect(stored.geo == full.geo)
            #expect(stored.policyPath == full.policyPath)
            #expect(stored.finalPolicy == "AT&T-RackNerd-Hysteria2")
            #expect(stored.rule == full.rule)
            #expect(stored.state == .completed)
            #expect(stored.inBytes == 15_770 && stored.outBytes == 1_140)
            #expect(stored.pid == 4242)
            #expect(stored.processPath == full.processPath)
            #expect(stored.bundlePath == full.bundlePath)
            #expect(stored.chain.count == 2)
            #expect(stored.chain[1].name == "helper \"quoted\"")
            #expect(stored.chain[1].startTime == nil)
            let storedStart = try #require(stored.chain[0].startTime)
            let fullStart = try #require(full.chain[0].startTime)
            #expect(abs(storedStart.timeIntervalSince(fullStart)) < 0.000_01)
            #expect(stored.appID == app.id)
            #expect(stored.localAddress == full.localAddress)
            #expect(stored.interface == "en0")
            #expect(stored.notes == full.notes)
            #expect(stored.isNew)
            #expect(stored.probeSessionID == probe)
            #expect(Fixture.close(stored.startedAt, full.startedAt))
            let completed = (try #require(stored.completedAt), try #require(full.completedAt))
            let setup = (try #require(stored.setupCompletedAt), try #require(full.setupCompletedAt))
            #expect(Fixture.close(completed.0, completed.1))
            #expect(Fixture.close(setup.0, setup.1))
            #expect(stored.writtenAt != nil)
            #expect(stored.timing == full.timing)
            #expect(stored.entryMode == 40 && stored.entry == .virtualInterface(udp: false))
            #expect(stored.originalPolicy == "AT&T-RackNerd-SNELL" && stored.modified == false)
            #expect(stored.endReason == "TCP error: Connection reset" && stored.endedWithError)
            #expect(stored.remoteIPSource == .ruleDNS)
            #expect(stored.remoteIPResolvedAt.map { Fixture.close($0, full.startedAt.addingTimeInterval(0.319)) } == true)

            let bare = try #require(page.rows.first { $0.key == empty.key })
            #expect(bare.isIPLiteral)
            #expect(bare.remoteIP == nil && bare.geo == nil && bare.url == nil && bare.port == nil && bare.pid == nil)
            #expect(bare.policyPath.isEmpty && bare.notes.isEmpty && bare.chain.isEmpty)
            #expect(bare.appID == nil && bare.probeSessionID == nil && bare.setupCompletedAt == nil && bare.completedAt == nil)
            #expect(bare.timing == nil && bare.entryMode == nil && bare.originalPolicy == nil && bare.modified == nil && bare.endReason == nil)
            #expect(bare.remoteIPSource == nil && bare.remoteIPResolvedAt == nil)
        }
    }

    @Test func upsertMergesUpdatesWithoutRegressing() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)

            var first = Fixture.request(device: device.id, id: 7)
            first.isNew = true
            first.appID = app.id
            first.remoteIP = "104.18.19.125"
            first.geo = GeoInfo(countryCode: "US", asn: 13335, organization: "Cloudflare, Inc.")
            first.inBytes = 500
            let ids = try await db.upsertRequests([first])
            let before = try #require(try await db.queryRequests(RequestQuery(range: .all)).rows.first)

            try await Task.sleep(for: .milliseconds(20))
            var update = Fixture.request(device: device.id, id: 7)
            update.state = .completed
            update.completedAt = first.startedAt.addingTimeInterval(3)
            update.inBytes = 9_000
            update.outBytes = 300
            update.policyPath = ["DIRECT"]
            update.notes = ["a", "b"]
            #expect(try await db.upsertRequests([update]) == ids)

            // A stale snapshot replayed from the spool must not undo the update.
            var stale = Fixture.request(device: device.id, id: 7)
            stale.state = .active
            stale.inBytes = 100
            try await db.upsertRequests([stale])

            let after = try #require(try await db.queryRequests(RequestQuery(range: .all)).rows.first)
            #expect(after.rowID == before.rowID)
            #expect(after.isNew)
            #expect(after.appID == app.id)
            #expect(after.remoteIP == "104.18.19.125")
            #expect(after.geo == first.geo)
            #expect(after.state == .completed)
            #expect(after.completedAt != nil)
            #expect(after.inBytes == 9_000 && after.outBytes == 300)
            #expect(after.policyPath == ["DIRECT"])
            #expect(after.notes == ["a", "b"])
            let writtenAfter = try #require(after.writtenAt)
            let writtenBefore = try #require(before.writtenAt)
            #expect(writtenAfter > writtenBefore)

            let row = try await db.rows("SELECT written_at, updated_at FROM requests").first.map { row in
                let read = PostgresRowReader(row)
                return (try read("written_at", as: Date.self), try read("updated_at", as: Date.self))
            }
            let (writtenAt, updatedAt) = try #require(row)
            #expect(writtenAt < updatedAt)
            #expect(try await db.devices().first?.rowCount == 1)

            // Duplicate keys inside one batch are merged instead of failing.
            var a = Fixture.request(device: device.id, id: 8)
            a.isNew = true
            var b = Fixture.request(device: device.id, id: 8)
            b.state = .failed
            let merged = try await db.upsertRequests([a, b])
            #expect(merged.count == 1)
            let failed = try await db.queryRequests(RequestQuery(range: .all, status: .failed))
            #expect(failed.rows.map(\.key.surgeID) == [8])
            #expect(failed.rows.first?.isNew == true)
            #expect(try await db.devices().first?.rowCount == 2)
        }
    }

    @Test func bulkUpsertOf2000Rows() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let rows = (1...2_000).map { index in
                var row = Fixture.request(device: device.id, id: Int64(index), host: "host\(index % 97).example.com")
                row.startedAt = Fixture.now.addingTimeInterval(-Double(index))
                row.policyPath = ["Proxy", "Node \(index % 5)"]
                row.notes = ["note \(index)"]
                row.remoteIP = "10.0.\(index / 256).\(index % 256)"
                row.chain = [ProcessLink(name: "proc", pid: Int32(index), path: "/usr/bin/proc", startTime: Fixture.now)]
                return row
            }
            let clock = ContinuousClock()
            let insertTime = try await clock.measure {
                let ids = try await db.upsertRequests(rows)
                #expect(ids.count == 2_000)
            }
            let updateTime = try await clock.measure {
                try await db.upsertRequests(rows.map { var r = $0; r.state = .completed; r.inBytes = 1; return r })
            }
            print("DatabaseLiveTests: upsert of 2,000 new rows took \(insertTime), re-upsert of the same rows took \(updateTime)")
            #expect(try await db.devices().first?.rowCount == 2_000)
            #expect(try await db.countRequests(since: .distantPast, scope: .all) == 2_000)
            #expect(try await db.estimatedRequestCount() == 2_000)
            #expect(insertTime < .seconds(20))
        }
    }

    @Test func queriesFilterCountAndPage() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let app = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(app)

            var rows: [RequestRecord] = []
            for index in 0..<30 {
                var row = Fixture.request(device: index.isMultiple(of: 3) ? mini.id : mac.id, id: Int64(index), host: "svc\(index).linear.app")
                row.startedAt = Fixture.now.addingTimeInterval(-Double(index) * 1_800)
                row.policyPath = index.isMultiple(of: 2) ? ["DIRECT"] : ["Proxy", "HK"]
                row.state = [.completed, .active, .failed, .rejected][index % 4]
                row.chain = [ProcessLink(name: index < 5 ? "node" : "Raycast", pid: 1, path: nil, startTime: nil)]
                row.remoteIP = "172.16.0.\(index)"
                if index >= 25 { row.appID = app.id }
                rows.append(row)
            }
            var old = Fixture.request(device: mac.id, id: 999, host: "old.example.com")
            old.startedAt = Fixture.now.addingTimeInterval(-40 * 24 * 3600)
            rows.append(old)
            try await db.upsertRequests(rows)

            let day = try await db.queryRequests(RequestQuery(range: .last24Hours, limit: 10))
            #expect(day.rows.count == 10)
            #expect(day.totalCount == 30)
            #expect(day.rows.map(\.startedAt) == day.rows.map(\.startedAt).sorted(by: >))
            #expect(day.elapsed > .zero)

            let second = try await db.queryRequests(RequestQuery(range: .last24Hours, limit: 10, offset: 10))
            #expect(Set(second.rows.map(\.key)).isDisjoint(with: day.rows.map(\.key)))

            #expect(try await db.queryRequests(RequestQuery(scope: .device(mini.id), range: .last24Hours)).totalCount == 10)
            #expect(try await db.queryRequests(RequestQuery(range: .last24Hours, appID: app.id)).totalCount == 5)
            #expect(try await db.queryRequests(RequestQuery(range: .last24Hours, policy: "HK")).totalCount == 15)
            #expect(try await db.queryRequests(RequestQuery(range: .last24Hours, status: .failed)).totalCount == 14)
            #expect(try await db.queryRequests(RequestQuery(range: .last24Hours, status: .active)).totalCount == 8)
            #expect(try await db.queryRequests(RequestQuery(range: .lastHour)).totalCount == 2)
            #expect(try await db.queryRequests(RequestQuery(range: .all)).totalCount == 31)
            #expect(try await db.queryRequests(RequestQuery(scope: .device(mac.id), range: .all)).totalCount == 21)

            // Search: host, process name, remote IP and app name; LIKE wildcards are literal.
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "SVC12.")).rows.map(\.key.surgeID) == [12])
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "node")).totalCount == 5)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "172.16.0.29")).rows.map(\.key.surgeID) == [29])
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "raycast")).totalCount >= 25)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "%")).totalCount == 0)

            #expect(try await db.distinctPolicies(since: nil) == ["DIRECT", "HK"])
            #expect(try await db.countRequests(since: Fixture.now.addingTimeInterval(-3_000), scope: .all) == 2)
            #expect(try await db.countRequests(since: .distantPast, scope: .device(mini.id)) == 10)

            let histogram = try await db.histogram(RequestQuery(range: .last24Hours), buckets: 24)
            #expect(histogram.counts.count == 24)
            #expect(histogram.counts.reduce(0, +) == 30)
            #expect(histogram.counts.last == 2)
            let all = try await db.histogram(RequestQuery(range: .all), buckets: 10)
            #expect(all.counts.reduce(0, +) == 31)
            #expect(all.counts.first == 1)
            #expect(Fixture.close(all.start, old.startedAt))
            let none = try await db.histogram(RequestQuery(range: .all, search: "nothing-matches"), buckets: 5)
            #expect(none.counts == [0, 0, 0, 0, 0])
        }
    }

    /// An alert's request read by its row, and History opened a little above it: the starts of the newer requests that
    /// match, nearest first, ordered as History orders them (a request that started at the same moment by its row), and a
    /// page that ends at the last of them still lists the request.
    @Test func oneStoredRequestAndTheRequestsAboveIt() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let app = Fixture.app("Claude", path: "/Applications/Claude.app")
            try await db.insertApp(app)
            // Starts with microseconds, which only an exact comparison keeps.
            let start = Fixture.now.addingTimeInterval(-600.000_123)
            var rows: [RequestRecord] = []
            for index in 0..<12 {
                var row = Fixture.request(device: mac.id, id: Int64(index), host: index.isMultiple(of: 4) ? "api.github.com" : "a.claude.ai")
                row.startedAt = start.addingTimeInterval(Double(index) * 10)
                row.appID = index == 7 ? nil : app.id
                rows.append(row)
            }
            let ids = try await db.upsertRequests(rows)
            var twin = Fixture.request(device: mac.id, id: 100, host: "a.claude.ai")
            twin.startedAt = rows[1].startedAt
            twin.appID = app.id
            let twinID = try #require(try await db.upsertRequests([twin])[twin.key])

            let rowID = try #require(ids[rows[1].key])
            #expect(twinID > rowID)
            let stored = try #require(try await db.request(id: rowID))
            #expect(stored.key == rows[1].key && stored.rowID == rowID && stored.host == "a.claude.ai" && stored.appID == app.id)
            #expect(try await db.request(id: twinID + 1_000) == nil)

            // Claude's requests to a.claude.ai above row 1: its twin (a later row), then 2, 3, 5, 6, 9, 10, 11.
            let query = RequestQuery(range: .all, appID: app.id, host: "a.claude.ai")
            let newer = try await db.newerRequestStarts(than: stored, matching: query, limit: 4)
            #expect(newer.count == 4)
            #expect(newer == newer.sorted())
            #expect(Fixture.close(newer[0], rows[1].startedAt) && Fixture.close(newer[3], rows[5].startedAt))
            #expect(try await db.newerRequestStarts(than: stored, matching: query, limit: 50).count == 8)
            let twinRow = try #require(try await db.request(id: twinID))
            #expect(try await db.newerRequestStarts(than: twinRow, matching: query, limit: 50).count == 7)
            let newestID = try #require(ids[rows[11].key])
            let newest = try #require(try await db.request(id: newestID))
            #expect(try await db.newerRequestStarts(than: newest, matching: query, limit: 50).isEmpty)

            // History up to the fourth start lists the request below the three above it, and the twin.
            var anchored = query
            anchored.until = newer[3]
            let page = try await db.queryRequests(anchored)
            #expect(page.rows.map(\.key.surgeID) == [5, 3, 2, 100, 1])
            #expect(page.totalCount == 5)
            let histogram = try await db.histogram(anchored, buckets: 4)
            #expect(histogram.counts.reduce(0, +) == 5)
            #expect(Fixture.close(histogram.end, newer[3]))
        }
    }

    @Test func requestsWrittenByOtherMacs() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            try await db.upsertRequests([Fixture.request(device: mac.id, id: 1), Fixture.request(device: mini.id, id: 1)])
            let initial = try await db.requestsWritten(after: .start, excluding: nil, limit: 10)
            #expect(initial.count == 2)
            // One transaction writes one `updated_at`: its rows follow each other by ID.
            let positions = initial.compactMap(RequestWriteCursor.init)
            #expect(positions.count == 2 && positions.first?.updatedAt == positions.last?.updatedAt)
            #expect(positions == positions.sorted() && Set(positions).count == 2)
            let cursor = try #require(positions.last)

            // The server's clock is past every row written so far; this Mac's clock plays no part.
            let now = try await db.requestWritePosition()
            #expect(now.updatedAt >= cursor.updatedAt)
            #expect(try await db.requestsWritten(after: now, excluding: nil, limit: 10).isEmpty)
            #expect(try await db.requestsWritten(after: cursor, excluding: mac.id, limit: 10).isEmpty)

            try await Task.sleep(for: .milliseconds(20))
            var update = Fixture.request(device: mini.id, id: 1)
            update.state = .completed
            try await db.upsertRequests([update, Fixture.request(device: mini.id, id: 2), Fixture.request(device: mac.id, id: 2)])

            // Written again, mini's first row moves behind the cursor's position, oldest row ID first.
            let fresh = try await db.requestsWritten(after: cursor, excluding: mac.id, limit: 10)
            #expect(fresh.map(\.key.surgeID) == [1, 2])
            #expect(fresh.allSatisfy { $0.deviceID == mini.id })
            #expect(fresh.first?.state == .completed)
            #expect(try await db.requestsWritten(after: cursor, excluding: mac.id, limit: 1).map(\.key.surgeID) == [1])

            // Page by page, each page strictly after the last row of the one before.
            let all = try await db.requestsWritten(after: cursor, excluding: nil, limit: 10)
            #expect(all.count == 3)
            var paged: [RequestKey] = []
            var position = cursor
            while true {
                let page = try await db.requestsWritten(after: position, excluding: nil, limit: 1)
                guard let last = page.last.flatMap(RequestWriteCursor.init) else { break }
                paged += page.map(\.key)
                position = last
            }
            #expect(paged == all.map(\.key))
        }
    }

    // MARK: - Processes

    @Test func processChainsAndTree() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)

            let t = Fixture.now.addingTimeInterval(-600)
            let cursor = ProcessLink(name: "Cursor", pid: 812, path: "/Applications/Cursor.app/Contents/MacOS/Cursor", startTime: t)
            let plugin = ProcessLink(name: "Cursor Helper (Plugin)", pid: 851, path: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)", startTime: t.addingTimeInterval(1))
            let renderer = ProcessLink(name: "Cursor Helper (Renderer)", pid: 845, path: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Renderer).app/Contents/MacOS/Cursor Helper (Renderer)", startTime: t.addingTimeInterval(2))
            let node = ProcessLink(name: "node", pid: 1201, path: "/usr/local/bin/node", startTime: t.addingTimeInterval(3))
            let git = ProcessLink(name: "git", pid: 1288, path: "/usr/bin/git", startTime: t.addingTimeInterval(4))
            let gitAgain = ProcessLink(name: "git", pid: 1390, path: "/usr/bin/git", startTime: t.addingTimeInterval(50))
            let remote = ProcessLink(name: "git-remote-https", pid: 1290, path: "/Library/Developer/CommandLineTools/usr/libexec/git-core/git-remote-https", startTime: t.addingTimeInterval(5))
            let noStart = ProcessLink(name: "ghost", pid: 7, path: nil, startTime: nil)

            let nodeID = try #require(try await db.upsertProcessChain(deviceID: device.id, chain: [cursor, plugin, noStart, node], appID: app.id))
            #expect(try await db.upsertProcessChain(deviceID: device.id, chain: [cursor, plugin, noStart, node], appID: nil) == nodeID)
            let remoteID = try #require(try await db.upsertProcessChain(deviceID: device.id, chain: [cursor, plugin, git, remote], appID: app.id))
            _ = try await db.upsertProcessChain(deviceID: device.id, chain: [cursor, plugin, gitAgain], appID: app.id)
            _ = try await db.upsertProcessChain(deviceID: device.id, chain: [cursor, renderer], appID: app.id)
            #expect(try await db.upsertProcessChain(deviceID: device.id, chain: [noStart], appID: app.id) == nil)

            let parents = try await db.rows("SELECT p.name, q.name AS parent FROM processes p LEFT JOIN processes q ON q.id = p.parent_id")
                .reduce(into: [String: String]()) { result, row in
                    let read = PostgresRowReader(row)
                    result[try read("name", as: String.self) + ":" + "\(result.count)"] = try read("parent", as: String?.self) ?? "-"
                }
            #expect(parents.values.filter { $0 == "Cursor Helper (Plugin)" }.count == 3)
            #expect(parents.values.filter { $0 == "-" }.count == 1)

            // Requests resolve process_id through the chain's leaf.
            var fromNode = Fixture.request(device: device.id, id: 1, host: "registry.npmjs.org")
            fromNode.appID = app.id
            fromNode.chain = [cursor, plugin, node]
            var fromNode2 = Fixture.request(device: device.id, id: 2, host: "registry.npmjs.org")
            fromNode2.appID = app.id
            fromNode2.chain = [cursor, plugin, node]
            var fromRemote = Fixture.request(device: device.id, id: 3, host: "github.com")
            fromRemote.appID = app.id
            fromRemote.chain = [cursor, plugin, git, remote]
            var direct = Fixture.request(device: device.id, id: 4, host: "140.82.112.3")
            direct.appID = app.id
            direct.chain = [cursor, plugin, git, remote]
            // The same process also made a request that is not the app's (attributed elsewhere, or to no app):
            // the tree counts the same rows as the app's header and Requests tab.
            var unattributed = Fixture.request(device: device.id, id: 5, host: "telemetry.example.com")
            unattributed.chain = [cursor, plugin, node]
            try await db.upsertRequests([fromNode, fromNode2, fromRemote, direct, unattributed])
            let linked = try await db.rows("SELECT surge_id, process_id FROM requests ORDER BY surge_id").map { row in
                try PostgresRowReader(row)("process_id", as: Int64?.self)
            }
            #expect(linked == [nodeID, nodeID, remoteID, remoteID, nodeID])

            let tree = try await db.processTree(appID: app.id, scope: .all)
            #expect(tree.map(\.name) == ["Cursor", "Cursor Helper (Plugin)", "node", "git", "git-remote-https", "Cursor Helper (Renderer)"])
            #expect(tree.map(\.depth) == [0, 1, 2, 2, 3, 1])
            let gitNode = try #require(tree.first { $0.name == "git" })
            #expect(gitNode.pid == 1390)
            #expect(gitNode.isRunning)
            let nodeNode = try #require(tree.first { $0.name == "node" })
            #expect(nodeNode.requestCount == 2 && nodeNode.domainCount == 1)
            let remoteNode = try #require(tree.first { $0.name == "git-remote-https" })
            #expect(remoteNode.requestCount == 2 && remoteNode.domainCount == 1)
            #expect(Set(tree.map(\.id)).count == tree.count)
            #expect(tree.allSatisfy { $0.deviceID == device.id })

            #expect(try await db.processTree(appID: app.id, scope: .device(UUID())).isEmpty)
            let stats = try await db.appStats(app.id, scope: .device(device.id))
            #expect(stats.processes == 6)
            #expect(stats.requests == 4)
        }
    }

    // MARK: - Inventory

    @Test func appHostsFirstContactAndTouch() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let app = Fixture.app("Docker", path: "/Applications/Docker.app")
            try await db.insertApp(app)

            var ip = Fixture.host(app: app.id, "104.16.98.215", kind: .ip)
            ip.isDirect = false
            ip.hosts = ["registry-1.docker.io"]
            ip.geo = GeoInfo(countryCode: "US", asn: 13335, organization: "Cloudflare, Inc.")
            ip.firstDeviceID = UUID()  // not a registered Mac: stored as NULL instead of failing
            var domain = Fixture.host(app: app.id, "registry-1.docker.io")
            domain.firstDeviceID = mini.id
            let created = try await db.insertAppHosts([domain, ip, domain])
            #expect(created.map(\.value) == ["registry-1.docker.io", "104.16.98.215"])
            #expect(try await db.insertAppHosts([domain]).isEmpty)
            let stored = try await db.appHosts(app.id, scope: .all)
            #expect(stored.first { $0.value == "registry-1.docker.io" }?.firstDeviceID == mini.id)
            #expect(stored.first { $0.kind == .ip }?.firstDeviceID == nil)

            // Two Macs racing on the same first contact: exactly one wins.
            let racer = Fixture.host(app: app.id, "auth.docker.io")
            async let first = db.insertAppHosts([racer])
            async let second = db.insertAppHosts([racer])
            let winners = try await first.count + second.count
            #expect(winners == 1)

            #expect(try await db.knownHosts() == [app.id: ["registry-1.docker.io", "104.16.98.215", "auth.docker.io"]])

            var touch = ip
            touch.requestCount = 5
            touch.lastSeen = Fixture.now.addingTimeInterval(120)
            touch.hosts = ["hub.docker.com", "registry-1.docker.io"]
            touch.policy = "Proxy › HK"
            touch.geo = nil
            var touchAgain = touch
            touchAgain.requestCount = 2
            touchAgain.lastSeen = Fixture.now.addingTimeInterval(60)
            touchAgain.isDirect = true
            try await db.touchAppHosts([touch, touchAgain, Fixture.host(app: app.id, "unknown.example.com")])

            let hosts = try await db.appHosts(app.id, scope: .all)
            #expect(hosts.count == 3)
            let storedIP = try #require(hosts.first { $0.kind == .ip })
            #expect(storedIP.requestCount == 1 + 7)
            #expect(Fixture.close(storedIP.lastSeen, touch.lastSeen))
            #expect(storedIP.hosts == ["hub.docker.com", "registry-1.docker.io"])
            #expect(storedIP.policy == "Proxy › HK")
            #expect(storedIP.geo == ip.geo)
            #expect(storedIP.isDirect)

            // Device scope: only entries that Mac reported in host_sources.
            try await db.touchHostSources([
                Fixture.source(.domain, "registry-1.docker.io", device: mini.id, app: app.id),
                Fixture.source(.ip, "104.16.98.215", device: mac.id, app: app.id),
            ])
            #expect(try await db.appHosts(app.id, scope: .device(mini.id)).map(\.value) == ["registry-1.docker.io"])
            #expect(try await db.appHosts(app.id, scope: .device(mac.id)).map(\.value) == ["104.16.98.215"])

            let stats = try await db.appStats(app.id, scope: .all)
            #expect(stats.domains == 2 && stats.ips == 1 && stats.sites == 1 && stats.directIPs == 1)
            #expect(stats.newIn24h == 3 && stats.newDomainsIn24h == 2)
            let miniStats = try await db.appStats(app.id, scope: .device(mini.id))
            #expect(miniStats.domains == 1 && miniStats.ips == 0)
        }
    }

    @Test func globalInventoryGroupsSources() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            let probe = ProbeSession(id: UUID(), deviceID: mac.id, url: "https://github.com", host: "github.com", mode: .desktop,
                                     startedAt: Fixture.now, endedAt: nil, steps: [], hosts: [])
            try await db.saveProbeSession(probe)

            var github = Fixture.source(.domain, "github.com", device: mac.id, app: app.id, path: "/Applications/Cursor.app/Contents/MacOS/Cursor", title: "Cursor")
            github.geo = GeoInfo(countryCode: "US", asn: 36459, organization: "GitHub, Inc.")
            var githubLater = github
            githubLater.seenAt = Fixture.now.addingTimeInterval(30)
            githubLater.requestDelta = 4
            githubLater.geo = nil
            try await db.touchHostSources([
                github, githubLater,
                Fixture.source(.domain, "github.com", device: mini.id, app: nil, path: "/usr/bin/git", title: "git"),
                Fixture.source(.domain, "github.com", device: mac.id, app: nil, path: "probe:\(probe.id.uuidString)", title: "Probe · github.com"),
                Fixture.source(.ip, "140.82.112.3", device: mac.id, app: nil, path: "/usr/bin/git", title: "git"),
            ])
            try await db.touchHostSources([githubLater])

            let all = try await db.inventory(kind: nil, search: "", scope: .all)
            #expect(all.count == 2)
            let entry = try #require(all.first { $0.value == "github.com" })
            #expect(entry.requestCount == 1 + 4 + 4 + 1 + 1)
            #expect(entry.sources.count == 3)
            #expect(entry.geo == github.geo)
            #expect(Fixture.close(entry.lastSeen, githubLater.seenAt))
            let probeSource = try #require(entry.sources.first { $0.probeSessionID != nil })
            #expect(probeSource.probeSessionID == probe.id)
            #expect(probeSource.path == "Site probe · github.com")
            #expect(entry.sources.contains { $0.appID == app.id && $0.title == "Cursor" })

            #expect(try await db.inventory(kind: .ip, search: "", scope: .all).map(\.value) == ["140.82.112.3"])
            #expect(try await db.inventory(kind: nil, search: "GIT", scope: .all).count == 2)
            #expect(try await db.inventory(kind: nil, search: "140.82", scope: .all).map(\.value) == ["140.82.112.3"])
            let miniOnly = try await db.inventory(kind: nil, search: "", scope: .device(mini.id))
            #expect(miniOnly.map(\.value) == ["github.com"])
            #expect(miniOnly.first?.sources.map(\.title) == ["git"])
        }
    }

    /// An app's domain or IP lists each process that reached it once, every Mac's rows of its path merged, and only that
    /// app's; one Mac lists the processes it reported, with every Mac's counts. The rows come through the primary key,
    /// without reading the rest of the table.
    @Test func hostProcessesMergeTheMacsSourcesOfOneApp() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)

            let node = "/usr/local/bin/node", helper = "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)"
            func source(_ kind: HostKind = .domain, value: String = "api.github.com", device: DeviceID, app: AppID?, path: String,
                        title: String, at seconds: TimeInterval, requests: Int64 = 1) -> HostSourceTouch {
                HostSourceTouch(kind: kind, value: value, deviceID: device, sourcePath: path, sourceTitle: title, appID: app, bundlePath: nil,
                                seenAt: Fixture.now.addingTimeInterval(seconds), requestDelta: requests, geo: nil)
            }
            try await db.touchHostSources([
                source(device: mac.id, app: cursor.id, path: node, title: "node", at: -7_200, requests: 2),
                source(device: mac.id, app: cursor.id, path: node, title: "node", at: -60, requests: 3),
                source(device: mini.id, app: cursor.id, path: node, title: "node", at: -600, requests: 4),
                source(device: mac.id, app: cursor.id, path: helper, title: "Cursor Helper (Plugin)", at: -30),
                // Requests Surge named no process for, stored with the Mac's name.
                source(device: mini.id, app: cursor.id, path: "", title: "Mac mini", at: -10, requests: 20),
                // Another app's process, another domain, the IP.
                source(device: mac.id, app: raycast.id, path: "/usr/bin/curl", title: "curl", at: -5),
                source(value: "github.com", device: mac.id, app: cursor.id, path: "/usr/bin/git", title: "git", at: -5),
                source(.ip, value: "140.82.112.3", device: mini.id, app: cursor.id, path: node, title: "node", at: -5),
            ])

            let all = try await db.hostProcesses(kind: .domain, value: "api.github.com", appID: cursor.id, scope: .all)
            #expect(all.map(\.path) == [node, helper, ""])
            let merged = try #require(all.first)
            #expect(merged.requestCount == 9 && merged.name == "node")
            #expect(Fixture.close(merged.firstSeen, Fixture.now.addingTimeInterval(-7_200)))
            #expect(Fixture.close(merged.lastSeen, Fixture.now.addingTimeInterval(-60)))
            #expect(merged.deviceIDs == [mac.id, mini.id], "the Mac that saw it last first")
            #expect(all[1].deviceIDs == [mac.id])

            let onMini = try await db.hostProcesses(kind: .domain, value: "api.github.com", appID: cursor.id, scope: .device(mini.id))
            #expect(onMini.map { "\($0.path) \($0.requestCount)" } == ["\(node) 9", " 20"])
            #expect(onMini.first?.deviceIDs == [mac.id, mini.id])
            #expect(try await db.hostProcesses(kind: .domain, value: "api.github.com", appID: raycast.id, scope: .all).map(\.name) == ["curl"])
            #expect(try await db.hostProcesses(kind: .ip, value: "140.82.112.3", appID: cursor.id, scope: .all).map(\.path) == [node])
            #expect(try await db.hostProcesses(kind: .ip, value: "api.github.com", appID: cursor.id, scope: .all).isEmpty)

            // Among many other addresses and apps, the statement reads the address's rows through the primary keys: the
            // app's in `app_host_sources` by (app, kind, value), every app's in `host_sources` by (kind, value).
            try await db.touchHostSources((0..<2_000).map { index in
                source(value: "svc\(index).example.com", device: mac.id, app: index.isMultiple(of: 2) ? cursor.id : raycast.id, path: node,
                       title: "node", at: -1)
            })
            try await db.execute("ANALYZE host_sources")
            try await db.execute("ANALYZE app_host_sources")
            var explain = PostgresDatabase.SQL("EXPLAIN ")
            let statement = PostgresDatabase.hostProcessStatement(kind: .domain, value: "api.github.com", appID: cursor.id)
            explain.append(statement.text)
            let plan = try await db.rows(PostgresQuery(unsafeSQL: explain.text, binds: statement.binds))
                .map { try $0.makeRandomAccess()[0].decode(String.self) }.joined(separator: "\n")
            #expect(plan.contains("app_host_sources_pkey") && plan.contains(" host_sources_pkey") && !plan.contains("Seq Scan"), "\(plan)")
            #expect(plan.contains("app_id =") && plan.contains("kind =") && plan.contains("value ="), "\(plan)")
        }
    }

    /// An executable two apps both ran to one address is listed under each, with that app's requests: `host_sources` has
    /// one row per Mac and process (under the app that used it last, counting every app's requests and those of none),
    /// `app_host_sources` one per app.
    @Test func appsSharingAProcessEachListItWithTheirOwnRequests() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)
            func curl(_ app: AppID?, at seconds: TimeInterval, requests: Int64) -> HostSourceTouch {
                Fixture.source(.domain, "api.github.com", device: mac.id, app: app, at: seconds, requests: requests)
            }
            // One flush with both apps' requests, then one with Cursor's again and requests of no app.
            try await db.touchHostSources([curl(cursor.id, at: -600, requests: 3), curl(raycast.id, at: -60, requests: 2)])
            try await db.touchHostSources([curl(cursor.id, at: -10, requests: 1), curl(nil, at: -5, requests: 7)])

            #expect(try await listed(db, "api.github.com", cursor.id) == ["curl 4 600-10"])
            #expect(try await listed(db, "api.github.com", raycast.id) == ["curl 2 60-60"])
            let shared = try #require(try await db.rows("SELECT app_id, request_count FROM host_sources").first)
            #expect(try PostgresRowReader(shared)("app_id", as: UUID?.self) == cursor.id)
            #expect(try PostgresRowReader(shared)("request_count", as: Int64.self) == 13)
            #expect(try await appHostSources(db) == ["\(cursor.id) api.github.com curl 4", "\(raycast.id) api.github.com curl 2"].sorted())

            // A deleted app's rows go with it; the shared row keeps its requests.
            try await db.deleteApp(raycast.id)
            #expect(try await appHostSources(db) == ["\(cursor.id) api.github.com curl 4"])
            #expect(try await listed(db, "api.github.com", cursor.id) == ["curl 4 600-10"])
        }
    }

    /// Schema v5 copies every `host_sources` row that has an app into `app_host_sources`, in batches, once: running it
    /// again, or resuming a copy that stopped, copies nothing twice. The processes listed stay what they were.
    @Test func upgradeFromV4CopiesTheSourcesOfEachApp() async throws {
        try await withTestDatabase(upTo: 4) { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)
            // What v4 builds recorded: the shared rows only, more of them than one batch copies.
            let node = "/usr/local/bin/node"
            for touch in [
                Fixture.source(.domain, "api.github.com", device: mac.id, app: cursor.id, path: node, title: "node", at: -600, requests: 5),
                Fixture.source(.domain, "api.github.com", device: mini.id, app: cursor.id, path: node, title: "node", at: -60, requests: 2),
                Fixture.source(.domain, "api.github.com", device: mac.id, app: raycast.id),
                Fixture.source(.domain, "example.org", device: mac.id, app: nil),
            ] {
                try await Self.olderBuildTouchHostSource(db, touch)
            }
            try await db.execute("""
                INSERT INTO host_sources (kind, value, device_id, source_path, source_title, app_id, first_seen, last_seen, request_count)
                SELECT 'domain', 'svc' || i || '.example.com', \(mac.id), '/usr/bin/curl', 'curl',
                       CASE WHEN i % 3 = 0 THEN NULL ELSE \(cursor.id)::uuid END, \(Fixture.now), \(Fixture.now), i
                FROM generate_series(1, 24000) AS i
                """)
            #expect(try await db.migrate() == Schema.latestVersion)
            func count(_ sql: String) async throws -> Int {
                try await db.rows(PostgresQuery(unsafeSQL: sql)).first.map { try PostgresRowReader($0)("n", as: Int.self) } ?? -1
            }
            // Every row with an app, as it was, marked as a copy.
            let copies = """
                SELECT count(*) AS n FROM host_sources s JOIN app_host_sources a
                    ON a.app_id = s.app_id AND a.kind = s.kind AND a.value = s.value AND a.device_id = s.device_id AND a.source_path = s.source_path
                   AND a.source_title = s.source_title AND a.first_seen = s.first_seen AND a.last_seen = s.last_seen
                   AND a.request_count = s.request_count AND a.backfilled
                """
            let all = "SELECT count(*) AS n FROM app_host_sources"
            #expect(try await count("SELECT count(*) AS n FROM host_sources WHERE app_id IS NOT NULL") == 16_003)
            #expect(try await count(copies) == 16_003)
            #expect(try await count(all) == 16_003)
            #expect(try await listed(db, "api.github.com", cursor.id) == ["node 7 600-60"])
            #expect(try await origins(db, "api.github.com", cursor.id) == ["node 2 copied", "node 2 shared", "node 5 copied", "node 5 shared"])

            // Run again, its record lost: nothing changes.
            try await db.execute("DELETE FROM schema_migrations WHERE version = 5")
            #expect(try await db.migrate() == Schema.latestVersion)
            #expect(try await count(copies) == 16_003)
            #expect(try await count(all) == 16_003)

            // A copy that stopped part of the way resumes after the last row it copied.
            try await db.execute("DELETE FROM schema_migrations WHERE version = 5")
            try await db.execute("DELETE FROM app_host_sources WHERE value > 'svc5'")
            #expect(try await count(all) < 16_003)
            #expect(try await db.migrate() == Schema.latestVersion)
            #expect(try await count(copies) == 16_003)
            #expect(try await count(all) == 16_003)
            #expect(try await db.migrate() == Schema.latestVersion)
        }
    }

    /// What a Mac still running a build before schema v5 records reaches `host_sources` only. An app lists it from there
    /// whenever that row names the app and no row of the app's own counts that Mac's process (its copy from the upgrade
    /// only while another app has taken the row over), and this build's first write of the app's row continues from
    /// those figures: no request is counted twice, none is dropped.
    @Test func whatOlderBuildsRecordIsListedUntilThisBuildCountsIt() async throws {
        try await withTestDatabase(upTo: 4) { db in
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mini)
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)
            func node(_ value: String, _ app: AppID?, at seconds: TimeInterval, requests: Int64) -> HostSourceTouch {
                Fixture.source(.domain, value, device: mini.id, app: app, path: "/usr/local/bin/node", title: "node", at: seconds, requests: requests)
            }
            // Before the upgrade the mini's older build recorded node for Cursor at two addresses.
            try await Self.olderBuildTouchHostSource(db, node("api.github.com", cursor.id, at: -7_200, requests: 5))
            try await Self.olderBuildTouchHostSource(db, node("registry.npmjs.org", cursor.id, at: -7_200, requests: 4))
            #expect(try await db.migrate() == Schema.latestVersion)

            // The mini runs its older build on: node reaches one address for Cursor again, the other for Raycast, and a
            // new one for Cursor.
            try await Self.olderBuildTouchHostSource(db, node("api.github.com", cursor.id, at: -600, requests: 3))
            try await Self.olderBuildTouchHostSource(db, node("registry.npmjs.org", raycast.id, at: -500, requests: 1))
            try await Self.olderBuildTouchHostSource(db, node("api.openai.com", cursor.id, at: -400, requests: 2))
            #expect(try await listed(db, "api.github.com", cursor.id) == ["node 8 7200-600"], "the shared row, not the copy it outgrew")
            #expect(try await listed(db, "registry.npmjs.org", cursor.id) == ["node 4 7200-7200"], "the copy, once Raycast took the row over")
            #expect(try await listed(db, "registry.npmjs.org", raycast.id) == ["node 5 7200-500"], "with Cursor's requests, as it counted them")
            #expect(try await listed(db, "api.openai.com", cursor.id) == ["node 2 400-400"])

            // The mini upgrades: this build's first writes continue from what was listed.
            try await db.touchHostSources([
                node("api.github.com", cursor.id, at: -60, requests: 1),
                node("registry.npmjs.org", cursor.id, at: -50, requests: 1),
                node("api.openai.com", cursor.id, at: -40, requests: 1),
                node("registry.npmjs.org", raycast.id, at: -30, requests: 1),
            ])
            #expect(try await listed(db, "api.github.com", cursor.id) == ["node 9 7200-60"])
            #expect(try await listed(db, "registry.npmjs.org", cursor.id) == ["node 5 7200-50"])
            #expect(try await listed(db, "registry.npmjs.org", raycast.id) == ["node 6 7200-30"])
            #expect(try await listed(db, "api.openai.com", cursor.id) == ["node 3 400-40"])
            #expect(try await db.rows("SELECT 1 FROM app_host_sources WHERE backfilled").isEmpty)

            // From then on only the app's own requests count.
            try await db.touchHostSources([node("api.github.com", cursor.id, at: -5, requests: 2), node("api.github.com", nil, at: -4, requests: 10)])
            try await db.touchHostSources([node("api.github.com", raycast.id, at: -3, requests: 1)])
            #expect(try await listed(db, "api.github.com", cursor.id) == ["node 11 7200-5"])
            #expect(try await listed(db, "api.github.com", raycast.id) == ["node 1 3-3"])
            #expect(try await origins(db, "api.github.com", cursor.id) == ["node 11 recorded"])
        }
    }

    /// Merging a device merges each app's host sources like the shared ones: counts added, the earlier first seen and
    /// the later last seen with its title; a row only the merged ID has moves. A merged row stays a copy of
    /// `host_sources` only when both were.
    @Test func mergingADeviceMergesEachAppsHostSources() async throws {
        try await withTestDatabase(upTo: 4) { db in
            let old = Fixture.device("Noah’s Mac mini")
            let new = Fixture.device("Mac mini")
            for device in [old, new] { try await db.upsertDevice(device) }
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)
            let git = "/usr/bin/git", node = "/usr/local/bin/node"
            // Copies the upgrade made of what both IDs recorded before it.
            try await Self.olderBuildTouchHostSource(db, Fixture.source(.domain, "github.com", device: old.id, app: cursor.id, path: git, title: "git",
                                                                        at: -7_200, requests: 2))
            try await Self.olderBuildTouchHostSource(db, Fixture.source(.domain, "github.com", device: new.id, app: cursor.id, path: git, title: "git",
                                                                        at: -3_600, requests: 3))
            try await Self.olderBuildTouchHostSource(db, Fixture.source(.domain, "example.org", device: old.id, app: raycast.id, at: -100))
            #expect(try await db.migrate() == Schema.latestVersion)
            // Rows counted for the apps' own requests under both IDs.
            func at(_ seconds: TimeInterval) -> Date { Fixture.now.addingTimeInterval(seconds) }
            try await db.execute("""
                INSERT INTO app_host_sources (app_id, kind, value, device_id, source_path, source_title, first_seen, last_seen, request_count)
                VALUES (\(cursor.id), 'domain', 'api.github.com', \(old.id), \(node), 'node', \(at(-600)), \(at(-600)), 4),
                       (\(cursor.id), 'domain', 'api.github.com', \(new.id), \(node), 'node (new)', \(at(-60)), \(at(-60)), 1),
                       (\(raycast.id), 'domain', 'api.github.com', \(old.id), \(node), 'node', \(at(-30)), \(at(-30)), 2),
                       (\(raycast.id), 'domain', 'example.org', \(new.id), '/usr/bin/curl', 'curl', \(at(-20)), \(at(-20)), 1)
                """)

            #expect(try await db.mergeDevice(old.id, into: new.id, batchSize: 2) == DeviceMergeResult(merged: true))
            let rows = try await db.rows("""
                SELECT a.app_id, a.value, a.device_id, a.source_title, a.first_seen, a.last_seen, a.request_count, a.backfilled
                FROM app_host_sources a ORDER BY a.value, a.app_id
                """).map { row in
                let read = PostgresRowReader(row)
                let app = try read("app_id", as: UUID.self) == cursor.id ? "Cursor" : "Raycast"
                let device = try read("device_id", as: UUID.self) == new.id ? "new" : "old"
                let first = Self.age(try read("first_seen", as: Date.self))
                let last = Self.age(try read("last_seen", as: Date.self))
                let origin = try read("backfilled", as: Bool.self) ? "copy" : "recorded"
                return "\(app) \(try read("value", as: String.self)) \(device) \(try read("source_title", as: String.self)) "
                    + "\(try read("request_count", as: Int64.self)) \(first)-\(last) \(origin)"
            }
            #expect(rows.sorted() == [
                "Cursor api.github.com new node (new) 5 600-60 recorded",
                "Cursor github.com new git 5 7200-3600 copy",
                "Raycast api.github.com new node 2 30-30 recorded",
                "Raycast example.org new curl 2 100-20 recorded",
            ])
            #expect(try await listed(db, "github.com", cursor.id) == ["git 5 7200-3600"])
            #expect(try await origins(db, "github.com", cursor.id) == ["git 5 copied", "git 5 shared"])

            // Merging again does nothing.
            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult())
            #expect(try await appHostSources(db).count == 4)
        }
    }

    /// An app lists after a merge what it listed of both IDs before: a process one ID lists from its `host_sources` row
    /// (an older build's writes after the upgrade, which no app row counts, or a copy that row outgrew) keeps those
    /// requests when the other ID's own row of the app joins it, or when the other ID's `host_sources` row names
    /// another app.
    @Test func mergingADeviceKeepsWhatEachIDListed() async throws {
        try await withTestDatabase(upTo: 4) { db in
            let old = Fixture.device("Noah’s Mac mini")
            let new = Fixture.device("Mac mini")
            for device in [old, new] { try await db.upsertDevice(device) }
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)
            func curl(_ value: String, _ device: DeviceID, _ app: AppID = cursor.id, at seconds: TimeInterval, requests: Int64) -> HostSourceTouch {
                Fixture.source(.domain, value, device: device, app: app, at: seconds, requests: requests)
            }
            // Before the upgrade: what becomes a copy.
            try await Self.olderBuildTouchHostSource(db, curl("stale.example", old.id, at: -7_200, requests: 7))
            try await Self.olderBuildTouchHostSource(db, curl("inverse.example", new.id, at: -7_200, requests: 2))
            #expect(try await db.migrate() == Schema.latestVersion)
            // After it, an older build writes under either ID: rows of no app's own, copies outgrown.
            for touch in [
                curl("lost.example", old.id, at: -600, requests: 3),
                curl("stale.example", old.id, at: -500, requests: 2),
                curl("inverse.example", new.id, at: -400, requests: 3),
                curl("fresh.example", new.id, at: -400, requests: 4),
                curl("taken.example", old.id, at: -300, requests: 3),
            ] {
                try await Self.olderBuildTouchHostSource(db, touch)
            }
            // This build counts the apps' own requests under the other ID.
            try await db.touchHostSources([
                curl("lost.example", new.id, at: -100, requests: 1),
                curl("stale.example", new.id, at: -100, requests: 1),
                curl("inverse.example", old.id, at: -100, requests: 3),
                curl("fresh.example", old.id, at: -100, requests: 2),
                curl("taken.example", new.id, raycast.id, at: -200, requests: 1),
            ])
            let domains = ["lost.example", "stale.example", "inverse.example", "fresh.example", "taken.example"]
            func everything() async throws -> [String] {
                var lists: [String] = []
                for domain in domains {
                    for app in [cursor.id, raycast.id] {
                        lists += try await listed(db, domain, app).map { "\(domain) \(app == cursor.id ? "Cursor" : "Raycast") \($0)" }
                    }
                }
                return lists
            }
            let before = try await everything()
            #expect(before == [
                "lost.example Cursor curl 4 600-100",
                "stale.example Cursor curl 10 7200-100",
                "inverse.example Cursor curl 8 7200-100",
                "fresh.example Cursor curl 6 400-100",
                "taken.example Cursor curl 3 300-300",
                "taken.example Raycast curl 1 200-200",
            ])

            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult(merged: true))
            #expect(try await everything() == before)
            #expect(try await origins(db, "lost.example", cursor.id) == ["curl 4 recorded", "curl 4 shared"])
            #expect(try await origins(db, "taken.example", cursor.id) == ["curl 3 copied"])

            // Capture goes on from there.
            try await db.touchHostSources([curl("lost.example", new.id, at: -10, requests: 1)])
            #expect(try await listed(db, "lost.example", cursor.id) == ["curl 5 600-10"])
            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult())
        }
    }

    @Test func ipInfoRoundTrip() async throws {
        try await withTestDatabase { db in
            #expect(try await db.ipInfo("8.8.8.8") == nil)
            let geo = GeoInfo(countryCode: "US", asn: 15169, organization: "Google LLC")
            try await db.saveIPInfo("8.8.8.8", geo: geo)
            try await db.saveIPInfo("[2001:4860:4860::8888]", geo: GeoInfo(countryCode: nil, asn: nil, organization: nil))
            try await db.saveIPInfo("not-an-ip", geo: geo)
            #expect(try await db.ipInfo("8.8.8.8") == geo)
            #expect(try await db.ipInfo("2001:4860:4860::8888") == GeoInfo(countryCode: nil, asn: nil, organization: nil))
            #expect(try await db.ipInfo("not-an-ip") == nil)
            let updated = GeoInfo(countryCode: "US", asn: 15169, organization: "Google")
            try await db.saveIPInfo("8.8.8.8", geo: updated)
            #expect(try await db.ipInfo("8.8.8.8") == updated)
        }
    }

    /// A newly monitored app is saved as importing its history; the backfill reports its progress, ending at 1, and
    /// finishing the import tells every Mac. An app an older build inserts (without the column) counts as imported.
    @Test func historyImportIsSharedThroughTheAppsTable() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let path = "/Applications/Imaginary Tool.app"
            let rows = (1...3).map { id -> RequestRecord in
                var row = Fixture.request(device: device.id, id: Int64(id), host: "api\(id).example.com")
                row.processPath = path + "/Contents/MacOS/Tool"
                return row
            }
            try await db.upsertRequests(rows)

            var app = Fixture.app("Imaginary Tool", path: path)
            app.importingHistory = true
            try await db.insertApp(app)
            #expect(try await db.apps().first { $0.id == app.id }?.importingHistory == true)

            let reported = Mutex<[Double]>([])
            #expect(try await db.backfill(appID: app.id, bundlePath: path) { value in reported.withLock { $0.append(value) } } == 3)
            let values = reported.withLock { $0 }
            #expect(values.last == 1 && values == values.sorted() && values.allSatisfy { (0...1).contains($0) })
            #expect(try await db.appHosts(app.id, scope: .all).count == 3)

            try await db.finishHistoryImport(app.id)
            #expect(try await db.apps().first { $0.id == app.id }?.importingHistory == false)

            try await db.execute("""
                INSERT INTO apps (id, name, path, tile_letter, tile_hue, created_at) VALUES (\(UUID()), 'Old', '/Applications/Old.app', 'O', 1, now())
                """)
            #expect(try await db.apps().first { $0.name == "Old" }?.importingHistory == false)
        }
    }

    @Test func backfillAttributesPastRequests() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            let path = "/Applications/Grok_Bot 100%.app"
            var rows: [RequestRecord] = []

            var main = Fixture.request(device: device.id, id: 1, host: "api.x.ai")
            main.processPath = path + "/Contents/MacOS/Grok"
            main.policyPath = ["AI", "US"]
            main.remoteIP = "104.18.1.1"
            rows.append(main)
            var helperLater = Fixture.request(device: device.id, id: 2, host: "api.x.ai")
            helperLater.startedAt = main.startedAt.addingTimeInterval(10)
            helperLater.bundlePath = path + "/"
            helperLater.policyPath = ["AI", "JP"]
            helperLater.remoteIP = "104.18.1.1"
            rows.append(helperLater)
            var direct = Fixture.request(device: device.id, id: 3, host: "149.154.175.60")
            direct.bundlePath = path
            rows.append(direct)
            var unrelated = Fixture.request(device: device.id, id: 4, host: "example.com")
            unrelated.processPath = "/Applications/Grok_Bot 100%.application/x"
            rows.append(unrelated)
            var lookalike = Fixture.request(device: device.id, id: 5, host: "example.org")
            lookalike.processPath = "/Applications/GrokXBot 100%.app/Contents/MacOS/x"
            rows.append(lookalike)
            try await db.upsertRequests(rows)

            #expect(try await db.countRequests(inBundle: path) == 3)
            #expect(try await db.countRequests(inBundle: path + "/") == 3)

            let app = Fixture.app("Grok Bot", path: path)
            try await db.insertApp(app)
            _ = try await db.insertAppHosts([Fixture.host(app: app.id, "api.x.ai", firstSeen: Fixture.now.addingTimeInterval(-86_400 * 3))])
            #expect(try await db.backfill(appID: app.id, bundlePath: path) == 3)
            #expect(try await db.backfill(appID: app.id, bundlePath: path) == 0)

            let hosts = try await db.appHosts(app.id, scope: .all)
            let domain = try #require(hosts.first { $0.kind == .domain && $0.value == "api.x.ai" })
            #expect(domain.site == "x.ai")
            #expect(domain.requestCount == 2)
            #expect(domain.policy == "AI › JP")
            #expect(domain.firstSeen < Fixture.now.addingTimeInterval(-86_400 * 2))
            #expect(domain.firstDeviceID == nil)  // the existing entry is older than any request: its first Mac stays
            let shared = try #require(hosts.first { $0.kind == .ip && $0.value == "104.18.1.1" })
            #expect(shared.hosts == ["api.x.ai"])
            #expect(!shared.isDirect)
            #expect(shared.firstDeviceID == device.id)
            #expect(shared.processName == "Grok")
            #expect(shared.policy == "AI › JP")
            let literal = try #require(hosts.first { $0.kind == .ip && $0.value == "149.154.175.60" })
            #expect(literal.isDirect)
            #expect(hosts.count == 3)
            #expect(try await db.queryRequests(RequestQuery(range: .all, appID: app.id)).totalCount == 3)
        }
    }

    // MARK: - Alerts

    @Test func alertsLifecycle() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let docker = Fixture.app("Docker", path: "/Applications/Docker.app")
            try await db.insertApp(cursor)
            try await db.insertApp(docker)
            let requestID = try #require(try await db.upsertRequests([Fixture.request(device: mac.id, id: 1)]).values.first)

            var ipAlert = Fixture.alert(device: mini.id, app: docker.id, value: "104.16.98.215")
            ipAlert.kind = .ip
            ipAlert.scope = .ip
            ipAlert.ip = "104.16.98.215"
            ipAlert.host = ""
            ipAlert.isDirect = true
            ipAlert.geo = GeoInfo(countryCode: "US", asn: 13335, organization: "Cloudflare")
            var siteAlert = Fixture.alert(device: mac.id, app: cursor.id, value: "raw.githubusercontent.com")
            siteAlert.requestRowID = requestID
            siteAlert.createdAt = Fixture.now.addingTimeInterval(5)
            let inserted = try await db.insertAlerts([ipAlert, siteAlert])
            #expect(inserted.count == 2)
            #expect(inserted[0].value == "104.16.98.215" && inserted[1].value == "raw.githubusercontent.com")
            #expect(inserted[0].id < inserted[1].id)

            let all = try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10)
            #expect(all.map(\.id) == [inserted[1].id, inserted[0].id])
            let storedIP = try #require(all.last)
            #expect(storedIP.geo == ipAlert.geo && storedIP.isDirect && storedIP.host == "" && storedIP.kind == .ip && storedIP.scope == .ip)
            #expect(all.first?.requestRowID == requestID)
            #expect(try await db.alerts(filter: .all, appID: docker.id, scope: .all, limit: 10).count == 1)
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .device(mac.id), limit: 10).count == 1)
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 1).count == 1)
            #expect(try await db.alerts(after: 0, excluding: mac.id).map(\.id) == [inserted[0].id])
            #expect(try await db.alerts(after: inserted[0].id, excluding: nil).map(\.id) == [inserted[1].id])

            #expect(try await db.unreadAlertCount(scope: .all) == 2)
            try await db.markAlertsRead([inserted[0].id])
            #expect(try await db.unreadAlertCount(scope: .all) == 1)
            #expect(try await db.unreadAlertCount(scope: .device(mini.id)) == 0)
            #expect(try await db.alerts(filter: .unread, appID: nil, scope: .all, limit: 10).map(\.id) == [inserted[1].id])
            try await db.markAllAlertsRead(appID: docker.id, scope: .all)
            #expect(try await db.unreadAlertCount(scope: .all) == 1)
            try await db.markAllAlertsRead(appID: nil, scope: .all)
            #expect(try await db.unreadAlertCount(scope: .all) == 0)
        }
    }

    // MARK: - Probes, egress

    @Test func probeSessionsRoundTrip() async throws {
        try await withTestDatabase { db in
            let device = Fixture.device("MacBook Pro")
            try await db.upsertDevice(device)
            var session = ProbeSession(
                id: UUID(), deviceID: device.id, url: "https://github.com/explore", host: "github.com", mode: .iphone,
                startedAt: Fixture.now, endedAt: nil,
                steps: [ProbeStep(at: 0, label: "Page load", url: "https://github.com/explore"), ProbeStep(at: 4.25, label: "点击 · Open a repo", url: nil)],
                hosts: [
                    ProbeHost(host: "github.com", firstAt: 0.012, lastAt: 6.5, requestCount: 12, ips: ["140.82.112.3"], step: 0),
                    ProbeHost(host: "avatars.githubusercontent.com", firstAt: 0.4, lastAt: 5, requestCount: 3, ips: [], step: 1),
                ]
            )
            try await db.saveProbeSession(session)
            var older = session
            older.id = UUID()
            older.startedAt = Fixture.now.addingTimeInterval(-3600)
            older.hosts = []
            try await db.saveProbeSession(older)

            session.endedAt = Fixture.now.addingTimeInterval(8)
            session.hosts = [ProbeHost(host: "github.com", firstAt: 0.012, lastAt: 7.75, requestCount: 14, ips: ["140.82.112.3", "140.82.112.4"], step: 0)]
            try await db.saveProbeSession(session)

            let sessions = try await db.probeSessions(limit: 10)
            #expect(sessions.map(\.id) == [session.id, older.id])
            let stored = sessions[0]
            #expect(stored.mode == .iphone)
            #expect(stored.steps == session.steps)
            #expect(stored.hosts == session.hosts)
            let ended = (try #require(stored.endedAt), try #require(session.endedAt))
            #expect(Fixture.close(ended.0, ended.1))
            #expect(try await db.probeSessions(limit: 1).count == 1)
        }
    }

    @Test func egressSamplesAndChanges() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)

            let earlier = Fixture.now.addingTimeInterval(-300)
            try await db.saveEgressSamples([
                EgressSample(policyPath: ["DIRECT"], ip: "203.0.113.7", location: "Hong Kong", network: "AS4760 HKT", latencyMs: 12, isCurrent: true, checkedAt: earlier, error: nil),
                EgressSample(policyPath: ["AI", "US-West"], ip: nil, location: nil, network: nil, latencyMs: nil, isCurrent: false, checkedAt: earlier, error: "Timed out"),
                EgressSample(policyPath: ["Removed"], ip: "198.51.100.1", location: nil, network: nil, latencyMs: 80, isCurrent: false, checkedAt: earlier.addingTimeInterval(-7200), error: nil),
            ], deviceID: mac.id)
            try await db.saveEgressSamples([
                EgressSample(policyPath: ["DIRECT"], ip: "203.0.113.7", location: "Hong Kong", network: "AS4760 HKT", latencyMs: 9, isCurrent: false, checkedAt: Fixture.now, error: nil),
                EgressSample(policyPath: ["AI", "US-West"], ip: "2001:db8::42", location: "Los Angeles, US", network: "AS9009 M247", latencyMs: 160, isCurrent: true,
                             checkedAt: Fixture.now, error: nil, networkType: "hosting", hasIPv6: true),
            ], deviceID: mac.id)
            try await db.saveEgressSamples([
                EgressSample(policyPath: ["DIRECT"], ip: "192.0.2.1", location: nil, network: nil, latencyMs: 3, isCurrent: true, checkedAt: Fixture.now, error: nil),
            ], deviceID: mini.id)

            let latest = try await db.latestEgress(deviceID: mac.id)
            #expect(latest.map(\.policyPath) == [["AI", "US-West"], ["DIRECT"]])
            #expect(latest.map(\.isCurrent) == [true, false])
            #expect(latest[0].ip == "2001:db8::42" && latest[0].latencyMs == 160 && latest[0].error == nil)
            #expect(latest[0].networkType == "hosting" && latest[0].hasIPv6 == true)
            #expect(latest[1].latencyMs == 9)
            #expect(latest[1].networkType == nil && latest[1].hasIPv6 == nil)
            #expect(try await db.latestEgress(deviceID: UUID()).isEmpty)

            try await db.insertEgressChange(EgressChange(id: 0, changedAt: earlier, ip: "203.0.113.7", policyPath: ["DIRECT"], reason: "Surge restarted"), deviceID: mac.id)
            try await db.insertEgressChange(EgressChange(id: 0, changedAt: Fixture.now, ip: "2001:db8::42", policyPath: ["AI", "US-West"], reason: "策略组手动切换"), deviceID: mac.id)
            await #expect(throws: DatabaseError.self) {
                try await db.insertEgressChange(EgressChange(id: 0, changedAt: .now, ip: "nope", policyPath: [], reason: ""), deviceID: mac.id)
            }
            let changes = try await db.egressChanges(deviceID: mac.id, limit: 10)
            #expect(changes.map(\.reason) == ["策略组手动切换", "Surge restarted"])
            #expect(changes[0].ip == "2001:db8::42" && changes[0].policyPath == ["AI", "US-West"] && changes[0].id > 0)
            #expect(try await db.egressChanges(deviceID: mac.id, limit: 1).count == 1)
            #expect(try await db.egressChanges(deviceID: mini.id, limit: 10).isEmpty)
        }
    }

    // MARK: - Migrations

    @Test func upgradeFromV1KeepsDataAndRetunesIndexes() async throws {
        try await withTestDatabase(upTo: 1) { db in
            #expect(try await db.schemaVersion() == 1)
            #expect(try await indexes(db)["requests_updated_idx"] == true)

            // Rows a v1 build wrote.
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            var rows: [RequestRecord] = []
            for index in 0..<50 {
                var row = Fixture.request(device: mac.id, id: Int64(index), host: "svc\(index).cursor.sh")
                row.startedAt = Fixture.now.addingTimeInterval(-Double(index) * 60)
                row.appID = index.isMultiple(of: 2) ? app.id : nil
                row.remoteIP = "104.18.0.\(index)"
                row.chain = [ProcessLink(name: "Cursor Helper", pid: 851, path: "/Applications/Cursor.app/Contents/MacOS/Cursor Helper", startTime: Fixture.now)]
                rows.append(row)
            }
            var ids: [RequestKey: Int64] = [:]
            for row in rows { ids[row.key] = try await Self.olderBuildUpsert(db, row) }
            _ = try await db.insertAppHosts([Fixture.host(app: app.id, "svc0.cursor.sh")])
            let alert = try #require(try await db.insertAlerts([Fixture.alert(device: mac.id, app: app.id, value: "svc0.cursor.sh")]).first)
            try await Self.olderBuildTouchHostSource(db, Fixture.source(.domain, "svc0.cursor.sh", device: mac.id, app: app.id))
            try await db.execute("""
                INSERT INTO egress_checks (device_id, checked_at, policy_path, ip, is_current)
                VALUES (\(mac.id), \(Fixture.now), \(["DIRECT"]), '203.0.113.7', true)
                """)

            #expect(try await db.migrate(upTo: 2) == 2)
            #expect(try await db.schemaVersion() == 2)

            // Everything else survived (this build reads requests with v4's columns: see the end).
            #expect(try await db.devices().first?.rowCount == 50)
            #expect(try await db.appHosts(app.id, scope: .all).map(\.value) == ["svc0.cursor.sh"])
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10).map(\.id) == [alert.id])
            #expect(try await db.inventory(kind: nil, search: "", scope: .all).map(\.value) == ["svc0.cursor.sh"])
            let egress = try #require(try await db.latestEgress(deviceID: mac.id).first)
            #expect(egress.ip == "203.0.113.7" && egress.networkType == nil && egress.hasIPv6 == nil)

            // The indexes were retuned, concurrently and validly.
            let upgraded = try await indexes(db)
            for name in ["requests_updated_brin_idx", "requests_search_trgm_idx", "requests_started_idx", "requests_app_started_idx", "host_sources_value_trgm_idx"] {
                #expect(upgraded[name] == true, "\(name)")
            }
            for name in ["requests_updated_idx", "requests_host_idx", "requests_host_trgm_idx", "requests_remote_ip_idx", "host_sources_last_seen_idx"] {
                #expect(upgraded[name] == nil, "\(name)")
            }
            let options = try await db.rows("""
                SELECT array_to_string(c.reloptions, ',') AS options FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = \(db.schema) AND c.relname = 'requests'
                """).first.map { try PostgresRowReader($0)("options", as: String?.self) }
            #expect(options == "fillfactor=80")

            // Writes work on the upgraded schema.
            try await db.saveEgressSamples([
                EgressSample(policyPath: ["DIRECT"], ip: "203.0.113.8", location: nil, network: nil, latencyMs: 4, isCurrent: true,
                             checkedAt: Fixture.now.addingTimeInterval(60), error: nil, networkType: "residential", hasIPv6: false),
            ], deviceID: mac.id)
            let checked = try #require(try await db.latestEgress(deviceID: mac.id).first)
            #expect(checked.networkType == "residential" && checked.hasIPv6 == false)

            // A migration whose record is missing simply runs again.
            try await db.execute("DELETE FROM schema_migrations WHERE version = 2")
            #expect(try await db.migrate(upTo: 2) == 2)
            #expect(try await indexes(db) == upgraded)

            // v3: the active-request index and BRIN autosummarize; closing old sessions uses the new index.
            #expect(try await db.migrate(upTo: 3) == 3)
            let v3 = try await indexes(db)
            #expect(v3["requests_active_idx"] == true)
            #expect(v3.count == upgraded.count + 1)
            #expect(try await indexOptions(db, "requests_updated_brin_idx") == ["pages_per_range=16", "autosummarize=on"])
            #expect(try await db.closeActiveRequests(deviceID: mac.id, before: Fixture.session + 1, at: Fixture.now) == 50)

            // Up to date: every row the v1 build wrote survived, and searches work on the upgraded schema.
            #expect(try await db.migrate() == Schema.latestVersion)
            let page = try await db.queryRequests(RequestQuery(range: .all, limit: 100))
            #expect(page.rows.count == 50 && page.totalCount == 50)
            #expect(Dictionary(uniqueKeysWithValues: page.rows.map { ($0.key, $0.rowID) }) == ids.mapValues { Optional($0) })
            let first = try #require(page.rows.first { $0.key.surgeID == 0 })
            #expect(first.appID == app.id && first.remoteIP == "104.18.0.0" && first.chain.count == 1)
            #expect(try await db.queryRequests(RequestQuery(range: .all, status: .active)).totalCount == 0)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "SVC4")).totalCount == 11)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "104.18.0.7")).rows.map(\.key.surgeID) == [7])
        }
    }

    @Test func indexStepsRunInTheBackgroundAndReplaceInvalidLeftovers() async throws {
        try await withTestDatabase(upTo: 2) { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            for id: Int64 in 1...2 { try await Self.olderBuildUpsert(db, Fixture.request(device: mac.id, id: id)) }

            // A build that failed half-way (here: a unique index over duplicates) leaves an invalid index behind.
            await #expect(throws: DatabaseError.self) {
                try await db.execute("CREATE UNIQUE INDEX CONCURRENTLY requests_active_idx ON requests (device_id) WHERE state = 'active'")
            }
            #expect(try await indexes(db)["requests_active_idx"] == false)

            // The transaction part is recorded at once; the index steps follow in the background.
            #expect(try await db.migrate(upTo: nil, indexBuilds: .background) == Schema.latestVersion)
            #expect(try await db.schemaVersion() == Schema.latestVersion)
            await db.indexMaintenanceFinished()
            #expect(try await indexes(db)["requests_active_idx"] == true)
            let unique = try await db.rows("""
                SELECT i.indisunique AS unique FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = \(db.schema) AND c.relname = 'requests_active_idx'
                """).first.map { try PostgresRowReader($0)("unique", as: Bool.self) }
            #expect(unique == false)
            #expect(try await indexOptions(db, "requests_updated_brin_idx") == ["pages_per_range=16", "autosummarize=on"])

            // While another Mac holds the index lock, nothing is built here and connecting does not wait.
            try await db.execute("DROP INDEX requests_active_idx")
            let schema = db.schema
            try await db.withConnection { connection in
                _ = try await connection.query(
                    "SELECT pg_advisory_lock(\(PostgresDatabase.indexLockClass), hashtext(\(schema)))", logger: PostgresDatabase.logger
                ).collect()
                let clock = ContinuousClock()
                let start = clock.now
                #expect(try await db.migrate() == Schema.latestVersion)
                #expect(start.duration(to: clock.now) < .seconds(2))
                #expect(try await indexes(db)["requests_active_idx"] == nil)
                _ = try await connection.query("SELECT pg_advisory_unlock_all()", logger: PostgresDatabase.logger).collect()
            }
            // Once the lock is free the steps are applied (here or by the background task started meanwhile).
            try await db.buildIndexes(upTo: nil, waitingForLock: .seconds(30))
            #expect(try await indexes(db)["requests_active_idx"] == true)
        }
    }

    @Test func newerSchemaStopsThisBuildOnlyWhenItMust() async throws {
        try await withTestDatabase { db in
            // A later migration that this build can keep writing to.
            let compatible = Schema.latestVersion + 1
            try await db.execute("INSERT INTO schema_migrations (version, name, requires_version) VALUES (\(compatible), 'compatible', 1)")
            #expect(try await db.migrate() == compatible)

            // One that requires a newer writer.
            let breaking = Schema.latestVersion + 2
            try await db.execute("INSERT INTO schema_migrations (version, name, requires_version) VALUES (\(breaking), 'breaking', \(breaking))")
            do {
                try await db.migrate()
                Issue.record("migrate() accepted a schema this build cannot write to")
            } catch let error as DatabaseError {
                guard case .unreachable(let reason) = error else {
                    Issue.record("Expected .unreachable, got \(error)")
                    return
                }
                #expect(reason == .schemaTooNew(schema: breaking, supported: Schema.latestVersion))
                #expect(reason.description.contains("Update Tidemark"))
            }
        }
    }

    @Test func onlyAMacWithMigrationsToApplyWaitsForAnotherMacsMigration() async throws {
        try await withTestDatabase { db in
            let (unblocked, waited) = try await db.withConnection { connection in
                // This connection plays another Mac that is migrating.
                _ = try await connection.query("SELECT pg_advisory_lock(\(PostgresDatabase.migrationLockKey))", logger: PostgresDatabase.logger).collect()
                let clock = ContinuousClock()

                // Up to date: connecting reads the versions and goes on without the lock.
                var start = clock.now
                #expect(try await db.migrate() == Schema.latestVersion)
                let unblocked = start.duration(to: clock.now)

                // A migration to apply: it waits for the other Mac.
                try await db.execute(PostgresQuery(unsafeSQL: "DELETE FROM schema_migrations WHERE version = \(Schema.latestVersion)"))
                start = clock.now
                let migration = Task { () throws -> Duration in
                    let version = try await db.migrate()
                    #expect(version == Schema.latestVersion)
                    return start.duration(to: clock.now)
                }
                try await Task.sleep(for: .milliseconds(700))
                _ = try await connection.query("SELECT pg_advisory_unlock(\(PostgresDatabase.migrationLockKey))", logger: PostgresDatabase.logger).collect()
                return (unblocked, try await migration.value)
            }
            #expect(unblocked < .milliseconds(500))
            #expect(waited >= .milliseconds(600))
            #expect(try await db.schemaVersion() == Schema.latestVersion)
        }
    }

    @Test func upgradeFromV3AddsRequestDetailsThatOlderWritesKeep() async throws {
        try await withTestDatabase(upTo: 3) { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            // Rows a v3 build wrote.
            func olderRow(_ id: Int64, state: RequestState = .active, remoteIP: String = "140.82.112.6", inBytes: Int64 = 0) -> RequestRecord {
                var row = Fixture.request(device: mac.id, id: id, host: "api.github.com")
                row.state = state
                row.remoteIP = remoteIP
                row.inBytes = inBytes
                return row
            }
            for id: Int64 in 1...3 { try await Self.olderBuildUpsert(db, olderRow(id)) }
            let before = try await indexes(db)

            #expect(try await db.migrate(upTo: 4) == 4)
            let upgraded = try await indexes(db)
            for name in ["requests_host_started_idx", "requests_remote_ip_started_idx", "dns_answers_domain_idx", "proxy_errors_target_idx",
                         "requests_ended_error_idx", "dns_answers_pkey", "proxy_errors_pkey"] {
                #expect(upgraded[name] == true, "\(name)")
            }
            #expect(upgraded.count == before.count + 7)
            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            #expect(rows.count == 3)
            #expect(rows.allSatisfy { $0.remoteIP == "140.82.112.6" && $0.endReason == nil && $0.timing == nil && $0.remoteIPSource == nil })

            // A migration whose record is lost runs again without changing anything.
            try await db.execute("DELETE FROM schema_migrations WHERE version = 4")
            #expect(try await db.migrate(upTo: 4) == 4)
            #expect(try await indexes(db) == upgraded)
            let columns = try await db.rows("""
                SELECT count(*) AS n FROM information_schema.columns WHERE table_schema = \(db.schema) AND table_name = 'requests'
                  AND column_name IN ('timing', 'entry_mode', 'original_policy', 'modified', 'end_reason', 'remote_ip_source', 'remote_ip_resolved_at')
                """).first.map { try PostgresRowReader($0)("n", as: Int.self) }
            #expect(columns == 7)

            // This build records the details.
            let resolvedAt = Fixture.now.addingTimeInterval(-0.5)
            var detailed = Fixture.request(device: mac.id, id: 1, host: "api.github.com")
            detailed.remoteIP = "140.82.112.6"
            detailed.remoteIPSource = .surgeCache
            detailed.remoteIPResolvedAt = resolvedAt
            detailed.timing = [RequestTimingRecord(name: "Rule Evaluating", duration: 0.0004)]
            detailed.entryMode = 1
            detailed.originalPolicy = "Proxy"
            detailed.modified = true
            detailed.endReason = "Broken pipe (POSIX:32)"
            try await db.upsertRequests([detailed])

            func stored() async throws -> RequestRecord {
                try #require(try await db.queryRequests(RequestQuery(range: .all, host: "api.github.com")).rows.first { $0.key == detailed.key })
            }
            func keepsDetails(_ row: RequestRecord) -> Bool {
                row.timing == detailed.timing && row.entryMode == 1 && row.originalPolicy == "Proxy" && row.modified == true
                    && row.endReason == "Broken pipe (POSIX:32)"
            }
            #expect(keepsDetails(try await stored()))

            // An older build rewriting the row names none of the new columns.
            try await Self.olderBuildUpsert(db, olderRow(1, state: .completed, inBytes: 900))
            var row = try await stored()
            #expect(keepsDetails(row) && row.state == .completed && row.inBytes == 900)
            #expect(row.remoteIPSource == .surgeCache && row.remoteIPResolvedAt.map { Fixture.close($0, resolvedAt) } == true)

            // A row an earlier build spooled, replayed by this one: the same address keeps its source.
            var spooled = Fixture.request(device: mac.id, id: 1, host: "api.github.com")
            spooled.remoteIP = "140.82.112.6"
            try await db.upsertRequests([spooled])
            row = try await stored()
            #expect(keepsDetails(row) && row.state == .completed)
            #expect(row.remoteIPSource == .surgeCache && row.remoteIPResolvedAt != nil)

            // Another address without a source: where it came from is unknown, not the earlier address's source.
            spooled.remoteIP = "140.82.112.7"
            try await db.upsertRequests([spooled])
            row = try await stored()
            #expect(row.remoteIP == "140.82.112.7" && row.remoteIPSource == nil && row.remoteIPResolvedAt == nil)
            #expect(keepsDetails(row))
            // A later write with a source names it again.
            spooled.remoteIPSource = .tidemarkLookup
            spooled.remoteIPResolvedAt = Fixture.now
            try await db.upsertRequests([spooled])
            #expect(try await stored().remoteIPSource == .tidemarkLookup)
        }
    }

    @Test func requestDetailsJoinRequestsByHostAndTime() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let start = Fixture.now.addingTimeInterval(-600)

            // Seven requests to api.github.com (five here, two on the mini), one elsewhere.
            var rows: [RequestRecord] = []
            for index in 0..<7 {
                var row = Fixture.request(device: index < 5 ? mac.id : mini.id, id: Int64(index + 1), host: "api.github.com")
                row.startedAt = start.addingTimeInterval(Double(index) * 10)
                row.completedAt = row.startedAt.addingTimeInterval(2)
                row.state = .completed
                row.endReason = index.isMultiple(of: 3) ? "TCP error: Connection reset" : "Closed by remote"
                rows.append(row)
            }
            var udp = Fixture.request(device: mac.id, id: 20, host: "stun.l.google.com")
            udp.endReason = "ICMP closed"
            udp.state = .completed
            rows.append(udp)
            // Three requests to GitHub's addresses, one as an IP literal.
            for (id, host, ip) in [(21, "github.com", "140.82.112.3"), (22, "140.82.112.3", "140.82.112.3"), (23, "github.com", "140.82.112.4")] {
                var row = Fixture.request(device: mac.id, id: Int64(id), host: host)
                row.startedAt = start.addingTimeInterval(Double(id))
                row.remoteIP = ip
                rows.append(row)
            }
            let ids = try await db.upsertRequests(rows)

            let first = try await db.requests(forHost: "API.GitHub.com", query: RequestQuery(range: .all, limit: 3))
            #expect(first.totalCount == 7 && first.rows.map(\.key.surgeID) == [7, 6, 5])
            let second = try await db.requests(forHost: "api.github.com", query: RequestQuery(range: .all, limit: 3, offset: 3))
            #expect(second.rows.map(\.key.surgeID) == [4, 3, 2])
            #expect(try await db.requests(forHost: "api.github.com", query: RequestQuery(scope: .device(mini.id), range: .all)).totalCount == 2)
            let errors = try await db.queryRequests(RequestQuery(range: .all, endedWithError: true))
            #expect(Set(errors.rows.map(\.key.surgeID)) == [1, 4, 7, 20], "resets and ICMP closes, though Surge said completed")
            #expect(try await db.requests(forHost: "api.github.com", query: RequestQuery(range: .all, endedWithError: true)).totalCount == 3)
            #expect(try await db.queryRequests(RequestQuery(range: .all, status: .failed)).totalCount == 0, "the state stays Surge's")
            #expect(try await db.histogram(RequestQuery(range: .all, host: "api.github.com"), buckets: 4).counts.reduce(0, +) == 7)
            // An IP finds every request that reached it, whatever host it named.
            let reached = try await db.queryRequests(RequestQuery(range: .all, remoteIP: "140.82.112.3"))
            #expect(reached.totalCount == 2 && reached.rows.map(\.key.surgeID) == [22, 21])
            #expect(try await db.queryRequests(RequestQuery(range: .all, remoteIP: "api.github.com")).totalCount == 0)

            // The exact host and the IP are served by their indexes.
            try await db.execute("ANALYZE requests")
            for (query, index) in [(RequestQuery(range: .all, host: "api.github.com"), "requests_host_started_idx"),
                                   (RequestQuery(range: .all, remoteIP: "140.82.112.3"), "requests_remote_ip_started_idx")] {
                let planned = try await db.withTransaction { connection in
                    _ = try await connection.query("SET LOCAL enable_seqscan = off", logger: PostgresDatabase.logger).collect()
                    var sql = PostgresDatabase.SQL("EXPLAIN SELECT 1 FROM requests r")
                    PostgresDatabase.appendFilters(query, window: .init(lower: nil), to: &sql)
                    sql.append(" ORDER BY r.started_at DESC LIMIT 50")
                    return try await connection.query(sql.query, logger: PostgresDatabase.logger).collect()
                        .map { try $0.makeRandomAccess()[0].decode(String.self) }.joined(separator: "\n")
                }
                #expect(planned.contains(index), "\(planned)")
            }
            // So are the requests that ended with an error, over all time: their count, the histogram's start and pages.
            for statement in ["SELECT count(*) FROM requests r", "SELECT min(r.started_at) FROM requests r", "SELECT 1 FROM requests r"] {
                let plannedErrors = try await db.withTransaction { connection in
                    _ = try await connection.query("SET LOCAL enable_seqscan = off", logger: PostgresDatabase.logger).collect()
                    var sql = PostgresDatabase.SQL("EXPLAIN " + statement)
                    PostgresDatabase.appendFilters(RequestQuery(range: .all, endedWithError: true), window: .init(lower: nil), to: &sql)
                    if statement.hasPrefix("SELECT 1") { sql.append(" ORDER BY r.started_at DESC, r.id DESC LIMIT 50") }
                    return try await connection.query(sql.query, logger: PostgresDatabase.logger).collect()
                        .map { try $0.makeRandomAccess()[0].decode(String.self) }.joined(separator: "\n")
                }
                #expect(plannedErrors.contains("requests_ended_error_idx"), "\(plannedErrors)")
            }

            // DNS answers: the watch event first, then completed from `dump dns`, under the same key.
            let resolved = start.addingTimeInterval(-30)
            var answer = DNSAnswer(deviceID: mac.id, domain: "api.github.com", resolvedAt: resolved, server: "https://cloudflare-dns.com/dns-query",
                                   interface: nil, addresses: ["140.82.112.6"], byTidemark: true)
            try await db.saveDNSAnswers([answer])
            var completed = answer
            completed.server = nil
            completed.byTidemark = false
            completed.path = "api.github.com -> 140.82.112.6"
            completed.log = "160.59ms Receive an A answer from https://cloudflare-dns.com/dns-query"
            completed.timeCostMs = 160.6
            completed.expiresAt = resolved.addingTimeInterval(300)
            let earlier = DNSAnswer(deviceID: mac.id, domain: "api.github.com", resolvedAt: start.addingTimeInterval(-3_600), addresses: ["140.82.112.5"])
            let later = DNSAnswer(deviceID: mac.id, domain: "api.github.com", resolvedAt: start.addingTimeInterval(45), addresses: ["140.82.112.4"])
            let elsewhere = DNSAnswer(deviceID: mini.id, domain: "api.github.com", resolvedAt: start.addingTimeInterval(1), addresses: ["140.82.112.3"])
            try await db.saveDNSAnswers([completed, earlier, later, elsewhere, completed])
            answer.path = completed.path
            answer.log = completed.log
            answer.timeCostMs = 160.6
            answer.expiresAt = completed.expiresAt
            let answers = try await db.dnsAnswers(forHost: "api.github.com", from: start.addingTimeInterval(-60), to: nil, scope: .device(mac.id), limit: 10)
            #expect(answers.map(\.addresses) == [["140.82.112.4"], ["140.82.112.6"]])
            let merged = try #require(answers.last)
            #expect(merged.server == answer.server && merged.byTidemark && merged.path == answer.path && merged.log == answer.log)
            #expect(merged.timeCostMs.map { abs($0 - 160.6) < 0.01 } == true && merged.expiresAt.map { Fixture.close($0, resolved.addingTimeInterval(300)) } == true)
            #expect(try await db.dnsAnswers(forHost: "api.github.com", from: nil, to: nil, scope: .all, limit: 10).count == 4)

            // Proxy errors: a node lists its last errors every time it is asked.
            func error(_ at: Date, _ host: String = "api.github.com", device: DeviceID? = nil) -> ProxyNodeError {
                ProxyNodeError(deviceID: device ?? mac.id, policy: "US-Hysteria2", lineHash: "POLICY::0123", at: at, targetHost: host, error: "Stream closed")
            }
            let request4 = try #require(rows.first { $0.key.surgeID == 4 })
            let end = try #require(request4.completedAt)
            let errorList = [error(end.addingTimeInterval(0.0001)), error(end.addingTimeInterval(1.5)), error(end, "collector.github.com"),
                             error(end, device: mini.id)]
            try await db.saveProxyErrors(errorList)
            try await db.saveProxyErrors(errorList)
            // The same error again, from the node asked by its name: an error is the node's, however it was asked.
            var byName = errorList[0]
            byName.lineHash = byName.policy
            try await db.saveProxyErrors([byName])
            #expect(try await db.proxyErrors(forHost: "api.github.com", from: nil, to: nil, scope: .all, limit: 10).count == 3)
            let found = try await db.proxyErrors(for: request4)
            #expect(found.count == 1 && found.allSatisfy { Fixture.close($0.at, end) }, "same Mac and host, within a second")
            #expect(try await db.proxyErrors(for: udp).isEmpty)

            // Everything else Tidemark knows about request 4.
            var stored4 = try #require(try await db.requests(forHost: "api.github.com", query: RequestQuery(range: .all)).rows.first { $0.key.surgeID == 4 })
            #expect(stored4.rowID == ids[request4.key])
            let app = Fixture.app("GitHub Desktop", path: "/Applications/GitHub Desktop.app")
            try await db.insertApp(app)
            var alert = Fixture.alert(device: mac.id, app: app.id, value: "api.github.com")
            alert.requestRowID = stored4.rowID
            let inserted = try #require(try await db.insertAlerts([alert]).first)
            let probe = ProbeSession(id: UUID(), deviceID: mac.id, url: "https://github.com", host: "github.com", mode: .desktop, startedAt: start,
                                     endedAt: nil, steps: [], hosts: [ProbeHost(host: "api.github.com", firstAt: 1, lastAt: 2, requestCount: 1, ips: [], step: 0)])
            try await db.saveProbeSession(probe)
            stored4.probeSessionID = probe.id
            func check(_ at: Date, ip: String) -> EgressSample {
                EgressSample(policyPath: ["AI", "US-Hysteria2"], ip: ip, location: nil, network: nil, latencyMs: 80, isCurrent: true, checkedAt: at, error: nil)
            }
            let checkedNear = stored4.startedAt.addingTimeInterval(100)
            try await db.saveEgressSamples([check(stored4.startedAt.addingTimeInterval(-500), ip: "198.51.100.1"), check(checkedNear, ip: "198.51.100.2")],
                                           deviceID: mac.id)
            try await db.insertEgressChange(EgressChange(id: 0, changedAt: stored4.startedAt.addingTimeInterval(-50), ip: "198.51.100.2",
                                                         policyPath: ["AI", "US-Hysteria2"], reason: "Network changed"), deviceID: mac.id)
            try await db.insertEgressChange(EgressChange(id: 0, changedAt: stored4.startedAt.addingTimeInterval(50), ip: "198.51.100.3",
                                                         policyPath: ["AI", "US-Hysteria2"], reason: "Surge restarted"), deviceID: mac.id)

            let related = try await db.relatedRecords(of: stored4)
            #expect(related.alert?.id == inserted.id)
            #expect(related.probeSession?.id == probe.id && related.probeSession?.hosts.map(\.host) == ["api.github.com"])
            #expect(related.egressCheck?.ip == "198.51.100.2", "the nearer check, after the start")
            #expect(related.egressChange?.ip == "198.51.100.2", "the change in effect at the start")
            #expect(related.dnsAnswer?.addresses == ["140.82.112.6"], "the latest answer before the start on its Mac")
            #expect(related.proxyErrors == found)

            // Only an answer that still held at the start: a later one that expired before it never served the request.
            var expired = DNSAnswer(deviceID: mac.id, domain: "api.github.com", resolvedAt: stored4.startedAt.addingTimeInterval(-10),
                                    addresses: ["140.82.112.9"])
            expired.expiresAt = stored4.startedAt.addingTimeInterval(-5)
            try await db.saveDNSAnswers([expired])
            #expect(try await db.relatedRecords(of: stored4).dnsAnswer?.addresses == ["140.82.112.6"])
            // An answer with no known expiry counts for an hour; one Surge cached for hours counts until it expires.
            let udpStart = udp.startedAt
            var longLived = DNSAnswer(deviceID: mac.id, domain: "stun.l.google.com", resolvedAt: udpStart.addingTimeInterval(-3 * 3_600),
                                      addresses: ["74.125.250.129"])
            longLived.expiresAt = udpStart.addingTimeInterval(3_600)
            let unknownExpiry = DNSAnswer(deviceID: mac.id, domain: "stun.l.google.com", resolvedAt: udpStart.addingTimeInterval(-2 * 3_600),
                                          addresses: ["74.125.250.130"])
            try await db.saveDNSAnswers([longLived, unknownExpiry])
            #expect(try await db.relatedRecords(of: udp).dnsAnswer?.addresses == ["74.125.250.129"])
            #expect(udp.mayHaveUsed(longLived) && !udp.mayHaveUsed(unknownExpiry) && !stored4.mayHaveUsed(expired))
            let recent = DNSAnswer(deviceID: mac.id, domain: "stun.l.google.com", resolvedAt: udpStart.addingTimeInterval(-600), addresses: ["74.125.250.131"])
            try await db.saveDNSAnswers([recent])
            #expect(try await db.relatedRecords(of: udp).dnsAnswer?.addresses == ["74.125.250.131"])
            // Nothing older than a day.
            try await db.execute("DELETE FROM dns_answers WHERE domain = 'stun.l.google.com'")
            longLived.resolvedAt = udpStart.addingTimeInterval(-25 * 3_600)
            try await db.saveDNSAnswers([longLived])
            #expect(try await db.relatedRecords(of: udp).dnsAnswer == nil)
            // An IP literal has no DNS answer, and a request nothing else refers to has nothing related.
            #expect(try await db.relatedRecords(of: Fixture.request(device: mini.id, id: 99, host: "203.0.113.1")) == RequestRelatedRecords())
        }
    }

    @Test func mergingADeviceKeepsRequestDetailsAnswersAndErrors() async throws {
        try await withTestDatabase { db in
            let old = Fixture.device("Mac mini")
            let new = Fixture.device("Mac mini")
            for device in [old, new] { try await db.upsertDevice(device) }

            // Request 1 under both IDs (only the old row has the details), request 2 only under the old one.
            var old1 = Fixture.request(device: old.id, id: 1, host: "api.github.com")
            old1.remoteIP = "140.82.112.6"
            old1.remoteIPSource = .ruleDNS
            old1.remoteIPResolvedAt = Fixture.now
            old1.timing = [RequestTimingRecord(name: "DNS Lookup", duration: 0.3)]
            old1.entryMode = 40
            old1.endReason = "TCP error: Connection reset"
            var new1 = Fixture.request(device: new.id, id: 1, host: "api.github.com")
            new1.remoteIP = "140.82.112.6"
            var old2 = Fixture.request(device: old.id, id: 2, host: "github.com")
            old2.endReason = "Closed by client"
            old2.originalPolicy = "Proxy"
            try await db.upsertRequests([old1, new1, old2])

            let answer = DNSAnswer(deviceID: old.id, domain: "api.github.com", resolvedAt: Fixture.now, addresses: ["140.82.112.6"])
            var both = answer
            both.deviceID = new.id
            let onlyOld = DNSAnswer(deviceID: old.id, domain: "github.com", resolvedAt: Fixture.now, addresses: ["140.82.112.3"])
            try await db.saveDNSAnswers([answer, both, onlyOld])
            let error = ProxyNodeError(deviceID: old.id, policy: "US", lineHash: "POLICY::1", at: Fixture.now, targetHost: "api.github.com", error: "Stream closed")
            var sameError = error
            sameError.deviceID = new.id
            sameError.lineHash = "US"
            var otherError = error
            otherError.targetHost = "github.com"
            try await db.saveProxyErrors([error, sameError, otherError])

            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult(merged: true, requestsMoved: 1, duplicatesDropped: 1))
            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            #expect(rows.count == 2 && rows.allSatisfy { $0.deviceID == new.id })
            let duplicate = try #require(rows.first { $0.key.surgeID == 1 })
            #expect(duplicate.timing == old1.timing && duplicate.entryMode == 40 && duplicate.endReason == "TCP error: Connection reset")
            #expect(duplicate.remoteIPSource == .ruleDNS && duplicate.remoteIPResolvedAt != nil, "the same address, so its source too")
            let moved = try #require(rows.first { $0.key.surgeID == 2 })
            #expect(moved.endReason == "Closed by client" && moved.originalPolicy == "Proxy")

            let answers = try await db.dnsAnswers(forHost: "api.github.com", from: nil, to: nil, scope: .all, limit: 10)
                + (try await db.dnsAnswers(forHost: "github.com", from: nil, to: nil, scope: .all, limit: 10))
            #expect(answers.count == 2 && answers.allSatisfy { $0.deviceID == new.id })
            let errors = try await db.proxyErrors(forHost: "api.github.com", from: nil, to: nil, scope: .all, limit: 10)
                + (try await db.proxyErrors(forHost: "github.com", from: nil, to: nil, scope: .all, limit: 10))
            #expect(errors.count == 2 && errors.allSatisfy { $0.deviceID == new.id })
            #expect(try await db.devices().map(\.id) == [new.id])
        }
    }

    /// An upsert the way builds before schema v4 write: their statements name none of v4's columns (a few of the
    /// older ones are enough here). An inserted row counts in `devices.row_count`, as their writes do.
    @discardableResult
    private static func olderBuildUpsert(_ db: PostgresDatabase, _ row: RequestRecord) async throws -> Int64 {
        let chain = try PostgresDatabase.jsonText(row.chain)
        let written = try await db.rows("""
            INSERT INTO requests AS r (device_id, surge_session, surge_id, started_at, method, host, remote_ip, app_id, chain, state, in_bytes)
            VALUES (\(row.deviceID), \(row.key.session), \(row.key.surgeID), \(row.startedAt), \(row.method), \(row.host), \(row.remoteIP)::inet,
                    \(row.appID), \(chain)::jsonb, \(row.state.rawValue), \(row.inBytes))
            ON CONFLICT (device_id, surge_session, surge_id) DO UPDATE SET
                remote_ip = COALESCE(excluded.remote_ip, r.remote_ip),
                state = CASE WHEN excluded.state = 'active' AND r.state <> 'active' THEN r.state ELSE excluded.state END,
                in_bytes = GREATEST(r.in_bytes, excluded.in_bytes),
                updated_at = now()
            RETURNING r.id, (r.xmax = 0) AS inserted
            """).first.map { row in
            let read = PostgresRowReader(row)
            return (id: try read("id", as: Int64.self), inserted: try read("inserted", as: Bool.self))
        }
        let result = try #require(written)
        if result.inserted { try await db.execute("UPDATE devices SET row_count = row_count + 1 WHERE id = \(row.deviceID)") }
        return result.id
    }

    /// A host source written the way builds before schema v5 write one: `host_sources` only, under the app that used the
    /// process last.
    private static func olderBuildTouchHostSource(_ db: PostgresDatabase, _ touch: HostSourceTouch) async throws {
        try await db.execute("""
            INSERT INTO host_sources AS s (kind, value, device_id, source_path, source_title, app_id, bundle_path, first_seen, last_seen, request_count)
            VALUES (\(touch.kind.rawValue), \(touch.value), \(touch.deviceID), \(touch.sourcePath), \(touch.sourceTitle), \(touch.appID),
                    \(touch.bundlePath), \(touch.seenAt), \(touch.seenAt), \(touch.requestDelta))
            ON CONFLICT (kind, value, device_id, source_path) DO UPDATE SET
                source_title = excluded.source_title,
                app_id = COALESCE(excluded.app_id, s.app_id),
                bundle_path = COALESCE(excluded.bundle_path, s.bundle_path),
                first_seen = LEAST(s.first_seen, excluded.first_seen),
                last_seen = GREATEST(s.last_seen, excluded.last_seen),
                request_count = s.request_count + excluded.request_count
            """)
    }

    // MARK: - Write path robustness

    @Test func writesForADeletedAppKeepTheirData() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let kept = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            let gone = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(kept)
            try await db.insertApp(gone)
            // Another Mac deletes the app while this one still attributes requests to it.
            try await db.deleteApp(gone.id)

            let link = ProcessLink(name: "Cursor", pid: 812, path: "/Applications/Cursor.app/Contents/MacOS/Cursor", startTime: Fixture.now)
            let processID = try #require(try await db.upsertProcessChain(deviceID: mac.id, chain: [link], appID: gone.id))
            var request = Fixture.request(device: mac.id, id: 1, host: "api2.cursor.sh")
            request.appID = gone.id
            request.chain = [link]
            var other = Fixture.request(device: mac.id, id: 2, host: "raycast.com")
            other.appID = kept.id
            #expect(try await db.upsertRequests([request, other]).count == 2)
            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            #expect(rows.first { $0.key.surgeID == 1 }?.appID == nil)
            #expect(rows.first { $0.key.surgeID == 2 }?.appID == kept.id)
            let processApp = try #require(try await db.rows("SELECT app_id FROM processes WHERE id = \(processID)").first)
            #expect(try PostgresRowReader(processApp)("app_id", as: UUID?.self) == nil)

            let created = try await db.insertAppHosts([Fixture.host(app: gone.id, "api2.cursor.sh"), Fixture.host(app: kept.id, "raycast.com")])
            #expect(created.map(\.appID) == [kept.id])
            try await db.touchAppHosts([Fixture.host(app: gone.id, "api2.cursor.sh")])
            try await db.touchHostSources([Fixture.source(.domain, "api2.cursor.sh", device: mac.id, app: gone.id)])
            #expect(try await db.inventory(kind: nil, search: "api2", scope: .all).first?.sources.map(\.appID) == [nil])
            let alerts = try await db.insertAlerts([
                Fixture.alert(device: mac.id, app: gone.id, value: "api2.cursor.sh"),
                Fixture.alert(device: mac.id, app: kept.id, value: "raycast.com"),
            ])
            #expect(alerts.map(\.appID) == [kept.id])
            try await db.setInstalled(appID: gone.id, deviceID: mac.id, installed: true)
            #expect(try await db.installs().isEmpty)
        }
    }

    @Test func alertsRetriedAfterALostReplyAreStoredOnce() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            let requestID = try #require(try await db.upsertRequests([Fixture.request(device: mac.id, id: 1)]).values.first)

            var alert = Fixture.alert(device: mac.id, app: app.id, value: "api2.cursor.sh")
            alert.requestRowID = requestID
            let first = try await db.insertAlerts([alert, alert])
            #expect(first.count == 1)
            // The same batch again (its commit's reply was lost): same row, no second notification.
            #expect(try await db.insertAlerts([alert]).map(\.id) == first.map(\.id))
            var later = alert
            later.createdAt = alert.createdAt.addingTimeInterval(1)
            let mixed = try await db.insertAlerts([later, alert])
            #expect(mixed.count == 2 && mixed[1].id == first[0].id && mixed[0].id != first[0].id)
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10).count == 2)

            // A request row removed in the meantime is unlinked instead of failing the insert.
            var orphan = Fixture.alert(device: mac.id, app: app.id, value: "x.cursor.sh")
            orphan.requestRowID = requestID + 1_000
            let stored = try #require(try await db.insertAlerts([orphan]).first)
            let listed = try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10)
            #expect(listed.contains { $0.id == stored.id && $0.requestRowID == nil })
        }
    }

    @Test func countingUpsertsAndClosingAnEndedSession() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            let mini = Fixture.device("Mac mini")
            try await db.upsertDevice(mac)
            try await db.upsertDevice(mini)
            let old = Fixture.session
            let new = Fixture.session + 60_000
            func request(_ device: DeviceID, _ session: Int64, _ id: Int64, _ state: RequestState = .active) -> RequestRecord {
                var row = Fixture.request(device: device, id: id)
                row.key.session = session
                row.state = state
                return row
            }

            let first = try await db.upsertRequestsCountingInserts([request(mac.id, old, 1), request(mac.id, old, 2), request(mini.id, old, 1)])
            #expect(first.inserted == 3 && first.ids.count == 3)
            var completed = request(mac.id, old, 3, .completed)
            completed.completedAt = Fixture.now.addingTimeInterval(-0.5)
            let second = try await db.upsertRequestsCountingInserts([request(mac.id, old, 1), completed, request(mac.id, new, 1)])
            #expect(second.inserted == 2 && second.ids.count == 3)
            #expect(second.ids[RequestKey(deviceID: mac.id, session: old, surgeID: 1)] == first.ids[RequestKey(deviceID: mac.id, session: old, surgeID: 1)])
            #expect(try await db.devices().first { $0.id == mac.id }?.rowCount == 4)

            let written = try await db.requestsWritten(after: .start, excluding: nil, limit: 10)
            let cursor = try #require(written.last.flatMap(RequestWriteCursor.init))
            func lastWrite(_ device: DeviceID, _ session: Int64, _ id: Int64) throws -> Date {
                try #require(written.first { $0.key == RequestKey(deviceID: device, session: session, surgeID: id) }?.writtenAt)
            }
            try await Task.sleep(for: .milliseconds(20))
            // Surge restarted (Tidemark noticed only later): the old session's active rows will never be updated
            // again. They ended after their last write, which is the closest known end.
            let restart = Date.now.addingTimeInterval(3_600)
            #expect(try await db.closeActiveRequests(deviceID: mac.id, before: new, at: restart) == 2)
            #expect(try await db.closeActiveRequests(deviceID: mac.id, before: new, at: restart) == 0)
            // A restart right after a row's last write bounds its end; a row cannot end before it started.
            var lateStart = request(mini.id, old, 2)
            lateStart.startedAt = Fixture.now.addingTimeInterval(5)
            try await db.upsertRequests([lateStart])
            let quickRestart = Fixture.now.addingTimeInterval(-0.5)
            #expect(try await db.closeActiveRequests(deviceID: mini.id, before: new, at: quickRestart) == 2)

            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            func row(_ device: DeviceID, _ session: Int64, _ id: Int64) -> RequestRecord? {
                rows.first { $0.key == RequestKey(deviceID: device, session: session, surgeID: id) }
            }
            for id: Int64 in [1, 2] {
                let closed = try #require(row(mac.id, old, id))
                #expect(closed.state == .completed)
                #expect(Fixture.close(try #require(closed.completedAt), try lastWrite(mac.id, old, id)))
            }
            #expect(Fixture.close(try #require(row(mac.id, old, 3)?.completedAt), try #require(completed.completedAt)))
            #expect(row(mac.id, new, 1)?.state == .active)
            #expect(Fixture.close(try #require(row(mini.id, old, 1)?.completedAt), quickRestart))
            #expect(Fixture.close(try #require(row(mini.id, old, 2)?.completedAt), lateStart.startedAt))
            // Other Macs pick the change up through their updated_at poll.
            let polled = try await db.requestsWritten(after: cursor, excluding: mini.id, limit: 10)
            #expect(Set(polled.map(\.key)) == [RequestKey(deviceID: mac.id, session: old, surgeID: 1), RequestKey(deviceID: mac.id, session: old, surgeID: 2)])
        }
    }

    // MARK: - Queries

    @Test func closingRequestsThatEndedWhileTidemarkWasAway() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            // Tidemark relaunches an hour later and lists Surge's active connections.
            let listedAt = Date.now.addingTimeInterval(3_600)
            var late = Fixture.request(device: mac.id, id: 4)
            late.startedAt = listedAt.addingTimeInterval(10)
            var otherSession = Fixture.request(device: mac.id, id: 5)
            otherSession.key.session = Fixture.session - 60_000
            try await db.upsertRequests([
                Fixture.request(device: mac.id, id: 1), Fixture.request(device: mac.id, id: 2),
                Fixture.request(device: mac.id, id: 3), late, otherSession,
            ])
            let lastWrite = try #require(try await db.requestsWritten(after: .start, excluding: nil, limit: 10).last?.writtenAt)
            // Surge still lists 1; 4 started after the listing; 5 belongs to another session.
            #expect(try await db.countVanishedRequests(deviceID: mac.id, session: Fixture.session, keeping: [1], startedBefore: listedAt) == 2)
            #expect(try await db.countVanishedRequests(deviceID: mac.id, session: Fixture.session, keeping: [], startedBefore: listedAt) == 3)
            #expect(try await db.closeVanishedRequests(deviceID: mac.id, session: Fixture.session, keeping: [1],
                                                       startedBefore: listedAt, at: listedAt) == 2)
            #expect(try await db.countVanishedRequests(deviceID: mac.id, session: Fixture.session, keeping: [1], startedBefore: listedAt) == 0)
            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            let states = Dictionary(uniqueKeysWithValues: rows.map { ($0.key.surgeID, $0.state) })
            #expect(states == [1: .active, 2: .completed, 3: .completed, 4: .active, 5: .active])
            // They ended while Tidemark was away, after its last write: not at the relaunch.
            for row in rows where row.state == .completed {
                #expect(Fixture.close(try #require(row.completedAt), lastWrite), "\(row.key.surgeID)")
            }
        }
    }

    @Test func searchesAndOtherMacPollsUseTheirIndexes() async throws {
        try await withTestDatabase { db in
            let mac = Fixture.device("MacBook Pro")
            try await db.upsertDevice(mac)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            var curl = Fixture.request(device: mac.id, id: 1, host: "github.com")
            curl.processPath = "/usr/bin/curl"
            try await db.upsertRequests([curl])

            /// The plan with only bitmap scans allowed: when no index serves the condition, PostgreSQL has to
            /// fall back to a (disabled) sequential scan.
            func plan(_ sql: PostgresDatabase.SQL) async throws -> String {
                try await db.withTransaction { connection in
                    _ = try await connection.query("SET LOCAL enable_seqscan = off", logger: PostgresDatabase.logger).collect()
                    _ = try await connection.query("SET LOCAL enable_indexscan = off", logger: PostgresDatabase.logger).collect()
                    return try await connection.query(sql.query, logger: PostgresDatabase.logger).collect()
                        .map { try $0.makeRandomAccess()[0].decode(String.self) }.joined(separator: "\n")
                }
            }
            var search = PostgresDatabase.SQL("EXPLAIN SELECT 1 FROM requests r")
            PostgresDatabase.appendFilters(RequestQuery(range: .all, search: "cursor"), window: .init(lower: nil), searchApps: [app.id], to: &search)
            let searchPlan = try await plan(search)
            #expect(searchPlan.contains("requests_search_trgm_idx") && searchPlan.contains("requests_app_started_idx"), "\(searchPlan)")
            #expect(!searchPlan.contains("Seq Scan"), "\(searchPlan)")
            var poll = PostgresDatabase.SQL("EXPLAIN ")
            let position = RequestWriteCursor(updatedAt: Date.now.addingTimeInterval(-5), rowID: 1)
            PostgresDatabase.appendRequestsWritten(after: position, excluding: mac.id, limit: 300, to: &poll)
            let pollPlan = try await plan(poll)
            #expect(pollPlan.contains("requests_updated_brin_idx") && !pollPlan.contains("Seq Scan"), "\(pollPlan)")

            // The indexed text joins columns with newlines; a term never matches across two of them.
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "github.com")).totalCount == 1)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "CURL")).totalCount == 1)
            #expect(try await db.queryRequests(RequestQuery(range: .all, search: "github.com\ncurl")).totalCount == 0)

            // Closing old sessions' and vanished requests reads only the few active rows, not the history.
            var history: [RequestRecord] = []
            for index in 0..<2_000 {
                var row = Fixture.request(device: mac.id, id: Int64(100 + index), host: "history.example.com")
                row.state = .completed
                history.append(row)
            }
            try await db.upsertRequests(history)
            try await db.execute("ANALYZE requests")
            var closeOld = PostgresDatabase.SQL("EXPLAIN ")
            PostgresDatabase.appendCloseActive(deviceID: mac.id, before: Fixture.session + 1, at: Fixture.now, to: &closeOld)
            let closeOldPlan = try await plan(closeOld)
            #expect(closeOldPlan.contains("requests_active_idx") && !closeOldPlan.contains("Seq Scan"), "\(closeOldPlan)")
            // The planner picks that index by itself too, with the statement's whole condition as its own.
            let chosen = try await db.rows(closeOld.query).map { try $0.makeRandomAccess()[0].decode(String.self) }
            #expect(chosen.contains { $0.contains("requests_active_idx") } && !chosen.contains { $0.contains("Seq Scan") }, "\(chosen)")
            #expect(chosen.contains { $0.contains("Index Cond") && $0.contains("device_id =") && $0.contains("surge_session <") }, "\(chosen)")
            var closeVanished = PostgresDatabase.SQL("EXPLAIN ")
            PostgresDatabase.appendCloseVanished(deviceID: mac.id, session: Fixture.session, keeping: [1], startedBefore: Fixture.now,
                                                 at: Fixture.now, to: &closeVanished)
            let closeVanishedPlan = try await plan(closeVanished)
            #expect(closeVanishedPlan.contains("requests_active_idx") && !closeVanishedPlan.contains("Seq Scan"), "\(closeVanishedPlan)")
        }
    }

    // MARK: - Merging devices

    @Test func mergingADeviceMovesEverythingAndDropsDuplicates() async throws {
        try await withTestDatabase { db in
            let old = Fixture.device("Noah’s Mac mini")
            var new = Fixture.device("Mac mini")
            new.createdAt = Fixture.now.addingTimeInterval(60)
            let other = Fixture.device("MacBook Pro")
            for device in [old, new, other] { try await db.upsertDevice(device) }
            let cursor = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            let raycast = Fixture.app("Raycast", path: "/Applications/Raycast.app")
            try await db.insertApp(cursor)
            try await db.insertApp(raycast)

            // Processes: both IDs recorded the same root process (a conflict); its child only under the old ID.
            let t = Fixture.now.addingTimeInterval(-600)
            let root = ProcessLink(name: "Cursor", pid: 812, path: "/Applications/Cursor.app/Contents/MacOS/Cursor", startTime: t)
            let child = ProcessLink(name: "node", pid: 1201, path: "/usr/local/bin/node", startTime: t.addingTimeInterval(3))
            let oldChild = try #require(try await db.upsertProcessChain(deviceID: old.id, chain: [root, child], appID: cursor.id))
            let newRoot = try #require(try await db.upsertProcessChain(deviceID: new.id, chain: [root], appID: nil))
            _ = try await db.upsertProcessChain(deviceID: other.id, chain: [root], appID: nil)

            // Requests: 1 and 3 only under the old ID; 2 under both (the new row knows less); 4 only under the new ID.
            var old1 = Fixture.request(device: old.id, id: 1, host: "registry.npmjs.org")
            old1.chain = [root, child]
            var old2 = Fixture.request(device: old.id, id: 2, host: "api2.cursor.sh")
            old2.chain = [root]
            old2.state = .completed
            old2.completedAt = Fixture.now
            old2.remoteIP = "104.18.19.125"
            old2.geo = GeoInfo(countryCode: "US", asn: 13335, organization: "Cloudflare, Inc.")
            old2.appID = cursor.id
            old2.isNew = true
            old2.inBytes = 4_096
            var old3 = Fixture.request(device: old.id, id: 3, host: "api3.cursor.sh")
            old3.chain = [root]
            var new2 = Fixture.request(device: new.id, id: 2, host: "api2.cursor.sh")
            new2.inBytes = 1_024
            let new4 = Fixture.request(device: new.id, id: 4, host: "example.org")
            // 5: the same request under both IDs, identical.
            let ids = try await db.upsertRequests([old1, old2, old3, new2, new4, Fixture.request(device: old.id, id: 5, host: "same.example"),
                                                   Fixture.request(device: new.id, id: 5, host: "same.example"), Fixture.request(device: other.id, id: 2)])
            let old2Row = try #require(ids[old2.key])
            let new2Row = try #require(ids[new2.key])
            func updatedAt() async throws -> [Int64: Date] {
                var updated: [Int64: Date] = [:]
                for row in try await db.rows("SELECT surge_id, updated_at FROM requests WHERE device_id <> \(other.id)") {
                    let read = PostgresRowReader(row)
                    updated[try read("surge_id", as: Int64.self)] = try read("updated_at", as: Date.self)
                }
                return updated
            }
            let writtenAt = try await updatedAt()

            // Everything else the old ID wrote.
            let alert = try #require(try await db.insertAlerts([
                AlertItem(id: 0, deviceID: old.id, appID: cursor.id, kind: .domain, scope: .host, value: "api2.cursor.sh", site: "cursor.sh",
                          host: "api2.cursor.sh", ip: nil, geo: nil, processName: "Cursor", isDirect: false, requestRowID: old2Row,
                          createdAt: Fixture.now, readAt: nil),
            ]).first)
            try await db.setInstalled(appID: cursor.id, deviceID: new.id, installed: false)
            try await db.setInstalled(appID: cursor.id, deviceID: old.id, installed: true)
            try await db.execute("UPDATE app_installs SET checked_at = now() + interval '1 hour' WHERE device_id = \(old.id)")
            try await db.setInstalled(appID: raycast.id, deviceID: old.id, installed: true)
            var earlierSource = Fixture.source(.domain, "github.com", device: old.id, app: cursor.id, path: "/usr/bin/git", title: "git (old)")
            earlierSource.seenAt = Fixture.now.addingTimeInterval(-3_600)
            earlierSource.requestDelta = 2
            let laterSource = Fixture.source(.domain, "github.com", device: new.id, app: nil, path: "/usr/bin/git", title: "git")
            try await db.touchHostSources([earlierSource, laterSource, Fixture.source(.domain, "example.org", device: old.id, app: nil)])
            try await db.saveProbeSession(ProbeSession(id: UUID(), deviceID: old.id, url: "https://github.com", host: "github.com", mode: .desktop,
                                                       startedAt: Fixture.now, endedAt: nil, steps: [], hosts: []))
            try await db.saveEgressSamples([EgressSample(policyPath: ["DIRECT"], ip: "203.0.113.7", location: nil, network: nil, latencyMs: 9,
                                                         isCurrent: true, checkedAt: Fixture.now, error: nil)], deviceID: old.id)
            try await db.insertEgressChange(EgressChange(id: 0, changedAt: Fixture.now, ip: "203.0.113.7", policyPath: ["DIRECT"], reason: "Surge restarted"),
                                            deviceID: old.id)
            var firstContact = Fixture.host(app: cursor.id, "api2.cursor.sh")
            firstContact.firstDeviceID = old.id
            _ = try await db.insertAppHosts([firstContact])

            // Two requests per transaction: the log moves in several batches.
            let merged = try await db.mergeDevice(old.id, into: new.id, batchSize: 2)
            #expect(merged == DeviceMergeResult(merged: true, requestsMoved: 2, duplicatesDropped: 2))

            let devices = try await db.devices()
            #expect(Set(devices.map(\.id)) == [new.id, other.id])
            let survivor = try #require(devices.first { $0.id == new.id })
            #expect(survivor.name == "Mac mini", "a Mac with rows of its own keeps its name")
            #expect(survivor.rowCount == 5)
            #expect(Fixture.close(survivor.createdAt, old.createdAt), "the Mac exists since its earlier ID")

            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            #expect(rows.count == 6)
            #expect(Set(rows.filter { $0.deviceID == new.id }.map(\.key.surgeID)) == [1, 2, 3, 4, 5])
            #expect(rows.allSatisfy { $0.deviceID != old.id })
            // Other Macs poll by `updated_at`: the duplicate the merge completed is newer; moved rows and a duplicate
            // that taught nothing are not.
            let updated = try await updatedAt()
            let completed = try #require(updated[2])
            #expect(completed > (try #require(writtenAt[2])))
            for id: Int64 in [1, 3, 4, 5] { #expect(updated[id] == writtenAt[id], "row \(id)") }
            let duplicate = try #require(rows.first { $0.key == new2.key })
            #expect(duplicate.rowID == new2Row, "the row it already had stays")
            #expect(duplicate.state == .completed && duplicate.completedAt.map { Fixture.close($0, Fixture.now) } == true)
            #expect(duplicate.remoteIP == "104.18.19.125" && duplicate.geo == old2.geo && duplicate.appID == cursor.id && duplicate.isNew)
            #expect(duplicate.inBytes == 4_096)

            // Requests link to the process of the new ID when both had it.
            let links = try await db.rows("SELECT surge_id, process_id FROM requests WHERE device_id = \(new.id) ORDER BY surge_id").map { row in
                let read = PostgresRowReader(row)
                return "\(try read("surge_id", as: Int64.self)):\(try read("process_id", as: Int64?.self).map(String.init) ?? "-")"
            }
            #expect(links == ["1:\(oldChild)", "2:\(newRoot)", "3:\(newRoot)", "4:-", "5:-"])
            let processes = try await db.rows("SELECT id, device_id, parent_id, app_id FROM processes WHERE device_id <> \(other.id) ORDER BY id").map { row in
                let read = PostgresRowReader(row)
                return (id: try read("id", as: Int64.self), device: try read("device_id", as: UUID.self), parent: try read("parent_id", as: Int64?.self),
                        app: try read("app_id", as: UUID?.self))
            }
            #expect(processes.map { $0.id } == [oldChild, newRoot].sorted())
            #expect(processes.allSatisfy { $0.device == new.id })
            #expect(processes.first { $0.id == oldChild }?.parent == newRoot)
            #expect(processes.first { $0.id == newRoot }?.app == cursor.id, "what only the old process knew")

            let alerts = try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10)
            #expect(alerts.map(\.id) == [alert.id])
            #expect(alerts.first?.deviceID == new.id && alerts.first?.requestRowID == new2Row)
            #expect(try await db.installs() == [cursor.id: [new.id: true], raycast.id: [new.id: true]], "the later check wins")
            let sources = try await db.rows("SELECT value, device_id, first_seen, last_seen, request_count, source_title FROM host_sources ORDER BY value")
                .map { row in
                    let read = PostgresRowReader(row)
                    return (value: try read("value", as: String.self), device: try read("device_id", as: UUID.self), first: try read("first_seen", as: Date.self),
                            last: try read("last_seen", as: Date.self), count: try read("request_count", as: Int64.self), title: try read("source_title", as: String.self))
                }
            #expect(sources.map { $0.value } == ["example.org", "github.com"])
            #expect(sources.allSatisfy { $0.device == new.id })
            let github = try #require(sources.last)
            #expect(Fixture.close(github.first, earlierSource.seenAt) && Fixture.close(github.last, laterSource.seenAt))
            #expect(github.count == 3 && github.title == "git")
            for table in ["probe_sessions", "egress_checks", "egress_changes"] {
                let owners = try await db.rows(PostgresQuery(unsafeSQL: "SELECT DISTINCT device_id FROM \(table)"))
                    .map { try PostgresRowReader($0)("device_id", as: UUID.self) }
                #expect(owners == [new.id], "\(table)")
            }
            #expect(try await db.appHosts(cursor.id, scope: .all).map(\.firstDeviceID) == [new.id])

            // Idempotent: nothing left to merge, and nothing changes.
            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult())
            #expect(try await db.mergeDevice(new.id, into: new.id) == DeviceMergeResult())
            #expect(try await db.mergeDevice(UUID(), into: new.id) == DeviceMergeResult())
            #expect(try await db.queryRequests(RequestQuery(range: .all)).rows.count == 6)
            #expect(try await db.devices().first { $0.id == new.id }?.rowCount == 5)
        }
    }

    @Test func aDeviceMergedIntoAFreshOrMissingRowKeepsItsName() async throws {
        try await withTestDatabase { db in
            // The new ID was registered moments ago under the computer's name: the name the user chose for the old one stays.
            let old = Fixture.device("Office Mac")
            var fresh = Fixture.device("Noah’s Mac mini")
            fresh.hue = 150
            try await db.upsertDevice(old)
            try await db.upsertDevice(fresh)
            try await db.upsertRequests([Fixture.request(device: old.id, id: 1)])
            #expect(try await db.mergeDevice(old.id, into: fresh.id).requestsMoved == 1)
            let renamed = try #require(try await db.devices().first)
            #expect(renamed.id == fresh.id && renamed.name == "Office Mac" && renamed.shortName == old.shortName)
            #expect(abs(renamed.hue - 150) < 0.001, "its own color")
            #expect(renamed.rowCount == 1)

            // Merged into an ID without a row: the row is created from the old one's.
            var studio = Fixture.device("Studio")
            studio.hue = 65
            studio.model = "Mac Studio · M2 Max"
            try await db.upsertDevice(studio)
            try await db.upsertRequests([Fixture.request(device: studio.id, id: 7), Fixture.request(device: studio.id, id: 8)])
            let missing = UUID()
            #expect(try await db.mergeDevice(studio.id, into: missing) == DeviceMergeResult(merged: true, requestsMoved: 2, duplicatesDropped: 0))
            let created = try #require(try await db.devices().first { $0.id == missing })
            #expect(created.name == "Studio" && created.model == studio.model && abs(created.hue - 65) < 0.001 && created.rowCount == 2)
            #expect(Fixture.close(created.createdAt, studio.createdAt))
            #expect(!(try await db.devices()).contains { $0.id == studio.id })
        }
    }

    @Test func aMergeThatStoppedHalfwayFinishesWhenItRunsAgain() async throws {
        try await withTestDatabase { db in
            let old = Fixture.device("Old ID")
            let new = Fixture.device("New ID")
            try await db.upsertDevice(old)
            try await db.upsertDevice(new)
            let app = Fixture.app("Cursor", path: "/Applications/Cursor.app")
            try await db.insertApp(app)
            try await db.upsertRequests((1...5).map { Fixture.request(device: old.id, id: $0) } + [Fixture.request(device: new.id, id: 5)])
            try await db.insertAlerts([Fixture.alert(device: old.id, app: app.id, value: "api2.cursor.sh")])

            // The last step fails: the requests moved, the old row and its alert are still there.
            try await db.execute(PostgresQuery(unsafeSQL: """
                CREATE FUNCTION tm_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'refused by the test'; END $$
                """))
            try await db.execute(PostgresQuery(unsafeSQL: "CREATE TRIGGER tm_refuse BEFORE UPDATE ON alerts FOR EACH ROW EXECUTE FUNCTION tm_refuse()"))
            await #expect(throws: DatabaseError.self) { try await db.mergeDevice(old.id, into: new.id, batchSize: 2, attempts: 1) }
            try await db.execute(PostgresQuery(unsafeSQL: "DROP TRIGGER tm_refuse ON alerts"))
            #expect(try await db.devices().contains { $0.id == old.id })
            #expect(try await db.queryRequests(RequestQuery(range: .all)).rows.allSatisfy { $0.deviceID == new.id })

            // Meanwhile the old ID wrote once more. Running again moves only what is left.
            var late = Fixture.request(device: old.id, id: 99, host: "late.example")
            late.key.session = Fixture.session + 1
            try await db.upsertRequests([late])
            let again = try await db.mergeDevice(old.id, into: new.id, batchSize: 2)
            #expect(again == DeviceMergeResult(merged: true, requestsMoved: 1, duplicatesDropped: 0))
            let rows = try await db.queryRequests(RequestQuery(range: .all)).rows
            #expect(rows.count == 6 && rows.allSatisfy { $0.deviceID == new.id })
            #expect(Set(rows.map(\.key.surgeID)) == [1, 2, 3, 4, 5, 99])
            #expect(try await db.devices().map(\.id) == [new.id])
            #expect(try await db.devices().first?.rowCount == 6)
            #expect(try await db.alerts(filter: .all, appID: nil, scope: .all, limit: 10).map(\.deviceID) == [new.id])
        }
    }

    @Test func aDeviceSomethingStillWritesUnderIsNeverMergedAway() async throws {
        try await withTestDatabase { db in
            let old = Fixture.device("Old ID")
            let new = Fixture.device("New ID")
            let remote = Fixture.device("Remote Surge")
            for device in [old, new, remote] { try await db.upsertDevice(device) }
            // A row an earlier version stored for a remote Surge; upserting the row again keeps that.
            try await db.execute("UPDATE devices SET is_remote = true WHERE id = \(remote.id)")
            try await db.upsertDevice(remote)
            try await db.upsertRequests((1...3).map { Fixture.request(device: old.id, id: $0) } + [Fixture.request(device: remote.id, id: 1)])

            // The old ID wrote moments ago: nothing moves.
            #expect(try await db.mergeDevice(old.id, into: new.id, idleFor: .seconds(60)) == DeviceMergeResult(refusal: .stillWriting))
            #expect(try await db.devices().contains { $0.id == old.id })
            #expect(try await db.queryRequests(RequestQuery(range: .all)).rows.filter { $0.deviceID == old.id }.count == 3)

            // A remote Surge is not a Mac: never merged, nor merged into.
            #expect(try await db.mergeDevice(remote.id, into: new.id) == DeviceMergeResult(refusal: .remoteSurge))
            #expect(try await db.mergeDevice(new.id, into: remote.id) == DeviceMergeResult(refusal: .remoteSurge))

            // Idle for an hour, but it writes again once the merge began (a trigger stands in for the other writer): the
            // merge stops, and the old ID stays.
            try await db.execute("UPDATE devices SET last_write_at = now() - interval '1 hour' WHERE id = \(old.id)")
            try await db.execute(PostgresQuery(unsafeSQL: """
                CREATE FUNCTION tm_touch() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN UPDATE devices SET last_write_at = now() WHERE id = '\(old.id.uuidString)'; RETURN NULL; END $$
                """))
            try await db.execute(PostgresQuery(unsafeSQL: "CREATE TRIGGER tm_touch AFTER UPDATE ON requests FOR EACH STATEMENT EXECUTE FUNCTION tm_touch()"))
            let interrupted = try await db.mergeDevice(old.id, into: new.id, idleFor: .seconds(60), batchSize: 1)
            #expect(interrupted == DeviceMergeResult(merged: false, requestsMoved: 1, duplicatesDropped: 0, refusal: .stillWriting))
            #expect(try await db.devices().contains { $0.id == old.id })
            try await db.execute(PostgresQuery(unsafeSQL: "DROP TRIGGER tm_touch ON requests"))

            // Once it stopped writing, the merge finishes.
            try await db.execute("UPDATE devices SET last_write_at = now() - interval '1 hour' WHERE id = \(old.id)")
            #expect(try await db.mergeDevice(old.id, into: new.id, idleFor: .seconds(60))
                    == DeviceMergeResult(merged: true, requestsMoved: 2, duplicatesDropped: 0))
            #expect(Set(try await db.devices().map(\.id)) == [new.id, remote.id])
        }
    }

    @Test func aMergeGivesWayToARowCaptureHolds() async throws {
        try await withTestDatabase { db in
            let old = Fixture.device("Old ID")
            let new = Fixture.device("New ID")
            try await db.upsertDevice(old)
            try await db.upsertDevice(new)
            let ids = try await db.upsertRequests([Fixture.request(device: old.id, id: 1), Fixture.request(device: new.id, id: 1),
                                                   Fixture.request(device: old.id, id: 2)])
            let held = try #require(ids[RequestKey(deviceID: new.id, session: Fixture.session, surgeID: 1)])

            // Capture is rewriting the row the merge would complete, and holds it for a while.
            let locked = AsyncStream<Void>.makeStream()
            let writer = Task {
                try await db.withTransaction(on: .writer) { connection in
                    _ = try await connection.query("SELECT id FROM requests WHERE id = \(held) FOR UPDATE", logger: PostgresDatabase.logger).collect()
                    locked.continuation.yield()
                    _ = try await connection.query("SELECT pg_sleep(4)", logger: PostgresDatabase.logger).collect()
                }
            }
            var signals = locked.stream.makeAsyncIterator()
            _ = await signals.next()
            let started = ContinuousClock.now
            let attempt = try await DatabaseWait.result(within: .seconds(10)) { try await db.mergeDevice(old.id, into: new.id, batchSize: 10, attempts: 1) }
            #expect(throws: DatabaseError.self) { try attempt.get() }
            #expect(started.duration(to: .now) < .seconds(3), "the merge waits less than capture would before giving up")
            #expect(try await db.queryRequests(RequestQuery(range: .all)).rows.filter { $0.deviceID == old.id }.count == 2, "its batch rolled back")

            try await writer.value
            #expect(try await db.mergeDevice(old.id, into: new.id) == DeviceMergeResult(merged: true, requestsMoved: 1, duplicatesDropped: 1))
        }
    }

    @Test func aMacsOtherIDsShareItsSurgeSessionsOrProcesses() async throws {
        try await withTestDatabase { db in
            func device(_ name: String, minutes: Double) -> Device {
                var device = Fixture.device(name)
                device.createdAt = Fixture.now.addingTimeInterval(minutes * 60)
                return device
            }
            let mac = device("This Mac", minutes: 0)
            let earlier = device("Earlier ID", minutes: 1)
            let current = device("Current Surge session", minutes: 2)
            let processes = device("Same processes", minutes: 3)
            let oneProcess = device("One process", minutes: 4)
            let remote = device("Remote Surge", minutes: 5)
            let other = device("Other Mac", minutes: 6)
            for device in [mac, earlier, current, processes, oneProcess, remote, other] { try await db.upsertDevice(device) }
            // A row an earlier version stored for a remote Surge.
            try await db.execute("UPDATE devices SET is_remote = true WHERE id = \(remote.id)")
            func request(_ device: Device, session: Int64) -> RequestRecord {
                var row = Fixture.request(device: device.id, id: 1)
                row.key.session = session
                return row
            }
            try await db.upsertRequests([
                request(mac, session: 1_000), request(mac, session: 2_000), request(earlier, session: 2_000), request(current, session: 3_000),
                request(remote, session: 1_000), request(other, session: 4_000), request(processes, session: 5_000), request(oneProcess, session: 6_000),
            ])
            let t = Fixture.now.addingTimeInterval(-3_600)
            let raycast = ProcessLink(name: "Raycast", pid: 540, path: "/Applications/Raycast.app/Contents/MacOS/Raycast", startTime: t)
            let node = ProcessLink(name: "node", pid: 1388, path: "/usr/local/bin/node", startTime: t.addingTimeInterval(5))
            _ = try await db.upsertProcessChain(deviceID: mac.id, chain: [raycast, node], appID: nil)
            _ = try await db.upsertProcessChain(deviceID: processes.id, chain: [raycast, node], appID: nil)
            _ = try await db.upsertProcessChain(deviceID: oneProcess.id, chain: [raycast], appID: nil)
            // The same PID started a millisecond later is another process.
            var later = node
            later.startTime = t.addingTimeInterval(5.001)
            _ = try await db.upsertProcessChain(deviceID: other.id, chain: [raycast, later], appID: nil)

            #expect(try await db.devicesSharingHistory(with: mac.id, sessions: [3_000]) == [earlier.id, current.id, processes.id])
            #expect(try await db.devicesSharingHistory(with: mac.id, sessions: []) == [earlier.id, processes.id])
            #expect(try await db.devicesSharingHistory(with: UUID(), sessions: []) == [])
        }
    }

    // MARK: - Harness

    /// The storage parameters of an index of the test schema (`pg_class.reloptions`).
    /// The processes `hostProcesses` lists under a domain of the app: name, requests and the ages of their first and last
    /// sighting in seconds (`node 7 600-60`).
    private func listed(_ db: PostgresDatabase, _ domain: String, _ app: AppID) async throws -> [String] {
        try await db.hostProcesses(kind: .domain, value: domain, appID: app, scope: .all).map { process in
            "\(process.name) \(process.requestCount) \(Self.age(process.firstSeen))-\(Self.age(process.lastSeen))"
        }
    }

    /// Every row `hostProcesses` reads for a domain of the app, with its origin (`node 5 shared`), sorted.
    private func origins(_ db: PostgresDatabase, _ domain: String, _ app: AppID) async throws -> [String] {
        try await db.hostProcessSightings(kind: .domain, value: domain, appID: app).map { "\($0.title) \($0.requestCount) \($0.origin)" }.sorted()
    }

    /// Every `app_host_sources` row: app, value, title and requests, sorted.
    private func appHostSources(_ db: PostgresDatabase) async throws -> [String] {
        try await db.rows("SELECT app_id, value, source_title, request_count FROM app_host_sources").map { row in
            let read = PostgresRowReader(row)
            return "\(try read("app_id", as: UUID.self)) \(try read("value", as: String.self)) \(try read("source_title", as: String.self)) "
                + "\(try read("request_count", as: Int64.self))"
        }.sorted()
    }

    /// Whole seconds before `Fixture.now`.
    private static func age(_ date: Date) -> Int { Int(Fixture.now.timeIntervalSince(date).rounded()) }

    private func indexOptions(_ db: PostgresDatabase, _ name: String) async throws -> [String] {
        try await db.rows("""
            SELECT COALESCE(c.reloptions, '{}') AS options FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(db.schema) AND c.relname = \(name)
            """).first.map { try PostgresRowReader($0)("options", as: [String].self) } ?? []
    }

    /// Every index of the test schema → whether it is valid.
    private func indexes(_ db: PostgresDatabase) async throws -> [String: Bool] {
        try await db.rows("""
            SELECT c.relname AS name, i.indisvalid AS valid FROM pg_index i
            JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(db.schema)
            """).reduce(into: [String: Bool]()) { result, row in
            let read = PostgresRowReader(row)
            result[try read("name", as: String.self)] = try read("valid", as: Bool.self)
        }
    }

    /// What `operation` threw (nil when it returned), or `CaptureTimeoutError` when it did not end within `limit`:
    /// a call that hangs fails its test instead of holding up the suite.
    private static func failure(within limit: Duration, _ operation: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
        do {
            try await CaptureTimeout.unstructured(limit, operation)
            return nil
        } catch {
            return error
        }
    }

    /// Runs `body` against a freshly migrated `tm_test_<8 hex>` schema (up to migration `version`, all of
    /// them when nil) and always drops it afterwards.
    fileprivate func withTestDatabase(upTo version: Int? = nil, _ body: (PostgresDatabase) async throws -> Void) async throws {
        let url = try #require(Self.databaseURL)
        let schema = "tm_test_" + String(format: "%08x", UInt32.random(in: .min ... .max))
        let db = PostgresDatabase(url: url, schema: schema)
        try await db.connect()

        var failure: (any Error)?
        do {
            try await db.migrate(upTo: version)
            try await body(db)
        } catch {
            failure = error
        }

        var dropError: (any Error)?
        for _ in 0..<3 {
            do {
                try await Self.dropTestSchema(db)
                dropError = nil
                break
            } catch {
                dropError = error
            }
        }
        let leftover = try await db.rows("SELECT count(*) AS n FROM pg_namespace WHERE nspname = \(schema)")
            .first.map { try PostgresRowReader($0)("n", as: Int.self) }
        #expect(leftover == 0, "schema \(schema) was not dropped")
        await db.shutdown()

        if let failure { throw failure }
        if let dropError { throw dropError }
    }

    private static func dropTestSchema(_ db: PostgresDatabase) async throws {
        // Never drop anything but a throwaway test schema.
        precondition(db.schema.hasPrefix("tm_test_") && PostgresDatabase.isValidSchemaName(db.schema))
        try await db.execute(PostgresQuery(unsafeSQL: "DROP SCHEMA IF EXISTS \(db.quotedSchema) CASCADE"))
    }
}

/// `TIDEMARK_TEST_DATABASE_URL`, or nil when unset (the suite is then skipped).
private let liveDatabaseURL: String? = {
    let value = ProcessInfo.processInfo.environment["TIDEMARK_TEST_DATABASE_URL"]?.trimmingCharacters(in: .whitespaces)
    return value?.isEmpty == false ? value : nil
}()

/// PostgresNIO declares a `PostgresDatabase` protocol too; this file imports both modules.
private typealias PostgresDatabase = Tidemark.PostgresDatabase

/// Work that goes on when its task is cancelled, like decoding rows between two statements.
private func busy(milliseconds: Int) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { continuation.resume() }
    }
}

/// Waits with a deadline: a call that never returns fails its test at once instead of hanging the whole run (Swift
/// Testing has no time limit by default, and awaiting a call ignores cancellation).
private enum DatabaseWait {
    struct StillRunning: Error, CustomStringConvertible {
        let timeout: Duration
        var description: String { "Still running after \(timeout)." }
    }

    /// What `work` returned or threw. Throws `StillRunning` when it has not finished within `timeout`; it is then
    /// left to finish in the background.
    static func result<T: Sendable>(within timeout: Duration = .seconds(10), _ work: @escaping @Sendable () async throws -> T) async throws -> Result<T, any Error> {
        let result = await CaptureTimeout.value(within: timeout) { () async -> Result<T, any Error>? in
            do { return .success(try await work()) } catch { return .failure(error) }
        }
        guard let result else { throw StillRunning(timeout: timeout) }
        return result
    }
}

/// Test data builders. Times are whole milliseconds so they survive PostgreSQL's microsecond precision.
private enum Fixture {
    static let now = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 * 1_000).rounded() / 1_000)
    static let session: Int64 = 1_761_300_000_000

    static func close(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 0.001 }

    static func device(_ name: String) -> Device {
        Device(id: UUID(), name: name, model: nil, shortName: Device.shortName(for: name), hue: 240,
               rowCount: 0, lastWriteAt: nil, createdAt: now)
    }

    static func app(_ name: String, path: String) -> MonitoredApp {
        MonitoredApp(id: UUID(), name: name, path: path, bundleID: nil, tileLetter: String(name.prefix(1)), tileHue: 210.5,
                     includeChildren: true, alertRule: .anyHost, alertNewIP: true, archivedAt: nil, createdAt: now)
    }

    static func request(device: DeviceID, id: Int64, host: String = "api.github.com") -> RequestRecord {
        RequestRecord(
            key: RequestKey(deviceID: device, session: session, surgeID: id), rowID: nil, startedAt: now.addingTimeInterval(-1),
            setupCompletedAt: nil, completedAt: nil, method: "HTTPS", host: host, port: nil, url: nil, remoteIP: nil, remoteAddress: nil,
            geo: nil, policyPath: [], rule: nil, state: .active, inBytes: 0, outBytes: 0, pid: nil, processPath: nil, bundlePath: nil,
            chain: [], appID: nil, localAddress: nil, interface: nil, notes: [], isNew: false, writtenAt: nil, probeSessionID: nil
        )
    }

    static func host(app: AppID, _ value: String, kind: HostKind = .domain, firstSeen: Date = now) -> AppHost {
        AppHost(appID: app, kind: kind, value: value, site: kind == .domain ? NaiveSiteClassifier().site(for: value) : nil,
                firstSeen: firstSeen, lastSeen: firstSeen, requestCount: 1, processName: "proc", policy: nil, geo: nil,
                isDirect: false, hosts: [])
    }

    static func source(_ kind: HostKind, _ value: String, device: DeviceID, app: AppID?, path: String = "/usr/bin/curl", title: String = "curl",
                       at seconds: TimeInterval = 0, requests: Int64 = 1) -> HostSourceTouch {
        HostSourceTouch(kind: kind, value: value, deviceID: device, sourcePath: path, sourceTitle: title, appID: app,
                        bundlePath: nil, seenAt: now.addingTimeInterval(seconds), requestDelta: requests, geo: nil)
    }

    static func alert(device: DeviceID, app: AppID, value: String) -> AlertItem {
        AlertItem(id: 0, deviceID: device, appID: app, kind: .domain, scope: .site, value: value, site: NaiveSiteClassifier().site(for: value),
                  host: value, ip: nil, geo: nil, processName: "node", isDirect: false, requestRowID: nil, createdAt: now, readAt: nil)
    }
}

/// `TIDEMARK_BACKFILL_ROWS`: how many `host_sources` rows `SchemaBackfillMeasurement` builds, or nil (skipped).
private let backfillRows: Int? = ProcessInfo.processInfo.environment["TIDEMARK_BACKFILL_ROWS"].flatMap { Int($0) }

/// Schema v5's copy of `host_sources`, measured on request (`TIDEMARK_BACKFILL_ROWS`, e.g. 1000000) in a throwaway schema:
/// how long upgrading from v4 takes, and how long writes like capture's (on the writer pool, a `devices` update and a
/// `host_sources` upsert in one transaction, about 20 a second) wait meanwhile; then the same copy as one statement in the
/// transaction that creates the table, for comparison. Prints its figures.
@Suite(.serialized, .enabled(if: liveDatabaseURL != nil && backfillRows != nil, "Set TIDEMARK_BACKFILL_ROWS to measure"), .timeLimit(.minutes(30)))
struct SchemaBackfillMeasurement {
    @Test func copiesHostSourcesWithoutHoldingCaptureUp() async throws {
        let rows = try #require(backfillRows)
        try await DatabaseLiveTests().withTestDatabase(upTo: 4) { db in
            let macs = (0..<3).map { Fixture.device("Mac \($0)") }
            for mac in macs { try await db.upsertDevice(mac) }
            let apps = (0..<20).map { Fixture.app("App \($0)", path: "/Applications/App \($0).app") }
            for app in apps { try await db.insertApp(app) }
            // Three Macs, 41 processes, two rows in three with one of the apps.
            let macIDs = macs.map { "'\($0.id)'::uuid" }.joined(separator: ", ")
            let appIDs = apps.map { "'\($0.id)'::uuid" }.joined(separator: ", ")
            try await db.execute(PostgresQuery(unsafeSQL: """
                INSERT INTO host_sources (kind, value, device_id, source_path, source_title, app_id, first_seen, last_seen, request_count)
                SELECT CASE WHEN i % 2 = 0 THEN 'domain' ELSE 'ip' END,
                       CASE WHEN i % 2 = 0 THEN 'svc' || (i / 6) || '.example' || (i % 97) || '.com'
                            ELSE '10.' || (i / 65536) % 256 || '.' || (i / 256) % 256 || '.' || i % 256 END,
                       (ARRAY[\(macIDs)])[1 + i % 3], '/usr/local/bin/tool' || (i % 41), 'tool' || (i % 41),
                       CASE WHEN i % 3 = 0 THEN NULL ELSE (ARRAY[\(appIDs)])[1 + i % 20] END,
                       now() - interval '30 days' + (i % 1000) * interval '1 minute', now() - (i % 1000) * interval '1 second', 1 + i % 50
                FROM generate_series(1, \(rows)) AS i
                ON CONFLICT DO NOTHING
                """), statementTimeout: .seconds(1_800))
            try await db.execute("ANALYZE host_sources")
            let stored = try await db.rows("""
                SELECT count(*) AS n, count(app_id) AS linked, pg_size_pretty(pg_total_relation_size('host_sources')) AS size FROM host_sources
                """).first.map { row in
                let read = PostgresRowReader(row)
                return (rows: try read("n", as: Int.self), linked: try read("linked", as: Int.self), size: try read("size", as: String.self))
            }
            let table = try #require(stored)

            let upgrade = try await Self.whileCaptureWrites(db, device: macs[0].id) { _ = try await db.migrate() }
            let copied = try await db.rows("SELECT count(*) AS n, pg_size_pretty(pg_total_relation_size('app_host_sources')) AS size FROM app_host_sources")
                .first.map { row in (rows: try PostgresRowReader(row)("n", as: Int.self), size: try PostgresRowReader(row)("size", as: String.self)) }
            #expect(copied?.rows == table.linked)

            // The same copy as one statement, in the transaction that creates the table.
            let single = try await Self.whileCaptureWrites(db, device: macs[0].id) {
                try await db.withTransaction(statementTimeout: .seconds(1_800)) { connection in
                    for statement in [
                        """
                        CREATE TABLE app_host_sources_single (LIKE app_host_sources INCLUDING ALL,
                            FOREIGN KEY (app_id) REFERENCES apps(id) ON DELETE CASCADE, FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE)
                        """,
                        """
                        INSERT INTO app_host_sources_single (app_id, kind, value, device_id, source_path, source_title, first_seen, last_seen,
                                                             request_count, bundle_path, backfilled)
                        SELECT app_id, kind, value, device_id, source_path, source_title, first_seen, last_seen, request_count, bundle_path, true
                        FROM host_sources WHERE app_id IS NOT NULL
                        """,
                    ] {
                        try await connection.query(PostgresQuery(unsafeSQL: statement), logger: PostgresDatabase.logger)
                    }
                }
            }
            let batches = table.rows / (Schema.migrations.last?.backfill?.batchSize ?? 1) + 1
            print("""
                v5 backfill: host_sources \(table.rows) rows (\(table.linked) with an app, \(table.size)); app_host_sources \(copied?.rows ?? -1) rows \
                (\(copied?.size ?? "?")).
                  migrate() v4 to v5 in \(batches) batches: \(upgrade.took); capture-like writes: \(upgrade.writes), the slowest \(upgrade.slowest), \
                \(upgrade.failures) failed.
                  one statement in the creating transaction: \(single.took); capture-like writes: \(single.writes), the slowest \(single.slowest), \
                \(single.failures) failed.
                """)
        }
    }

    struct Measured {
        var took: Duration
        var writes: Int
        var slowest: Duration
        var failures: Int
    }

    /// Runs `work` while a task writes like capture every 50 ms, and reports how long it took and how the writes fared.
    private static func whileCaptureWrites(_ db: PostgresDatabase, device: DeviceID, _ work: () async throws -> Void) async throws -> Measured {
        final class Flag: Sendable {
            private let value = Atomic(false)
            var isSet: Bool { value.load(ordering: .acquiring) }
            func set() { value.store(true, ordering: .releasing) }
        }
        let clock = ContinuousClock()
        let stop = Flag()
        let writer = Task { () -> (writes: Int, slowest: Duration, failures: Int) in
            var (writes, slowest, failures) = (0, Duration.zero, 0)
            while !stop.isSet {
                let started = clock.now
                do {
                    try await db.withTransaction(on: .writer) { connection in
                        _ = try await connection.query("UPDATE devices SET row_count = row_count + 1, last_write_at = now() WHERE id = \(device)",
                                                       logger: PostgresDatabase.logger).collect()
                        _ = try await connection.query("""
                            INSERT INTO host_sources AS s (kind, value, device_id, source_path, source_title, first_seen, last_seen, request_count)
                            VALUES ('domain', 'capture.example.com', \(device), '/usr/bin/curl', 'curl', now(), now(), 1)
                            ON CONFLICT (kind, value, device_id, source_path) DO UPDATE SET last_seen = excluded.last_seen,
                                request_count = s.request_count + 1
                            """, logger: PostgresDatabase.logger).collect()
                    }
                    writes += 1
                } catch {
                    failures += 1
                }
                slowest = max(slowest, started.duration(to: clock.now))
                try? await Task.sleep(for: .milliseconds(50))
            }
            return (writes, slowest, failures)
        }
        try await Task.sleep(for: .milliseconds(200))
        let started = clock.now
        do {
            try await work()
        } catch {
            stop.set()
            _ = await writer.value
            throw error
        }
        let took = started.duration(to: clock.now)
        stop.set()
        let written = await writer.value
        return Measured(took: took, writes: written.writes, slowest: written.slowest, failures: written.failures)
    }
}
