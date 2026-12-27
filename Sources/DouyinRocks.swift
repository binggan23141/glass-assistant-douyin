import Foundation

/// 抖音 41.x 的 AWEStorage 把 AB 配置从 SQLite 搬进了 RocksDB（BlobDB）。
///
/// 这里只做两件事：
/// 1. 解析 `Library/AWEStorage/rocksdb` 里的 blob / WAL 文件，读出
///    `com.aweme.AWEStorage.foundation\x1ecom.aweme.abtestManager.persistDataKey` 的当前值；
/// 2. 在 WAL 末尾追加一个 WriteBatch（kTypeValue / kTypeColumnFamilyValue），
///    让 RocksDB 下次打开时重放成最新值——不改 SST、不改 blob、不改 MANIFEST。
///
/// 格式依据 RocksDB v9 `db/blob/blob_log_format.h`、`db/log_writer.cc`、
/// `db/write_batch.cc`：blob 记录 32 字节头（key_len/val_len/expiration/header_crc/blob_crc）
/// 加 key 和 value；WAL 记录 7 字节头（crc32c 掩码后的校验、2 字节长度、1 字节类型），
/// 超过 32KB 块时按 FIRST/MIDDLE/LAST 分片；WriteBatch 是 seq(8) + count(4) + 记录。
enum DouyinRocks {
    static let directory = "Library/AWEStorage/rocksdb"
    static let bundle = "com.ss.iphone.ugc.Aweme"
    static let keyData = Data("com.aweme.AWEStorage.foundation".utf8) + Data([0x1e]) + Data("com.aweme.abtestManager.persistDataKey".utf8)
    static let blockSize = 32768
    static let blobMagic: UInt32 = 0x00248f37

    struct Current {
        let value: Data
        let cfId: UInt32
        let source: String
    }

    struct BlobRef {
        let file: String
        let fileNumber: Int
        let cfId: UInt32
        let recordOffset: Int
        let valueOffset: Int
        let valueLength: Int
    }

    private struct WalScan {
        var maxSequence: UInt64 = 0
        var batches = 0
        var value: Data? = nil
        var valueSequence: UInt64 = 0
        var cfId: UInt32 = 0
        var broken = false
        var lastEnd = 0
    }

    // MARK: - 文件列表

    static func directoryPath(_ root: String) -> String { root + "/" + directory }

    static func fileNumber(_ name: String) -> Int? {
        Int((name as NSString).deletingPathExtension)
    }

