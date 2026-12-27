import Foundation
import CoreFoundation
import Darwin

func douyinError(_ text: String) -> NSError {
    NSError(domain: "DouyinGlass", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
}

enum DouyinCacheMode: String, Sendable { case indexed, cleared, inconsistent, absent }

struct DouyinSnapshot: Sendable {
    let container: String
    let encoding: String
    let flags: [String: Bool]
    let enabled: Bool
    let cacheReady: Bool
    let canRestore: Bool
    let usesStartupSnapshotOnly: Bool
    let cacheMode: DouyinCacheMode
    var antiReset = false
    var rocksDetail = ""
}

private struct DouyinRecord: Equatable {
    let domain: String
    let storageType: Int64
    let data: Data?
}

private final class DouyinDatabase {
    static let canonicalDomain = "com.aweme.AWEStorage.foundation"
    static let guardPrefix = "ga_douyin_guard_v1_"
    var handle: OpaquePointer?

    init(_ path: String, write: Bool) throws {
        let status = sqlite3_open_v2(path, &handle, write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY, nil)
        guard status == SQLITE_OK else { let text = failure(); sqlite3_close(handle); handle = nil; throw text }
        sqlite3_busy_timeout(handle, 1500)
    }
    deinit { sqlite3_close(handle) }
    func failure() -> NSError { douyinError(GL("抖音数据库操作失败：") + String(cString: sqlite3_errmsg(handle))) }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func text(_ st: OpaquePointer?, _ col: Int32) -> String {
        guard let st, let pointer = sqlite3_column_text(st, col) else { return "" }
        return String(cString: pointer)
    }
    private func blob(_ st: OpaquePointer?, _ col: Int32, key: String, type: Int64, allowsPlaceholder: Bool) throws -> Data? {
        guard let st else { throw failure() }
        let columnType = sqlite3_column_type(st, col)
        if allowsPlaceholder && type == 0 && columnType == SQLITE_NULL {
            // 抖音/TikTok 可将 Libra 缓存迁移到 chunk，留下 TYPE=0、DATA=NULL 的占位记录。
            return nil
        }
        guard columnType == SQLITE_BLOB else {
            throw douyinError(GL("抖音配置记录 DATA 类型异常（\(key)，TYPE=\(type)，SQLite 类型=\(columnType)），未修改。"))
        }
        let count = Int(sqlite3_column_bytes(st, col))
        guard count > 0, count <= 64 * 1024 * 1024, let bytes = sqlite3_column_blob(st, col) else {
            throw douyinError(GL("抖音配置记录为空或过大（\(key)），未修改。"))
        }
        return Data(bytes: bytes, count: count)
    }

    /// 先按 `com.aweme.AWEStorage.foundation` 域查找，找不到再跨域兜底。
    func findRecord(_ key: String, allowsPlaceholder: Bool = false) throws -> DouyinRecord? {
        var statement: OpaquePointer?
        let sql = "SELECT DOMAIN,TYPE,DATA FROM UNIFYTABLE WHERE KEY=? ORDER BY CASE WHEN DOMAIN='\(Self.canonicalDomain)' THEN 0 ELSE 1 END, DOMAIN LIMIT 2"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK else { throw failure() }
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw failure() }
        let domain = text(statement, 0)
        let type = sqlite3_column_int64(statement, 1)
        let data = try blob(statement, 2, key: key, type: type, allowsPlaceholder: allowsPlaceholder)
        let next = sqlite3_step(statement)
        if next == SQLITE_ROW {
            if domain != Self.canonicalDomain { throw douyinError(GL("抖音配置记录不唯一（\(key)），已停止操作。")) }
        } else if next != SQLITE_DONE { throw failure() }
        return DouyinRecord(domain: domain, storageType: type, data: data)
    }

    func record(_ key: String, allowsPlaceholder: Bool = false) throws -> DouyinRecord {
        guard let record = try findRecord(key, allowsPlaceholder: allowsPlaceholder) else {
            throw douyinError(GL("抖音配置记录不存在（\(key)），请先启动抖音一次并完全退出。"))
        }
        return record
    }

    func read(_ key: String) throws -> Data {
        guard let data = try record(key).data else {
            throw douyinError(GL("抖音配置记录 DATA 为空（\(key)），未修改。"))
        }
        return data
    }

    func update(_ data: Data, key: String, domain: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "UPDATE UNIFYTABLE SET DATA=? WHERE DOMAIN=? AND KEY=?", -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let status = data.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(data.count), transient) }
        guard status == SQLITE_OK,
              sqlite3_bind_text(statement, 2, domain, -1, transient) == SQLITE_OK,
              sqlite3_bind_text(statement, 3, key, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE,
              sqlite3_changes(handle) == 1 else { throw failure() }
    }

    /// 找不到 AB 记录时给出的只读诊断：表清单、总行数、域分布、疑似 AB/设置候选键。
    func diagnostics() throws -> String {
        var lines: [String] = []
        var statement: OpaquePointer?
        var tables: [String] = []
        if sqlite3_prepare_v2(handle, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let table = text(statement, 0)
                var count: Int64 = 0
                var countStatement: OpaquePointer?
                let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
                if sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM \"\(escaped)\"", -1, &countStatement, nil) == SQLITE_OK,
                   sqlite3_step(countStatement) == SQLITE_ROW {
                    count = sqlite3_column_int64(countStatement, 0)
                }
                sqlite3_finalize(countStatement)
                tables.append("\(table):\(count)")
            }
        }
        sqlite3_finalize(statement)
        statement = nil
        lines.append(GL("表：") + (tables.isEmpty ? GL("无") : tables.joined(separator: " ")))
        var total = 0
        if sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM UNIFYTABLE", -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW { total = Int(sqlite3_column_int64(statement, 0)) }
        }
        sqlite3_finalize(statement)
        lines.append(GL("库内共 \(total) 行"))
        statement = nil
        if sqlite3_prepare_v2(handle, "SELECT DOMAIN, COUNT(*) FROM UNIFYTABLE GROUP BY DOMAIN ORDER BY COUNT(*) DESC LIMIT 8", -1, &statement, nil) == SQLITE_OK {
            var domains: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                domains.append("\(text(statement, 0)):\(sqlite3_column_int64(statement, 1))")
            }
            if !domains.isEmpty { lines.append(GL("域：") + domains.joined(separator: " / ")) }
        }
        sqlite3_finalize(statement)
        statement = nil
        let sql = "SELECT DOMAIN,KEY,TYPE,LENGTH(DATA) FROM UNIFYTABLE WHERE KEY LIKE '%abtest%' OR KEY LIKE '%ab_test%' OR KEY LIKE '%libra%' OR KEY LIKE '%settings%' OR KEY LIKE '%persist%' OR KEY LIKE '%groupData%' OR KEY LIKE '%experiment%' OR KEY LIKE '%expt%' ORDER BY KEY LIMIT 16"
        if sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK {
            var rows: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append("\(text(statement, 0)) | \(text(statement, 1)) | type=\(sqlite3_column_int64(statement, 2)) len=\(sqlite3_column_int64(statement, 3))")
            }
            lines.append(GL("候选键：") + (rows.isEmpty ? GL("无") : "\n" + rows.joined(separator: "\n")))
        }
        sqlite3_finalize(statement)
        return lines.joined(separator: "\n")
    }

    // 只管理本模块创建的三个触发器，保护整条启动快照。
    func guardDefinitions() throws -> [String: String] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'ga_douyin_guard_v1_*'", -1, &st, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(st) }
        var result: [String: String] = [:]
        var code = sqlite3_step(st)
        while code == SQLITE_ROW {
            guard let name = sqlite3_column_text(st, 0), let sql = sqlite3_column_text(st, 1) else { throw failure() }
            result[String(cString: name)] = String(cString: sql)
            code = sqlite3_step(st)
        }
        guard code == SQLITE_DONE else { throw failure() }
        return result
    }
    static var expectedGuards: [String: String] {
        Dictionary(uniqueKeysWithValues: ["INSERT", "UPDATE", "DELETE"].map { op in
            let side = op == "INSERT" ? "NEW" : "OLD"
            let name = guardPrefix + op.lowercased()
            let sql = "CREATE TRIGGER \(name) BEFORE \(op) ON UNIFYTABLE WHEN \(side).KEY='com.aweme.abtestManager.persistDataKey' BEGIN SELECT RAISE(IGNORE); END"
            return (name, sql)
        })
    }
    func guardEnabled() throws -> Bool {
        let definitions = try guardDefinitions()
        guard definitions.allSatisfy({ Self.expectedGuards[$0.key] == $0.value }) else {
            throw douyinError(GL("抖音防还原触发器结构不匹配，未修改。"))
        }
        guard definitions.isEmpty || definitions.count == 3 else { throw douyinError(GL("抖音防还原触发器不完整，请先关闭防还原。")) }
        return definitions.count == 3
    }
    func removeGuards() throws {
        let definitions = try guardDefinitions()
        guard definitions.allSatisfy({ Self.expectedGuards[$0.key] == $0.value }) else {
            throw douyinError(GL("抖音防还原触发器结构不匹配，未修改。"))
        }
        for name in definitions.keys { try exec("DROP TRIGGER " + name) }
    }
    func installGuards() throws {
        guard try guardDefinitions().isEmpty else { throw douyinError(GL("抖音防还原触发器已存在。")) }
        for sql in Self.expectedGuards.values { try exec(sql) }
        guard try guardEnabled() else { throw failure() }
    }
    func backup(to url: URL) throws {
        var destination: OpaquePointer?
        guard sqlite3_open_v2(url.path, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            sqlite3_close(destination); throw douyinError(GL("无法保存抖音数据库备份。"))
        }
        defer { sqlite3_close(destination) }
        guard let backup = sqlite3_backup_init(destination, "main", handle, "main") else { throw douyinError(GL("无法初始化抖音数据库备份。")) }
        let status = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finish == SQLITE_OK else { throw douyinError(GL("抖音数据库备份未完成，未修改文件。")) }
    }
}

