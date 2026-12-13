import AppKit
import ApplicationServices
import SQLite3
import SwiftUI
import XCTest
@testable import ClipboardAssistant

final class DatabaseRecoveryTests: XCTestCase {
    private let secret = "clipboard-body-must-not-leak"

    override func tearDown() {
        DatabaseRecovery.relocate = { try FileManager.default.moveItem(at: $0, to: $1) }
        DatabaseRecovery.markIncomplete = { FileManager.default.createFile(atPath: $0.path, contents: Data()) }
        super.tearDown()
    }

    func testHealthyDatabaseStaysInPlace() throws {
        let directory = try makeDirectory()
        do {
            _ = try HistoryStore(directory: directory)
        }
        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("corrupt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertEqual(try HistoryStore(directory: directory).fetchAll().count, 0)
    }

    func testCorruptDatabaseIsQuarantinedAndPayloadSurvivesRecovery() throws {
        let directory = try makeDirectory()
        let itemID = UUID().uuidString
        let payload = directory.appendingPathComponent("payloads/\(itemID)")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(secret.utf8).write(to: payload.appendingPathComponent("body.txt"))
        try Data("wal".utf8).write(to: directory.appendingPathComponent("history.db-wal"))
        try Data("shm".utf8).write(to: directory.appendingPathComponent("history.db-shm"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        try Data("thumb".utf8).write(to: directory.appendingPathComponent("thumbs/keep.jpg"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("staging"), withIntermediateDirectories: true)
        try Data("stage".utf8).write(to: directory.appendingPathComponent("staging/job"))
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))

        try DatabaseRecovery.prepare(directory: directory, now: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try HistoryStore(directory: directory)
        try store.recoverArchives()
        XCTAssertEqual(try store.fetchAll().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.path))

        let kept = try quarantineDirectory(in: directory).appendingPathComponent("payloads/\(itemID)/body.txt")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), secret)
        let archived = try Data(contentsOf: quarantineDirectory(in: directory).appendingPathComponent("history.db"))
        XCTAssertEqual(archived, original)
        let quarantined = try quarantineDirectory(in: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantined.appendingPathComponent("history.db-wal").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantined.appendingPathComponent("history.db-shm").path))
        XCTAssertEqual(try Data(contentsOf: quarantined.appendingPathComponent("thumbs/keep.jpg")), Data("thumb".utf8))
        XCTAssertEqual(try Data(contentsOf: quarantined.appendingPathComponent("staging/job")), Data("stage".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("thumbs/keep.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("staging/job").path))
        let notice = try notice(in: directory)
        XCTAssertEqual(notice.folder, try quarantineDirectory(in: directory).lastPathComponent)
        XCTAssertFalse(notice.resetAt.isEmpty)
        XCTAssertFalse(notice.folder.contains("/"))
    }

    func testFailedMoveRollsBackWithoutNoticeOrNewDatabase() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        let payload = directory.appendingPathComponent("payloads/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(secret.utf8).write(to: payload.appendingPathComponent("body.txt"))
        var calls = 0
        DatabaseRecovery.relocate = { source, destination in
            calls += 1
            if calls == 2 { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.moveItem(at: source, to: destination)
        }

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("quarantine"))
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payload.appendingPathComponent("body.txt").path))
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertFalse(incompleteExists(in: directory))
    }

