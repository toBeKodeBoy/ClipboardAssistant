import Foundation
import SQLite3

/**
 * 启动前检查历史库是否损坏。
 *
 * 检查连接在移动文件前关闭。只读打开会把截断或缺少 WAL 的库当成暂时不可用，应用会一直无法启动，因此这里用可读写连接完成判定。损坏时先写下 incomplete，再把数据库和负载移到 corrupt/，
 * 写完通知并删掉标记后交给 HistoryStore 建空库。标记还在时不把缺库当成首次启动。不读取损坏文件里的历史或片段。日志只记结果码。
 *
 * @author toBeKodeBoy
 * @date 2026/12/14
 */
enum DatabaseRecovery {
    /**
     * 关于页和主面板使用的重置通知。
     *
     * folder 只是隔离目录名，不是绝对路径。
     */
    struct Notice: Codable, Equatable {
        var resetAt: String
        var folder: String
    }

    /**
     * 移动一个文件或目录。测试可换成会失败的实现。
     */
    static var relocate: (URL, URL) throws -> Void = { source, destination in
        try FileManager.default.moveItem(at: source, to: destination)
    }

    /**
     * 在隔离目录里创建 incomplete。测试可换成失败的实现。
     */
    static var markIncomplete: (URL) -> Bool = { url in
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }

    /**
     * 在打开 HistoryStore 之前检查目录。
     *
     * 没有数据库时直接返回。发现未完成的隔离、未来版本或非损坏错误时抛出，不建新库。
     * 隔离已经写好合法通知、只剩标记时，删掉标记后继续。
     *
     * @param directory 应用支持目录
     * @param now 这次隔离目录名和通知时间
     * @param fileManager 文件系统
     * @throws StoreError.open 隔离未完成、移动失败或通知写失败
     * @throws SnippetError.futureVersion 数据库版本高于当前应用
     */
    static func prepare(directory: URL, now: Date = Date(), fileManager: FileManager = .default) throws {
        let root = directory.appendingPathComponent("corrupt", isDirectory: true)
        if let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
           entries.contains(where: { fileManager.fileExists(atPath: $0.appendingPathComponent("incomplete").path) }) {
            try finishOrBlockIncomplete(directory: directory, entries: entries, fileManager: fileManager)
        }
        let database = directory.appendingPathComponent("history.db")
        guard fileManager.fileExists(atPath: database.path) else { return }
        switch inspect(path: database.path) {
        case .healthy:
            return
        case .futureVersion:
            throw SnippetError.futureVersion
        case .corrupt(let code):
            try quarantine(directory: directory, now: now, fileManager: fileManager)
            AppLog.store.error("quarantined code=\(code)")
        case .unavailable:
            throw StoreError.open("unavailable")
        }
    }

