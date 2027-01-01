import Foundation

/// Noir 备份包（.kinobackup）格式。
///
/// 本质是「只存储、不压缩」的 ZIP 包：
/// - `manifest.json`：全部条目/未识别文件/本地归类/已导入
///   记录/未匹配字幕/播放进度/演员档案 +
///   封面与自定义头像索引；
/// - `Covers/<缓存键>.jpg`：封面缓存目录里的全部图片
///   （刮削封面、竖版海报、115 封面、截帧封面、女优头像）；
/// - `Avatars/<头像键>.jpg`：自定义演员头像。
///
/// 导入沿用 2.3.9 合并逻辑：条目/封面/归类/文件夹/
/// 字幕/进度合并补全，不删本地已有记录；备份里有的
/// 演员档案（女优/女演员分类 + 自定义头像）覆盖同名
/// 本地档案，备份里没有的本地档案保留。
///
/// 为什么不用 JSON+base64：用户封面可达近 1GB，base64
/// 全量进内存会爆。ZIP 存储格式可流式逐文件拷贝，
/// 导出/导入都只占小块内存；包也能被系统「文件」App
/// 识别，另一台装同软件的设备可直接导入，数据包互通。
/// 只实现 stored（method=0）读写：本 App 导出的包只用
/// stored，导入也只认自己导出的包（manifest 带 magic 校验）。
struct KinoBackupManifest: Codable {
    static let magicValue = "KINO-BACKUP"
    static let currentFormatVersion = 1

    var magic: String
    var formatVersion: Int
    var exportedAt: Date
    var appVersion: String
    var entries: [LibraryEntry]
    var unrecognizedFiles: [VideoFile]
    var uncategorizedFolders: [UncategorizedFolder]
    var importedFolders: [ImportedFolderRecord]
    var unmatchedSubtitles: [SubtitleFile]
    var playbackProgress: [String: PlaybackProgress]
    var covers: [CoverInfo]
    /// 演员档案（分类 + 自定义头像键）。2.4.0 起导出
    /// 带此字段（可为空数组）；导入时覆盖同名本地
    /// 档案，备份里没有的本地档案保留。旧备份无此
    /// 字段（nil）时不触碰本地档案。Optional 兼容旧包。
    var actressProfiles: [ActressProfile]? = nil
    /// 自定义头像图片索引（包内 Avatars/ 下）。
    /// 旧备份无此字段即无自定义头像可同步。
    var customAvatars: [CoverInfo]? = nil

    struct CoverInfo: Codable {
        /// CoverCache 缓存键（番号 / 番号-thumb / 番号-115 /
        /// 番号-frame / avatar-名字）。
        var key: String
        /// 包内文件名（Covers/ 下）。
        var fileName: String
        var size: Int64
        var modifiedAt: Date?
    }
}

enum KinoBackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

// MARK: - CRC32（ZIP 校验）

enum ZipCRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func update(_ crc: UInt32, bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c = crc ^ 0xFFFF_FFFF
        for byte in bytes {
            c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        data.withUnsafeBytes { update(crc, bytes: $0) }
    }
}

// MARK: - ZIP stored 写入（流式）

struct ZipStoredWriter {
    private struct CentralEntry {
        var name: String
        var crc: UInt32
        var size: UInt64
        var localOffset: UInt64
        var dosTime: UInt16
        var dosDate: UInt16
    }

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var central: [CentralEntry] = []
    /// 包预计超过 ZIP32 的 4GB/条目数上限时启用 ZIP64；
    /// 小包保持旧格式，旧版 Noir 也能导入大包以外的包。
    /// 36000 张剧照约 5GB，旧版写到 4GB（进度约 79%）
    /// 就失败/闪退，ZIP64 是唯一不丢图的做法。
    let useZip64: Bool
    /// 已处理字节回调（算 CRC 一遍 + 写入一遍都计，
    /// manifest 内存数据计一遍）：调用方据此把打包
    /// 进度绑到真实字节工作量，逐块上报不跳数。
    var onBytesProcessed: ((UInt64) -> Void)?
    private var processedBytes: UInt64 = 0