struct DouyinGlassStore {
    enum Operation: Sendable { case setEnabled(Bool), restore }

    static let bundle = "com.ss.iphone.ugc.Aweme"
    static let dbPath = "Library/AWEStorage/UnifyStorage.sqlite"
    // 抖音与 TikTok 同属 AWE/Libra 存储：内部域名与记录键一致，实验开关名不同。
    static let groupKey = "com.aweme.TTKLibraCommonManager.groupData"
    static let settingsKey = "aweme.snssdk.com.v1.settings"
    static let startupKey = "com.aweme.abtestManager.persistDataKey"
    static let chunkName = "com.aweme.TTKLibraCommonManager.groupData.chunk"
    static let cachePath = "Documents/infra-filestorage/ab_chunk/regular/"
    static let glassKeys = ["aiDouyinEnableLiquidGlass",
                            "aiDouyinEnableFakeLiquidGlass",
                            "aiDouyinEnableLiquidGlassHighDynamic",
                            "aiDouyinEnableHighDynamicAnimationOnLiquidGlass"]

    let backupRoot: URL
    init(backupRoot: URL? = nil) {
        self.backupRoot = backupRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Backups/Douyin")
    }

    private func state(_ data: Data) throws -> [AnyHashable: Any] {
        let value = try DouyinCodec.blobState(data)
        guard let dict = value as? [AnyHashable: Any] else {
            throw douyinError(GL("抖音配置无法解析。"))
        }
        return dict
    }
    private func flags(_ state: [AnyHashable: Any]) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for key in Self.glassKeys { out[key] = state[key] as? Bool ?? false }
        return out
    }
    private func flagsEqual(_ a: [String: Bool], _ b: [String: Bool]) -> Bool {
        Self.glassKeys.allSatisfy { a[$0] == b[$0] }
    }
    private func isEnabled(_ state: [String: Bool]) -> Bool {
        Self.glassKeys.allSatisfy { state[$0] == true }
    }
    private func dict(_ value: Any?) -> [AnyHashable: Any] {
        if let d = value as? [AnyHashable: Any] { return d }
        if let d = value as? [String: Any] { return Dictionary(uniqueKeysWithValues: d.map { (AnyHashable($0.key), $0.value) }) }
        return [:]
    }

    private func cacheMode(_ metadata: [AnyHashable: Any], chunkSize: Int) throws -> DouyinCacheMode {
        guard let sizes = metadata["sizes"] as? [String: Any], let value = sizes[Self.chunkName] as? NSNumber,
              CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite,
              value.doubleValue >= 0, value.doubleValue <= Double(64 * 1024 * 1024),
              value.doubleValue == Double(value.int64Value) else {
            throw douyinError(GL("抖音辅助缓存登记长度类型不受支持，未修改。"))
        }
        if value.intValue == chunkSize { return .indexed }
        if value.intValue == 0,
           let status = metadata["status"] as? NSNumber, CFGetTypeID(status) != CFBooleanGetTypeID(), status.doubleValue == 0,
           let keys = metadata["keys"] as? [Any], keys.isEmpty { return .cleared }
        return .inconsistent
    }

    private func plistKeysReport(root: String) -> String {
        let path = URL(fileURLWithPath: root).appendingPathComponent("Library/Preferences/com.ss.iphone.ugc.Aweme.plist").path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any] else { return GL("Aweme.plist：读取失败") }
        let keys = dict.keys.sorted()
        let interesting = keys.filter { key in
            let lower = key.lowercased()
            return lower.contains("abtest") || lower.contains("ab_test") || lower.contains("experiment") || lower.contains("expt") || lower.contains("glass") || lower.contains("liquid") || lower.contains("setting") || lower.contains("config")
        }
        var lines = [GL("Aweme.plist 键数：\(keys.count)"), GL("相关键：") + (interesting.isEmpty ? GL("无") : interesting.prefix(30).joined(separator: ", "))]
        for key in interesting.prefix(12) {
            var desc = String(describing: dict[key] ?? "")
            if desc.count > 400 { desc = String(desc.prefix(400)) + GL("…") }
            lines.append("\(key) = \(desc)")
        }
        return lines.joined(separator: "\n")
    }

    private func hexWindow(_ data: Data, from start: Int, count: Int) -> String {
        let lower = max(data.startIndex, start)
        let upper = min(data.endIndex, start + count)
        guard lower < upper else { return GL("（越界）") }
        var lines: [String] = []
        var offset = lower
        while offset < upper {
            let end = min(offset + 32, upper)
            var hex = ""
            for index in offset..<end { hex += String(format: "%02x ", data[index]) }
            lines.append(String(format: "%06llx: ", UInt64(offset - data.startIndex)) + hex)
            offset = end
        }
        return lines.joined(separator: "\n")
    }

    private func rocksReport(root: String) -> String {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: root).appendingPathComponent("Library/AWEStorage/rocksdb").path
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return GL("rocksdb：（无）") }
        let keywords = ["persistDataKey", "aiDouyinEnable", "liquid_glass", "liquidGlass", "abtest", "gurd_cache"]
        var lines: [String] = []
        var used = 0
        for name in names.sorted() {
            if used >= 10 { break }
            let full = dir + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            let size = ((try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0, size <= 16 * 1024 * 1024 else {
                if size > 16 * 1024 * 1024 { lines.append("\(name) size=\(size) skip") }
                continue
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: full), options: .mappedIfSafe) else { continue }
            var parts: [String] = []
            for keyword in keywords {
                let needle = Data(keyword.utf8)
                var search = data.startIndex
                var count = 0
                while count < 2, let finding = data.range(of: needle, options: [], in: search..<data.endIndex) {
                    count += 1
                    let start = max(data.startIndex, finding.lowerBound - 120)
                    let end = min(data.endIndex, finding.upperBound + 420)
                    let preview = data[start..<end].map { byte -> String in
                        if byte >= 32 && byte < 127 { return String(UnicodeScalar(byte)) }
                        return "."
                    }.joined()
                    parts.append("  [\(keyword)] \(preview)")
                    if keyword == "persistDataKey" || keyword == "abtest" {
                        let domainNeedle = Data("com.aweme.AWEStorage.foundation".utf8)
                        var hexStart = finding.lowerBound - 96
                        if let domainRange = data.range(of: domainNeedle, options: [], in: max(data.startIndex, finding.lowerBound - 240)..<finding.lowerBound) {
                            hexStart = domainRange.lowerBound - 32
                        }
                        parts.append("  HEX @\(String(format: "%06llx", UInt64(max(data.startIndex, hexStart) - data.startIndex))):\n" + hexWindow(data, from: hexStart, count: 240))
                        if let bplist = data.range(of: Data("bplist00".utf8), options: [], in: finding.upperBound..<min(data.endIndex, finding.upperBound + 300)) {
                            parts.append("  BPLIST @\(String(format: "%06llx", UInt64(bplist.lowerBound - data.startIndex))):\n" + hexWindow(data, from: bplist.lowerBound - 48, count: 160))
                        }
                    }
                    search = finding.upperBound
                }
            }
            if !parts.isEmpty {
                lines.append("### \(name) size=0x\(String(size, radix: 16))")
                lines.append(contentsOf: parts.prefix(8))
                used += 1
            }
        }
        return lines.isEmpty ? GL("rocksdb：无命中") : lines.joined(separator: "\n")
    }

    private func storageReport(root: String) -> String {
        let fm = FileManager.default
        func size(_ path: String) -> Int64 {
            guard let attrs = try? fm.attributesOfItem(atPath: path), let number = attrs[.size] as? NSNumber else { return -1 }
            return number.int64Value
        }
        func list(_ relative: String, limit: Int = 16) -> String {
            let dir = URL(fileURLWithPath: root).appendingPathComponent(relative).path
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return GL("（无）") }
            let parts = names.sorted().prefix(limit).map { "\($0)(\(size(dir + "/" + $0)))" }
            return parts.isEmpty ? GL("（空）") : parts.joined(separator: " ")
        }
        var lines: [String] = []
        lines.append(GL("AWEStorage：") + list("Library/AWEStorage"))
        lines.append(GL("ab_chunk：") + list("Documents/infra-filestorage/ab_chunk/regular"))
        lines.append(GL("Preferences：") + list("Library/Preferences", limit: 24))
        let patterns: [(String, Data)] = [
            ("aiDouyinEnable", Data("aiDouyinEnable".utf8)),
            ("liquid_glass", Data("liquid_glass".utf8)),
            ("liquidGlass", Data("liquidGlass".utf8)),
            ("persistDataKey", Data("persistDataKey".utf8)),
            ("groupData", Data("groupData".utf8)),
            ("abtest", Data("abtest".utf8)),
            ("experiment", Data("experiment".utf8)),
            ("TTKLibra", Data("TTKLibra".utf8)),
            ("gurd_cache", Data("gurd_cache".utf8))
        ]
        let roots = ["Library/AWEStorage", "Library/Preferences", "Library/Application Support", "Documents/infra-filestorage", "Documents"]
        let nameKeywords = ["abtest", "ab_test", "libra", "expt", "experiment", "groupdata", "gurd", "awestorage", "safe_mode", "mmkv", "mmexpt"]
        var hits: [String] = []
        var scanned = 0
        for relative in roots {
            let base = URL(fileURLWithPath: root).appendingPathComponent(relative).path
            guard let enumerator = fm.enumerator(atPath: base) else { continue }
            var steps = 0
            while let rel = enumerator.nextObject() as? String {
                steps += 1
                if steps > 3000 || scanned >= 500 || hits.count >= 20 { break }
                let full = base + "/" + rel
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                let byteCount = size(full)
                guard byteCount > 0, byteCount <= 4 * 1024 * 1024 else { continue }
                let lowered = URL(fileURLWithPath: full).lastPathComponent.lowercased()
                let nameHit = nameKeywords.first { lowered.contains($0) }
                guard nameHit != nil || relative.contains("AWEStorage") || relative.contains("infra-filestorage") || relative.contains("Preferences") else { continue }
                scanned += 1
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: full), options: .mappedIfSafe) else { continue }
                var found: [String] = []
                for (label, pattern) in patterns where data.range(of: pattern) != nil { found.append(label) }
                if let nameHit, !found.contains("name:" + nameHit) { found.append("name:" + nameHit) }
                if !found.isEmpty {
                    hits.append(relative + "/" + rel + " [" + found.joined(separator: ",") + "]")
                }
            }
            if hits.count >= 20 { break }
        }
        lines.append(GL("命中文件：") + (hits.isEmpty ? GL("无") : "\n" + hits.joined(separator: "\n")))
        return lines.joined(separator: "\n")
    }

    func discover() throws -> String {
        var diagnostic: NSString?
        guard let root = GlassDataContainerForBundleIdentifier(Self.bundle, &diagnostic) else {
            throw douyinError(GL("未找到抖音，请先打开一次。\n") + (diagnostic as String? ?? ""))
        }
        return root
    }

    func inspect(container: String) throws -> DouyinSnapshot {
        try access(container) { root in
            if let rocks = try rocksInspect(root: root) { return rocks }
            let db = try DouyinDatabase(path(root, Self.dbPath).path, write: false)
            let startupBlob: Data
            do {
                startupBlob = try db.read(Self.startupKey)
            } catch {
                let info = (try? db.diagnostics()) ?? GL("数据库诊断读取失败。")
                throw douyinError(error.localizedDescription + "\n" + info + "\n" + storageReport(root: root) + "\n" + plistKeysReport(root: root) + "\n" + rocksReport(root: root))
            }
            let startup = try state(startupBlob)
            let startupFlags = flags(startup)
            var settingsFlags: [String: Bool]? = nil
            if let settingsData = try db.findRecord(Self.settingsKey)?.data {
                settingsFlags = flags(try state(settingsData))
            }
            let groupRecord = try db.findRecord(Self.groupKey, allowsPlaceholder: true)
            var groupFlags: [String: Bool]? = nil
            if let groupData = try groupRecord?.data {
                groupFlags = flags(try state(groupData))
            }
            let chunkURL = path(root, Self.cachePath + Self.chunkName)
            let metaURL = path(root, Self.cachePath + "__metadata")
            let chunkData = try readIfExists(chunkURL)
            let metaData = try readIfExists(metaURL)
            var mode: DouyinCacheMode = .absent
            var auxiliaryFlags: [String: Bool]? = nil
            if let chunkData, let metaData {
                let chunk = try DouyinCodec.chunkObject(chunkData)
                let metadata = dict(try DouyinCodec.chunkObject(metaData))
                mode = try cacheMode(metadata, chunkSize: chunkData.count)
                let auxValue = try DouyinCodec.configurationState(chunk)
                if let auxState = auxValue as? [AnyHashable: Any] {
                    auxiliaryFlags = flags(auxState)
                }
            } else if chunkData != nil || metaData != nil {
                mode = .inconsistent
            }
            var consistent = true
            if let settingsFlags, !flagsEqual(settingsFlags, startupFlags) { consistent = false }
            if let groupFlags, !flagsEqual(groupFlags, startupFlags) { consistent = false }
            if mode == .indexed, let auxiliaryFlags, !flagsEqual(auxiliaryFlags, startupFlags) { consistent = false }
            if mode == .inconsistent { consistent = false }
            return DouyinSnapshot(container: root,
                                  encoding: startup["encoding"] as? String ?? "unknown",
                                  flags: startupFlags,
                                  enabled: isEnabled(startupFlags),
                                  cacheReady: consistent,
                                  canRestore: try baseline(root) != nil,
                                  usesStartupSnapshotOnly: groupRecord?.data == nil,
                                  cacheMode: mode,
                                  antiReset: try db.guardEnabled())
        }
    }

    /// RocksDB 路径（抖音 41.x）：读 blob/WAL 里的 persistDataKey。
    private func rocksInspect(root: String) throws -> DouyinSnapshot? {
        guard let current = try DouyinRocks.currentValue(root: root) else { return nil }
        let payload = DouyinRocks.archivePayload(current.value)
        let startup: [AnyHashable: Any]
        do {
            startup = try state(payload)
        } catch {
            let head = payload.prefix(16).map { String(format: "%02x", $0) }.joined()
            throw douyinError(GL("RocksDB 配置解析失败（来源 ") + current.source + GL("，") + String(current.value.count)
                              + GL(" 字节，头部 ") + head + GL("）：") + error.localizedDescription)
        }
        let startupFlags = flags(startup)
        return DouyinSnapshot(container: root,
                              encoding: startup["encoding"] as? String ?? "bplist",
                              flags: startupFlags,
                              enabled: isEnabled(startupFlags),
                              cacheReady: true,
                              canRestore: DouyinRocks.baselineExists(backupRoot: backupRoot, root: root),
                              usesStartupSnapshotOnly: true,
                              cacheMode: .cleared,
                              antiReset: false,
                              rocksDetail: DouyinRocks.summary(root: root))
    }

    /// RocksDB 路径写入：往当前 WAL 追加一个 WriteBatch，不改 SST / blob / MANIFEST。
    private func rocksChange(root: String, current: DouyinRocks.Current, operation: Operation) throws -> String {
        let archive = DouyinRocks.archivePayload(current.value)
        switch operation {
        case .restore:
            guard let baseline = DouyinRocks.loadBaseline(backupRoot: backupRoot, root: root) else {
                throw douyinError(GL("当前抖音安装还没有 RocksDB 原始设置备份。"))
            }
            if baseline == current.value { return GL("已经是原始设置。") }
            let appended = try DouyinRocks.appendBatch(root: root, value: baseline, cfId: current.cfId)
            guard DouyinRocks.verify(root: root, value: baseline) else {
                throw douyinError(GL("抖音 RocksDB 回读校验失败：") + DouyinRocks.verifyDetail(root: root)
                                  + GL("；写入后 ") + appended.report)
            }
            return GL("已恢复抖音 RocksDB 原始设置，请重新启动抖音。")
        case .setEnabled(let enabled):
            if DouyinRocks.loadBaseline(backupRoot: backupRoot, root: root) == nil {
                try DouyinRocks.saveBaseline(backupRoot: backupRoot, root: root, value: current.value)
            }
            let patched = try DouyinCodec.patchBlob(archive, enabled: enabled, original: nil)
            let target = DouyinRocks.wrapPayload(patched, like: current.value)
            if target == current.value { return enabled ? GL("液态玻璃底栏已开启。") : GL("液态玻璃底栏已关闭。") }
            var appended = try DouyinRocks.appendBatch(root: root, value: target, cfId: current.cfId)
            if !DouyinRocks.verify(root: root, value: target) {
                appended = try DouyinRocks.appendBatch(root: root, value: target, cfId: current.cfId)
            }
            guard DouyinRocks.verify(root: root, value: target) else {
                throw douyinError(GL("抖音 RocksDB 回读校验失败：期望 len ") + DouyinRocks.hex(target.count)
                                  + " fp " + String(format: "%016llx", DouyinRocks.fingerprint(target)) + GL("，")
                                  + DouyinRocks.verifyDetail(root: root) + GL("；写入后 ") + appended.report)
            }
            let source = (try? DouyinRocks.currentValue(root: root))?.source ?? ""
            let targetInfo = "len " + DouyinRocks.hex(target.count) + " fp " + String(format: "%016llx", DouyinRocks.fingerprint(target))
            return enabled ? GL("已写入抖音 RocksDB 配置（") + source + GL("，") + targetInfo + GL("；") + appended.report + GL("），请重新启动抖音。")
                : GL("已关闭液态玻璃底栏（") + source + GL("，") + targetInfo + GL("；") + appended.report + GL("），请重新启动抖音。")
        }
    }

    func change(container: String, operation: Operation) throws -> String {
        try access(container) { root in
            if let current = try DouyinRocks.currentValue(root: root) {
                return try rocksChange(root: root, current: current, operation: operation)
            }
            let db = try DouyinDatabase(path(root, Self.dbPath).path, write: true)
            let chunkURL = path(root, Self.cachePath + Self.chunkName)
            let metaURL = path(root, Self.cachePath + "__metadata")
            let chunkData = try readIfExists(chunkURL)
            let metaData = try readIfExists(metaURL)
            let hasAux = chunkData != nil && metaData != nil
            if (chunkData == nil) != (metaData == nil) { throw douyinError(GL("抖音辅助缓存不完整，未修改。")) }
            let startupRecord = try db.record(Self.startupKey)
            guard let startupBlob = startupRecord.data else {
                throw douyinError(GL("抖音配置记录 DATA 为空（\(Self.startupKey)），未修改。"))
            }
            let settingsRecord = try db.findRecord(Self.settingsKey)
            let settingsBlob = settingsRecord?.data
            let groupRecord = try db.findRecord(Self.groupKey, allowsPlaceholder: true)
            let groupBlob = groupRecord?.data
            var chunk: [AnyHashable: Any]? = nil
            var metadata: [AnyHashable: Any]? = nil
            if hasAux {
                chunk = dict(try DouyinCodec.chunkObject(chunkData!))
                metadata = dict(try DouyinCodec.chunkObject(metaData!))
            }
            let mode: DouyinCacheMode
            if hasAux, let metadata {
                mode = try cacheMode(metadata, chunkSize: chunkData!.count)
                guard mode != .inconsistent else {
                    throw douyinError(GL("抖音辅助缓存与元数据长度不匹配（登记 \((metadata["sizes"] as? [String: Any])?[Self.chunkName] ?? GL("未知"))，实际 \(chunkData!.count)），未修改。"))
                }
            } else { mode = .absent }
            let hadGuard = try db.guardEnabled()
            let saved = try baseline(root)
            let restoring: Bool, enabled: Bool
            switch operation {
            case .restore: restoring = true; enabled = false
            case .setEnabled(let value): restoring = false; enabled = value
            }
            if restoring && saved == nil, hadGuard {
                return try setAntiReset(container: root, enabled: false)
            }
            if restoring && saved == nil { throw douyinError(GL("当前抖音安装还没有原始设置备份。")) }
            let oldStartup = restoring ? saved?["startupBlob"] as? Data : nil
            let oldSettings = restoring ? saved?["settingsBlob"] as? Data : nil
            let oldGroup = restoring ? saved?["blob"] as? Data : nil
            var oldChunk: [AnyHashable: Any]? = nil
            if restoring, let savedChunk = saved?["chunk"] as? Data {
                oldChunk = dict(try DouyinCodec.chunkObject(savedChunk))
            }
            let newStartup = try DouyinCodec.patchBlob(startupBlob, enabled: enabled, original: oldStartup)
            let newSettings: Data? = try settingsBlob.map { try DouyinCodec.patchBlob($0, enabled: enabled, original: oldSettings) }
            let newGroup: Data? = try groupBlob.map { try DouyinCodec.patchBlob($0, enabled: enabled, original: oldGroup) }
            var outputs: [Data] = hasAux ? [chunkData!, metaData!] : []
            if hasAux, let chunk, let metadata {
                let patched = try DouyinCodec.patchConfiguration(chunk, enabled: enabled, original: oldChunk)
                let newChunk = NSDictionary(dictionary: patched).isEqual(to: chunk) ? chunkData! : try DouyinCodec.encodeChunk(patched)
                guard var sizes = metadata["sizes"] as? [String: Any] else {
                    throw douyinError(GL("抖音辅助缓存元数据格式异常，未修改。"))
                }
                sizes[Self.chunkName] = newChunk.count
                var newMetadata = metadata
                newMetadata["sizes"] = sizes
                let newMeta = NSDictionary(dictionary: newMetadata).isEqual(to: metadata) ? metaData! : try DouyinCodec.encodeChunk(newMetadata)
                outputs = [newChunk, newMeta]
            }
            let base = directory(root)
            let transaction = base.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true)
            // SQLite 官方备份 API 包含 WAL 中已提交的数据，不移动或删除 WAL/SHM。
            try db.backup(to: transaction.appendingPathComponent("UnifyStorage.sqlite"))
            var record: [String: Any] = ["container": root, "bundle": Self.bundle, "groupPlaceholder": groupBlob == nil,
                                         "startupBlob": startupBlob, "auxiliaryManaged": hasAux]
            if let settingsBlob { record["settingsBlob"] = settingsBlob }
            if let groupBlob { record["blob"] = groupBlob }
            if hasAux { record["chunk"] = chunkData!; record["metadata"] = metaData! }
            let recordData = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
            try save(recordData, to: transaction.appendingPathComponent("Before.plist"))
            if saved == nil { try save(recordData, to: base.appendingPathComponent("OriginalSettings.plist")) }
            var journal: [String: Any] = ["pending": true, "container": root, "bundle": Self.bundle, "date": Date()]
            let journalURL = transaction.appendingPathComponent("Transaction.plist")
            func saveJournal() throws {
                try PropertyListSerialization.data(fromPropertyList: journal, format: .binary, options: 0).write(to: journalURL, options: .atomic)
            }
            try saveJournal()
            let auxURLs = hasAux ? [chunkURL, metaURL] : []
            let auxAttrs = try auxURLs.map { try FileManager.default.attributesOfItem(atPath: $0.path) }
            try db.exec("BEGIN IMMEDIATE")
            var written: [Int] = []
            do {
                guard try db.findRecord(Self.groupKey, allowsPlaceholder: true) == groupRecord,
                      try db.read(Self.startupKey) == startupBlob,
                      (try db.findRecord(Self.settingsKey)?.data) == settingsBlob,
                      try db.guardEnabled() == hadGuard,
                      try readIfExists(chunkURL) == chunkData,
                      try readIfExists(metaURL) == metaData else {
                    throw douyinError(GL("抖音配置发生变化，请完全退出后重试。"))
                }
                try db.removeGuards()
                if hasAux {
                    for index in 0..<2 {
                        let original = index == 0 ? chunkData! : metaData!
                        guard outputs[index] != original else { continue }
                        try safe(root, auxURLs[index])
                        written.append(index)
                        try write(outputs[index], to: auxURLs[index], attributes: auxAttrs[index])
                        guard try read(auxURLs[index]) == outputs[index] else { throw douyinError(GL("抖音辅助缓存回读失败。")) }
                    }
                }
                if let newGroup, newGroup != groupBlob { try db.update(newGroup, key: Self.groupKey, domain: groupRecord?.domain ?? DouyinDatabase.canonicalDomain) }
                if newStartup != startupBlob { try db.update(newStartup, key: Self.startupKey, domain: startupRecord.domain) }
                if let newSettings, let settingsBlob, newSettings != settingsBlob { try db.update(newSettings, key: Self.settingsKey, domain: settingsRecord?.domain ?? DouyinDatabase.canonicalDomain) }
                let expectedGroup = newGroup ?? groupBlob
                let expectedSettings = newSettings ?? settingsBlob
                guard (try db.findRecord(Self.groupKey, allowsPlaceholder: true)?.data) == expectedGroup,
                      try db.read(Self.startupKey) == newStartup,
                      (try db.findRecord(Self.settingsKey)?.data) == expectedSettings else {
                    throw douyinError(GL("抖音数据库回读失败。"))
                }
                if hadGuard && enabled && !restoring { try db.installGuards() }
                try db.exec("COMMIT")
            } catch {
                let failure = error.localizedDescription
                var rollbackOK = true
                do {
                    try db.exec("ROLLBACK")
                    let rolledGroup = try db.findRecord(Self.groupKey, allowsPlaceholder: true)?.data
                    let rolledStartup = try db.read(Self.startupKey)
                    let rolledSettings = try db.findRecord(Self.settingsKey)?.data
                    let rolledGuard = try db.guardEnabled()
                    if rolledGroup != groupBlob || rolledStartup != startupBlob || rolledSettings != settingsBlob || rolledGuard != hadGuard {
                        rollbackOK = false
                    }
                } catch { rollbackOK = false }
                for index in written.reversed() {
                    do {
                        let original = index == 0 ? chunkData! : metaData!
                        try safe(root, auxURLs[index]); try write(original, to: auxURLs[index], attributes: auxAttrs[index])
                        if try read(auxURLs[index]) != original { rollbackOK = false }
                    } catch { rollbackOK = false }
                }
                journal["pending"] = !rollbackOK; journal["rolledBack"] = rollbackOK; try? saveJournal()
                throw douyinError(failure + (rollbackOK ? GL("。本次修改已回滚。") : GL("。部分回滚失败，备份位于：") + transaction.path))
            }
            journal["pending"] = false; try? saveJournal()
            return restoring ? GL("已恢复抖音原始开关，请重新启动抖音。") : enabled ? GL("已同步三份数据库配置与有效辅助缓存，请重新启动抖音。") : GL("已关闭液态玻璃底栏，请重新启动抖音。")
        }
    }

    func setAntiReset(container: String, enabled: Bool) throws -> String {
        try access(container) { root in
            if DouyinRocks.containsRecord(root: root) {
                throw douyinError(GL("抖音 41.x 的配置在 RocksDB 中，暂不支持防还原。"))
            }
            let db = try DouyinDatabase(path(root, Self.dbPath).path, write: true)
            let before = try db.guardDefinitions()
            let backup = directory(root).appendingPathComponent("Guard-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try db.backup(to: backup.appendingPathComponent("UnifyStorage.sqlite"))
            try db.exec("BEGIN IMMEDIATE")
            do {
                guard try db.guardDefinitions() == before else { throw douyinError(GL("抖音配置发生变化，请完全退出后重试。")) }
                try db.removeGuards()
                if enabled {
                    let current = flags(try state(db.read(Self.startupKey)))
                    guard Self.glassKeys.allSatisfy({ current[$0] == true }) else {
                        throw douyinError(GL("请先开启抖音液态玻璃，再启用防还原。"))
                    }
                    try db.installGuards()
                }
                guard try db.guardEnabled() == enabled else { throw db.failure() }
                try db.exec("COMMIT")
            } catch { try? db.exec("ROLLBACK"); throw error }
            return enabled ? GL("已开启防还原，启动快照内其他实验也将暂停更新。") : GL("已删除防还原触发器，启动配置可正常更新。")
        }
    }

    private func path(_ root: String, _ relative: String) -> URL { URL(fileURLWithPath: root).appendingPathComponent(relative) }
    private func directory(_ root: String) -> URL { backupRoot.appendingPathComponent(URL(fileURLWithPath: root).lastPathComponent) }

    private func baseline(_ root: String) throws -> [String: Any]? {
        let url = directory(root).appendingPathComponent("OriginalSettings.plist")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let record = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              record["container"] as? String == root, record["bundle"] as? String == Self.bundle,
              let startupBlob = record["startupBlob"] as? Data else {
            throw douyinError(GL("抖音备份与当前安装不匹配。"))
        }
        _ = try DouyinCodec.blobState(startupBlob)
        if let value = record["blob"] {
            guard let blob = value as? Data else { throw douyinError(GL("抖音原始 Libra 归档备份格式异常。")) }
            _ = try DouyinCodec.blobState(blob)
        } else {
            guard record["groupPlaceholder"] as? Bool == true else { throw douyinError(GL("抖音原始配置备份不完整。")) }
        }
        if let data = record["settingsBlob"] as? Data { _ = try DouyinCodec.blobState(data) }
        if let chunkData = record["chunk"] as? Data {
            _ = try DouyinCodec.chunkObject(chunkData)
            if let value = record["metadata"] {
                guard let metaData = value as? Data else { throw douyinError(GL("抖音原始辅助缓存备份格式异常。")) }
                _ = try DouyinCodec.chunkObject(metaData)
            }
        }
        return record
    }

    private func safe(_ root: String, _ target: URL) throws {
        guard target.path.hasPrefix(root + "/") else { throw douyinError(GL("抖音文件路径越界。")) }
        var cursor = root
        for part in [""] + String(target.path.dropFirst(root.count + 1)).components(separatedBy: "/") {
            if !part.isEmpty { cursor += "/" + part }
            var info = stat()
            guard lstat(cursor, &info) == 0, (info.st_mode & S_IFMT) == (cursor == target.path ? S_IFREG : S_IFDIR) else {
                throw douyinError(GL("抖音文件不存在或路径含符号链接：") + cursor)
            }
        }
    }

    private func access<T>(_ container: String, operation: (String) throws -> T) throws -> T {
        guard !container.split(separator: "/").contains("..") else { throw douyinError(GL("抖音路径含非法跳转。")) }
        var root = (container as NSString).standardizingPath
        if root.hasPrefix("/private/var/") { root.removeFirst(8) }
        var own = (NSHomeDirectory() as NSString).standardizingPath
        if own.hasPrefix("/private/var/") { own.removeFirst(8) }
        guard root != own else { throw douyinError(GL("已拒绝玻璃助手自身目录。")) }
        let prefix = "/var/mobile/Containers/Data/Application/"
        guard root.hasPrefix(prefix), UUID(uuidString: String(root.dropFirst(prefix.count))) != nil else {
            throw douyinError(GL("抖音数据目录不合法。"))
        }
        var method: NSString?
        let handle = WCGrantAccess(root, &method)
        guard handle >= 0 else { throw douyinError(GL("无法访问抖音：") + (method as String? ?? GL("请检查连接与签名设置"))) }
        defer { WCReleaseAccess(handle) }
        try safe(root, path(root, Self.dbPath))
        for suffix in ["-wal", "-shm", "-journal"] {
            let url = path(root, Self.dbPath + suffix)
            if FileManager.default.fileExists(atPath: url.path) { try safe(root, url) }
        }
        for relative in [Self.cachePath + Self.chunkName, Self.cachePath + "__metadata"] {
            let url = path(root, relative)
            if FileManager.default.fileExists(atPath: url.path) { try safe(root, url) }
        }
        return try operation(root)
    }

    private func readIfExists(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw douyinError(GL("无法读取抖音文件：") + url.lastPathComponent)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let data = try file.read(upToCount: 64 * 1024 * 1024 + 1) ?? Data()
        guard !data.isEmpty, data.count <= 64 * 1024 * 1024 else { throw douyinError(GL("抖音文件为空或过大。")) }
        return data
    }
    private func read(_ url: URL) throws -> Data {
        guard let data = try readIfExists(url) else { throw douyinError(GL("无法读取抖音文件：") + url.lastPathComponent) }
        return data
    }
    private func save(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
        guard try Data(contentsOf: url) == data else { throw douyinError(GL("抖音备份回读失败。")) }
    }
    private func write(_ data: Data, to url: URL, attributes: [FileAttributeKey: Any]) throws {
        try data.write(to: url, options: .atomic)
        var keep: [FileAttributeKey: Any] = [.posixPermissions: attributes[.posixPermissions] ?? 0o600]
#if os(iOS)
        keep[.protectionKey] = attributes[.protectionKey]
#endif
        try FileManager.default.setAttributes(keep, ofItemAtPath: url.path)
    }
}
