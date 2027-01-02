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

/// 备份进度回报器（后台线程安全）：进度只增不减、
/// 按真实工作量（字节/条目）推进，变化够大或阶段
/// 变化才回主线程刷新，界面不卡、数字不跳不假死。
final class BackupProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastValue: Double = 0
    private var lastPhase = ""
    private let apply: @MainActor (Double, String) -> Void

    init(apply: @escaping @MainActor (Double, String) -> Void) {
        self.apply = apply
    }

    func report(_ value: Double, phase: String) {
        let clamped = min(max(value, 0), 1)
        lock.lock()
        let monotonic = max(clamped, lastValue)
        let shouldSend = monotonic - lastValue >= 0.002
            || phase != lastPhase || monotonic >= 1
        if shouldSend {
            lastValue = monotonic
            lastPhase = phase
        }
        lock.unlock()
        guard shouldSend else { return }
        let apply = self.apply
        Task { @MainActor in apply(monotonic, phase) }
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
        let reporter = BackupProgressReporter { [weak self] value, phase in
            guard let self else { return }
            self.backupProgress = value
            self.backupProgressPhase = phase
        }

        // 备份副本里每条都补唯一 entryID（本地 entries
        // 不写回）：同番号拆分兄弟各有身份证，恢复时
        // 不再按番号被合并。派生了新 ID 的条目，其封面
        // 按旧键补一份别名进包，恢复后封面键对得上。
        let backupEntries = Self.entriesWithUniqueBackupIDs(entries)
        let covers = Self.coverFilesWithSplitAliases(
            CoverCache.shared.allCoverFiles(),
            originalEntries: entries,
            backupEntries: backupEntries)
        // 自定义头像只导出档案引用的文件，避免孤儿图进包。
        // 头像文件已丢失/损坏的档案导出时清掉头像键，
        // 分类照常保留，避免备份引用不存在的图片。
        let profiles = actressProfiles.values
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
        // 多个档案万一共用同一头像键，包内只放一份。
        var seenAvatarKeys = Set<String>()
        let avatarFiles = avatarFileCandidates.filter {
            seenAvatarKeys.insert($0.key).inserted
        }
        let manifest = KinoBackupManifest(
            magic: KinoBackupManifest.magicValue,
            formatVersion: KinoBackupManifest.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "2.9.7",
            entries: backupEntries,
            unrecognizedFiles: unrecognizedFiles,
            uncategorizedFolders: uncategorizedFolders,
            importedFolders: importedFolders,
            unmatchedSubtitles: unmatchedSubtitles,
            playbackProgress: playbackProgressByCode,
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

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let fileName = "Noir备份-\(formatter.string(from: Date()))"
            + ".kinobackup"
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: destination)

        // 打包放后台流式拷贝，不卡界面。图片总字节数
        // 接近 ZIP32 的 4GB 上限或条目数接近上限时
        // 启用 ZIP64（36000 张剧照约 5GB，旧版写到
        // 4GB、进度约 79% 就失败）；小包保持旧格式。
        // 进度按真实字节：打包 2%–78%（每文件 CRC 读
        // + 写入各一半工作量），质检 78%–98%，完成
        // 100%。质检不过删掉坏包、报明原因，绝不把
        // 没验过的包当成功交出去。
        let coverFiles = covers
        let customAvatarFiles = avatarFiles
        let imageBytes = coverFiles.reduce(Int64(0)) { $0 + $1.size }
            + customAvatarFiles.reduce(Int64(0)) { $0 + $1.size }
        let useZip64 = imageBytes > 4_000_000_000
            || coverFiles.count + customAvatarFiles.count > 60_000
        let expectedEntries = manifest.entries.count
        let expectedCovers = manifest.covers.count
        let expectedAvatars = manifest.customAvatars?.count ?? 0
        do {
            try await Task.detached(priority: .userInitiated) {
                let manifestData = try JSONEncoder().encode(manifest)
                var writer = try ZipStoredWriter(
                    url: destination, useZip64: useZip64)
                try writer.add(name: "manifest.json",
                               data: manifestData,
                               modifiedAt: manifest.exportedAt)
                // 每文件两遍字节（CRC 读 + 写）计工作量。
                let totalWork = max(imageBytes * 2, 1)
                var doneWork: Int64 = 0
                func packProgress(_ fileDone: Int64, base: Int64) {
                    let fraction = Double(base + fileDone)
                        / Double(totalWork)
                    reporter.report(
                        0.02 + 0.76 * min(fraction, 1),
                        phase: "打包中")
                }
                for cover in coverFiles {
                    let base = doneWork
                    try writer.addFile(
                        name: "Covers/\(cover.key).jpg",
                        url: cover.url,
                        modifiedAt: cover.modifiedAt
                            ?? manifest.exportedAt) { fileDone in
                        packProgress(fileDone, base: base)
                    }
                    doneWork += cover.size * 2
                }
                for avatar in customAvatarFiles {
                    let base = doneWork
                    try writer.addFile(
                        name: "Avatars/\(avatar.key).jpg",
                        url: avatar.url,
                        modifiedAt: avatar.modifiedAt
                            ?? manifest.exportedAt) { fileDone in
                        packProgress(fileDone, base: base)
                    }
                    doneWork += avatar.size * 2
                }
                try writer.finish()
                // 导出质检：重开包、清单对账（条目/封面/
                // 头像数与写入口径一致）、逐条目 CRC 全验。
                reporter.report(0.78, phase: "质检中")
                let reader = try ZipStoredReader(url: destination)
                guard let manifestEntry = reader.entry(
                        named: "manifest.json") else {
                    throw KinoBackupError.message(
                        "质检失败：包内缺 manifest.json，备份未生成")
                }
                let decoded = try JSONDecoder().decode(
                    KinoBackupManifest.self,
                    from: reader.data(for: manifestEntry))
                guard decoded.magic
                        == KinoBackupManifest.magicValue,
                      decoded.entries.count == expectedEntries,
                      decoded.covers.count == expectedCovers,
                      (decoded.customAvatars?.count ?? 0)
                        == expectedAvatars,
                      reader.entries.count
                        == 1 + expectedCovers + expectedAvatars
                else {
                    throw KinoBackupError.message(
                        "质检失败：包内数量对不上，备份未生成，请重试")
                }
                try reader.verifyAll { done, total in
                    let fraction = total > 0
                        ? Double(done) / Double(total) : 1
                    reporter.report(
                        0.78 + 0.20 * min(fraction, 1),
                        phase: "质检中")
                }
            }.value
        } catch {
            // 失败不留半截包冒充成功。
            try? FileManager.default.removeItem(at: destination)
            backupProgressPhase = "导出失败"
            backupStatusText = "导出失败：\(error.localizedDescription)"
            throw error
        }

        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path))?[.size] as? NSNumber
        let sizeText = ByteCountFormatter.string(
            fromByteCount: size?.int64Value ?? 0, countStyle: .file)
        let actressCounts = currentActressCounts()
        let imageCount = expectedCovers + expectedAvatars
        reporter.report(1, phase: "完成")
        backupProgress = 1
        backupProgressPhase = "完成"
        backupStatusText = "备份包已生成并质检通过："
            + "\(expectedEntries) 部影片、"
            + "\(imageCount) 张图片，\(sizeText)。"
            + "请在分享面板选「存储到文件」存到手机本地，"
            + "或发给另一台设备导入。"
        // 本地封面目录为空却有影片时明说：包里没有
        // 封面，导入另一台设备封面要重新下载，不许
        // 当成完整备份假报（2.9.7）。
        let exportCoverNote = expectedEntries > 0
            && expectedCovers == 0
            ? " · 注意：本地无封面文件，包内不含封面"
            : ""
        if !exportCoverNote.isEmpty {
            backupStatusText += "注意：本地封面目录为空，"
                + "备份包内没有封面文件。"
        }
        backupCompletion = BackupCompletionInfo(
            title: "导出完成",
            countsLine: "\(expectedEntries)部影片 · "
                + "\(imageCount)张图片",
            actressLine: "女优\(actressCounts.actresses)位 · "
                + "女演员\(actressCounts.performers)位",
            detailLine: "质检通过 · \(sizeText)"
                + exportCoverNote)
        return destination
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
        let reporter = BackupProgressReporter { [weak self] value, phase in
            guard let self else { return }
            self.backupProgress = value
            self.backupProgressPhase = phase
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        // 先质检、再解包到临时暂存目录（后台流式），
        // 全部通过才回主线程合并：坏包在动现有数据之
        // 前就被拦住，现有片库原样保留。
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "kino-backup-import-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagingAvatars = staging.appendingPathComponent(
            "Avatars", isDirectory: true)

        let manifest: KinoBackupManifest
        do {
            manifest = try await Task.detached(
                priority: .userInitiated
            ) {
                let reader: ZipStoredReader
                do {
                    reader = try ZipStoredReader(url: url)
                } catch {
                    // 兜底：纯 JSON 清单（无封面）也认，
                    // 方便排查；标识不对照样拦。
                    if let data = try? Data(contentsOf: url),
                       let decoded = try? JSONDecoder().decode(
                           KinoBackupManifest.self, from: data),
                       decoded.magic
                           == KinoBackupManifest.magicValue {
                        reporter.report(0.35, phase: "解包中")
                        return decoded
                    }
                    throw error
                }
                guard let manifestEntry = reader.entry(
                        named: "manifest.json") else {
                    throw KinoBackupError.message(
                        "这不是 Noir 备份包（缺 manifest.json），"
                        + "现有片库未动")
                }
                let manifestData = try reader.data(for: manifestEntry)
                let decoded = try JSONDecoder().decode(
                    KinoBackupManifest.self, from: manifestData)
                guard decoded.magic
                        == KinoBackupManifest.magicValue else {
                    throw KinoBackupError.message(
                        "这不是 Noir 备份包（标识不匹配），"
                        + "现有片库未动")
                }
                guard decoded.formatVersion
                        <= KinoBackupManifest.currentFormatVersion
                else {
                    throw KinoBackupError.message(
                        "备份包版本太新，请先升级 Noir 再导入")
                }
                // 清单对账：清单列的每张图包里必须真有、
                // 大小必须对上；缺图/对不上就是坏包，拦。
                var missing = 0
                var sizeMismatch = 0
                for cover in decoded.covers {
                    guard let entry = reader.entry(
                        named: "Covers/\(cover.fileName)")
                    else { missing += 1; continue }
                    if Int64(entry.size) != cover.size {
                        sizeMismatch += 1
                    }
                }
                for avatar in decoded.customAvatars ?? [] {
                    guard let entry = reader.entry(
                        named: "Avatars/\(avatar.fileName)")
                    else { missing += 1; continue }
                    if Int64(entry.size) != avatar.size {
                        sizeMismatch += 1
                    }
                }
                guard missing == 0, sizeMismatch == 0 else {
                    throw KinoBackupError.message(
                        "质检未通过：备份包缺失 \(missing) 张图片、"
                        + "\(sizeMismatch) 张大小对不上，"
                        + "已拦住，现有片库未动")
                }
                // 整包 CRC 质检（质检 0%–35%，按字节）。
                try reader.verifyAll { done, total in
                    let fraction = total > 0
                        ? Double(done) / Double(total) : 1
                    reporter.report(
                        0.35 * min(fraction, 1), phase: "质检中")
                }
                // 解包到暂存（35%–60%，按字节）。
                try FileManager.default.createDirectory(
                    at: staging, withIntermediateDirectories: true)
                let imageInfos: [(prefix: String,
                                   info: KinoBackupManifest.CoverInfo,
                                   folder: URL)] =
                    decoded.covers.map {
                        ("Covers", $0, staging)
                    } + (decoded.customAvatars ?? []).map {
                        ("Avatars", $0, stagingAvatars)
                    }
                if !(decoded.customAvatars ?? []).isEmpty {
                    try FileManager.default.createDirectory(
                        at: stagingAvatars,
                        withIntermediateDirectories: true)
                }
                let totalBytes = max(
                    imageInfos.reduce(Int64(0)) { $0 + $1.info.size },
                    1)
                var doneBytes: Int64 = 0
                for item in imageInfos {
                    guard let entry = reader.entry(
                        named: "\(item.prefix)/\(item.info.fileName)")
                    else { continue }
                    // 文件名只取最后一段，防包内路径穿越。
                    let safeName = (item.info.fileName as NSString)
                        .lastPathComponent
                    try reader.extract(
                        entry,
                        to: item.folder
                            .appendingPathComponent(safeName))
                    doneBytes += item.info.size
                    reporter.report(
                        0.35 + 0.25 * min(
                            Double(doneBytes) / Double(totalBytes), 1),
                        phase: "解包中")
                }
                return decoded
            }.value
        } catch {
            backupProgressPhase = "导入失败"
            backupStatusText =
                "导入失败：\(error.localizedDescription)"
            throw error
        }

        guard manifest.magic == KinoBackupManifest.magicValue else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（标识不匹配），现有片库未动")
        }

        // 合并（60%–75%）：分段让出主线程，进度跟随
        // 已处理条目数，界面不假死。
        reporter.report(0.60, phase: "合并中")
        backupProgress = max(backupProgress, 0.60)
        backupProgressPhase = "合并中"
        let summary = await mergeBackupManifest(manifest) {
            done, total in
            let fraction = total > 0
                ? Double(done) / Double(total) : 1
            reporter.report(
                0.60 + 0.15 * min(fraction, 1), phase: "合并中")
        }

        // 封面落盘（75%–92%）：本地缺失才写；已有且
        // 备份较新才覆盖，不拿旧封面盖掉本地新封面。
        // 分段让出主线程。
        reporter.report(0.75, phase: "写入封面中")
        backupProgressPhase = "写入封面中"
        var restoredCovers = 0
        var skippedExistingCovers = 0
        var missingStagedCovers = 0
        var failedCovers = 0
        for (index, cover) in manifest.covers.enumerated() {
            if index % 50 == 0 {
                if !manifest.covers.isEmpty {
                    let value = 0.75 + 0.17 * Double(index)
                        / Double(manifest.covers.count)
                    reporter.report(value, phase: "写入封面中")
                    backupProgress = max(backupProgress, value)
                }
                await Task.yield()
            }
            let safeName = (cover.fileName as NSString).lastPathComponent
            let staged = staging.appendingPathComponent(safeName)
            guard FileManager.default.fileExists(
                atPath: staged.path) else {
                missingStagedCovers += 1
                continue
            }
            if let localDate = CoverCache.shared.coverModifiedAt(
                    for: cover.key),
               let backupDate = cover.modifiedAt,
               backupDate <= localDate {
                skippedExistingCovers += 1
                continue
            }
            if CoverCache.shared.restoreCoverFile(
                from: staged, code: cover.key) {
                restoredCovers += 1
            } else {
                failedCovers += 1
            }
        }
        // 拆分条目封面补齐：旧备份封面只有番号键，
        // 拆分兄弟恢复后封面键是 split 身份键。目标键
        // 缺图时把番号键封面（旧时两条共用同一键显示）
        // 复制过去，帧/115 主封面不丢；已有图不覆盖。
        var copiedSplitCovers = 0
        var splitChecked = 0
        for entry in entries
        where entry.entryID?.hasPrefix("split-") == true
            && entry.id != entry.code {
            splitChecked += 1
            if splitChecked % 100 == 0 { await Task.yield() }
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
        // 演员档案同步：备份里有的覆盖同名本地档案，
        // 没有的本地档案保留；头像文件缺失/损坏的档案
        // 整条跳过，本地原档案不动，不影响片库合并。
        reporter.report(0.92, phase: "同步演员档案中")
        backupProgressPhase = "同步演员档案中"
        let profileSummary = applyBackupProfiles(
            manifest, stagingAvatars: stagingAvatars)
        if restoredCovers > 0 || copiedSplitCovers > 0
            || profileSummary.restoredAvatars > 0 {
            bumpCoverRevision()
            CoverImageLoader.clearMemoryCache()
        }
        saveCache()
        // 建派生清单存盘（94%–99%）：之后退软件重进
        // 直接读清单，不再全库重新清点缓冲。
        reporter.report(0.94, phase: "建立清单中")
        backupProgress = max(backupProgress, 0.94)
        backupProgressPhase = "建立清单中"
        await rebuildDerivedIndexAndPersist()

        // 完成计数当场真实数：影片 = 导入后库内条目，
        // 图片 = 本地封面目录 + 自定义头像目录真实
        // 文件数，女优/女演员按分组分类。绝不写死。
        let imageCount = await Task.detached(priority: .utility) {
            CoverCache.shared.usage().count
                + CoverCache.shared.customAvatarCount()
        }.value
        let actressCounts = currentActressCounts()
        // 封面对账：包内封面 = 写入 + 本地已有跳过 +
        // 解包缺失 + 写入失败，任何一张没落盘都明说，
        // 不许静默假装成功（2.9.7）。
        var coverNote = ""
        if manifest.covers.isEmpty, !entries.isEmpty {
            coverNote = "注意：备份包内没有封面文件，"
                + "封面将按需重新下载。"
        } else if missingStagedCovers > 0 || failedCovers > 0 {
            coverNote = "注意：包内封面 \(manifest.covers.count) 张，"
                + "写入 \(restoredCovers) 张，"
                + "本地已有跳过 \(skippedExistingCovers) 张，"
                + "解包缺失 \(missingStagedCovers) 张，"
                + "写入失败 \(failedCovers) 张，"
                + "没落盘的封面将按需重新下载。"
        }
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
        if !coverNote.isEmpty {
            result += coverNote
        }
        if profileSummary.skipped > 0 {
            result += "\(profileSummary.skipped) 位演员的头像文件"
                + "缺失或损坏，已跳过，本地原分类与头像保留。"
        }
        reporter.report(1, phase: "完成")
        backupProgress = 1
        backupProgressPhase = "完成"
        backupStatusText = result
        progressText = result
        backupCompletion = BackupCompletionInfo(
            title: "导入完成",
            countsLine: "\(entries.count)部影片 · "
                + "\(imageCount)张图片",
            actressLine: "女优\(actressCounts.actresses)位 · "
                + "女演员\(actressCounts.performers)位",
            detailLine: "质检通过 · 新增\(summary.added)部"
                + " · 合并补全\(summary.merged)部"
                + " · 写入封面\(restoredCovers)张"
                + (coverNote.isEmpty ? "" : " · " + coverNote))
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
        var existingIDs = Set(entries.map { $0.id })
        for (backupIndex, backupEntry) in backupEntries.enumerated() {
            if backupIndex % 200 == 0 {
                progress?(backupIndex, backupEntries.count)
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
                if existingIDs.contains(copy.id) {
                    var derived = Self.splitBackupEntryID(
                        code: copy.code, files: copy.files)
                    var suffix = 2
                    while existingIDs.contains(derived) {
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
                existingIDs.insert(copy.id)
                added += 1
                // 增量更新索引（与整表重建同口径）：此前
                // 每新增一条就全库重建索引，空库导入
                // 五千部是平方级、主线程假死。
                let newIndex = entries.count - 1
                indexByEntryID[copy.id] = newIndex
                if copy.entryID == nil {
                    indexByCodeKey[
                        CodeExtractor.normalizeKey(copy.code)]
                        = newIndex
                }
                for file in copy.files {
                    indexByFileKey[file.dedupeKey] = newIndex
                    if !file.pickcode.isEmpty {
                        indexByFileKey["pc:\(file.pickcode)"]
                            = newIndex
                    }
                    if !file.fid.isEmpty {
                        indexByFileKey["fid:\(file.fid)"]
                            = newIndex
                    }
                }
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
            // 预览图/预告片随较新刮削结果走：此前合并
            // 不带 stillURLs，导入后预览图张数会丢。
            if let stills = backup.stillURLs, !stills.isEmpty {
                result.stillURLs = stills
                result.stillSource = backup.stillSource
                    ?? result.stillSource
            }
            result.trailerURL = backup.trailerURL
                ?? result.trailerURL
            result.actressInfoVersion = backup.actressInfoVersion
                ?? result.actressInfoVersion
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
            if (result.stillURLs ?? []).isEmpty {
                result.stillURLs = backup.stillURLs
                result.stillSource = result.stillSource
                    ?? backup.stillSource
            }
            result.trailerURL = result.trailerURL
                ?? backup.trailerURL
            result.actressInfoVersion = result.actressInfoVersion
                ?? backup.actressInfoVersion
        }
        return result
    }
}
