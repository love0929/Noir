import Foundation

enum JavDBError: LocalizedError {
    case notFound(String)
    case blocked(String)
    case network(String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let code):
            return "JavDB 未找到番号 \(code)"
        case .blocked(let detail):
            return "JavDB 访问受限（可能需要登录/VIP 或地区限制）：\(detail)"
        case .network(let msg):
            return "网络错误：\(msg)"
        case .parseFailed(let detail):
            return "页面解析失败，JavDB 可能已改版：\(detail)"
        }
    }
}

/// JavDB 刮削器：纯 URLSession + 正则解析 HTML，不引入第三方库。
///
/// 注意：JavDB 对未登录/部分地区/IP 有访问限制（跳转登录页、403、
/// Cloudflare 验证等），且部分内容需要 VIP。本刮削器只做公开页面解析，
/// 失败时抛出明确错误，由上层记录并提供重试，不做绕过限制的处理。
struct JavDBScraper {
    private static let baseURL = "https://javdb.com"
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 按番号刮削。内部串行发两次请求（搜索+详情），调用方负责条目间限速。
    func scrape(code: String) async throws -> MovieMetadata {
        let searchHTML = try await fetchHTML(path: "/search?q=\(code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code)&f=all")
        guard let detailPath = Self.findDetailPath(in: searchHTML, code: code) else {
            throw JavDBError.notFound(code)
        }
        let detailHTML = try await fetchHTML(path: detailPath)
        return try Self.parseDetail(html: detailHTML, code: code, detailPath: detailPath)
    }

    /// 手动 JavDB 刮剧照：搜索番号精确匹配进详情，
    /// 只抓剧照区大图，番号核对页面，刮不到抛明确原因。
    func scrapeStills(code: String) async throws
        -> [(large: String, thumb: String)] {
        // 长等待+重试：开/关 VPN 哪个通哪个，不死磕。
        // 搜索多拼法宽松匹配：带横杠/去横杠/小写都试，
        // 任一拼法找到番号对上的详情就用。
        let queries = [code,
                       code.replacingOccurrences(of: "-", with: ""),
                       code.lowercased(),
                       code.replacingOccurrences(of: "-", with: "")
                           .lowercased(),
                       code.replacingOccurrences(of: "-", with: " ")]
        var detailPath: String?
        var lastError: Error?
        for query in queries where detailPath == nil {
            do {
                let html = try await fetchHTML(
                    path: "/search?q=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query)&f=all",
                    timeout: 30, retries: 1)
                detailPath = Self.findDetailPath(in: html, code: code)
            } catch {
                lastError = error
            }
        }
        guard let detailPath else {
            if let lastError { throw lastError }
            throw JavDBError.notFound(code)
        }
        let detailHTML = try await fetchHTML(
            path: detailPath, timeout: 30, retries: 2)
        return try await Self.parsePreviewStills(
            html: detailHTML, code: code)
    }