    func testFailedRollbackLeavesIncompleteAndBlocksTheNextPrepare() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("payloads/keep"), withIntermediateDirectories: true)
        var calls = 0
        DatabaseRecovery.relocate = { source, destination in
            calls += 1
            if calls == 1 {
                try FileManager.default.moveItem(at: source, to: destination)
                return
            }
            throw CocoaError(.fileWriteUnknown)
        }

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory))
        XCTAssertTrue(incompleteExists(in: directory))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))

        DatabaseRecovery.relocate = { try FileManager.default.moveItem(at: $0, to: $1) }
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
    }

    func testFutureVersionIsNotQuarantined() throws {
        let directory = try makeDirectory()
        do {
            let store = try HistoryStore(directory: directory)
            try store.database.execute("PRAGMA user_version = 5")
        }
        var moved = false
        DatabaseRecovery.relocate = { _, _ in moved = true }
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? SnippetError, .futureVersion)
        }
        XCTAssertFalse(moved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("corrupt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
    }

    @MainActor
    func testDiagnosticsReportResetWithoutClipboardText() throws {
        let directory = try makeDirectory()
        let itemID = UUID().uuidString
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("payloads/\(itemID)"), withIntermediateDirectories: true)
        try Data(secret.utf8).write(to: directory.appendingPathComponent("payloads/\(itemID)/body.txt"))
        try Data("not-a-database".utf8).write(to: directory.appendingPathComponent("history.db"))
        try DatabaseRecovery.prepare(directory: directory)
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let model = AppModel(store: try HistoryStore(directory: directory), settings: settings)
        model.hotkeys = FakeGlobalHotkeys()
        model.start()
        model.monitor.stop()

        let data = try XCTUnwrap(model.diagnosticsJSON())
        let json = String(decoding: data, as: UTF8.self)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["databaseReset"] as? Bool, true)
        XCTAssertFalse(json.contains(secret))
        XCTAssertTrue(model.databaseResetNotice)

        model.banner = AppModel.databaseResetMessage
        model.dismissDatabaseReset()
        XCTAssertFalse(model.databaseResetNotice)
        XCTAssertNil(model.banner)
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))
        model.databaseResetNotice = true
        model.banner = "其他提示"
        XCTAssertTrue(DatabaseRecovery.removeNotice(directory: directory))
        model.dismissDatabaseReset()
        XCTAssertFalse(model.databaseResetNotice)
        XCTAssertEqual(model.banner, "其他提示")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try quarantineDirectory(in: directory).path))
        let cleared = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(model.diagnosticsJSON())) as? [String: Any])
        XCTAssertEqual(cleared["databaseReset"] as? Bool, false)
    }

    func testMissingDatabaseIsLeftForHistoryStore() throws {
        let directory = try makeDirectory()
        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("corrupt").path))
        XCTAssertTrue(DatabaseRecovery.removeNotice(directory: directory))
    }

    func testDirectoryShapedDatabaseIsNotQuarantined() throws {
        let directory = try makeDirectory()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("history.db"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("unavailable"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))
    }

    func testQuarantineRootFailureLeavesTheDatabaseInPlace() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        try original.write(to: directory.appendingPathComponent("corrupt"))
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))
    }

    func testNoticeWriteFailureLeavesIncompleteAndBlocksReplacement() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("corrupt/notice.json"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("quarantine"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertTrue(incompleteExists(in: directory))
        XCTAssertEqual(try Data(contentsOf: try quarantineDirectory(in: directory).appendingPathComponent("history.db")), original)
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
    }

    func testHalfMovedDatabaseIsNotTreatedAsFirstLaunch() throws {
        let directory = try makeDirectory()
        let folder = directory.appendingPathComponent("corrupt/20261214-120000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not-a-database".utf8).write(to: folder.appendingPathComponent("history.db"))
        FileManager.default.createFile(atPath: folder.appendingPathComponent("incomplete").path, contents: Data())

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.db")), Data("not-a-database".utf8))
    }

    func testFinishedQuarantineClearsALeftoverMarker() throws {
        let directory = try makeDirectory()
        let folder = directory.appendingPathComponent("corrupt/20261214-120000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appendingPathComponent("history.db"))
        FileManager.default.createFile(atPath: folder.appendingPathComponent("incomplete").path, contents: Data())
        try JSONEncoder().encode(DatabaseRecovery.Notice(resetAt: "2026-12-14T00:00:00Z", folder: "20261214-120000"))
            .write(to: directory.appendingPathComponent("corrupt/notice.json"))

        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertFalse(incompleteExists(in: directory))
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.db")), Data("kept".utf8))
    }

    func testIncompleteBlocksWhileTheDatabaseRemains() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        let folder = directory.appendingPathComponent("corrupt/20261214-120000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("incomplete").path, contents: Data())
        try JSONEncoder().encode(DatabaseRecovery.Notice(resetAt: "2026-12-14T00:00:00Z", folder: "20261214-120000"))
            .write(to: directory.appendingPathComponent("corrupt/notice.json"))

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
        XCTAssertTrue(incompleteExists(in: directory))
    }

    func testInvalidNoticeDoesNotClearAnIncompleteMarker() throws {
        let unreadable = try makeDirectory()
        try plantIncomplete(in: unreadable)
        let noticeURL = unreadable.appendingPathComponent("corrupt/notice.json")
        try JSONEncoder().encode(DatabaseRecovery.Notice(resetAt: "2026-12-14T00:00:00Z", folder: "kept")).write(to: noticeURL)
        XCTAssertEqual(chmod(noticeURL.path, 0), 0)
        defer { _ = chmod(noticeURL.path, 0o644) }
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: unreadable)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertEqual(chmod(noticeURL.path, 0o644), 0)
        XCTAssertTrue(incompleteExists(in: unreadable))

        let broken = try makeDirectory()
        try plantIncomplete(in: broken)
        try Data("nope".utf8).write(to: broken.appendingPathComponent("corrupt/notice.json"))
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: broken)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }

        let escaped = try makeDirectory()
        try plantIncomplete(in: escaped)
        try JSONEncoder().encode(DatabaseRecovery.Notice(resetAt: "2026-12-14T00:00:00Z", folder: "../kept"))
            .write(to: escaped.appendingPathComponent("corrupt/notice.json"))
        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: escaped)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.appendingPathComponent("history.db").path))
    }

    func testMarkerCreationFailureLeavesTheDatabaseInPlace() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        DatabaseRecovery.markIncomplete = { _ in false }

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("quarantine"))
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.db")), original)
        XCTAssertFalse(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertFalse(incompleteExists(in: directory))
    }

    func testQuarantineStopsWhenTheMarkerCannotBeDeleted() throws {
        let directory = try makeDirectory()
        let original = Data("not-a-database".utf8)
        try original.write(to: directory.appendingPathComponent("history.db"))
        let locked = LockedFolder()
        DatabaseRecovery.relocate = { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
            if source.lastPathComponent == "history.db" {
                locked.url = destination.deletingLastPathComponent()
                _ = chmod(locked.url?.path ?? "", 0o555)
            }
        }
        defer {
            if let url = locked.url { _ = chmod(url.path, 0o755) }
        }

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("quarantine"))
        }
        let folder = try XCTUnwrap(locked.url)
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertTrue(incompleteExists(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.db")), original)

        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertFalse(incompleteExists(in: directory))
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
    }

    func testLeftoverMarkerThatCannotBeRemovedStillBlocks() throws {
        let directory = try makeDirectory()
        let folder = directory.appendingPathComponent("corrupt/20261214-120000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("incomplete").path, contents: Data())
        try JSONEncoder().encode(DatabaseRecovery.Notice(resetAt: "2026-12-14T00:00:00Z", folder: "20261214-120000"))
            .write(to: directory.appendingPathComponent("corrupt/notice.json"))
        XCTAssertEqual(chmod(folder.path, 0o555), 0)
        defer { _ = chmod(folder.path, 0o755) }

        XCTAssertThrowsError(try DatabaseRecovery.prepare(directory: directory)) { error in
            XCTAssertEqual(error as? StoreError, .open("incomplete quarantine"))
        }
        XCTAssertTrue(incompleteExists(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.db").path))
    }

    func testQuarantineFolderNameSkipsOccupiedNames() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let base = folderName(for: now)
        XCTAssertEqual(DatabaseRecovery.quarantineFolderName(now: now) { $0 == base || $0 == "\(base)-2" }, "\(base)-3")

        let directory = try makeDirectory()
        try Data("not-a-database".utf8).write(to: directory.appendingPathComponent("history.db"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("corrupt/\(base)"), withIntermediateDirectories: true)
        try DatabaseRecovery.prepare(directory: directory, now: now)
        XCTAssertEqual(try notice(in: directory).folder, "\(base)-2")
    }

    func testTruncatedDatabaseIsQuarantined() throws {
        let directory = try makeDirectory()
        do {
            _ = try HistoryStore(directory: directory)
        }
        let url = directory.appendingPathComponent("history.db")
        let header = try Data(contentsOf: url).prefix(128)
        try header.write(to: url)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("history.db-wal"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("history.db-shm"))
        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertEqual(try HistoryStore(directory: directory).fetchAll().count, 0)
        XCTAssertEqual(try Data(contentsOf: try quarantineDirectory(in: directory).appendingPathComponent("history.db")), header)
    }

    func testBrokenSchemaQuarantinesWhenQuickCheckCannotBePrepared() throws {
        let directory = try makeDirectory()
        let database = directory.appendingPathComponent("history.db")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            database.path,
            "CREATE TABLE t(x); PRAGMA writable_schema=ON; UPDATE sqlite_master SET sql='CREATE TABLE t(x' WHERE name='t';"
        ]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        try DatabaseRecovery.prepare(directory: directory)
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertFalse(incompleteExists(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try quarantineDirectory(in: directory).appendingPathComponent("history.db").path))
    }

    func testInspectionClassifiesEveryOpenAndPragmaResult() {
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_CORRUPT, version: nil, check: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_NOTADB, version: nil, check: nil), .corrupt(SQLITE_NOTADB))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_CANTOPEN, version: nil, check: nil), .unavailable)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .corrupt(SQLITE_CORRUPT), check: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .failed, check: .text("ok")), .unavailable)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .text("5"), check: .text("ok")), .unavailable)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: nil, check: .text("ok")), .unavailable)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(5), check: .text("malformed")), .futureVersion)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(4), check: .text(" ok ")), .healthy)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(0), check: .text("*** malformed")), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(1), check: .integer(0)), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(1), check: .corrupt(SQLITE_NOTADB)), .corrupt(SQLITE_NOTADB))
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(1), check: .failed), .unavailable)
        XCTAssertEqual(DatabaseRecovery.interpretInspection(openCode: SQLITE_OK, version: .integer(1), check: nil), .unavailable)

        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_CORRUPT, stepCode: SQLITE_OK, columnType: SQLITE_NULL, integer: 0, text: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_NOTADB, stepCode: SQLITE_OK, columnType: SQLITE_NULL, integer: 0, text: nil), .corrupt(SQLITE_NOTADB))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_BUSY, stepCode: SQLITE_OK, columnType: SQLITE_NULL, integer: 0, text: nil), .failed)
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_CORRUPT, columnType: SQLITE_NULL, integer: 0, text: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_NOTADB, columnType: SQLITE_NULL, integer: 0, text: nil), .corrupt(SQLITE_NOTADB))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_DONE, columnType: SQLITE_NULL, integer: 0, text: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_BUSY, columnType: SQLITE_NULL, integer: 0, text: nil), .failed)
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_ROW, columnType: SQLITE_INTEGER, integer: 4, text: nil), .integer(4))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_ROW, columnType: SQLITE_TEXT, integer: 0, text: nil), .corrupt(SQLITE_CORRUPT))
        XCTAssertEqual(DatabaseRecovery.pragmaValue(prepareCode: SQLITE_OK, stepCode: SQLITE_ROW, columnType: SQLITE_TEXT, integer: 0, text: "ok"), .text("ok"))
    }

    @MainActor
    func testDismissKeepsTheNoticeWhenTheFileCannotBeRemoved() throws {
        let directory = try makeDirectory()
        try Data("not-a-database".utf8).write(to: directory.appendingPathComponent("history.db"))
        try DatabaseRecovery.prepare(directory: directory)
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let model = AppModel(store: try HistoryStore(directory: directory), settings: settings)
        model.hotkeys = FakeGlobalHotkeys()
        model.start()
        model.monitor.stop()
        let corrupt = directory.appendingPathComponent("corrupt")
        XCTAssertEqual(chmod(corrupt.path, 0o555), 0)
        defer { _ = chmod(corrupt.path, 0o755) }
        model.dismissDatabaseReset()
        XCTAssertTrue(model.databaseResetNotice)
        XCTAssertTrue(DatabaseRecovery.hasNotice(in: directory))
        XCTAssertEqual(chmod(corrupt.path, 0o755), 0)
        model.dismissDatabaseReset()
        XCTAssertFalse(model.databaseResetNotice)
    }

    @MainActor
    func testRecoveryNoticeRendersAndDismissesFromThePanelAndAboutPage() throws {
        let directory = try makeDirectory()
        try Data("not-a-database".utf8).write(to: directory.appendingPathComponent("history.db"))
        try DatabaseRecovery.prepare(directory: directory)
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let model = AppModel(store: try HistoryStore(directory: directory), settings: settings)
        model.hotkeys = FakeGlobalHotkeys()
        model.start()
        model.monitor.stop()

        let history = render(HistoryPanelView().environmentObject(model))
        defer {
            history.orderOut(nil)
            history.contentViewController = nil
        }
        XCTAssertTrue(pressButton(titled: L10n.text("知道了", "OK"), in: history))
        XCTAssertFalse(model.databaseResetNotice)

        let aboutDirectory = try makeDirectory()
        try Data("not-a-database".utf8).write(to: aboutDirectory.appendingPathComponent("history.db"))
        try DatabaseRecovery.prepare(directory: aboutDirectory)
        let aboutModel = AppModel(store: try HistoryStore(directory: aboutDirectory), settings: settings)
        aboutModel.hotkeys = FakeGlobalHotkeys()
        aboutModel.start()
        aboutModel.monitor.stop()
        let about = render(SettingsView(initialTab: .about).environmentObject(aboutModel))
        defer {
            about.orderOut(nil)
            about.contentViewController = nil
        }
        XCTAssertTrue(pressButton(titled: L10n.text("知道了", "OK"), in: about))
        XCTAssertFalse(aboutModel.databaseResetNotice)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func quarantineDirectory(in directory: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("corrupt"),
            includingPropertiesForKeys: nil
        )
        let folders = entries.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        if let database = folders.first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("history.db").path)
        }) {
            return database
        }
        return try XCTUnwrap(folders.first)
    }

    private func folderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    @MainActor
    private func render<V: View>(_ view: V) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = NSHostingController(rootView: view)
        window.level = NSWindow.Level(rawValue: 2002)
        window.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor
    private func pressButton(titled title: String, in window: NSWindow) -> Bool {
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var seen: Set<Int> = []
        for button in accessibleButtons(element, seen: &seen) where accessibleTitle(button) == title {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            _ = window
            return true
        }
        return false
    }

    private func accessibleButtons(_ element: AXUIElement, seen: inout Set<Int>) -> [AXUIElement] {
        let identity = Int(CFHash(element))
        guard seen.insert(identity).inserted else { return [] }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        let children = value as? [AXUIElement] ?? []
        var buttons: [AXUIElement] = []
        for child in children {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role)
            if (role as? String) == (kAXButtonRole as String) {
                buttons.append(child)
            }
            buttons.append(contentsOf: accessibleButtons(child, seen: &seen))
        }
        return buttons
    }

    private func accessibleTitle(_ element: AXUIElement) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
        if let title = value as? String, !title.isEmpty { return title }
        var description: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &description)
        return description as? String ?? ""
    }

    private func notice(in directory: URL) throws -> DatabaseRecovery.Notice {
        let data = try Data(contentsOf: directory.appendingPathComponent("corrupt/notice.json"))
        return try JSONDecoder().decode(DatabaseRecovery.Notice.self, from: data)
    }

    private func plantIncomplete(in directory: URL) throws {
        let folder = directory.appendingPathComponent("corrupt/20261214-120000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("incomplete").path, contents: Data())
    }

    private final class LockedFolder {
        var url: URL?
    }

    private func incompleteExists(in directory: URL) -> Bool {
        let root = directory.appendingPathComponent("corrupt")
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return false
        }
        return entries.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("incomplete").path) }
    }
}
