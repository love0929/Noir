import Foundation

/// 备份导出/导入（.kinobackup）。
///
/// 备份包含全部封面图片与视频信息（番号/标题/女优/
/// 类型/字幕标记/文件 pickcode·fid/本地归类/未识别
/// 条目），以及演员档案（女优/女演员分类 + 自定义
/// 头像），存手机本地、跨设备互通，导入能识别备份包
/// （manifest magic 校验）。导入是合并（2.3.9 逻辑）：
/// 精确 entryID 优先，其次文件 pickcode/fid、番号
/// 兜底匹配已有条目补全，本轮已认领的本地条目不再
/// 被第二条备份条目合并（同番号拆分兄弟各建各的），
/// 不覆盖本地手动主演；备份里有的演员
/// 档案覆盖同名本地档案，备份里没有的本地档案保留，
/// 旧备份无档案字段时不触碰本地档案。
enum BackupImportMode {
    /// 导入备份：合并补全，封面缺失或备份较新时写入。
    case merge
}


/// 备份进度上报（后台线程安全）：只认真实工作量
/// 算出的比例，单调不回退，变化太小不上报避免
/// 主线程被进度刷新淹没；阶段变化立即上报。
final class BackupProgressReporter: @unchecked Sendable {
    private weak var store: LibraryStore?
    private let lock = NSLock()
    private var lastFraction: Double = -1
    private var lastPhase = ""

    init(store: LibraryStore) {
        self.store = store
    }

    func report(_ fraction: Double, phase: String) {
        let clamped = min(max(fraction, 0), 0.999)
        lock.lock()
        let value = max(clamped, lastFraction)
        let shouldSend = phase != lastPhase
            || value - lastFraction >= 0.0005
        if shouldSend {
            lastFraction = value
            lastPhase = phase
        }
        lock.unlock()
        guard shouldSend else { return }
        Task { @MainActor [weak store] in
            store?.backupProgress = value
            store?.backupProgressPhase = phase
        }
    }
}

extension LibraryStore {

    // MARK: - 导出备份

    /// 导出全部封面+信息为 .kinobackup 文件（临时目录），
    /// 调用方用分享面板存到「文件」App 本地或发给另一台设备。
    func exportBackupPackage() async throws -> URL {
        guard !isBackupWorking else {
            throw KinoBackupError.message("备份正在处理中，请稍等")
        }
        isBackupWorking = true
        backupCompletion = nil
        backupStatusText = "正在打包备份（全部封面+视频信息）…"
        backupProgress = 0
        backupProgressTitle = "正在导出备份包"
        backupProgressPhase = "准备中"
        defer { isBackupWorking = false }
        let reporter = BackupProgressReporter(store: self)

        // 快照在主线程取（值拷贝），枚举封面目录、
        // 校验头像、打包、质检全放后台流式做，界面
        // 不僵。进度按真实字节：打包（每图算 CRC 一
        // 遍 + 写入一遍）+ 质检（逐文件 CRC 一遍）
        // 合成一条 0→100，阶段切换数字不回退。
        let snapshotEntries = entries
        let snapshotProfiles = actressProfiles
        let snapshotUnrecognized = unrecognizedFiles
        let snapshotFolders = uncategorizedFolders
        let snapshotImported = importedFolders
        let snapshotSubtitles = unmatchedSubtitles
        let snapshotProgress = playbackProgressByCode

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let fileName = "Noir备份-\(formatter.string(from: Date()))"
            + ".kinobackup"
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: destination)

        struct ExportOutcome {
            var filmCount: Int
            var imageCount: Int
            var coverCount: Int
            var avatarCount: Int
            var actresses: Int
            var performers: Int
            var packageBytes: Int64
        }