    static func parsePreviewStills(
        html: String, code: String
    ) async throws -> [(large: String, thumb: String)] {
        let panelCode = firstCapture(
            pattern: #"<strong>\s*(?:番號|番号|識別碼|识别码)[:：]?\s*</strong>\s*<span[^>]*>(.*?)</span>"#,
            in: html, options: [.dotMatchesLineSeparators])
            .map { stripTags($0) }
        let key = CodeExtractor.normalizeKey(code)
        if let panelCode, !panelCode.isEmpty {
            guard CodeExtractor.normalizeKey(panelCode) == key else {
                throw JavDBError.parseFailed(
                    "详情页番号 \(panelCode) 与 \(code) 不一致，已丢弃")
            }
        } else {
            let title = firstCapture(
                pattern: #"<title>(.*?)</title>"#, in: html) ?? ""
            guard CodeExtractor.normalizeKey(stripTags(title))
                .contains(key) else {
                throw JavDBError.parseFailed(
                    "详情页标题没有番号 \(code)，已丢弃")
            }
        }
        guard let start = html.range(of: "preview-images") else {
            throw JavDBError.parseFailed("详情页没有剧照区")
        }
        var segment = String(html[start.lowerBound...]
            .prefix(120000))
        for stop in ["magnets-content", "同系列", "演員其他",
                     "演員的其他"] {
            if let end = segment.range(of: stop) {
                segment = String(segment[..<end.lowerBound])
                break
            }
        }
        // tile-item 锚点 href 是大图、里面 img src 是小图，
        // 成对保留：预览用小图快显，保存下大图。
        func absoluteURL(_ raw: String) -> String? {
            var url = raw.replacingOccurrences(of: "&amp;", with: "&")
            if url.hasPrefix("//") { url = "https:" + url }
            if url.hasPrefix("/") { url = baseURL + url }
            return url.hasPrefix("http") ? url : nil
        }
        let cover = firstCapture(
            pattern: #"<meta[^>]+property="og:image"[^>]+content="([^"]+)""#,
            in: html)
        var pairs: [(large: String, thumb: String)] = []
        let anchorBlocks = regexMatches(
            pattern: #"<a[^>]+class="[^"]*tile-item[^"]*"[^>]*>.*?</a>"#,
            in: segment,
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        for block in anchorBlocks where !block.isEmpty {
            guard let href = firstCapture(
                    pattern: #"href="([^"]+)""#, in: block[0]),
                  let large = absoluteURL(href),
                  !large.contains("now_printing"),
                  large != cover,
                  !pairs.contains(where: { $0.large == large })
            else { continue }
            let thumbRaw = firstCapture(
                pattern: #"<img[^>]+(?:src|data-src)="([^"]+)""#,
                in: block[0])
            let thumb = thumbRaw.flatMap(absoluteURL) ?? large
            pairs.append((large, thumb))
            if pairs.count >= 20 { break }
        }
        if pairs.isEmpty {
            let imgs = regexMatches(
                pattern: #"<img[^>]+(?:src|data-src)="([^"]+)""#,
                in: segment, options: [.caseInsensitive])
                .compactMap { $0.count > 1 ? $0[1] : nil }
            for raw in imgs {
                guard let url = absoluteURL(raw),
                      !url.contains("now_printing"),
                      url != cover,
                      !pairs.contains(where: { $0.large == url })
                else { continue }
                pairs.append((url, url))
                if pairs.count >= 20 { break }
            }
        }
        let urls = pairs.map { $0.large }
        let flags = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask {
                    (i, await StillHTTP.imageReachable(
                        url, referer: "https://javdb.com/"))
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        let stills = zip(pairs, flags).filter { $0.1 }.map { $0.0 }
        guard !stills.isEmpty else {
            throw JavDBError.parseFailed(
                "剧照区图片全部打不开（图床拦截或已失效）")
        }
        return stills
    }

    // MARK: - 请求

    private func fetchHTML(path: String,
                           timeout: TimeInterval = 10,
                           retries: Int = 0) async throws -> String {
        var lastError: Error = JavDBError.network("请求失败")
        for attempt in 0...retries {
            do {
                return try await fetchHTMLOnce(
                    path: path, timeout: timeout)
            } catch let error as JavDBError {
                lastError = error
                // 只重试网络/受限（超时、403、429、登录跳转），
                // 解析失败重试也没用。
                switch error {
                case .network, .blocked:
                    if attempt < retries {
                        try? await Task.sleep(nanoseconds:
                            UInt64(attempt + 1) * 1_500_000_000)
                        continue
                    }
                default:
                    throw error
                }
            }
        }
        throw lastError
    }

    private func fetchHTMLOnce(path: String,
                               timeout: TimeInterval) async throws -> String {
        guard let url = URL(string: Self.baseURL + path) else {
            throw JavDBError.parseFailed("URL 无效：\(path)")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw JavDBError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw JavDBError.blocked("HTTP \(http.statusCode)")
            }
            if let finalURL = http.url?.absoluteString,
               finalURL.contains("/login") || finalURL.contains("sign_in") {
                throw JavDBError.blocked("被跳转到登录页")
            }
        }
        guard let html = String(data: data, encoding: .utf8) else {
            throw JavDBError.parseFailed("响应不是 UTF-8 文本")
        }
        if html.contains("Just a moment") || html.contains("cf-challenge") {
            throw JavDBError.blocked("触发 Cloudflare 验证")
        }
        // 登录/年龄确认拦截页也是 200，但没有搜索结果，
        // 以前误报「未找到番号」。识别出来报真实原因。
        if !html.contains("/v/")
            && (html.contains("請登入") || html.contains("请登录")
                || html.contains("登入後") || html.contains("登录后")
                || html.contains("age-verify")
                || html.contains("未滿18") || html.contains("未满18")) {
            throw JavDBError.blocked("被登录/年龄确认页拦截")
        }
        return html
    }

    // MARK: - 搜索结果解析

    /// 在搜索结果里找番号精确匹配的详情链接。
    /// 结果项结构大致为 <a class="box" href="/v/xxxx">…<div class="video-title">番号 标题</div>…</a>
    static func findDetailPath(in html: String, code: String) -> String? {
        let pattern = #"<a[^>]+href="(/v/[^"]+)"[^>]*>(.*?)</a>"#
        let matches = regexMatches(pattern: pattern, in: html, options: [.dotMatchesLineSeparators])
        // 严格匹配：结果文本归一化后必须包含目标番号归一化键，
        // 绝不拿第一个/唯一搜索结果凑数，避免挂错封面。
        let normalizedCode = CodeExtractor.normalizeKey(code)
        for groups in matches where groups.count >= 3 {
            let href = groups[1]
            let innerKey = CodeExtractor.normalizeKey(
                stripTags(groups[0]))
            if innerKey.contains(normalizedCode) {
                return href
            }
        }
        // 兜底：页面任意位置番号紧邻的 /v/ 链接。
        if let href = firstCapture(
            pattern: #"href="(/v/[^"]+)"[^>]*>[^<]*"# + code,
            in: html, options: [.caseInsensitive]) {
            return href
        }
        return nil
    }

    // MARK: - 详情页解析

    static func parseDetail(html: String, code: String, detailPath: String) throws -> MovieMetadata {
        // 标题：<h2 class="title is-4">…</h2> 或 <title>… | JavDB</title>
        var title = firstCapture(pattern: #"<h2[^>]*class="[^"]*title[^"]*"[^>]*>(.*?)</h2>"#, in: html)
            .map { stripTags($0) }
        if title == nil || title?.isEmpty == true {
            title = firstCapture(pattern: #"<title>(.*?)</title>"#, in: html)
                .map { stripTags($0).replacingOccurrences(of: "| JavDB", with: "").trimmingCharacters(in: .whitespaces) }
        }
        guard let finalTitle = title, !finalTitle.isEmpty else {
            throw JavDBError.parseFailed("未找到标题")
        }

        // 封面：优先 og:image，其次详情图 <img class="video-cover" src=…>
        var cover = firstCapture(pattern: #"<meta[^>]+property="og:image"[^>]+content="([^"]+)""#, in: html)
        if cover == nil {
            cover = firstCapture(pattern: #"<img[^>]+class="[^"]*video-cover[^"]*"[^>]+src="([^"]+)""#, in: html)
        }
        if let coverValue = cover, coverValue.hasPrefix("//") {
            cover = "https:" + coverValue
        }

        // 信息面板：<div class="panel-block"><strong>日期:</strong><span class="value">…</span></div>
        func panelValue(_ labels: [String]) -> String? {
            for label in labels {
                let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>\\s*<span[^>]*class=\"[^\"]*value[^\"]*\"[^>]*>(.*?)</span>"
                if let raw = firstCapture(pattern: pattern, in: html, options: [.dotMatchesLineSeparators]) {
                    let text = stripTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { return text }
                }
            }
            return nil
        }

        func panelLinks(_ labels: [String]) -> [String] {
            for label in labels {
                let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>\\s*<span[^>]*class=\"[^\"]*value[^\"]*\"[^>]*>(.*?)</span>"
                if let raw = firstCapture(pattern: pattern, in: html, options: [.dotMatchesLineSeparators]) {
                    let links = regexMatches(pattern: #"<a[^>]*>(.*?)</a>"#, in: raw, options: [.dotMatchesLineSeparators])
                        .compactMap { $0.count > 1 ? stripTags($0[1]).trimmingCharacters(in: .whitespaces) : nil }
                        .filter { !$0.isEmpty }
                    if !links.isEmpty { return links }
                    let text = stripTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    }
                }
            }
            return []
        }

        /// 取信息面板中某标签之后、面板结束（首个 </div>）之前的原始 HTML。
        /// 不能用 panelLinks 的非贪婪 </span> 截取：每位演员可能各包一个
        /// <span>，会在第一人处截断，性别 symbol 也会丢。
        func panelSegment(_ label: String) -> String? {
            let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                    in: html, range: NSRange(html.startIndex..., in: html)),
                  let matchRange = Range(match.range, in: html) else { return nil }
            let rest = html[matchRange.upperBound...]
            if let end = rest.range(of: "</div>") {
                return String(rest[..<end.lowerBound])
            }
            return String(rest.prefix(4000))
        }

        // 女优：演員面板混有男优，须按性别标记过滤（见 actressNames）。
        // 优先「女優」面板（纯女性区），其次「演員」面板再过滤。
        func actressNames() -> [String] {
            for label in ["女優", "女优", "演員", "演员"] {
                guard let segment = panelSegment(label) else { continue }
                if segment.contains("<a") {
                    // 有链接就只认链接+性别标记的结果，哪怕全被过滤掉
                    // 也不回退到无过滤文本，避免男优被重新加回来。
                    let names = Self.femaleNames(fromAnchorSegment: segment)
                    if !names.isEmpty { return names }
                    continue
                }
                // 无链接的纯文本：按 ♀/♂ 符号过滤。
                let text = stripTags(segment)
                let chunks = text
                    .split(whereSeparator: { ",，、/".contains($0) })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let femaleChunks = chunks.filter { $0.contains("♀") }
                let kept = femaleChunks.isEmpty
                    ? chunks.filter { !$0.contains("♂") }
                    : femaleChunks
                let names = kept.map {
                    $0.replacingOccurrences(of: "♀", with: "")
                        .replacingOccurrences(of: "♂", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
                if !names.isEmpty { return names }
            }
            return []
        }

        // 评分：<span class="score-stars">…</span> 附近的数字，或 panel 中的「評分/评分」
        var rating = panelValue(["評分", "评分"])
        if rating == nil {
            rating = firstCapture(pattern: #"class="[^"]*score[^"]*"[^>]*>\s*([0-9]+(?:\.[0-9]+)?)"#, in: html)
        }

        return MovieMetadata(
            code: code,
            title: finalTitle,
            coverURL: cover,
            actresses: actressNames(),
            releaseDate: panelValue(["日期", "發行日期", "发行日期"]),
            duration: panelValue(["時長", "时长"]),
            maker: panelValue(["片商", "製作商", "制作商"]),
            series: panelValue(["系列"]),
            tags: panelLinks(["類別", "类别", "標籤", "标签"]),
            rating: rating,
            detailURL: baseURL + detailPath,
            scrapedAt: Date()
        )
    }

    /// 从一段含演员链接的 HTML 中只提取女性演员名。
    ///
    /// JavDB 详情页性别标记（开源刮削器 javinizer-go / mdcx 的实测结论）：
    /// - 女优链接带 class="actor-female"（或 gender-female），男优无标记；
    /// - 旧版/镜像在链接后跟 <strong class="symbol female">♀</strong> /
    ///   <strong class="symbol male">♂</strong>。
    /// 逐个链接判定：标记只归属它前面的那个链接（取到下一个链接之前）。
    /// 面板出现任一女性标记时，未标记的一律按男优丢弃（绝不混入分类）；
    /// 只有男性标记时丢弃男性、保留未标记；完全无标记（镜像省略性别）
    /// 时原样保留，避免把真女优丢光。
    static func femaleNames(fromAnchorSegment segment: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        let nsSegment = segment as NSString
        let matches = regex.matches(
            in: segment, range: NSRange(location: 0, length: nsSegment.length))
        struct Entry { let name: String; let gender: Int } // 1 女 / -1 男 / 0 未知
        var entries: [Entry] = []
        for (index, match) in matches.enumerated() {
            let anchorHTML = nsSegment.substring(with: match.range)
            let inner = match.numberOfRanges > 1
                ? nsSegment.substring(with: match.range(at: 1)) : ""
            let rawName = stripTags(inner)
            let name = rawName
                .replacingOccurrences(of: "♀", with: "")
                .replacingOccurrences(of: "♂", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { continue }
            // 链接后、下一个链接前的片段：symbol 元素所在处。
            let afterStart = match.range.location + match.range.length
            let afterEnd = index + 1 < matches.count
                ? matches[index + 1].range.location : nsSegment.length
            let following = afterEnd > afterStart
                ? nsSegment.substring(
                    with: NSRange(location: afterStart,
                                  length: min(afterEnd - afterStart, 300)))
                : ""
            let anchorLower = anchorHTML.lowercased()
            let followingLower = following.lowercased()
            // 注意 "female" 含 "male"：先判女性，再判男性。
            let isFemale = rawName.contains("♀") || following.contains("♀")
                || anchorLower.contains("female") || followingLower.contains("female")
            let isMale = !isFemale && (rawName.contains("♂") || following.contains("♂")
                || anchorLower.contains("male") || followingLower.contains("male"))
            entries.append(Entry(name: name, gender: isFemale ? 1 : (isMale ? -1 : 0)))
        }
        let kept: [Entry]
        if entries.contains(where: { $0.gender == 1 }) {
            kept = entries.filter { $0.gender == 1 }
        } else if entries.contains(where: { $0.gender == -1 }) {
            kept = entries.filter { $0.gender != -1 }
        } else {
            kept = entries
        }
        var seen = Set<String>()
        return kept.map(\.name).filter { seen.insert($0).inserted }
    }

    // MARK: - HTML 工具

    private static func normalize(_ code: String) -> String {
        code.uppercased().replacingOccurrences(of: "-", with: "")
    }

    static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: #"<[^>]+>"#, with: " ", options: .regularExpression
        )
        let entities: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">",
            "&quot;": "\"", "&#39;": "'", "&nbsp;": " "
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func firstCapture(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> String? {
        let matches = regexMatches(pattern: pattern, in: text, options: options)
        guard let first = matches.first, first.count > 1 else { return nil }
        return first[1]
    }

    static func regexMatches(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { i in
                if let r = Range(match.range(at: i), in: text) {
                    return String(text[r])
                }
                return ""
            }
        }
    }
}