    private mutating func reportProcessed(_ count: Int) {
        processedBytes += UInt64(count)
        onBytesProcessed?(processedBytes)
    }

    init(url: URL, useZip64: Bool = false) throws {
        self.useZip64 = useZip64
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    private mutating func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
        if !useZip64, offset > UInt64(UInt32.max) {
            throw KinoBackupError.message(
                "备份包超过 4GB，导出失败，请重试")
        }
    }

    private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
        let c = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let year: Int = max(1980, min(2107, c.year ?? 1980))
        let month: Int = c.month ?? 1
        let day: Int = c.day ?? 1
        let hour: Int = c.hour ?? 0
        let minute: Int = c.minute ?? 0
        let second: Int = c.second ?? 0
        let dosDateValue: Int = ((year - 1980) << 9) | (month << 5) | day
        let dosTimeValue: Int = (hour << 11) | (minute << 5) | (second / 2)
        let dosDate = UInt16(dosDateValue)
        let dosTime = UInt16(dosTimeValue)
        return (dosTime, dosDate)
    }

    private mutating func writeLocalHeader(
        name: String, crc: UInt32, size: UInt64,
        dosTime: UInt16, dosDate: UInt16) throws {
        let nameData = Data(name.utf8)
        var extra = Data()
        if useZip64 {
            // ZIP64 extra：未压缩大小 + 压缩大小（stored 相同）。
            extra.appendUInt16(0x0001)
            extra.appendUInt16(16)
            extra.appendUInt64(size)
            extra.appendUInt64(size)
        }
        var header = Data()
        header.appendUInt32(0x0403_4B50)
        header.appendUInt16(useZip64 ? 45 : 20)
        header.appendUInt16(0x0800)      // UTF-8 文件名
        header.appendUInt16(0)           // stored
        header.appendUInt16(dosTime)
        header.appendUInt16(dosDate)
        header.appendUInt32(crc)
        header.appendUInt32(useZip64 ? 0xFFFF_FFFF : UInt32(size))
        header.appendUInt32(useZip64 ? 0xFFFF_FFFF : UInt32(size))
        header.appendUInt16(UInt16(nameData.count))
        header.appendUInt16(UInt16(extra.count))
        try write(header)
        try write(nameData)
        if !extra.isEmpty { try write(extra) }
    }

    /// 写入内存数据（manifest.json 用）。
    mutating func add(name: String, data: Data, modifiedAt: Date) throws {
        guard data.count <= Int(UInt32.max) else {
            throw KinoBackupError.message("备份清单过大，无法导出")
        }
        let crc = ZipCRC32.update(0, data: data)
        let (dosTime, dosDate) = Self.dosDateTime(modifiedAt)
        let localOffset = offset
        try writeLocalHeader(name: name, crc: crc,
                             size: UInt64(data.count),
                             dosTime: dosTime, dosDate: dosDate)
        try write(data)
        reportProcessed(data.count)
        central.append(CentralEntry(
            name: name, crc: crc, size: UInt64(data.count),
            localOffset: localOffset, dosTime: dosTime, dosDate: dosDate))
    }

    /// 流式写入磁盘文件（封面用）：先算 CRC+大小再写头，
    /// 分块拷贝，不把整张封面读进内存。
    mutating func addFile(name: String, url: URL,
                          modifiedAt: Date) throws {
        let attrs = try FileManager.default.attributesOfItem(
            atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size >= 0, size <= Int64(UInt32.max) else {
            throw KinoBackupError.message("单个封面文件过大，无法导出")
        }
        var crc: UInt32 = 0
        let readHandle = try FileHandle(forReadingFrom: url)
        defer { try? readHandle.close() }
        // 每块读完立即释放：后台任务没有 runloop 排空
        // autoreleasepool，几万张图的分块 Data 会一直
        // 堆在内存里直到被系统杀掉（闪退）。
        while true {
            let chunk = try autoreleasepool {
                try readHandle.read(upToCount: 1 << 20)
            }
            guard let chunk, !chunk.isEmpty else { break }
            crc = ZipCRC32.update(crc, data: chunk)
            reportProcessed(chunk.count)
        }
        let (dosTime, dosDate) = Self.dosDateTime(modifiedAt)
        let localOffset = offset
        try writeLocalHeader(name: name, crc: crc,
                             size: UInt64(size),
                             dosTime: dosTime, dosDate: dosDate)
        try readHandle.seek(toOffset: 0)
        var written: Int64 = 0
        while true {
            let chunk = try autoreleasepool {
                try readHandle.read(upToCount: 1 << 20)
            }
            guard let chunk, !chunk.isEmpty else { break }
            try write(chunk)
            reportProcessed(chunk.count)
            written += Int64(chunk.count)
        }
        guard written == size else {
            throw KinoBackupError.message(
                "导出时封面文件发生变化，请重试")
        }
        central.append(CentralEntry(
            name: name, crc: crc, size: UInt64(size),
            localOffset: localOffset, dosTime: dosTime, dosDate: dosDate))
    }

    mutating func finish() throws {
        if !useZip64, central.count > 65_000 {
            throw KinoBackupError.message(
                "封面数量过多，导出失败，请重试")
        }
        let centralStart = offset
        for entry in central {
            let nameData = Data(entry.name.utf8)
            var extra = Data()
            if useZip64 {
                // ZIP64 extra 顺序：未压缩、压缩、local 偏移。
                extra.appendUInt16(0x0001)
                extra.appendUInt16(24)
                extra.appendUInt64(entry.size)
                extra.appendUInt64(entry.size)
                extra.appendUInt64(entry.localOffset)
            }
            var record = Data()
            record.appendUInt32(0x0201_4B50)
            record.appendUInt16(useZip64 ? 45 : 20)
            record.appendUInt16(useZip64 ? 45 : 20)
            record.appendUInt16(0x0800)
            record.appendUInt16(0)
            record.appendUInt16(entry.dosTime)
            record.appendUInt16(entry.dosDate)
            record.appendUInt32(entry.crc)
            record.appendUInt32(useZip64 ? 0xFFFF_FFFF
                                          : UInt32(entry.size))
            record.appendUInt32(useZip64 ? 0xFFFF_FFFF
                                          : UInt32(entry.size))
            record.appendUInt16(UInt16(nameData.count))
            record.appendUInt16(UInt16(extra.count))
            record.appendUInt16(0)       // comment
            record.appendUInt16(0)       // disk number
            record.appendUInt16(0)       // internal attrs
            record.appendUInt32(0)       // external attrs
            record.appendUInt32(useZip64 ? 0xFFFF_FFFF
                                          : UInt32(entry.localOffset))
            try write(record)
            try write(nameData)
            if !extra.isEmpty { try write(extra) }
            reportProcessed(record.count + nameData.count
                            + extra.count)
        }
        let centralSize = offset - centralStart
        if useZip64 {
            let eocd64Offset = offset
            var eocd64 = Data()
            eocd64.appendUInt32(0x0606_4B50)
            eocd64.appendUInt64(44)      // 本记录剩余字节数
            eocd64.appendUInt16(45)      // version made by
            eocd64.appendUInt16(45)      // version needed
            eocd64.appendUInt32(0)       // disk
            eocd64.appendUInt32(0)       // central 目录所在 disk
            eocd64.appendUInt64(UInt64(central.count))
            eocd64.appendUInt64(UInt64(central.count))
            eocd64.appendUInt64(centralSize)
            eocd64.appendUInt64(centralStart)
            try write(eocd64)
            reportProcessed(eocd64.count)
            var locator = Data()
            locator.appendUInt32(0x0706_4B50)
            locator.appendUInt32(0)
            locator.appendUInt64(eocd64Offset)
            locator.appendUInt32(1)      // 总 disk 数
            try write(locator)
            reportProcessed(locator.count)
        }
        var end = Data()
        end.appendUInt32(0x0605_4B50)
        end.appendUInt16(0)
        end.appendUInt16(0)
        end.appendUInt16(useZip64 ? 0xFFFF
            : UInt16(min(central.count, Int(UInt16.max))))
        end.appendUInt16(useZip64 ? 0xFFFF
            : UInt16(min(central.count, Int(UInt16.max))))
        end.appendUInt32(useZip64 ? 0xFFFF_FFFF
                                  : UInt32(centralSize))
        end.appendUInt32(useZip64 ? 0xFFFF_FFFF
                                  : UInt32(centralStart))
        end.appendUInt16(0)
        try write(end)
        reportProcessed(end.count)
        try handle.close()
    }
}