        let outcome: ExportOutcome
        do {
            outcome = try await Task.detached(
                priority: .userInitiated
            ) {
                // 备份副本里每条都补唯一 entryID（本地
                // entries 不写回）：同番号拆分兄弟各有
                // 身份证，恢复时不再按番号被合并。
                let backupEntries = Self.entriesWithUniqueBackupIDs(
                    snapshotEntries)
                let covers = Self.coverFilesWithSplitAliases(
                    CoverCache.shared.allCoverFiles(),
                    originalEntries: snapshotEntries,
                    backupEntries: backupEntries)
                // 自定义头像只导出档案引用的文件；头像
                // 文件已丢失/损坏的档案清掉头像键，分类
                // 照常保留，避免备份引用不存在的图片。
                let profiles = snapshotProfiles.values
                    .sorted { $0.name < $1.name }
                    .map { profile -> ActressProfile in
                        var profile = profile
                        if let key = profile.customAvatarKey,
                           !Self.hasValidImageHeader(
                               at: CoverCache.shared
                                   .customAvatarFileURL(for: key)) {
                            profile.customAvatarKey = nil
                        }
                        return profile
                    }
                let avatarFileCandidates: [(key: String, url: URL,
                                   size: Int64, modifiedAt: Date?)] =
                    profiles.compactMap { profile in
                        guard let key = profile.customAvatarKey
                        else { return nil }
                        let url = CoverCache.shared
                            .customAvatarFileURL(for: key)
                        guard FileManager.default.fileExists(
                            atPath: url.path) else { return nil }
                        let attrs = try? FileManager.default
                            .attributesOfItem(atPath: url.path)
                        return (key: key, url: url,
                                size: (attrs?[.size] as? NSNumber)?
                                    .int64Value ?? 0,
                                modifiedAt: attrs?[.modificationDate]
                                    as? Date)
                    }
                var seenAvatarKeys = Set<String>()
                let avatarFiles = avatarFileCandidates.filter {
                    seenAvatarKeys.insert($0.key).inserted
                }
                let exportedAt = Date()
                let manifest = KinoBackupManifest(
                    magic: KinoBackupManifest.magicValue,
                    formatVersion:
                        KinoBackupManifest.currentFormatVersion,
                    exportedAt: exportedAt,
                    appVersion: "2.9.4",
                    entries: backupEntries,
                    unrecognizedFiles: snapshotUnrecognized,
                    uncategorizedFolders: snapshotFolders,
                    importedFolders: snapshotImported,
                    unmatchedSubtitles: snapshotSubtitles,
                    playbackProgress: snapshotProgress,
                    covers: covers.map {
                        KinoBackupManifest.CoverInfo(
                            key: $0.key, fileName: "\($0.key).jpg",
                            size: $0.size, modifiedAt: $0.modifiedAt)
                    },
                    actressProfiles: profiles,
                    customAvatars: avatarFiles.map {
                        KinoBackupManifest.CoverInfo(
                            key: $0.key, fileName: "\($0.key).jpg",
                            size: $0.size, modifiedAt: $0.modifiedAt)
                    })
                let manifestData = try JSONEncoder().encode(manifest)
                let imageBytes = covers.reduce(Int64(0)) {
                        $0 + $1.size
                    } + avatarFiles.reduce(Int64(0)) { $0 + $1.size }
                // 工作量：打包 = 清单 1 遍 + 图片 2 遍
                // （CRC + 写入）；质检 = 清单 + 图片 1 遍。
                // 图片总字节接近 ZIP32 上限或条目数接近
                // 上限时启用 ZIP64；小包保持旧格式。
                let useZip64 = imageBytes > 4_000_000_000
                    || covers.count + avatarFiles.count > 60_000
                // 中央目录尾巴也计工作量：每条 46 字节
                // 记录 + 文件名 + ZIP64 extra，另加结尾
                // 记录，进度不在打包尾巴停住。
                let centralEntryCount = 1 + covers.count
                    + avatarFiles.count
                let centralWork = UInt64(centralEntryCount * 46)
                    + UInt64("manifest.json".utf8.count)
                    + covers.reduce(UInt64(0)) {
                        $0 + UInt64("Covers/\($1.key).jpg"
                            .utf8.count)
                    }
                    + avatarFiles.reduce(UInt64(0)) {
                        $0 + UInt64("Avatars/\($1.key).jpg"
                            .utf8.count)
                    }
                    + (useZip64
                        ? UInt64(centralEntryCount * 24) + 56 + 20
                        : 0)
                    + 22
                let packagingWork = UInt64(manifestData.count)
                    + UInt64(max(imageBytes, 0)) * 2
                    + centralWork
                let qcWork = UInt64(manifestData.count)
                    + UInt64(max(imageBytes, 0))
                let totalWork = max(packagingWork + qcWork, 1)
                var writer = try ZipStoredWriter(
                    url: destination, useZip64: useZip64)
                writer.onBytesProcessed = { processed in
                    reporter.report(
                        Double(processed) / Double(totalWork),
                        phase: "打包中")
                }
                try writer.add(name: "manifest.json",
                               data: manifestData,
                               modifiedAt: exportedAt)
                for cover in covers {
                    try writer.addFile(
                        name: "Covers/\(cover.key).jpg",
                        url: cover.url,
                        modifiedAt: cover.modifiedAt ?? exportedAt)
                }
                for avatar in avatarFiles {
                    try writer.addFile(
                        name: "Avatars/\(avatar.key).jpg",
                        url: avatar.url,
                        modifiedAt: avatar.modifiedAt ?? exportedAt)
                }
                try writer.finish()

                // 导出后质检：重新打开包逐文件验 CRC，
                // 再对清单引用与写入计数。质检只读不改
                // 包；不过关抛错，绝不报成功。
                reporter.report(
                    Double(packagingWork) / Double(totalWork),
                    phase: "质检中")
                do {
                    let reader = try ZipStoredReader(url: destination)
                    try reader.verifyAll { verified, _ in
                        reporter.report(
                            Double(packagingWork + verified)
                                / Double(totalWork),
                            phase: "质检中")
                    }
                    try Self.verifyManifestReferences(
                        manifest, reader: reader)
                    guard reader.entries.count
                            == 1 + covers.count + avatarFiles.count
                    else {
                        throw KinoBackupError.message(
                            "包内文件数对不上（写入 "
                            + "\(1 + covers.count + avatarFiles.count)"
                            + "，读出 \(reader.entries.count)）")
                    }
                } catch {
                    throw KinoBackupError.message(
                        "导出质检没通过："
                        + error.localizedDescription
                        + "。这份备份包不要用，请重新导出。")
                }

                // 女优/女演员计数从实际写入的条目 + 档案
                // 当场数，与女优页口径一致（可见条目按
                // 分类归属分组，再按档案分类分两类）。
                var categoryByName: [String: ActressProfileCategory]
                    = [:]
                for profile in profiles {
                    categoryByName[profile.name] = profile.category
                }
                var leadNames = Set<String>()
                for entry in backupEntries
                where entry.isLibraryVisible {
                    if let lead = entry.effectiveCategoryActress,
                       !lead.isEmpty {
                        leadNames.insert(lead)
                    }
                }
                var actresses = 0
                var performers = 0
                for name in leadNames {
                    if (categoryByName[name] ?? .actress)
                        == .actress {
                        actresses += 1
                    } else {
                        performers += 1
                    }
                }
                let packageBytes = (try? FileManager.default
                    .attributesOfItem(atPath: destination.path))?
                    [.size] as? NSNumber
                return ExportOutcome(
                    filmCount: backupEntries.count,
                    imageCount: covers.count + avatarFiles.count,
                    coverCount: covers.count,
                    avatarCount: avatarFiles.count,
                    actresses: actresses,
                    performers: performers,
                    packageBytes: packageBytes?.int64Value ?? 0)
            }.value
        } catch {
            backupProgressPhase = ""
            backupStatusText = "导出失败："
                + error.localizedDescription
            throw error
        }