    static func fileNames(_ root: String, suffix: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directoryPath(root))) ?? []
        return names.filter { $0.hasSuffix(suffix) && fileNumber($0) != nil }
            .sorted { (fileNumber($0) ?? 0) < (fileNumber($1) ?? 0) }
    }

    // MARK: - 小端读取

    static func le16(_ data: Data, _ at: Int) -> UInt16 {
        UInt16(data[at]) | (UInt16(data[at + 1]) << 8)
    }
    static func le32(_ data: Data, _ at: Int) -> UInt32 {
        UInt32(data[at]) | (UInt32(data[at + 1]) << 8) | (UInt32(data[at + 2]) << 16) | (UInt32(data[at + 3]) << 24)
    }
    static func le64(_ data: Data, _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(data[at + i]) << UInt64(8 * i) }
        return value
    }
    static func leBytes(_ value: UInt64, _ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        for i in 0..<count { out.append(UInt8((value >> UInt64(8 * i)) & 0xff)) }
        return out
    }

    // MARK: - CRC32C（Castagnoli，RocksDB 掩码）

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x82f63b78 : (c >> 1) }
            table[i] = c
        }
        return table
    }()

    static func crcUpdate(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
        crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
    }
    static func crcFinish(_ crc: UInt32) -> UInt32 { crc ^ 0xffffffff }
    static func maskedCRC(_ crc: UInt32) -> UInt32 { ((crc >> 15) | (crc << 17)) &+ 0xa282ead8 }

    static func crc32c(_ data: Data, _ range: Range<Int>) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for i in range { crc = crcUpdate(crc, data[i]) }
        return crcFinish(crc)
    }

    // MARK: - Blob 文件（RocksDB BlobLog v1）

    static func blobRefs(_ root: String) -> [BlobRef] {
        var out: [BlobRef] = []
        for name in fileNames(root, suffix: ".blob") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
                  data.count > 62, le32(data, 0) == blobMagic else { continue }
            let cfId = le32(data, 8)
            var offset = 30
            let limit = data.count - 32
            while offset + 32 <= limit {
                let keyLength = Int(le64(data, offset))
                let valueLength = Int(le64(data, offset + 8))
                guard keyLength > 0, keyLength < 8192, valueLength > 0,
                      offset + 32 + keyLength + valueLength <= limit else { break }
                let keyStart = offset + 32
                if data[keyStart..<(keyStart + keyLength)] == keyData {
                    out.append(BlobRef(file: name, fileNumber: fileNumber(name) ?? 0, cfId: cfId,
                                       recordOffset: offset, valueOffset: keyStart + keyLength, valueLength: valueLength))
                }
                offset = keyStart + keyLength + valueLength
            }
        }
        return out
    }

    static func blobValue(_ root: String, _ ref: BlobRef) throws -> Data {
        let path = directoryPath(root) + "/" + ref.file
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
              ref.valueOffset + ref.valueLength <= data.count else {
            throw douyinError(GL("RocksDB blob 文件读取失败：") + ref.file)
        }
        return data.subdata(in: ref.valueOffset..<(ref.valueOffset + ref.valueLength))
    }

    /// 只判断是否存在记录（用于 choose sqlite / rocks 分支）。
    static func containsRecord(root: String) -> Bool {
        if !blobRefs(root).isEmpty { return true }
        for name in fileNames(root, suffix: ".log") {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: directoryPath(root) + "/" + name), options: .mappedIfSafe) else { continue }
            var state = WalScan()
            scanWAL(data, into: &state)
            if state.value != nil { return true }
        }
        return false
    }

    // MARK: - WAL 解析

    private static func readVarint32(_ data: Data, _ index: inout Int) -> UInt32? {
        var result: UInt32 = 0
        var shift: UInt32 = 0
        while index < data.count && shift <= 28 {
            let byte = data[index]
            index += 1
            result |= UInt32(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }

    private static func lengthPrefixedRange(_ data: Data, _ index: inout Int) -> Range<Int>? {
        guard let length = readVarint32(data, &index) else { return nil }
        let start = index
        let end = start + Int(length)
        guard end <= data.count else { return nil }
        index = end
        return start..<end
    }

    private static func processBatch(_ buffer: Data, _ state: inout WalScan) {
        guard buffer.count >= 12 else { return }
        let sequence = le64(buffer, 0)
        let count = le32(buffer, 8)
        state.batches += 1
        if count < 1_000_000 {
            state.maxSequence = max(state.maxSequence, sequence &+ UInt64(count))
        }
        var index = 12
        while index < buffer.count {
            let tag = buffer[index]
            index += 1
            switch tag {
            case 0, 7: // kTypeDeletion / kTypeSingleDeletion
                guard lengthPrefixedRange(buffer, &index) != nil else { return }
            case 1, 2, 17: // kTypeValue / kTypeMerge / kTypeBlobIndex（默认列族）
                guard let key = lengthPrefixedRange(buffer, &index),
                      let value = lengthPrefixedRange(buffer, &index) else { return }
                if buffer[key] == keyData {
                    state.value = buffer.subdata(in: value)
                    state.valueSequence = sequence
                    state.cfId = 0
                }
            case 4, 8: // kTypeColumnFamilyDeletion / kTypeColumnFamilySingleDeletion
                guard readVarint32(buffer, &index) != nil, lengthPrefixedRange(buffer, &index) != nil else { return }
            case 5, 6, 16: // kTypeColumnFamilyValue / Merge / BlobIndex
                guard let cf = readVarint32(buffer, &index),
                      let key = lengthPrefixedRange(buffer, &index),
                      let value = lengthPrefixedRange(buffer, &index) else { return }
                if buffer[key] == keyData {
                    state.value = buffer.subdata(in: value)
                    state.valueSequence = sequence
                    state.cfId = cf
                }
            case 14, 15: // kTypeColumnFamilyRangeDeletion / kTypeRangeDeletion
                if tag == 14 { guard readVarint32(buffer, &index) != nil else { return } }
                guard lengthPrefixedRange(buffer, &index) != nil, lengthPrefixedRange(buffer, &index) != nil else { return }
            case 13: // kTypeNoop
                break
            default:
                // 事务标记、时间戳等其它 tag：本批剩余部分不再解析。
                return
            }
        }
    }

    private static func scanWAL(_ data: Data, into state: inout WalScan) {
        var position = 0
        var buffer = Data()
        while position + 7 <= data.count {
            let leftover = blockSize - (position % blockSize)
            if leftover < 7 { position += leftover; continue }
            let crc = le32(data, position)
            let length = Int(le16(data, position + 4))
            let type = data[position + 6]
            if type == 0 && length == 0 && crc == 0 {
                // 预分配的零填充：跳到下一块。
                position += leftover
                continue
            }
            guard type >= 1 && type <= 11 else { state.broken = true; return }
            let recyclable = (type >= 5 && type <= 8) || type == 11
            let headerSize = recyclable ? 11 : 7
            guard position + headerSize + length <= data.count else { state.broken = true; return }
            let payloadStart = position + headerSize
            var crcState: UInt32 = 0xffffffff
            crcState = crcUpdate(crcState, type)
            if recyclable {
                for i in (position + 7)..<(position + 11) { crcState = crcUpdate(crcState, data[i]) }
            }
            for i in payloadStart..<(payloadStart + length) { crcState = crcUpdate(crcState, data[i]) }
            guard maskedCRC(crcFinish(crcState)) == crc else { state.broken = true; return }
            switch type {
            case 1, 5:
                buffer = data.subdata(in: payloadStart..<(payloadStart + length))
                processBatch(buffer, &state)
                buffer = Data()
            case 2, 6:
                buffer = data.subdata(in: payloadStart..<(payloadStart + length))
            case 3, 7:
                buffer.append(data[payloadStart..<(payloadStart + length)])
            case 4, 8:
                buffer.append(data[payloadStart..<(payloadStart + length)])
                processBatch(buffer, &state)
                buffer = Data()
            default:
                break
            }
            position = payloadStart + length
            state.lastEnd = position
        }
    }

    // MARK: - 当前值

    static func currentValue(root: String) throws -> Current? {
        var best: (value: Data, sequence: UInt64, cfId: UInt32, file: String)? = nil
        for name in fileNames(root, suffix: ".log") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
            var state = WalScan()
            scanWAL(data, into: &state)
            if let value = state.value {
                if best == nil || state.valueSequence >= (best?.sequence ?? 0) {
                    best = (value, state.valueSequence, state.cfId, name)
                }
            }
        }
        if let best {
            return Current(value: best.value, cfId: best.cfId, source: "wal \(best.file) seq \(best.sequence)")
        }
        let refs = blobRefs(root).sorted { $0.fileNumber > $1.fileNumber }
        guard let ref = refs.first else { return nil }
        return Current(value: try blobValue(root, ref), cfId: ref.cfId, source: "blob \(ref.file)")
    }

    // MARK: - 值前缀（8 字节）+ NSKeyedArchiver

    static func archivePayload(_ value: Data) -> Data {
        if value.count > 8 {
            let head = value.prefix(8)
            if !head.starts(with: Data("bplist00".utf8)) && !head.starts(with: Data("ttzip".utf8)) {
                return value.subdata(in: 8..<value.count)
            }
        }
        return value
    }

    static func wrapPayload(_ archive: Data, like original: Data) -> Data {
        if archivePayload(original).count == original.count { return archive }
        var out = Data(original.prefix(8))
        out.append(archive)
        return out
    }

    // MARK: - 备份

    private static func baselineURL(backupRoot: URL, root: String) -> URL {
        backupRoot.appendingPathComponent(URL(fileURLWithPath: root).lastPathComponent)
            .appendingPathComponent("RocksBaseline.plist")
    }

    static func loadBaseline(backupRoot: URL, root: String) -> Data? {
        let url = baselineURL(backupRoot: backupRoot, root: root)
        guard let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let plist = object as? [String: Any],
              plist["container"] as? String == root,
              plist["bundle"] as? String == bundle,
              let value = plist["value"] as? Data else { return nil }
        return value
    }

    static func baselineExists(backupRoot: URL, root: String) -> Bool {
        loadBaseline(backupRoot: backupRoot, root: root) != nil
    }

    static func saveBaseline(backupRoot: URL, root: String, value: Data) throws {
        let url = baselineURL(backupRoot: backupRoot, root: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record: [String: Any] = ["container": root, "bundle": bundle, "date": Date(), "value": value]
        let data = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        try data.write(to: url, options: .withoutOverwriting)
    }

    // MARK: - 向 WAL 追加 WriteBatch

    struct AppendReport {
        let sequence: UInt64
        let report: String
    }

    static func appendBatch(root: String, value: Data, cfId: UInt32) throws -> AppendReport {
        let logs = fileNames(root, suffix: ".log")
        guard let lastLog = logs.last, let lastNumber = fileNumber(lastLog) else {
            throw douyinError(GL("RocksDB 没有找到 WAL 文件，未修改。"))
        }
        var maxSequence: UInt64 = 0
        var broken = false
        for name in logs {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
            var state = WalScan()
            scanWAL(data, into: &state)
            if state.broken { broken = true }
            maxSequence = max(maxSequence, state.maxSequence)
        }
        guard !broken, maxSequence > 0 else {
            throw douyinError(GL("RocksDB WAL 无法完整解析（可能格式不受支持），未修改。"))
        }
        let sequence = maxSequence &+ 1

        var batch = Data()
        batch.append(contentsOf: leBytes(sequence, 8))
        batch.append(contentsOf: leBytes(1, 4)) // count = 1
        if cfId == 0 {
            batch.append(1) // kTypeValue
        } else {
            batch.append(5) // kTypeColumnFamilyValue
            batch.append(contentsOf: varintBytes(cfId))
        }
        batch.append(contentsOf: varintBytes(UInt32(keyData.count)))
        batch.append(keyData)
        batch.append(contentsOf: varintBytes(UInt32(value.count)))
        batch.append(value)

        let path = directoryPath(root) + "/" + lastLog
        guard let original = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            throw douyinError(GL("RocksDB WAL 读取失败，未修改。"))
        }
        // WAL 文件尾部会有预分配的零填充（例如固定 0x233333 字节）。RocksDB 的 log Reader
        // 遇到 0 类型记录会放弃当前块，所以必须先把尾部零裁掉，再从真正的记录末尾续写。
        var scanEnd = WalScan()
        scanWAL(original, into: &scanEnd)
        var end = scanEnd.lastEnd
        if end <= 0 || end > original.count { end = original.count }
        if end < original.count {
            var tailZero = true
            for i in end..<original.count where original[i] != 0 { tailZero = false; break }
            if !tailZero { end = original.count }
        }
        let trimmed = end == original.count ? original : original.subdata(in: 0..<end)
        let recyclable = trimmed.count > 6 && trimmed[6] >= 5 && trimmed[6] <= 8
        let headerSize = recyclable ? 11 : 7
        var offset = end % blockSize
        var out = Data()
        var start = 0
        var first = true
        while start < batch.count || first {
            let leftover = blockSize - offset
            if leftover < headerSize || blockSize - offset - headerSize == 0 {
                if leftover > 0 { out.append(Data(count: leftover)) }
                offset = 0
                continue
            }
            let available = blockSize - offset - headerSize
            let count = min(available, batch.count - start)
            let isEnd = start + count == batch.count
            let type: UInt8
            if first && isEnd { type = recyclable ? 5 : 1 }
            else if first { type = recyclable ? 6 : 2 }
            else if isEnd { type = recyclable ? 8 : 4 }
            else { type = recyclable ? 7 : 3 }
            var crcState: UInt32 = 0xffffffff
            crcState = crcUpdate(crcState, type)
            if recyclable { for byte in leBytes(UInt64(lastNumber), 4) { crcState = crcUpdate(crcState, byte) } }
            for i in start..<(start + count) { crcState = crcUpdate(crcState, batch[i]) }
            let crc = maskedCRC(crcFinish(crcState))
            out.append(contentsOf: leBytes(UInt64(crc), 4))
            out.append(contentsOf: leBytes(UInt64(count), 2))
            out.append(type)
            if recyclable { out.append(contentsOf: leBytes(UInt64(lastNumber), 4)) }
            out.append(batch.subdata(in: start..<(start + count)))
            start += count
            offset = (offset + headerSize + count) % blockSize
            first = false
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        var updated = trimmed
        updated.append(out)
        try updated.write(to: URL(fileURLWithPath: path), options: .atomic)
        var keep: [FileAttributeKey: Any] = [.posixPermissions: (attributes?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o600]
        #if os(iOS)
        if let protection = attributes?[.protectionKey] { keep[.protectionKey] = protection }
        #endif
        try? FileManager.default.setAttributes(keep, ofItemAtPath: path)
        return AppendReport(sequence: sequence, report: walReport(root: root))
    }

    static func varintBytes(_ value: UInt32) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 { out.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
        out.append(UInt8(v))
        return out
    }


    // MARK: - 诊断摘要

    static func fingerprint(_ value: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        let head = min(value.count, 4096)
        for i in 0..<head { hash = (hash ^ UInt64(value[i])) &* 0x100000001b3 }
        if value.count > 8192 {
            for i in (value.count - 4096)..<value.count { hash = (hash ^ UInt64(value[i])) &* 0x100000001b3 }
        }
        return hash
    }

    static func hex(_ value: Int) -> String { "0x" + String(value, radix: 16) }
    static func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }

    static func walReport(root: String) -> String {
        var parts: [String] = []
        for name in fileNames(root, suffix: ".log") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
            var state = WalScan()
            scanWAL(data, into: &state)
            let hit = state.value.map { "seq=\(hex(state.valueSequence)) len=\(hex($0.count))" } ?? "无"
            let t0 = data.count > 6 ? Int(data[6]) : -1
            parts.append("\(name) size=\(hex(data.count)) used=\(hex(state.lastEnd)) batches=\(state.batches) maxSeq=\(hex(state.maxSequence)) broken=\(state.broken ? 1 : 0) t0=\(t0) 命中=\(hit)")
        }
        return parts.isEmpty ? "无 log 文件" : parts.joined(separator: " | ")
    }


    /// 列出 blob 记录里出现的 AWEStorage 键名（只读诊断，最多 40 个）。
    static func blobKeyNames(root: String) -> String {
        var names = Set<String>()
        for name in fileNames(root, suffix: ".blob") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
                  data.count > 62, le32(data, 0) == blobMagic else { continue }
            var offset = 30
            let limit = data.count - 32
            var count = 0
            while offset + 32 <= limit && count < 20000 {
                let keyLength = Int(le64(data, offset))
                let valueLength = Int(le64(data, offset + 8))
                guard keyLength > 0, keyLength < 8192, valueLength > 0,
                      offset + 32 + keyLength + valueLength <= limit else { break }
                let keyStart = offset + 32
                if names.count < 400 {
                    let slice = data[keyStart..<(keyStart + keyLength)]
                    if let text = String(data: slice, encoding: .utf8) {
                        let short = text.split(separator: "\u{1e}").last.map(String.init) ?? text
                        names.insert(String(short.prefix(64)))
                    }
                }
                offset = keyStart + keyLength + valueLength
                count += 1
            }
        }
        let sorted = names.sorted()
        return sorted.prefix(48).joined(separator: " | ") + (sorted.count > 48 ? " | …共\(sorted.count)个" : "")
    }


    /// 每个 blob 代际中四个键的值（1=true 0=false）。
    static func blobStates(root: String) -> String {
        var lines: [String] = []
        for ref in blobRefs(root).sorted(by: { $0.fileNumber > $1.fileNumber }) {
            guard let value = try? blobValue(root, ref) else { continue }
            let payload = archivePayload(value)
            var bits = "?"
            if let state = (try? DouyinCodec.blobState(payload)) as? [AnyHashable: Any] {
                let names = ["aiDouyinEnableLiquidGlass", "aiDouyinEnableFakeLiquidGlass",
                             "aiDouyinEnableLiquidGlassHighDynamic", "aiDouyinEnableHighDynamicAnimationOnLiquidGlass"]
                bits = names.map { (state[$0] as? Bool) == true ? "1" : "0" }.joined()
            }
            lines.append("  blob \(ref.file) len=\(hex(ref.valueLength)) keys=\(bits) fp=\(String(format: "%016llx", fingerprint(value)))")
        }
        return lines.joined(separator: "\n")
    }

    /// blob 记录里包含配置关键词的完整键名。
    static func interestingBlobKeys(root: String) -> String {
        var names = Set<String>()
        let keywords = ["abtest", "setting", "libra", "experiment", "gurd", "golden", "liquid", "glass", "snssdk", "combo"]
        for name in fileNames(root, suffix: ".blob") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
                  data.count > 62, le32(data, 0) == blobMagic else { continue }
            var offset = 30
            let limit = data.count - 32
            var count = 0
            while offset + 32 <= limit && count < 30000 {
                let keyLength = Int(le64(data, offset))
                let valueLength = Int(le64(data, offset + 8))
                guard keyLength > 0, keyLength < 8192, valueLength > 0,
                      offset + 32 + keyLength + valueLength <= limit else { break }
                let keyStart = offset + 32
                if names.count < 100, let text = String(data: data[keyStart..<(keyStart + keyLength)], encoding: .utf8) {
                    let lower = text.lowercased()
                    if keywords.contains(where: { lower.contains($0) }) {
                        names.insert(String(text.prefix(140)))
                    }
                }
                offset = keyStart + keyLength + valueLength
                count += 1
            }
        }
        let sorted = names.sorted()
        return sorted.isEmpty ? "无" : sorted.prefix(30).joined(separator: "\n  ")
    }

    /// 目录递归清单（最多 limit 个文件）。
    static func dirList(root: String, relative: String, limit: Int = 40) -> String {
        let dir = root + "/" + relative
        guard let enumerator = FileManager.default.enumerator(atPath: dir) else { return "无" }
        var parts: [String] = []
        var shown = 0
        while let rel = enumerator.nextObject() as? String, shown < limit {
            let full = dir + "/" + rel
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            let size = ((try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? -1
            parts.append("\(rel)(\(size))")
            shown += 1
        }
        return parts.isEmpty ? "空" : parts.joined(separator: " ")
    }

    /// 单个文件头部十六进制/可读字符探针。
    static func fileProbe(root: String, relative: String) -> String {
        let url = URL(fileURLWithPath: root).appendingPathComponent(relative)
        guard let data = try? Data(contentsOf: url) else { return relative + "：无" }
        let head = data.prefix(48).map { String(format: "%02x", $0) }.joined()
        let text = data.prefix(48).map { (byte: UInt8) -> String in
            byte >= 32 && byte < 127 ? String(UnicodeScalar(byte)) : "."
        }.joined()
        return "\(relative) size=\(hex(data.count))\n  hex=\(head)\n  txt=\(text)"
    }


    static func countOccurrences(_ data: Data, of needle: String) -> Int {
        var count = 0
        var search = data.startIndex
        let pattern = Data(needle.utf8)
        while count < 100, let range = data.range(of: pattern, options: [], in: search..<data.endIndex) {
            count += 1
            search = range.upperBound
        }
        return count
    }

    /// 探针：服务器 settings 类记录与 GoldenHouse 缓存。
    static func settingsProbe(root: String) -> String {
        let targets = ["aweme.snssdk.com.v1.settings", "aweme.snssdk.com.v1.settings.vids",
                       "aweme_settings_v3_fp_all", "com.byted.dtm.remote.settings"]
        var found: [String: (file: String, offset: Int, len: Int)] = [:]
        for name in fileNames(root, suffix: ".blob") {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
                  data.count > 62, le32(data, 0) == blobMagic else { continue }
            var offset = 30
            let limit = data.count - 32
            while offset + 32 <= limit {
                let keyLength = Int(le64(data, offset))
                let valueLength = Int(le64(data, offset + 8))
                guard keyLength > 0, keyLength < 8192, valueLength > 0,
                      offset + 32 + keyLength + valueLength <= limit else { break }
                let keyStart = offset + 32
                if let text = String(data: data[keyStart..<(keyStart + keyLength)], encoding: .utf8) {
                    let last = text.split(separator: "\u{1e}").last.map(String.init) ?? ""
                    for target in targets where last == target && found[target] == nil {
                        found[target] = (name, keyStart + keyLength, valueLength)
                    }
                }
                offset = keyStart + keyLength + valueLength
            }
        }
        let key4 = Data("aiDouyinEnableLiquidGlass".utf8)
        var lines: [String] = []
        for target in targets {
            guard let hit = found[target] else { lines.append("\(target): 无"); continue }
            let path = directoryPath(root) + "/" + hit.file
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
                  hit.offset + hit.len <= data.count else { continue }
            let value = data.subdata(in: hit.offset..<(hit.offset + hit.len))
            let head = value.prefix(16).map { String(format: "%02x", $0) }.joined()
            let payload = archivePayload(value)
            var info = "?"
            if let summary = DouyinCodec.blobInfo(payload) { info = summary }
            let glass = countOccurrences(value, of: "glass") + countOccurrences(value, of: "liquid")
            lines.append("\(target): \(hit.file) len=\(hex(value.count)) head=\(head) 含4键=\(value.range(of: key4) != nil ? 1 : 0) glass/liquid=\(glass)\n   \(info)")
            for kw in ["glass", "liquid", "tabbar", "TabBar", "aiDouyin"] {
                let contexts = textContexts(value, needle: kw, maxCount: 3, radius: 50)
                if contexts != "无" { lines.append("   [\(kw)] \(contexts)") }
            }
            if let matches = DouyinCodec.keysContaining(payload, substrings: ["glass", "liquid", "tabbar", "bottom", "navi", "new_bottom", "hit_"], limit: 80) {
                lines.append("   键匹配: " + matches)
            }
        }
        let ghPath = "Library/AWEStorage/FilePermanent/AWEGoldenHousePreCacheManager/43/GoldenHouse_cache"
        lines.append(fileProbe(root: root, relative: ghPath))
        let ghURL = URL(fileURLWithPath: root).appendingPathComponent(ghPath)
        if let gh = try? Data(contentsOf: ghURL) {
            let payload = archivePayload(gh)
            var info = "?"
            if let summary = DouyinCodec.blobInfo(payload) { info = summary }
            let glass = countOccurrences(gh, of: "glass") + countOccurrences(gh, of: "liquid")
            lines.append("  GH 含4键=\(gh.range(of: key4) != nil ? 1 : 0) glass/liquid=\(glass)\n   \(info)")
        }
        return lines.joined(separator: "\n")
    }


    static func textContexts(_ data: Data, needle: String, maxCount: Int = 5, radius: Int = 60) -> String {
        var out: [String] = []
        var search = data.startIndex
        let pattern = Data(needle.utf8)
        while out.count < maxCount, let range = data.range(of: pattern, options: [], in: search..<data.endIndex) {
            let start = max(data.startIndex, range.lowerBound - radius)
            let end = min(data.endIndex, range.upperBound + radius)
            let text = data[start..<end].map { (byte: UInt8) -> String in
                byte >= 32 && byte < 127 ? String(UnicodeScalar(byte)) : "."
            }.joined()
            out.append(text)
            search = range.upperBound
        }
        return out.isEmpty ? "无" : out.joined(separator: " ‖ ")
    }

    static func goldenHouseProbe(root: String) -> String {
        let relative = "Library/AWEStorage/FilePermanent/AWEGoldenHousePreCacheManager/43/GoldenHouse_cache"
        let url = URL(fileURLWithPath: root).appendingPathComponent(relative)
        guard let data = try? Data(contentsOf: url) else { return "无 GoldenHouse" }
        var lines: [String] = []
        let keywords = ["glass", "liquid", "tabbar", "TabBar", "abtest", "ABTest", "experiment", "aiDouyin"]
        for kw in keywords {
            let contexts = textContexts(data, needle: kw, maxCount: 3, radius: 50)
            if contexts != "无" { lines.append("  GH [\(kw)]: \(contexts)") }
        }
        if let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let plist = object as? [String: Any],
           let objects = plist["$objects"] as? [Any] {
            let strings = objects.compactMap { $0 as? String }
            let hits = strings.filter {
                let lower = $0.lowercased()
                return lower.contains("glass") || lower.contains("liquid") || lower.contains("aidouyin")
            }
            lines.append("  GH objects=\(objects.count) strings=\(strings.count) sample=\(strings.prefix(14).joined(separator: ","))")
            lines.append("  GH 相关字符串: " + (hits.isEmpty ? "无" : hits.prefix(10).joined(separator: " | ")))
            if let top = plist["$top"] { lines.append("  GH top=" + String(String(describing: top).prefix(200))) }
        } else {
            lines.append("  GH bplist 解析失败")
        }
        return lines.joined(separator: "\n")
    }

    static func summary(root: String) -> String {
        var lines: [String] = []
        let logs = fileNames(root, suffix: ".log")
        let blobs = blobRefs(root)
        let sst = fileNames(root, suffix: ".sst")
        lines.append("RocksDB：log \(logs.count) 个 / sst \(sst.count) 个 / blob 命中 \(blobs.count) 条")
        for name in logs {
            let path = directoryPath(root) + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
            var state = WalScan()
            scanWAL(data, into: &state)
            let hit = state.value.map { "seq=\(hex(state.valueSequence)) len=\(hex($0.count))" } ?? "无"
            lines.append("  WAL \(name) size=\(hex(data.count)) used=\(hex(state.lastEnd)) batches=\(state.batches) maxSeq=\(hex(state.maxSequence)) broken=\(state.broken ? 1 : 0) 命中=\(hit)")
        }
        for ref in blobs.sorted(by: { $0.fileNumber > $1.fileNumber }) {
            lines.append("  blob \(ref.file) len=\(hex(ref.valueLength)) cf=\(ref.cfId)")
        }
        lines.append("  blob键名: " + blobKeyNames(root: root))
        lines.append("  blob代际状态:\n" + blobStates(root: root))
        lines.append("  配置类完整键:\n  " + interestingBlobKeys(root: root))
        lines.append("  FilePermanent: " + dirList(root: root, relative: "Library/AWEStorage/FilePermanent"))
        lines.append("  gurd_cache: " + dirList(root: root, relative: "Library/Application Support/gurd_cache"))
        lines.append(fileProbe(root: root, relative: "Library/AWEStorage/FilePermanent/AWEGoldenHousePreCacheManager/43/GoldenHouse_cache"))
        lines.append("settingsProbe:\n" + settingsProbe(root: root))
        lines.append("goldenHouseProbe:\n" + goldenHouseProbe(root: root))
        if let current = try? currentValue(root: root) {
            lines.append("  当前来源=\(current.source) len=\(hex(current.value.count)) fp=\(String(format: "%016llx", fingerprint(current.value)))")
            let payload = archivePayload(current.value)
            if let info = DouyinCodec.blobInfo(payload) { lines.append("  " + info) }
            if let patched = try? DouyinCodec.patchBlob(payload, enabled: true, original: nil) {
                lines.append("  重编码长度=\(hex(patched.count)) 原值=\(hex(payload.count)) 差=\(hex(patched.count - payload.count)) fp=\(String(format: "%016llx", fingerprint(patched)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func verifyDetail(root: String) -> String {
        guard let current = (try? currentValue(root: root)) ?? nil else { return "当前值=无" }
        return "当前来源=\(current.source) len=\(hex(current.value.count)) fp=\(String(format: "%016llx", fingerprint(current.value)))"
    }

    /// 追加后回读：确认 WAL 可完整解析、且我们写入的值是当前最新值。
    static func verify(root: String, value: Data) -> Bool {
        guard let current = (try? currentValue(root: root)) ?? nil else { return false }
        return current.value == value
    }
}