// MARK: - ZIP stored 读取

struct ZipStoredReader {
    struct Entry {
        var name: String
        var method: UInt16
        var crc: UInt32
        var size: UInt64
        var localOffset: UInt64
    }

    let url: URL
    let entries: [Entry]
    let fileSize: UInt64
    private let entriesByName: [String: Entry]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        self.fileSize = fileSize
        guard fileSize >= 22 else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（文件太小）")
        }
        // 尾部找 End Of Central Directory（注释最长 64KB）。
        let tailLength = min(fileSize, 65_557)
        try handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try handle.read(upToCount: Int(tailLength)),
              tail.count == Int(tailLength) else {
            throw KinoBackupError.message("备份包读取失败")
        }
        var eocdIndex: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.uint32LE(at: i) == 0x0605_4B50 {
                    eocdIndex = i
                    break
                }
            }
        }
        guard let eocd = eocdIndex else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（找不到包目录）")
        }
        var count = Int(tail.uint16LE(at: eocd + 10))
        var centralSize = Int(tail.uint32LE(at: eocd + 12))
        var centralOffset = UInt64(tail.uint32LE(at: eocd + 16))
        // ZIP64：经典 EOCD 字段饱和时，紧挨它前面是
        // locator，指向 ZIP64 EOCD，真实值在那里。
        // 旧 ZIP32 包不走这条，老包照常导入。
        if count == 0xFFFF || centralSize == 0xFFFF_FFFF
            || centralOffset == 0xFFFF_FFFF {
            guard eocd >= 20,
                  tail.uint32LE(at: eocd - 20) == 0x0706_4B50 else {
                throw KinoBackupError.message(
                    "备份包已损坏（找不到 ZIP64 目录）")
            }
            let eocd64Offset = tail.uint64LE(at: eocd - 20 + 8)
            try handle.seek(toOffset: eocd64Offset)
            guard let eocd64 = try handle.read(upToCount: 56),
                  eocd64.count == 56,
                  eocd64.uint32LE(at: 0) == 0x0606_4B50 else {
                throw KinoBackupError.message(
                    "备份包已损坏（ZIP64 目录异常）")
            }
            count = Int(eocd64.uint64LE(at: 32))
            centralSize = Int(eocd64.uint64LE(at: 40))
            centralOffset = eocd64.uint64LE(at: 48)
        }
        guard centralOffset + UInt64(centralSize) <= fileSize else {
            throw KinoBackupError.message("备份包已损坏（目录越界）")
        }
        try handle.seek(toOffset: centralOffset)
        guard let central = try handle.read(upToCount: centralSize),
              central.count == centralSize else {
            throw KinoBackupError.message("备份包目录读取失败")
        }
        var parsed: [Entry] = []
        var pos = 0
        for _ in 0..<count {
            guard pos + 46 <= central.count,
                  central.uint32LE(at: pos) == 0x0201_4B50 else {
                throw KinoBackupError.message("备份包已损坏（目录条目异常）")
            }
            let method = central.uint16LE(at: pos + 10)
            let crc = central.uint32LE(at: pos + 16)
            var size = UInt64(central.uint32LE(at: pos + 24))
            let compressedSize = central.uint32LE(at: pos + 20)
            let nameLength = Int(central.uint16LE(at: pos + 28))
            let extraLength = Int(central.uint16LE(at: pos + 30))
            let commentLength = Int(central.uint16LE(at: pos + 32))
            var localOffset = UInt64(central.uint32LE(at: pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLength + extraLength
                    <= central.count else {
                throw KinoBackupError.message("备份包已损坏（文件名越界）")
            }
            let name = String(
                decoding: central[nameStart..<(nameStart + nameLength)],
                as: UTF8.self)
            // ZIP64 extra（tag 0x0001）：只为饱和字段按序
            // 出现未压缩大小、压缩大小、local 偏移。
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            while extraPos + 4 <= extraEnd {
                let tag = central.uint16LE(at: extraPos)
                let length = Int(central.uint16LE(at: extraPos + 2))
                let valueStart = extraPos + 4
                guard valueStart + length <= extraEnd else { break }
                if tag == 0x0001 {
                    var cursor = valueStart
                    if size == 0xFFFF_FFFF, cursor + 8 <= valueStart + length {
                        size = central.uint64LE(at: cursor)
                        cursor += 8
                    }
                    if compressedSize == 0xFFFF_FFFF {
                        cursor += 8
                    }
                    if localOffset == 0xFFFF_FFFF,
                       cursor + 8 <= valueStart + length {
                        localOffset = central.uint64LE(at: cursor)
                    }
                }
                extraPos = valueStart + length
            }
            parsed.append(Entry(name: name, method: method, crc: crc,
                                size: size, localOffset: localOffset))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        entries = parsed
        // 几万张图逐张线性找条目是平方级，建名字索引。
        var byName: [String: Entry] = [:]
        byName.reserveCapacity(parsed.count)
        for entry in parsed where byName[entry.name] == nil {
            byName[entry.name] = entry
        }
        entriesByName = byName
    }

    func entry(named name: String) -> Entry? {
        entriesByName[name]
    }

    /// 定位条目数据区起点（跳过 local header）。
    private func dataOffset(of entry: Entry,
                            handle: FileHandle) throws -> UInt64 {
        try handle.seek(toOffset: entry.localOffset)
        guard let header = try handle.read(upToCount: 30),
              header.count == 30,
              header.uint32LE(at: 0) == 0x0403_4B50 else {
            throw KinoBackupError.message("备份包已损坏（文件头异常）")
        }
        let nameLength = UInt64(header.uint16LE(at: 26))
        let extraLength = UInt64(header.uint16LE(at: 28))
        return entry.localOffset + 30 + nameLength + extraLength
    }


    /// 全包质检（2.9.4）：逐条目核对 local header
    /// 文件名与中央目录一致、数据区不越界、stored
    /// 方式、逐块 CRC 与目录记录一致；重名条目直接
    /// 判坏（清单引用会歧义）。只读不改包。进度按
    /// 已验字节 / 全部条目字节逐块上报。
    /// 返回全部条目字节总数。
    @discardableResult
    func verifyAll(
        progress: ((UInt64, UInt64) -> Void)? = nil
    ) throws -> UInt64 {
        var seenNames = Set<String>()
        for entry in entries {
            guard seenNames.insert(entry.name).inserted else {
                throw KinoBackupError.message(
                    "备份包已损坏（条目重名：\(entry.name)）")
            }
            guard entry.method == 0 else {
                throw KinoBackupError.message(
                    "备份包用了不支持的压缩方式，请用 Noir 重新导出")
            }
        }
        let totalBytes = entries.reduce(UInt64(0)) { $0 + $1.size }
        var verifiedBytes: UInt64 = 0
        progress?(0, totalBytes)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        for entry in entries {
            let start = try dataOffset(of: entry, handle: handle)
            // local header 里的文件名必须与中央目录一致，
            // 防止目录被改过指向别的数据。
            try handle.seek(toOffset: entry.localOffset + 30)
            let nameLength = entry.name.utf8.count
            guard let nameData = try handle.read(
                    upToCount: nameLength),
                  nameData.count == nameLength,
                  String(decoding: nameData, as: UTF8.self)
                    == entry.name else {
                throw KinoBackupError.message(
                    "备份包已损坏（条目名不一致：\(entry.name)）")
            }
            guard start <= fileSize,
                  entry.size <= fileSize - start else {
                throw KinoBackupError.message(
                    "备份包已损坏（数据越界：\(entry.name)）")
            }
            try handle.seek(toOffset: start)
            var remaining = Int64(entry.size)
            var crc: UInt32 = 0
            while remaining > 0 {
                let chunkSize = Int(min(remaining, 1 << 20))
                let chunk = try autoreleasepool {
                    try handle.read(upToCount: chunkSize)
                }
                guard let chunk, !chunk.isEmpty else {
                    throw KinoBackupError.message(
                        "备份包已损坏（数据不完整：\(entry.name)）")
                }
                crc = ZipCRC32.update(crc, data: chunk)
                remaining -= Int64(chunk.count)
                verifiedBytes += UInt64(chunk.count)
                progress?(verifiedBytes, totalBytes)
            }
            guard crc == entry.crc else {
                throw KinoBackupError.message(
                    "备份包校验失败（\(entry.name)），文件可能已损坏")
            }
            if entry.size == 0 {
                progress?(verifiedBytes, totalBytes)
            }
        }
        return totalBytes
    }

    /// 读小文件进内存（manifest.json），带 CRC 校验。
    func data(for entry: Entry) throws -> Data {
        guard entry.method == 0 else {
            throw KinoBackupError.message(
                "备份包用了不支持的压缩方式，请用 Noir 重新导出")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: try dataOffset(of: entry, handle: handle))
        var result = Data()
        var remaining = Int64(entry.size)
        var crc: UInt32 = 0
        while remaining > 0 {
            let chunkSize = Int(min(remaining, 1 << 20))
            let chunk = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let chunk, !chunk.isEmpty else {
                throw KinoBackupError.message("备份包已损坏（数据不完整）")
            }
            crc = ZipCRC32.update(crc, data: chunk)
            result.append(chunk)
            remaining -= Int64(chunk.count)
        }
        guard crc == entry.crc else {
            throw KinoBackupError.message("备份包校验失败，文件可能已损坏")
        }
        return result
    }

    /// 流式解出到目标文件（封面用），带 CRC 校验。
    func extract(
        _ entry: Entry, to destination: URL,
        progress: ((UInt64) -> Void)? = nil
    ) throws {
        guard entry.method == 0 else {
            throw KinoBackupError.message(
                "备份包用了不支持的压缩方式，请用 Noir 重新导出")
        }
        let readHandle = try FileHandle(forReadingFrom: url)
        defer { try? readHandle.close() }
        try readHandle.seek(
            toOffset: try dataOffset(of: entry, handle: readHandle))
        FileManager.default.createFile(
            atPath: destination.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: destination)
        var remaining = Int64(entry.size)
        var crc: UInt32 = 0
        do {
            while remaining > 0 {
                let chunkSize = Int(min(remaining, 1 << 20))
                // 每块立即释放，几万张图导入不堆内存。
                let chunk = try autoreleasepool {
                    try readHandle.read(upToCount: chunkSize)
                }
                guard let chunk, !chunk.isEmpty else {
                    throw KinoBackupError.message(
                        "备份包已损坏（数据不完整）")
                }
                crc = ZipCRC32.update(crc, data: chunk)
                try writeHandle.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
                progress?(UInt64(chunk.count))
            }
            try writeHandle.close()
        } catch {
            try? writeHandle.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        guard crc == entry.crc else {
            try? FileManager.default.removeItem(at: destination)
            throw KinoBackupError.message(
                "备份包校验失败，文件可能已损坏")
        }
    }
}

// MARK: - 小端读写辅助

extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendUInt32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    func uint16LE(at index: Int) -> UInt16 {
        UInt16(self[index]) | (UInt16(self[index + 1]) << 8)
    }

    func uint32LE(at index: Int) -> UInt32 {
        UInt32(self[index])
            | (UInt32(self[index + 1]) << 8)
            | (UInt32(self[index + 2]) << 16)
            | (UInt32(self[index + 3]) << 24)
    }

    mutating func appendUInt64(_ value: UInt64) {
        appendUInt32(UInt32(value & 0xFFFF_FFFF))
        appendUInt32(UInt32(value >> 32))
    }

    func uint64LE(at index: Int) -> UInt64 {
        UInt64(uint32LE(at: index))
            | (UInt64(uint32LE(at: index + 4)) << 32)
    }
}