        let sizeText = ByteCountFormatter.string(
            fromByteCount: outcome.packageBytes, countStyle: .file)
        backupProgress = 1
        backupProgressPhase = "完成"
        backupStatusText = "备份完成，质检通过："
            + "\(outcome.filmCount)部影片 · "
            + "\(outcome.imageCount)张图片，"
            + "女优\(outcome.actresses)位 · "
            + "女演员\(outcome.performers)位，\(sizeText)。"
            + "请在分享面板选「存储到文件」存到手机本地，"
            + "或发给另一台设备导入。"
        backupCompletion = BackupCompletion(
            title: "备份完成",
            countsLine: "\(outcome.filmCount)部影片 · "
                + "\(outcome.imageCount)张图片",
            actressLine: "女优\(outcome.actresses)位 · "
                + "女演员\(outcome.performers)位",
            detailLine: "质检通过 · \(sizeText)"
                + "（封面\(outcome.coverCount)张、"
                + "自定义头像\(outcome.avatarCount)张）")
        return destination
    }

    /// 清单引用对数（导出质检/导入前质检共用）：
    /// 清单里引用的每张封面/头像，包里必须真有且
    /// 大小对得上；缺一张、大小差一字节都判坏包。
    nonisolated static func verifyManifestReferences(
        _ manifest: KinoBackupManifest,
        reader: ZipStoredReader
    ) throws {
        for cover in manifest.covers {
            guard let entry = reader.entry(
                    named: "Covers/\(cover.fileName)") else {
                throw KinoBackupError.message(
                    "备份包缺图片：\(cover.fileName)")
            }
            guard Int64(entry.size) == cover.size else {
                throw KinoBackupError.message(
                    "备份包图片大小对不上：\(cover.fileName)")
            }
        }
        for avatar in manifest.customAvatars ?? [] {
            guard let entry = reader.entry(
                    named: "Avatars/\(avatar.fileName)") else {
                throw KinoBackupError.message(
                    "备份包缺头像：\(avatar.fileName)")
            }
            guard Int64(entry.size) == avatar.size else {
                throw KinoBackupError.message(
                    "备份包头像大小对不上：\(avatar.fileName)")
            }
        }
    }

    /// 导出前自定义头像文件头校验（含旧版 XOR 包装）。
    private nonisolated static func hasValidImageHeader(
        at url: URL
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let head = (try? handle.read(upToCount: 16)) ?? nil
        else { return false }
        return CoverCache.isImageData(head)
            || CoverCache.decodeImagePayload(head) != nil
    }

    // MARK: - 导入备份

    /// 导入 .kinobackup 备份包，返回结果说明。
    /// 合并规则：已有条目按 entryID/文件键/番号匹配
    /// 补全封面与信息（本轮已认领条目不重复合并，
    /// 同番号拆分兄弟单独建条）；新条目直接加入（之后
    /// 重新导入主文件会按 pickcode 对上，不会重复）；
    /// 本地手动主演不被覆盖；封面本地缺失或备份较新才写入。
    /// 演员档案：备份里有的覆盖同名本地档案（分类 +
    /// 自定义头像），备份里没有的本地档案保留；旧备份
    /// 无档案字段时不触碰本地档案。档案引用的头像文件
    /// 缺失/损坏时整条档案跳过，本地原档案保留。
    func importBackupPackage(from url: URL,
                             mode: BackupImportMode) async throws -> String {
        guard !isBackupWorking, !isScanning, !isScraping else {
            throw KinoBackupError.message(
                "正在导入/刮削/处理备份，请等当前任务完成再试")
        }
        isBackupWorking = true
        backupCompletion = nil
        backupStatusText = "正在导入备份…"
        backupProgress = 0
        backupProgressTitle = "正在导入备份包"
        backupProgressPhase = "质检中"
        defer { isBackupWorking = false }
        let reporter = BackupProgressReporter(store: self)

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "kino-backup-import-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagingAvatars = staging.appendingPathComponent(
            "Avatars", isDirectory: true)

        // 阶段权重（每阶段内部按真实字节/条数走）：
        // 质检 0–30%、解包 30–55%、合并 55–70%、
        // 封面落盘 70–92%、档案收尾 92–96%、
        // 建立索引 96–99.9%，完成才到 100%。
        let manifest: KinoBackupManifest
        do {
            manifest = try await Task.detached(
                priority: .userInitiated
            ) {
                let reader: ZipStoredReader
                do {
                    reader = try ZipStoredReader(url: url)
                } catch {
                    // 兜底：纯 JSON 清单（无封面）也认。
                    // 质检 = 清单能解码 + 标识/版本对。
                    if let data = try? Data(contentsOf: url),
                       let decoded = try? JSONDecoder().decode(
                           KinoBackupManifest.self, from: data),
                       decoded.magic
                           == KinoBackupManifest.magicValue,
                       decoded.formatVersion
                           <= KinoBackupManifest.currentFormatVersion {
                        reporter.report(0.30, phase: "质检中")
                        return decoded
                    }
                    throw error
                }
                guard let manifestEntry = reader.entry(
                        named: "manifest.json") else {
                    throw KinoBackupError.message(
                        "这不是 Noir 备份包（缺 manifest.json）")
                }
                let manifestData = try reader.data(for: manifestEntry)
                let decoded = try JSONDecoder().decode(
                    KinoBackupManifest.self, from: manifestData)
                guard decoded.magic
                        == KinoBackupManifest.magicValue else {
                    throw KinoBackupError.message(
                        "这不是 Noir 备份包（标识不匹配）")
                }
                guard decoded.formatVersion
                        <= KinoBackupManifest.currentFormatVersion
                else {
                    throw KinoBackupError.message(
                        "备份包版本太新，请先升级 Noir 再导入")
                }
                // 导入前质检：逐文件 CRC + 清单引用对数，
                // 全过才解包。坏包在这里拦住，现有片库
                // 一根汗毛都不动。
                do {
                    try reader.verifyAll { verified, total in
                        let fraction = total > 0
                            ? Double(verified) / Double(total) : 1
                        reporter.report(
                            0.30 * fraction, phase: "质检中")
                    }
                    try Self.verifyManifestReferences(
                        decoded, reader: reader)
                } catch {
                    throw KinoBackupError.message(
                        "导入前质检没通过："
                        + error.localizedDescription
                        + "。现有片库没有动，请换一份备份包再试。")
                }
                // 解包到暂存目录（后台流式，逐块进度）。
                try FileManager.default.createDirectory(
                    at: staging, withIntermediateDirectories: true)
                let extractTotal = decoded.covers.reduce(UInt64(0)) {
                        $0 + UInt64(max($1.size, 0))
                    } + (decoded.customAvatars ?? []).reduce(
                        UInt64(0)) { $0 + UInt64(max($1.size, 0)) }
                var extracted: UInt64 = 0
                func extractProgress(_ chunk: UInt64) {
                    extracted += chunk
                    let fraction = extractTotal > 0
                        ? Double(extracted) / Double(extractTotal)
                        : 1
                    reporter.report(
                        0.30 + 0.25 * min(fraction, 1),
                        phase: "解包中")
                }
                for cover in decoded.covers {
                    guard let entry = reader.entry(
                            named: "Covers/\(cover.fileName)")
                    else {
                        // 质检已保证存在；走到这里说明包在
                        // 质检后被换掉，按坏包处理。
                        throw KinoBackupError.message(
                            "备份包缺图片：\(cover.fileName)")
                    }
                    let safeName = (cover.fileName as NSString)
                        .lastPathComponent
                    try reader.extract(
                        entry,
                        to: staging.appendingPathComponent(safeName),
                        progress: extractProgress)
                }
                let avatarInfos = decoded.customAvatars ?? []
                if !avatarInfos.isEmpty {
                    try FileManager.default.createDirectory(
                        at: stagingAvatars,
                        withIntermediateDirectories: true)
                    for avatar in avatarInfos {
                        guard let entry = reader.entry(
                                named: "Avatars/\(avatar.fileName)")
                        else {
                            throw KinoBackupError.message(
                                "备份包缺头像：\(avatar.fileName)")
                        }
                        let safeName = (avatar.fileName as NSString)
                            .lastPathComponent
                        try reader.extract(
                            entry,
                            to: stagingAvatars
                                .appendingPathComponent(safeName),
                            progress: extractProgress)
                    }
                }
                reporter.report(0.55, phase: "解包中")
                return decoded
            }.value
        } catch {
            backupProgressPhase = ""
            backupStatusText = "导入失败："
                + error.localizedDescription
            throw error
        }

        guard manifest.magic == KinoBackupManifest.magicValue else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（标识不匹配）")
        }

        // 合并（分片让出主线程，进度按已处理条目数）。
        let summary = await mergeBackupManifest(manifest) {
            done, total in
            let fraction = total > 0
                ? Double(done) / Double(total) : 1
            reporter.report(
                0.55 + 0.15 * fraction, phase: "合并中")
        }

        // 封面落盘：本地缺失才写；已有且备份较新才
        // 覆盖。按字节进度，每 50 张让出主线程，
        // 几万张图界面不僵。
        var restoredCovers = 0
        let restoreTotal = manifest.covers.reduce(UInt64(0)) {
            $0 + UInt64(max($1.size, 0))
        }
        var restoreDone: UInt64 = 0
        for (index, cover) in manifest.covers.enumerated() {
            restoreDone += UInt64(max(cover.size, 0))
            if index % 50 == 0 || index == manifest.covers.count - 1 {
                let fraction = restoreTotal > 0
                    ? Double(restoreDone) / Double(restoreTotal) : 1
                reporter.report(
                    0.70 + 0.22 * min(fraction, 1),
                    phase: "写入封面中")
                await Task.yield()
            }
            let safeName = (cover.fileName as NSString).lastPathComponent
            let staged = staging.appendingPathComponent(safeName)
            guard FileManager.default.fileExists(
                atPath: staged.path) else { continue }
            if let localDate = CoverCache.shared.coverModifiedAt(
                    for: cover.key),
               let backupDate = cover.modifiedAt,
               backupDate <= localDate {
                continue
            }
            if CoverCache.shared.restoreCoverFile(
                from: staged, code: cover.key) {
                restoredCovers += 1
            }
        }
        // 拆分条目封面补齐（旧备份封面只有番号键）。
        var copiedSplitCovers = 0
        var splitChecked = 0
        for entry in entries
        where entry.entryID?.hasPrefix("split-") == true
            && entry.id != entry.code {
            splitChecked += 1
            if splitChecked % 100 == 0 {
                await Task.yield()
            }
            for suffix in ["", "-thumb", "-115", "-frame"] {
                let sourceKey = entry.code + suffix
                let targetKey = entry.id + suffix
                if CoverCache.shared.hasCachedFile(for: sourceKey),
                   !CoverCache.shared.hasCachedFile(for: targetKey) {
                    CoverCache.shared.copy(
                        from: sourceKey, to: targetKey)
                    copiedSplitCovers += 1
                }
            }
        }
        reporter.report(0.92, phase: "同步演员档案中")
        let profileSummary = applyBackupProfiles(
            manifest, stagingAvatars: stagingAvatars)
        if restoredCovers > 0 || copiedSplitCovers > 0
            || profileSummary.restoredAvatars > 0 {
            bumpCoverRevision()
            CoverImageLoader.clearMemoryCache()
        }
        saveCache()
        reporter.report(0.96, phase: "建立索引中")
        // 导入后建一次派生索引缓存存盘，之后重进
        // 直接读，不再全量分组重数。
        await rebuildDerivedIndexCache { done, total in
            reporter.report(
                0.96 + 0.039 * Double(done) / Double(max(total, 1)),
                phase: "建立索引中")
        }

        // 完成计数当场数：影片 = 导入后库内条目，
        // 图片 = 本地封面目录 + 自定义头像目录真实
        // 文件数（后台枚举），女优/女演员按分组分类。
        let imageCount = await Task.detached(priority: .utility) {
            CoverCache.shared.usage().count
                + CoverCache.shared.customAvatarCount()
        }.value
        let actressCounts = currentActressCounts()
        var result = "导入完成，质检通过："
            + "\(entries.count)部影片 · \(imageCount)张图片，"
            + "女优\(actressCounts.actresses)位 · "
            + "女演员\(actressCounts.performers)位。"
            + "新增 \(summary.added) 部，合并补全 \(summary.merged) 部，"
            + "写入封面 \(restoredCovers) 张"
        if profileSummary.restoredAvatars > 0 {
            result += "，自定义头像 "
                + "\(profileSummary.restoredAvatars) 张"
        }
        result += "。"
        if profileSummary.skipped > 0 {
            result += "\(profileSummary.skipped) 位演员的头像文件"
                + "缺失或损坏，已跳过，本地原分类与头像保留。"
        }
        backupProgress = 1
        backupProgressPhase = "完成"
        backupStatusText = result
        progressText = result
        backupCompletion = BackupCompletion(
            title: "导入完成",
            countsLine: "\(entries.count)部影片 · "
                + "\(imageCount)张图片",
            actressLine: "女优\(actressCounts.actresses)位 · "
                + "女演员\(actressCounts.performers)位",
            detailLine: "质检通过 · 新增\(summary.added)部"
                + " · 合并补全\(summary.merged)部"
                + " · 写入封面\(restoredCovers)张")
        return result
    }

    /// 应用备份里的演员档案：同名覆盖分类与自定义
    /// 头像；备份里没有的本地档案保留；旧备份无档案
    /// 字段（nil）直接返回零计数、不触碰本地档案。
    /// 档案引用的头像不在索引内、暂存文件缺失或不是
    /// 有效图片时整条跳过，本地原档案保留。
    private func applyBackupProfiles(
        _ manifest: KinoBackupManifest,
        stagingAvatars: URL
    ) -> (applied: Int, actresses: Int, performers: Int, restoredAvatars: Int, skipped: Int) {
        guard let backupProfiles = manifest.actressProfiles
        else { return (0, 0, 0, 0, 0) }
        var avatarInfoByKey: [String: KinoBackupManifest.CoverInfo]
            = [:]
        for info in manifest.customAvatars ?? []
        where avatarInfoByKey[info.key] == nil {
            avatarInfoByKey[info.key] = info
        }
        var applied = 0
        var actresses = 0
        var performers = 0
        var restoredAvatars = 0
        var skipped = 0
        var replacedOldKeys = Set<String>()
        for profile in backupProfiles {
            // 档案按演员名精确键控，不裁剪名字，
            // 避免与本地同名档案对不上而多出一份。
            let name = profile.name
            guard !name.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty else {
                skipped += 1
                continue
            }
            let appliedProfile = profile
            if let key = profile.customAvatarKey {
                guard let info = avatarInfoByKey[key] else {
                    skipped += 1
                    continue
                }
                let safeName = (info.fileName as NSString)
                    .lastPathComponent
                let staged = stagingAvatars
                    .appendingPathComponent(safeName)
                guard CoverCache.shared.restoreCustomAvatarFile(
                        from: staged, key: key) else {
                    skipped += 1
                    continue
                }
                restoredAvatars += 1
            }
            if let oldKey = actressProfiles[name]?.customAvatarKey,
               oldKey != appliedProfile.customAvatarKey {
                replacedOldKeys.insert(oldKey)
            }
            actressProfiles[name] = appliedProfile
            applied += 1
            if appliedProfile.category == .actress {
                actresses += 1
            } else {
                performers += 1
            }
        }
        // 清掉被覆盖后已无人引用的旧头像文件；
        // 仍被保留的本地档案引用的不删。
        let referencedKeys = Set(actressProfiles.values
            .compactMap { $0.customAvatarKey })
        for key in replacedOldKeys
        where !referencedKeys.contains(key) {
            CoverCache.shared.removeCustomAvatar(key: key)
        }
        return (applied, actresses, performers, restoredAvatars, skipped)
    }

    /// 给一份条目副本补齐唯一 entryID（备份导出用；
    /// 本地撞身份补号也复用同一套派生，本地身份与
    /// 备份身份一致）：已有 entryID 保留，nil 的同番号
    /// 第一条用 entryID=code（旧 id/封面键不变），同番号
    /// 后续兄弟与重复 entryID 的后续条目派生确定性
    /// split 身份。组内按文件签名排序定谁保留原身份，
    /// 条目顺序变化不影响分配；文件不变则多次导出
    /// 派生 ID 稳定，重复导入按精确 ID 对上不重复建。
    static func entriesWithUniqueBackupIDs(
        _ source: [LibraryEntry]
    ) -> [LibraryEntry] {
        let signatures = source.map {
            backupFileSignature($0.files)
        }
        var groups: [String: [Int]] = [:]
        for (index, entry) in source.enumerated() {
            let candidate = entry.entryID.flatMap {
                $0.isEmpty ? nil : $0
            } ?? entry.code
            groups[candidate, default: []].append(index)
        }
        var assigned: [Int: String] = [:]
        // 全部原身份先保留，派生 ID 不许撞上任何原身份。
        var used = Set(groups.keys)
        var deferred: [Int] = []
        for (candidate, indices) in groups {
            let ordered = indices.sorted { a, b in
                if signatures[a] != signatures[b] {
                    return signatures[a] < signatures[b]
                }
                return a < b
            }
            assigned[ordered[0]] = candidate
            deferred.append(contentsOf: ordered.dropFirst())
        }
        for index in deferred.sorted() {
            let base = splitBackupEntryID(
                code: source[index].code,
                files: source[index].files)
            var derived = base
            var suffix = 2
            while used.contains(derived) {
                derived = base + "-\(suffix)"
                suffix += 1
            }
            assigned[index] = derived
            used.insert(derived)
        }
        return source.enumerated().map { index, entry in
            var copy = entry
            copy.entryID = assigned[index] ?? entry.id
            return copy
        }
    }

    /// 拆分条目确定性身份：番号 + 排序后文件去重键
    /// 的 FNV-1a 哈希（不用随机种子 Hasher，跨启动
    /// 跨设备结果一致）。
    private static func splitBackupEntryID(
        code: String, files: [VideoFile]
    ) -> String {
        var hash: UInt64 = 14695981039346656037
        let text = code + "\n" + backupFileSignature(files)
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let hex = String(hash, radix: 16)
        return "split-"
            + String(repeating: "0",
                     count: max(0, 16 - hex.count)) + hex
    }

    private static func backupFileSignature(
        _ files: [VideoFile]
    ) -> String {
        files.map { $0.dedupeKey }.sorted()
            .joined(separator: "\n")
    }

    /// 导出封面别名：条目在备份副本里派生了新身份时，
    /// 封面键随 id 变（主封面/竖版/115/帧四种键），
    /// 把旧键封面文件以新键再放一份进包，恢复后拆分
    /// 兄弟封面与手机上显示一致。目标键已有文件不加。
    private static func coverFilesWithSplitAliases(
        _ covers: [(key: String, url: URL,
                    size: Int64, modifiedAt: Date?)],
        originalEntries: [LibraryEntry],
        backupEntries: [LibraryEntry]
    ) -> [(key: String, url: URL,
           size: Int64, modifiedAt: Date?)] {
        var byKey: [String: (key: String, url: URL,
                             size: Int64, modifiedAt: Date?)] = [:]
        for cover in covers where byKey[cover.key] == nil {
            byKey[cover.key] = cover
        }
        var result = covers
        var existingKeys = Set(covers.map { $0.key })
        for (original, backup) in zip(originalEntries,
                                      backupEntries)
        where original.id != backup.id {
            for suffix in ["", "-thumb", "-115", "-frame"] {
                let sourceKey = original.id + suffix
                let targetKey = backup.id + suffix
                guard let source = byKey[sourceKey],
                      !existingKeys.contains(targetKey)
                else { continue }
                result.append((key: targetKey, url: source.url,
                               size: source.size,
                               modifiedAt: source.modifiedAt))
                existingKeys.insert(targetKey)
            }
        }
        return result
    }

    /// 合并清单到当前媒体库，返回新增/合并计数。
    private func mergeBackupManifest(
        _ manifest: KinoBackupManifest,
        progress: ((Int, Int) -> Void)? = nil
    ) async -> (added: Int, merged: Int) {
        // 本地归类文件夹映射：同 id 优先，其次同名；
        // 新文件夹保留原 id（被占则换新 id 并记录映射）。
        var folderIDMap: [String: String] = [:]
        for folder in manifest.uncategorizedFolders {
            if uncategorizedFolders.contains(where: { $0.id == folder.id }) {
                folderIDMap[folder.id] = folder.id
            } else if let sameName = uncategorizedFolders.first(
                        where: { $0.name == folder.name }) {
                folderIDMap[folder.id] = sameName.id
            } else {
                var copy = folder
                copy.parentID = folder.parentID.flatMap {
                    folderIDMap[$0] ?? $0
                }
                uncategorizedFolders.append(copy)
                folderIDMap[folder.id] = copy.id
            }
        }
        // 父级后补映射（子文件夹先于父级出现时）。
        for index in uncategorizedFolders.indices {
            if let parent = uncategorizedFolders[index].parentID,
               let mapped = folderIDMap[parent],
               mapped != parent {
                uncategorizedFolders[index].parentID = mapped
            }
        }

        // 已有条目索引：文件键 + 条目身份 + 番号键。
        // 备份条目已补齐唯一 entryID 后精确身份优先；
        // 文件键/番号兜底只匹配本轮未认领下标，绝不
        // 把同番号第二条合并进刚认领的第一条。
        var indexByFileKey: [String: Int] = [:]
        var indexByCodeKey: [String: Int] = [:]
        var indexByEntryID: [String: Int] = [:]
        func rebuildIndex() {
            indexByFileKey = [:]
            indexByCodeKey = [:]
            indexByEntryID = [:]
            for (index, entry) in entries.enumerated() {
                indexByEntryID[entry.id] = index
                if entry.entryID == nil {
                    indexByCodeKey[
                        CodeExtractor.normalizeKey(entry.code)]
                        = index
                }
                for file in entry.files {
                    indexByFileKey[file.dedupeKey] = index
                    if !file.pickcode.isEmpty {
                        indexByFileKey["pc:\(file.pickcode)"] = index
                    }
                    if !file.fid.isEmpty {
                        indexByFileKey["fid:\(file.fid)"] = index
                    }
                }
            }
        }
        rebuildIndex()

        // 备份条目先补齐唯一 entryID（旧备份 nil 条目
        // 同番号拆分兄弟在此派生 split 身份，与新版
        // 导出派生规则一致）。本轮每个本地条目只被
        // 一条备份条目认领：精确 entryID 优先，文件键/
        // 番号兜底只能匹配未认领下标，已被认领就单独
        // 新建——同番号第二条不再并进第一条。
        let backupEntries = Self.entriesWithUniqueBackupIDs(
            manifest.entries)
        var claimed = Set<Int>()
        var added = 0
        var merged = 0
        for (entryIndex, backupEntry) in backupEntries.enumerated() {
            // 分片让出主线程：几千条合并时界面不僵，
            // 进度按已处理条目真实上报。
            if entryIndex % 50 == 0 {
                progress?(entryIndex, backupEntries.count)
                await Task.yield()
            }
            var matchIndex: Int?
            if let entryID = backupEntry.entryID,
               let found = indexByEntryID[entryID],
               !claimed.contains(found) {
                matchIndex = found
            }
            if matchIndex == nil {
                for file in backupEntry.files {
                    if let found = indexByFileKey[file.dedupeKey],
                       !claimed.contains(found) {
                        matchIndex = found
                        break
                    }
                }
            }
            if matchIndex == nil, backupEntry.entryID == nil,
               let found = indexByCodeKey[
                   CodeExtractor.normalizeKey(backupEntry.code)],
               !claimed.contains(found) {
                matchIndex = found
            }

            guard let index = matchIndex else {
                var copy = backupEntry
                // 身份键已被库中条目占用（该条目本轮已被
                // 其他备份条目认领）时派生新 split 身份，
                // 不建重复 id 条目。
                if entries.contains(where: { $0.id == copy.id }) {
                    var derived = Self.splitBackupEntryID(
                        code: copy.code, files: copy.files)
                    var suffix = 2
                    while entries.contains(
                        where: { $0.id == derived }) {
                        derived = Self.splitBackupEntryID(
                            code: copy.code, files: copy.files)
                            + "-\(suffix)"
                        suffix += 1
                    }
                    copy.entryID = derived
                }
                copy.uncategorizedFolderID =
                    backupEntry.uncategorizedFolderID.flatMap {
                        folderIDMap[$0]
                    }
                entries.append(copy)
                claimed.insert(entries.count - 1)
                added += 1
                rebuildIndex()
                continue
            }

            claimed.insert(index)
            merged += 1
            // 文件合并去重，字幕挂载合并。
            var fileIndexByKey: [String: Int] = [:]
            for (fileIndex, file) in entries[index].files.enumerated() {
                fileIndexByKey[file.dedupeKey] = fileIndex
            }
            for file in backupEntry.files {
                if let fileIndex = fileIndexByKey[file.dedupeKey] {
                    var local = entries[index].files[fileIndex]
                    var subtitleKeys = Set(
                        (local.subtitles ?? []).map { $0.dedupeKey })
                    var subtitles = local.subtitles ?? []
                    for subtitle in file.subtitles ?? []
                    where subtitleKeys.insert(
                        subtitle.dedupeKey).inserted {
                        subtitles.append(subtitle)
                    }
                    local.subtitles = subtitles.isEmpty
                        ? local.subtitles : subtitles
                    if (local.thumbURL ?? "").isEmpty {
                        local.thumbURL = file.thumbURL
                    }
                    if local.parentCID == nil {
                        local.parentCID = file.parentCID
                    }
                    entries[index].files[fileIndex] = local
                } else {
                    entries[index].files.append(file)
                }
            }
            // 元数据合并（手动主演最后统一压回第一位）。
            entries[index].metadata = Self.mergedMetadata(
                local: entries[index].metadata,
                backup: backupEntry.metadata)
            if let metadata = entries[index].metadata,
               !metadata.isFilenameFallback {
                entries[index].state = .success
            }
            // 手动主演：本地有则保留（导入不覆盖），
            // 本地没有才采用备份的。
            if entries[index].manualLeadActress == nil,
               let backupLead = backupEntry.manualLeadActress {
                entries[index].manualLeadActress = backupLead
                entries[index].manualLeadActressUpdatedAt =
                    backupEntry.manualLeadActressUpdatedAt
                entries[index].leadActressConfirmed =
                    backupEntry.leadActressConfirmed
            }
            if entries[index].leadActressConfirmed == nil {
                entries[index].leadActressConfirmed =
                    backupEntry.leadActressConfirmed
            }
            if let manual = entries[index].manualLeadActress,
               var metadata = entries[index].metadata {
                var actresses = metadata.actresses.filter {
                    $0.trimmingCharacters(
                        in: .whitespacesAndNewlines) != manual
                }
                actresses.insert(manual, at: 0)
                metadata.actresses = actresses
                entries[index].metadata = metadata
            }
            // 手动演员归类：本地有则保留，本地
            // 没有才采用备份的；采用后移出未归类文件夹，
            // 与归类真同步一致。导出走整条目 Codable，
            // 新字段自动进备份包，旧包无此字段兼容解码。
            if entries[index].manualCategoryActress == nil,
               let category = backupEntry.manualCategoryActress {
                entries[index].manualCategoryActress = category
                entries[index].manualCategoryUpdatedAt =
                    backupEntry.manualCategoryUpdatedAt
                entries[index].uncategorizedFolderID = nil
            }
            if entries[index].uncategorizedFolderID == nil,
               let folderID = backupEntry.uncategorizedFolderID {
                entries[index].uncategorizedFolderID =
                    folderIDMap[folderID]
            }
            if entries[index].preferredPan115CoverFileID == nil {
                entries[index].preferredPan115CoverFileID =
                    backupEntry.preferredPan115CoverFileID
            }
            if entries[index].frameCoverFileID == nil {
                entries[index].frameCoverFileID =
                    backupEntry.frameCoverFileID
            }
            if entries[index].hasEmbeddedSubtitles == nil {
                entries[index].hasEmbeddedSubtitles =
                    backupEntry.hasEmbeddedSubtitles
            }
            if entries[index].isManuallyMatched == nil {
                entries[index].isManuallyMatched =
                    backupEntry.isManuallyMatched
            }
            // 核对摘出标记：本地没有才采用备份的，
            // 恢复编辑完的新备份后正常导入不并回去。
            if entries[index].isCheckExtracted == nil {
                entries[index].isCheckExtracted =
                    backupEntry.isCheckExtracted
            }
        }
        progress?(backupEntries.count, backupEntries.count)
        entries.sort { $0.code < $1.code }

        // 未识别文件/未匹配字幕合并去重；
        // 已进入条目的文件从未识别列表移出。
        let entryFileKeys = Set(entries.flatMap {
            $0.files.map { $0.dedupeKey }
        })
        var unrecognizedKeys = Set(
            unrecognizedFiles.map { $0.dedupeKey })
        for file in manifest.unrecognizedFiles
        where !entryFileKeys.contains(file.dedupeKey)
            && unrecognizedKeys.insert(file.dedupeKey).inserted {
            unrecognizedFiles.append(file)
        }
        unrecognizedFiles.removeAll {
            entryFileKeys.contains($0.dedupeKey)
        }
        let attachedSubtitleKeys = Set(entries.flatMap {
            $0.files.flatMap {
                ($0.subtitles ?? []).map { $0.dedupeKey }
            }
        })
        var unmatchedKeys = Set(unmatchedSubtitles.map { $0.dedupeKey })
        for subtitle in manifest.unmatchedSubtitles
        where !attachedSubtitleKeys.contains(subtitle.dedupeKey)
            && unmatchedKeys.insert(subtitle.dedupeKey).inserted {
            unmatchedSubtitles.append(subtitle)
        }
        unmatchedSubtitles.removeAll {
            attachedSubtitleKeys.contains($0.dedupeKey)
        }

        // 已导入文件夹记录合并（同 cid 取较新时间）。
        for record in manifest.importedFolders {
            if let index = importedFolders.firstIndex(
                    where: { $0.cid == record.cid }) {
                if record.importedAt > importedFolders[index].importedAt {
                    importedFolders[index] = record
                }
            } else {
                importedFolders.append(record)
            }
        }
        // 播放进度合并（同番号取较新）。
        for (code, progress) in manifest.playbackProgress {
            if let local = playbackProgressByCode[code],
               local.updatedAt >= progress.updatedAt {
                continue
            }
            playbackProgressByCode[code] = progress
        }
        return (added, merged)
    }

    /// 元数据合并：本地缺失/文件名兜底时采用备份真实信息；
    /// 两边都有真实信息时以较新刮削结果更新标题/类型/封面
    /// 等字段，空字段不覆盖；女优名单本地为空或备份较新
    /// 才换（手动主演由调用方压回第一位，不受影响）。
    private static func mergedMetadata(
        local: MovieMetadata?,
        backup: MovieMetadata?) -> MovieMetadata? {
        guard let backup else { return local }
        guard let local else { return backup }
        if local.isFilenameFallback, !backup.isFilenameFallback {
            return backup
        }
        if backup.isFilenameFallback {
            return local
        }
        var result = local
        let backupNewer = backup.scrapedAt > local.scrapedAt
        if backupNewer {
            if !backup.title.isEmpty { result.title = backup.title }
            if let cover = backup.coverURL, !cover.isEmpty {
                result.coverURL = cover
            }
            if let thumb = backup.thumbURL, !thumb.isEmpty {
                result.thumbURL = thumb
            }
            if !backup.tags.isEmpty { result.tags = backup.tags }
            if !backup.actresses.isEmpty {
                result.actresses = backup.actresses
            }
            result.releaseDate = backup.releaseDate ?? result.releaseDate
            result.duration = backup.duration ?? result.duration
            result.maker = backup.maker ?? result.maker
            result.series = backup.series ?? result.series
            result.rating = backup.rating ?? result.rating
            result.detailURL = backup.detailURL ?? result.detailURL
            result.source = backup.source ?? result.source
            result.coverReferer =
                backup.coverReferer ?? result.coverReferer
            result.leadActressAvatarURL =
                backup.leadActressAvatarURL
                ?? result.leadActressAvatarURL
            result.scrapedAt = backup.scrapedAt
        } else {
            // 本地较新：只补本地缺的字段。
            if (result.coverURL ?? "").isEmpty {
                result.coverURL = backup.coverURL
            }
            if (result.thumbURL ?? "").isEmpty {
                result.thumbURL = backup.thumbURL
            }
            if result.tags.isEmpty { result.tags = backup.tags }
            if result.actresses.isEmpty {
                result.actresses = backup.actresses
            }
            result.releaseDate = result.releaseDate ?? backup.releaseDate
            result.duration = result.duration ?? backup.duration
            result.maker = result.maker ?? backup.maker
            result.series = result.series ?? backup.series
            result.rating = result.rating ?? backup.rating
            result.detailURL = result.detailURL ?? backup.detailURL
            result.leadActressAvatarURL =
                result.leadActressAvatarURL
                ?? backup.leadActressAvatarURL
        }
        return result
    }
}