    /**
     * 通知文件是否还在。
     *
     * @param directory 应用支持目录
     * @param fileManager 文件系统
     * @return 存在 corrupt/notice.json 时返回 true
     */
    static func hasNotice(in directory: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: noticeURL(in: directory).path)
    }

    /**
     * 删掉重置通知，保留隔离目录。
     *
     * 文件本来就不存在也算成功。删除失败时返回 false，调用方应留下提示。
     *
     * @param directory 应用支持目录
     * @param fileManager 文件系统
     * @return 通知已经不在时返回 true
     */
    @discardableResult
    static func removeNotice(directory: URL, fileManager: FileManager = .default) -> Bool {
        let url = noticeURL(in: directory)
        guard fileManager.fileExists(atPath: url.path) else { return true }
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    /**
     * 把打开结果、版本和 quick_check 收成一种检查结论。
     *
     * 只有损坏码或非 ok 的检查结果才隔离。忙、权限和未来版本都不隔离。
     *
     * @param openCode sqlite3_open_v2 的结果码
     * @param version 读到的 user_version；打开失败时为空
     * @param check quick_check 的结果；版本高于当前应用时为空
     * @return 健康、未来版本、损坏或暂时不可用
     */
    static func interpretInspection(openCode: Int32, version: PragmaValue?, check: PragmaValue?) -> Inspection {
        if openCode == SQLITE_CORRUPT || openCode == SQLITE_NOTADB {
            return .corrupt(openCode)
        }
        guard openCode == SQLITE_OK else {
            return .unavailable
        }
        switch version {
        case .corrupt(let value):
            return .corrupt(value)
        case .failed:
            return .unavailable
        case .integer(let value) where value > 4:
            return .futureVersion
        case .integer:
            break
        case .text:
            return .unavailable
        case nil:
            return .unavailable
        }
        switch check {
        case .text(let value) where value.trimmingCharacters(in: .whitespacesAndNewlines) == "ok":
            return .healthy
        case .text, .integer:
            return .corrupt(SQLITE_CORRUPT)
        case .corrupt(let value):
            return .corrupt(value)
        case .failed, nil:
            return .unavailable
        }
    }

    /**
     * 把一条 PRAGMA 的结果码和列值收成版本或检查结果。
     *
     * 不保留 quick_check 的页详情，调用方只能看到损坏或失败。
     *
     * @param prepareCode sqlite3_prepare_v2 的结果码
     * @param stepCode sqlite3_step 的结果码；准备失败时忽略
     * @param columnType 第一列的 sqlite 类型
     * @param integer 第一列的整数值
     * @param text 第一列的文本
     * @return 整数、文本、损坏码或失败
     */
    static func pragmaValue(
        prepareCode: Int32,
        stepCode: Int32,
        columnType: Int32,
        integer: Int64,
        text: String?
    ) -> PragmaValue {
        if prepareCode == SQLITE_CORRUPT || prepareCode == SQLITE_NOTADB {
            return .corrupt(prepareCode)
        }
        guard prepareCode == SQLITE_OK else {
            return .failed
        }
        if stepCode == SQLITE_CORRUPT || stepCode == SQLITE_NOTADB {
            return .corrupt(stepCode)
        }
        guard stepCode == SQLITE_ROW else {
            if stepCode == SQLITE_DONE { return .corrupt(SQLITE_CORRUPT) }
            return .failed
        }
        if columnType == SQLITE_INTEGER {
            return .integer(integer)
        }
        guard let text else {
            return .corrupt(SQLITE_CORRUPT)
        }
        return .text(text)
    }

    /**
     * 选择不与已有目录冲突的隔离目录名。
     *
     * @param now 用来生成 yyyyMMdd-HHmmss 的时间
     * @param exists 该目录名是否已经占用
     * @return 可用的目录名
     */
    static func quarantineFolderName(now: Date, exists: (String) -> Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = formatter.string(from: now)
        var name = base
        var suffix = 2
        while exists(name) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        return name
    }

    private static let movableNames = [
        "history.db-wal",
        "history.db-shm",
        "payloads",
        "thumbs",
        "staging",
        "history.db"
    ]

    enum Inspection: Equatable {
        case healthy
        case futureVersion
        case corrupt(Int32)
        case unavailable
    }

    enum PragmaValue: Equatable {
        case integer(Int64)
        case text(String)
        case corrupt(Int32)
        case failed
    }

    /**
     * 用一次短连接读取版本并做 quick_check，然后关闭。
     *
     * 不打开创建标志，避免把缺失文件建成空库。版本高于 4 时不再做 quick_check。
     */
    private static func inspect(path: String) -> Inspection {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { sqlite3_close(db) }
        guard code == SQLITE_OK else {
            return interpretInspection(openCode: code, version: .failed, check: nil)
        }
        sqlite3_busy_timeout(db, 2_000)
        let version = pragma(db, "PRAGMA user_version")
        let check: PragmaValue?
        if case .integer(let value) = version, value <= 4 {
            check = pragma(db, "PRAGMA quick_check(1)")
        } else {
            check = nil
        }
        return interpretInspection(openCode: code, version: version, check: check)
    }

    /**
     * 执行一条只返回一列的 PRAGMA。
     *
     * @param db 已打开的短连接
     * @param sql PRAGMA 语句
     * @return 整数值、文本、损坏码或其它失败
     */
    private static func pragma(_ db: OpaquePointer?, _ sql: String) -> PragmaValue {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK else {
            return pragmaValue(prepareCode: prepared, stepCode: prepared, columnType: SQLITE_NULL, integer: 0, text: nil)
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            return pragmaValue(prepareCode: prepared, stepCode: step, columnType: SQLITE_NULL, integer: 0, text: nil)
        }
        let columnType = sqlite3_column_type(statement, 0)
        let integer = sqlite3_column_int64(statement, 0)
        let text = sqlite3_column_text(statement, 0).map { String(cString: $0) }
        return pragmaValue(prepareCode: prepared, stepCode: step, columnType: columnType, integer: integer, text: text)
    }

    /**
     * 把库和负载移进带时间的隔离目录，成功后再写通知。
     *
     * 移动前先写 incomplete。移动失败时按相反顺序移回。移回、通知或标记删除失败则留下 incomplete，调用方不得建新库。
     */
    private static func quarantine(directory: URL, now: Date, fileManager: FileManager) throws {
        let root = directory.appendingPathComponent("corrupt", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = quarantineFolderName(now: now) { candidate in
            fileManager.fileExists(atPath: root.appendingPathComponent(candidate).path)
        }
        let destination = root.appendingPathComponent(folder, isDirectory: true)
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("incomplete")
        guard markIncomplete(marker) else {
            try? fileManager.removeItem(at: destination)
            throw StoreError.open("quarantine")
        }
        var moved: [(URL, URL)] = []
        do {
            for name in movableNames {
                let source = directory.appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else { continue }
                let target = destination.appendingPathComponent(name, isDirectory: isDirectory.boolValue)
                try relocate(source, target)
                moved.append((source, target))
            }
        } catch {
            rollback(moved, destination: destination, fileManager: fileManager)
            throw StoreError.open("quarantine")
        }
        do {
            try writeNotice(directory: directory, folder: folder, now: now)
            try fileManager.removeItem(at: marker)
        } catch {
            throw StoreError.open("quarantine")
        }
    }

    /**
     * 标记还在时决定是收尾还是拒绝启动。
     *
     * 原位已经没有数据库，且通知是合法文件时，删掉标记并继续。否则视为移到一半。
     *
     * @param directory 应用支持目录
     * @param entries corrupt 目录的直接子项
     * @param fileManager 文件系统
     * @throws StoreError.open 隔离未完成或标记删不掉
     */
    private static func finishOrBlockIncomplete(directory: URL, entries: [URL], fileManager: FileManager) throws {
        let database = directory.appendingPathComponent("history.db")
        guard !fileManager.fileExists(atPath: database.path), validNotice(in: directory, fileManager: fileManager) else {
            throw StoreError.open("incomplete quarantine")
        }
        for entry in entries {
            let marker = entry.appendingPathComponent("incomplete")
            guard fileManager.fileExists(atPath: marker.path) else { continue }
            do {
                try fileManager.removeItem(at: marker)
            } catch {
                throw StoreError.open("incomplete quarantine")
            }
        }
    }

    /**
     * 通知是否是可读取的合法文件。
     *
     * 目录、坏 JSON，以及空目录名或含 `/`、`..` 的目录名都不算完成。
     *
     * @param directory 应用支持目录
     * @param fileManager 文件系统
     * @return 可以交给界面显示时返回 true
     */
    private static func validNotice(in directory: URL, fileManager: FileManager) -> Bool {
        let url = noticeURL(in: directory)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        guard !isDirectory.boolValue else { return false }
        guard let data = try? Data(contentsOf: url) else { return false }
        guard let notice = try? JSONDecoder().decode(Notice.self, from: data) else { return false }
        return !notice.folder.isEmpty && !notice.folder.contains("/") && !notice.folder.contains("..")
    }

    /**
     * 把已经移走的项目按相反顺序移回。
     *
     * 任一移回失败就留下 incomplete，已经移回的文件不再删掉。
     *
     * @param moved 已成功移动的原路径和目标路径
     * @param destination 这次隔离目录
     * @param fileManager 文件系统
     */
    private static func rollback(_ moved: [(URL, URL)], destination: URL, fileManager: FileManager) {
        var rollbackFailed = false
        for (source, target) in moved.reversed() {
            do {
                try relocate(target, source)
            } catch {
                rollbackFailed = true
            }
        }
        if rollbackFailed {
            fileManager.createFile(atPath: destination.appendingPathComponent("incomplete").path, contents: Data())
        } else {
            try? fileManager.removeItem(at: destination)
        }
    }

    private static func writeNotice(directory: URL, folder: String, now: Date) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        let notice = Notice(resetAt: formatter.string(from: now), folder: folder)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(notice).write(to: noticeURL(in: directory), options: .atomic)
    }

    private static func noticeURL(in directory: URL) -> URL {
        directory.appendingPathComponent("corrupt/notice.json")
    }
}
