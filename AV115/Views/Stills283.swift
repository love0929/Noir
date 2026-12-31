import SwiftUI
import UIKit
import AVKit
import ImageIO

// MARK: - 2.8.3 预告片/剧照（只加这一项，不要片商）
// 手机平板同一套功能同一套代码，不单独开灶。
// 11 渠道全接：DMM直链、MGStage直链、片商官网、r18.dev、
// AVBase、JavBus、JavDB手动、FC2站、1pondo、素人维基、av_neme。
// 必须准对：番号对上才存，刮不到空着不瞎加，报原因。

struct StillMiss: Identifiable, Hashable {
    let entryID: String
    let code: String
    let reason: String
    var id: String { entryID }
}

// MARK: - HTTP（短超时、不跟重定向验真图）

final class StillNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum StillHTTP {
    static let noRedirectSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config,
                          delegate: StillNoRedirectDelegate(),
                          delegateQueue: nil)
    }()
    static let pageSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/17.0 Mobile/15E148 Safari/604.1"

    /// 真图判定：200 且图片类型，302 占位图绝不算。
    static func imageExists(_ urlString: String,
                            referer: String? = nil) async -> Bool {
        guard let url = URL(string: urlString),
              !urlString.contains("now_printing")
        else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (_, response) = try? await noRedirectSession
            .data(for: request),
              let http = response as? HTTPURLResponse
        else { return false }
        // 放宽验图：HEAD 被拒/类型写得怪都不误杀，
        // 一律 GET 首段再判；只拒占位图与 HTML。
        if http.statusCode == 200 {
            let type = http.value(
                forHTTPHeaderField: "Content-Type") ?? ""
            if type.contains("image") { return true }
        }
        if (300..<400).contains(http.statusCode) {
            let location = http.value(
                forHTTPHeaderField: "Location") ?? ""
            if location.contains("now_printing") { return false }
        }
        return await imageReachable(urlString, referer: referer)
    }

    /// GET 首段验真（拒 HEAD 的图床）：200/206 且图片类型。
    static func imageReachable(_ urlString: String,
                               referer: String? = nil) async -> Bool {
        guard let url = URL(string: urlString),
              !urlString.contains("now_printing")
        else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (_, response) = try? await noRedirectSession
            .data(for: request),
              let http = response as? HTTPURLResponse
        else { return false }
        let type = (http.value(forHTTPHeaderField: "Content-Type")
            ?? "").lowercased()
        if (300..<400).contains(http.statusCode) {
            let location = http.value(
                forHTTPHeaderField: "Location") ?? ""
            return !location.contains("now_printing")
                && (location.contains(".jpg")
                    || location.contains(".jpeg")
                    || location.contains(".png")
                    || location.contains(".webp"))
        }
        // 只拒 HTML/文本占位页；octet-stream 等怪类型
        // 也算图（下载存本地时再按图片头校验）。
        return (http.statusCode == 200 || http.statusCode == 206)
            && !type.contains("text/html")
            && !type.contains("text/plain")
    }

    /// 预告片验真：200/206 且视频类型才存。
    static func videoReachable(_ urlString: String,
                               referer: String? = nil) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (_, response) = try? await noRedirectSession
            .data(for: request),
              let http = response as? HTTPURLResponse
        else { return false }
        let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        return (http.statusCode == 200 || http.statusCode == 206)
            && (type.contains("video") || type.contains("octet-stream"))
    }

    static func fetchHTML(_ urlString: String,
                          referer: String? = nil,
                          cookie: String? = nil,
                          retries: Int = 1) async -> String? {
        for attempt in 0...retries {
            if let html = await fetchHTMLOnce(
                urlString, referer: referer, cookie: cookie) {
                return html
            }
            if attempt < retries {
                try? await Task.sleep(
                    nanoseconds: 1_200_000_000)
            }
        }
        return nil
    }

    private static func fetchHTMLOnce(
        _ urlString: String,
        referer: String? = nil,
        cookie: String? = nil
    ) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,ja;q=0.8,en;q=0.7",
                         forHTTPHeaderField: "Accept-Language")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await pageSession
            .data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200
        else { return nil }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .shiftJIS)
    }
}

// MARK: - 多渠道刮削

enum StillScraper {
    struct Result {
        var stills: [String] = []
        var source: String?
        var trailer: String?
        var reasons: [String] = []
    }

    enum Kind { case censored, amateur, uncensored, fc2 }

    static func kind(_ code: String) -> Kind {
        let upper = code.uppercased()
        if FallbackScrapers.fc2ArticleID(from: code) != nil { return .fc2 }
        if FallbackScrapers.heyzoID(from: code) != nil
            || FallbackScrapers.tokyoHotID(from: code) != nil
            || FallbackScrapers.dateCodeID(
                from: code, prefixes: ["1PONDO", "CARIB"]) != nil {
            return .uncensored
        }
        if upper.range(of: #"^\d{3}[A-Z]{2,6}[-_ ]?\d+$"#,
                       options: .regularExpression) != nil {
            return .amateur
        }
        if let parts = FallbackScrapers.standardParts(from: code),
           ["SIRO", "STP", "STN", "GANA", "MIUM", "ARA", "DCV"]
            .contains(parts.prefix) {
            return .amateur
        }
        return .censored
    }

    static func isPrestigeLabel(_ code: String) -> Bool {
        guard let parts = FallbackScrapers.standardParts(from: code)
        else { return false }
        return ["ABP", "ABW", "ABF", "ABS", "ABN", "BGN", "CHN",
                "EDD", "FFT", "FIV", "INJ", "JBS", "LOL", "MGT",
                "PPT", "SGA", "SRN", "TAK", "URW", "WPS", "YRH"]
            .contains(parts.prefix)
    }

    /// 正常渠道：适用渠道全部并行问（短超时），按优先序
    /// 取第一个番号核对过的；预告片并行验。JavDB 不自动跑，
    /// 只手动（用户自己匹配）。
    static func scrape(code: String) async -> Result {
        let k = kind(code)
        typealias Job = (name: String,
                         run: () async -> [String]?)
        var jobs: [Job] = []
        switch k {
        case .censored:
            jobs = [
                ("DMM", { await dmmStills(code: code) }),
                ("MGStage", { await mgstageDirectStills(code: code) }),
                ("片商官网", { await officialStills(code: code) }),
                ("r18.dev", { await r18Stills(code: code) }),
                ("AVBase", { await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code) }),
                ("JavBus", { await pageStills(
                    url: "https://www.javbus.com/\(code)",
                    base: "https://www.javbus.com", code: code,
                    cookie: "existmag=all") }),
                ("MGStage页", { await mgstagePageStills(code: code) }),
            ]
        case .amateur:
            jobs = [
                ("MGStage", { await mgstageDirectStills(code: code) }),
                ("MGStage页", { await mgstagePageStills(code: code) }),
                ("素人维基", { await amateurWikiStills(code: code) }),
                ("av_neme", { await avNemeStills(code: code) }),
                ("AVBase", { await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code) }),
                ("JavBus", { await pageStills(
                    url: "https://www.javbus.com/\(code)",
                    base: "https://www.javbus.com", code: code,
                    cookie: "existmag=all") }),
                ("DMM", { await dmmStills(code: code) }),
                ("r18.dev", { await r18Stills(code: code) }),
            ]
        case .uncensored:
            jobs = [
                ("1pondo", { await onePondoStills(code: code) }),
                ("AVBase", { await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code) }),
                ("JavBus", { await pageStills(
                    url: "https://www.javbus.com/\(code)",
                    base: "https://www.javbus.com", code: code,
                    cookie: "existmag=all") }),
            ]
        case .fc2:
            jobs = [
                ("FC2站", { await fc2Stills(code: code) }),
            ]
        }
        async let trailerTask = trailer(code: code, kind: k)
        let hits = await withTaskGroup(
            of: (Int, String, [String]?).self
        ) { group in
            for (i, job) in jobs.enumerated() {
                group.addTask { (i, job.name, await job.run()) }
            }
            var collected: [(Int, String, [String]?)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var result = Result()
        for (_, name, stills) in hits {
            if let stills, !stills.isEmpty, result.stills.isEmpty {
                result.stills = stills
                result.source = name
            } else if result.stills.isEmpty {
                result.reasons.append("\(name)没刮到")
            }
        }
        result.trailer = await trailerTask
        if result.stills.isEmpty, result.reasons.isEmpty {
            result.reasons.append("正常渠道没刮到")
        }
        return result
    }

    /// 手动 JavDB：只抓详情页剧照区，番号核对页面，
    /// 刮不到把原因原样报出来。
    static func manualJavDB(code: String) async -> Result {
        do {
            let stills = try await JavDBScraper()
                .scrapeStills(code: code)
            guard !stills.isEmpty else {
                return Result(reasons: ["JavDB详情页没有剧照"])
            }
            return Result(stills: stills, source: "JavDB手动")
        } catch {
            var reason = "JavDB：\(error.localizedDescription)"
            if reason.contains("网络") || reason.contains("受限")
                || reason.contains("超时") {
                reason += "（关VPN不行就开VPN，哪个通哪个）"
            }
            return Result(reasons: [reason])
        }
    }

    // MARK: 直链渠道

    private static func verifiedPrefix(
        _ urls: [String], referer: String
    ) async -> [String] {
        let flags = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask {
                    (i, await StillHTTP.imageExists(url, referer: referer))
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        // 单张验失败只丢那张，不截断后面整串。
        return zip(urls, flags).filter { $0.1 }.map { $0.0 }
    }

    /// DMM 直链：cid 六种拼法并行验首图，302 占位绝不存。
    private static func dmmStills(code: String) async -> [String]? {
        guard let cid = FallbackScrapers.contentID(from: code)
        else { return nil }
        var variants = [cid, "1" + cid, "h_118" + cid,
                        "118" + cid, "2" + cid, "6" + cid]
        // 数字位数变体（4 位补零/不补零）也试，
        // 302 占位仍绝不存，不串片。
        if let parts = FallbackScrapers.standardParts(from: code) {
            let prefix = parts.prefix.lowercased()
            let four = String(repeating: "0",
                              count: max(0, 4 - parts.digits.count))
                + parts.digits
            for extra in [prefix + four, prefix + parts.digits,
                          "1" + prefix + four]
            where !variants.contains(extra) {
                variants.append(extra)
            }
        }
        let hits = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, variant) in variants.enumerated() {
                group.addTask {
                    let first = "https://pics.dmm.co.jp/digital/video/"
                        + "\(variant)/\(variant)jp-1.jpg"
                    return (i, await StillHTTP.imageExists(
                        first, referer: "https://www.dmm.co.jp/"))
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        guard let hit = hits.first(where: { $0.1 }) else { return nil }
        let variant = variants[hit.0]
        let urls = (1...12).map {
            "https://pics.dmm.co.jp/digital/video/"
                + "\(variant)/\(variant)jp-\($0).jpg"
        }
        let stills = await verifiedPrefix(
            urls, referer: "https://www.dmm.co.jp/")
        return stills.isEmpty ? nil : stills
    }

    /// MGStage 直链：文件名带完整番号，错段 403 不串片。
    private static func mgstageDirectStills(
        code: String
    ) async -> [String]? {
        let upper = code.uppercased()
        guard let g = JavDBScraper.regexMatches(
            pattern: #"^(\d{3})?([A-Z]{2,6})[-_ ]?(\d{2,5})$"#,
            in: upper).first, g.count > 3 else { return nil }
        let label = ((g[1]) + g[2]).lowercased()
        let number = g[3]
        // 素人厂牌 MGStage 商品番号带数字前缀
        // （GANA=318GANA、LUXU=259LUXU、MIUM=300MIUM、
        // SIRO=456SIRO），两种拼法都验，文件名带完整
        // 番号、错拼 403，不串片。
        let prefixMap = ["gana": "318", "luxu": "259",
                         "mium": "300", "siro": "456"]
        var labelVariants = [label, label.uppercased()]
        if let prefix = prefixMap[label] {
            labelVariants.append(prefix + label)
            labelVariants.append(prefix + label.uppercased())
        }
        var segments: [String] = []
        if isPrestigeLabel(code) { segments.append("prestige") }
        if label == "siro" || label == "stp" || label == "stn" {
            segments.append("shirouto")
        }
        if label.hasSuffix("gana") { segments.append("nanpatv") }
        for extra in ["prestige", "shirouto", "nanpatv", "nanpa",
                      "nampatv", "giga", "mgstage", "realworks",
                      "hmp", "bibian", "luxu", "mium"]
        where !segments.contains(extra) { segments.append(extra) }
        var combos: [(segment: String, label: String)] = []
        for variant in labelVariants {
            for segment in segments {
                combos.append((segment, variant))
            }
        }
        let hits = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, combo) in combos.enumerated() {
                group.addTask {
                    let first = "https://image.mgstage.com/images/"
                        + "\(combo.segment)/\(combo.label)/\(number)/"
                        + "cap_e_0_\(combo.label)-\(number).jpg"
                    return (i, await StillHTTP.imageExists(
                        first, referer: "https://www.mgstage.com/"))
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        guard let hit = hits.first(where: { $0.1 }) else { return nil }
        let combo = combos[hit.0]
        let urls = (0...19).map {
            "https://image.mgstage.com/images/\(combo.segment)/"
                + "\(combo.label)/\(number)/"
                + "cap_e_\($0)_\(combo.label)-\(number).jpg"
        }
        let stills = await verifiedPrefix(
            urls, referer: "https://www.mgstage.com/")
        return stills.isEmpty ? nil : stills
    }

    private static func mgstagePageStills(
        code: String
    ) async -> [String]? {
        // GANA 等素人厂牌商品番号带数字前缀，两种都试。
        let prefixMap = ["GANA": "318", "LUXU": "259",
                         "MIUM": "300", "SIRO": "456"]
        var variants = [code]
        if let parts = FallbackScrapers.standardParts(from: code),
           let prefix = prefixMap[parts.prefix] {
            variants.append(prefix + code)
        }
        for variant in variants {
            let url = "https://www.mgstage.com/product/"
                + "product_detail/\(variant)/"
            if let html = await StillHTTP.fetchHTML(
                url, referer: "https://www.mgstage.com/",
                cookie: "adc=1; age_check_done=1"),
               pageContainsCode(html, code: code),
               let stills = await codeMatchedImages(
                html: html, base: "https://www.mgstage.com",
                code: code, mustContain: "cap_e") {
                return stills
            }
        }
        return nil
    }

    /// 片商官网：Prestige 走官网搜索进商品页，其余走
    /// FANZA/DMM 官网详情页；只收 URL 带本番号的图。
    private static func officialStills(code: String) async -> [String]? {
        if isPrestigeLabel(code) {
            let encoded = code.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics) ?? code
            let search = "https://www.prestige-av.com/goods/"
                + "goods_list.php?mode=search&keyword=\(encoded)"
            guard let html = await StillHTTP.fetchHTML(
                search, referer: "https://www.prestige-av.com/")
            else { return nil }
            if let stills = await codeMatchedImages(
                html: html, base: "https://www.prestige-av.com",
                code: code) {
                return stills
            }
            // 搜索页找商品页链接再进一层。
            for link in extractLinks(html, base: "https://www.prestige-av.com")
            where pageContainsCode(link, code: code) {
                if let page = await StillHTTP.fetchHTML(
                    link, referer: search),
                   pageContainsCode(page, code: code),
                   let stills = await codeMatchedImages(
                    html: page, base: "https://www.prestige-av.com",
                    code: code) {
                    return stills
                }
            }
            return nil
        }
        guard let cid = FallbackScrapers.contentID(from: code)
        else { return nil }
        for variant in [cid, "1" + cid] {
            let url = "https://www.dmm.co.jp/digital/videoa/-/"
                + "detail/=/cid=\(variant)/"
            if let html = await StillHTTP.fetchHTML(
                url, referer: "https://www.dmm.co.jp/",
                cookie: "age_check_done=1"),
               pageContainsCode(html, code: code),
               let stills = await codeMatchedImages(
                html: html, base: "https://www.dmm.co.jp",
                code: code) {
                return stills
            }
        }
        return nil
    }

    private static func r18Stills(code: String) async -> [String]? {
        let url = "https://r18.dev/videos/vod/movies/detail/-/"
            + "dvd_id=\(code)/json"
        guard let html = await StillHTTP.fetchHTML(
            url, referer: "https://r18.dev/"),
              pageContainsCode(html, code: code)
        else { return nil }
        return await codeMatchedImages(
            html: html, base: "https://r18.dev", code: code)
    }

    /// 通用详情页（AVBase/JavBus）：页面含番号且图片 URL
    /// 带本番号/cid 才收，推荐位其他片的图一律不收。
    private static func pageStills(url: String, base: String,
                                   code: String,
                                   cookie: String? = nil) async -> [String]? {
        guard let html = await StillHTTP.fetchHTML(
            url, referer: base + "/", cookie: cookie),
              pageContainsCode(html, code: code)
        else { return nil }
        return await codeMatchedImages(
            html: html, base: base, code: code)
    }

    private static func fc2Stills(code: String) async -> [String]? {
        guard let id = FallbackScrapers.fc2ArticleID(from: code)
        else { return nil }
        let url = "https://adult.contents.fc2.com/article/\(id)/"
        guard let html = await StillHTTP.fetchHTML(
            url, referer: "https://adult.contents.fc2.com/")
        else { return nil }
        // FC2 图 URL 带文章 id 才收。
        var found: [String] = []
        for img in extractImages(html, base: "https://adult.contents.fc2.com")
        where img.contains(id) && !found.contains(img) {
            if await StillHTTP.imageReachable(
                img, referer: "https://adult.contents.fc2.com/") {
                found.append(img)
            }
            if found.count >= 12 { break }
        }
        return found.isEmpty ? nil : found
    }

    private static func onePondoStills(code: String) async -> [String]? {
        guard let id = FallbackScrapers.dateCodeID(
            from: code, prefixes: ["1PONDO"]) else { return nil }
        let url = "https://www.1pondo.tv/movies/\(id)/"
        guard let html = await StillHTTP.fetchHTML(
            url, referer: "https://www.1pondo.tv/")
        else { return nil }
        var found: [String] = []
        for img in extractImages(html, base: "https://www.1pondo.tv")
        where img.contains(id) && !found.contains(img) {
            if await StillHTTP.imageReachable(
                img, referer: "https://www.1pondo.tv/") {
                found.append(img)
            }
            if found.count >= 12 { break }
        }
        return found.isEmpty ? nil : found
    }

    /// 素人维基（seesaa）：番号页只收 URL 带番号的图。
    private static func amateurWikiStills(
        code: String
    ) async -> [String]? {
        let encoded = code.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? code
        let urls = [
            "https://av-actress.seesaa.net/search?q=\(encoded)",
            "https://shiroutowiki.seesaa.net/search?q=\(encoded)",
        ]
        for url in urls {
            if let html = await StillHTTP.fetchHTML(url),
               pageContainsCode(html, code: code),
               let stills = await codeMatchedImages(
                html: html, base: "https://seesaa.net", code: code) {
                return stills
            }
        }
        return nil
    }

    /// av_neme：站内搜索进详情，只收 URL 带番号的图。
    private static func avNemeStills(code: String) async -> [String]? {
        let encoded = code.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? code
        let search = "https://av-neme.com/?s=\(encoded)"
        guard let html = await StillHTTP.fetchHTML(search),
              pageContainsCode(html, code: code)
        else { return nil }
        if let stills = await codeMatchedImages(
            html: html, base: "https://av-neme.com", code: code) {
            return stills
        }
        for link in extractLinks(html, base: "https://av-neme.com")
        where pageContainsCode(link, code: code) {
            if let page = await StillHTTP.fetchHTML(link, referer: search),
               pageContainsCode(page, code: code),
               let stills = await codeMatchedImages(
                html: page, base: "https://av-neme.com", code: code) {
                return stills
            }
        }
        return nil
    }

    // MARK: 预告片（DMM/官网/MGStage 能刮刮，验真才存）

    private static func trailer(code: String, kind: Kind) async -> String? {
        var candidates: [(String, String)] = []
        if kind == .censored || kind == .amateur,
           let cid = FallbackScrapers.contentID(from: code) {
            for variant in [cid, "1" + cid] {
                let head = String(variant.prefix(1))
                let head3 = String(variant.prefix(3))
                for suffix in ["_mhb_w", "_sm_w", "_dmb_w"] {
                    candidates.append((
                        "https://cc3001.dmm.co.jp/litevideo/freepv/"
                        + "\(head)/\(head3)/\(variant)/"
                        + "\(variant)\(suffix).mp4",
                        "https://www.dmm.co.jp/"))
                }
            }
        }
        // MGStage 商品页里的 mp4（URL 带番号才收）。
        if kind == .censored || kind == .amateur {
            let url = "https://www.mgstage.com/product/"
                + "product_detail/\(code)/"
            if let html = await StillHTTP.fetchHTML(
                url, referer: "https://www.mgstage.com/",
                cookie: "adc=1; age_check_done=1") {
                for mp4 in extractVideos(html, base: "https://www.mgstage.com")
                where pageContainsCode(mp4, code: code) {
                    candidates.append((mp4, "https://www.mgstage.com/"))
                }
            }
        }
        for (url, referer) in candidates {
            if await StillHTTP.videoReachable(url, referer: referer) {
                return url
            }
        }
        return nil
    }

    // MARK: 工具

    static func pageContainsCode(_ text: String, code: String) -> Bool {
        let key = CodeExtractor.normalizeKey(code)
        guard !key.isEmpty else { return false }
        let flat = text.uppercased()
            .filter { $0.isLetter || $0.isNumber }
        return flat.contains(key)
    }

    /// 只收图片 URL 本身带本番号或 cid 的图，逐张验真。
    private static func codeMatchedImages(
        html: String, base: String, code: String,
        mustContain: String? = nil
    ) async -> [String]? {
        let key = CodeExtractor.normalizeKey(code)
        let cidKey = FallbackScrapers.contentID(from: code)
            .map { CodeExtractor.normalizeKey($0) } ?? ""
        var candidates: [String] = []
        for img in extractImages(html, base: base) {
            let flat = img.uppercased()
                .filter { $0.isLetter || $0.isNumber }
            guard flat.contains(key)
                    || (!cidKey.isEmpty && flat.contains(cidKey))
            else { continue }
            if let mustContain, !img.contains(mustContain) { continue }
            // 封面图不算剧照（pl/ps 后缀），只要 jp/cap/sample 类。
            if img.contains("pl.jpg") || img.contains("ps.jpg") {
                continue
            }
            // 缩略小图不要，只留大图（高清）。
            let lower = img.lowercased()
            if lower.contains("thumb") || lower.contains("_s.jpg")
                || lower.contains("small") {
                continue
            }
            if !candidates.contains(img) { candidates.append(img) }
            if candidates.count >= 16 { break }
        }
        guard !candidates.isEmpty else { return nil }
        let flags = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, url) in candidates.enumerated() {
                group.addTask {
                    (i, await StillHTTP.imageReachable(
                        url, referer: base + "/"))
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        let found = zip(candidates, flags)
            .filter { $0.1 }.map { $0.0 }
        return found.isEmpty ? nil : Array(found.prefix(12))
    }

    static func absolute(_ raw: String, base: String) -> String? {
        let cleaned = raw.replacingOccurrences(of: "&amp;", with: "&")
        if cleaned.hasPrefix("http") { return cleaned }
        if cleaned.hasPrefix("//") { return "https:" + cleaned }
        if cleaned.hasPrefix("/") { return base + cleaned }
        return base + "/" + cleaned
    }

    static func extractImages(_ html: String, base: String) -> [String] {
        var results: [String] = []
        let pattern = #"(?:src|href|data-src)="([^"]+\.(?:jpg|jpeg|png|webp)[^"]*)""#
        for m in JavDBScraper.regexMatches(
            pattern: pattern, in: html, options: [.caseInsensitive])
        where m.count > 1 {
            if let abs = absolute(m[1], base: base),
               !abs.contains("now_printing"),
               !results.contains(abs) {
                results.append(abs)
            }
        }
        // JSON 里转义过的 URL（r18.dev）。
        let jsonPattern = #"(https?:\\/\\/[^"\\]+\.(?:jpg|jpeg|png|webp)[^"\\]*)"#
        for m in JavDBScraper.regexMatches(
            pattern: jsonPattern, in: html, options: [.caseInsensitive])
        where m.count > 1 {
            let cleaned = m[1].replacingOccurrences(of: "\\/", with: "/")
            if !cleaned.contains("now_printing"),
               !results.contains(cleaned) {
                results.append(cleaned)
            }
        }
        return results
    }

    static func extractVideos(_ html: String, base: String) -> [String] {
        var results: [String] = []
        let pattern = #"(?:src|href|data-src)="([^"]+\.mp4[^"]*)""#
        for m in JavDBScraper.regexMatches(
            pattern: pattern, in: html, options: [.caseInsensitive])
        where m.count > 1 {
            if let abs = absolute(m[1], base: base),
               !results.contains(abs) {
                results.append(abs)
            }
        }
        return results
    }

    static func extractLinks(_ html: String, base: String) -> [String] {
        var results: [String] = []
        for m in JavDBScraper.regexMatches(
            pattern: #"href="([^"]+)""#, in: html,
            options: [.caseInsensitive]) where m.count > 1 {
            if let abs = absolute(m[1], base: base),
               !results.contains(abs) {
                results.append(abs)
            }
        }
        return results
    }
}

// MARK: - 批量/手动刮剧照（只动剧照字段，其余不动）

extension LibraryStore {
    /// 批量刮剧照：并发 4 部、渠道并行短超时，
    /// 一个不再一分钟；结果按原序回填不串片。
    /// 完成回调没刮到清单（番号+原因），竖排显示。
    func scrapeStills(entryIDs: Set<String>,
                      manualJavDB: Bool,
                      completion: @escaping ([StillMiss]) -> Void) {
        guard !isScanning, !isScraping else {
            completion([]); return
        }
        let ids = Array(entryIDs)
        guard !ids.isEmpty else { completion([]); return }
        isScraping = true
        let label = manualJavDB ? "JavDB手动刮剧照" : "刮剧照"
        progressText = "\(label)（0/\(ids.count)）"
        Task { @MainActor in
            var done = 0
            var ok = 0
            var missed: [StillMiss] = []
            var cursor = 0
            while cursor < ids.count {
                if !isScraping { break }
                let chunk = Array(
                    ids[cursor..<min(cursor + 4, ids.count)])
                cursor += chunk.count
                var jobs: [(id: String, code: String)] = []
                for id in chunk {
                    if let entry = entry(code: id) {
                        jobs.append((id, entry.code))
                    } else { done += 1 }
                }
                progressText = "\(label)（\(done)/\(ids.count)）"
                    + (jobs.first.map { " \($0.code)" } ?? "")
                let results = await withTaskGroup(
                    of: (Int, StillScraper.Result).self
                ) { group in
                    for (offset, job) in jobs.enumerated() {
                        group.addTask {
                            let result = manualJavDB
                                ? await StillScraper.manualJavDB(
                                    code: job.code)
                                : await StillScraper.scrape(
                                    code: job.code)
                            return (offset, result)
                        }
                    }
                    var collected: [(Int, StillScraper.Result)] = []
                    for await item in group { collected.append(item) }
                    return collected.sorted { $0.0 < $1.0 }
                }
                // 剧照下载存本地（封面缓存目录，备份自动
                // 包含），开不开 VPN 都能看；存不下的丢弃，
                // 一张都存不下算没刮到并报原因。
                var localized: [Int: StillScraper.Result] = [:]
                for (offset, result) in results
                where !result.stills.isEmpty {
                    var copy = result
                    copy.stills = await StillLocalStore.store(
                        urls: result.stills,
                        code: jobs[offset].code)
                    if copy.stills.isEmpty {
                        copy.reasons.append(
                            "剧照下载存本地失败（网络/VPN）")
                    }
                    localized[offset] = copy
                }
                for (offset, rawResult) in results {
                    let result = localized[offset] ?? rawResult
                    let job = jobs[offset]
                    if let index = entryIndex(identityOrCode: job.id) {
                        if !result.stills.isEmpty
                            || result.trailer != nil {
                            if entries[index].metadata == nil {
                                entries[index].metadata = MovieMetadata(
                                    code: job.code, title: job.code,
                                    coverURL: nil, actresses: [],
                                    releaseDate: nil, duration: nil,
                                    maker: nil, series: nil, tags: [],
                                    rating: nil, detailURL: nil,
                                    scrapedAt: Date(),
                                    stillURLs: result.stills.isEmpty
                                        ? nil : result.stills,
                                    trailerURL: result.trailer,
                                    stillSource: result.source)
                            } else {
                                if !result.stills.isEmpty {
                                    entries[index].metadata?.stillURLs =
                                        result.stills
                                    entries[index].metadata?.stillSource =
                                        result.source
                                }
                                if let trailer = result.trailer {
                                    entries[index].metadata?.trailerURL =
                                        trailer
                                }
                            }
                        }
                        if !result.stills.isEmpty {
                            ok += 1
                        } else {
                            missed.append(StillMiss(
                                entryID: job.id, code: job.code,
                                reason: result.reasons
                                    .joined(separator: "；")))
                        }
                    }
                    done += 1
                }
                saveCache()
                progressText = "\(label)（\(done)/\(ids.count)）"
            }
            saveCache()
            isScraping = false
            progressText = "\(label)完成：成功 \(ok)/\(done) 部"
                + (missed.isEmpty ? ""
                   : "，没刮到 \(missed.count) 部")
            completion(missed)
        }
    }
}

extension LibraryStore {
    /// 旧版远程剧照链接迁移存本地（打开详情时触发，
    /// 成功后 stillURLs 换成本地引用，之后不走网络）。
    func migrateStillsToLocal(entryID: String) {
        guard let index = entryIndex(identityOrCode: entryID),
              let urls = entries[index].metadata?.stillURLs,
              urls.contains(where: { $0.hasPrefix("http") })
        else { return }
        let code = entries[index].code
        Task { @MainActor in
            let refs = await StillLocalStore.store(
                urls: urls, code: code)
            guard !refs.isEmpty,
                  let i = entryIndex(identityOrCode: entryID)
            else { return }
            entries[i].metadata?.stillURLs = refs
            saveCache()
        }
    }
}

// MARK: - 剧照图加载（降采样解码+缓存，滑动不卡）

/// 剧照本地文件：存封面缓存目录 `<番号>-still-<n>.jpg`，
/// stillURLs 存 `stillfile:<键>` 引用。备份导出/导入走
/// 既有封面文件通道自动包含，不改备份合并逻辑。
enum StillLocalStore {
    static func ref(code: String, index: Int) -> String {
        "stillfile:\(code)-still-\(index + 1)"
    }
    static func key(fromRef ref: String) -> String? {
        ref.hasPrefix("stillfile:")
            ? String(ref.dropFirst("stillfile:".count)) : nil
    }
    /// 并行下载存本地，返回成功引用的有序列表。
    static func store(urls: [String], code: String) async -> [String] {
        let flags = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask {
                    if key(fromRef: url) != nil { return (i, true) }
                    var request = URLRequest(
                        url: URL(string: url) ?? URL(fileURLWithPath: "/"))
                    request.timeoutInterval = 20
                    request.setValue(StillHTTP.userAgent,
                                     forHTTPHeaderField: "User-Agent")
                    request.setValue(referer(for: url),
                                     forHTTPHeaderField: "Referer")
                    guard let (data, response) = try? await URLSession
                            .shared.data(for: request),
                          let http = response as? HTTPURLResponse,
                          http.statusCode == 200,
                          !data.isEmpty,
                          CoverCache.shared.store(
                            data: data,
                            code: "\(code)-still-\(i + 1)")
                    else { return (i, false) }
                    return (i, true)
                }
            }
            var collected: [(Int, Bool)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        return flags.filter { $0.1 }.map { ref(code: code, index: $0.0) }
    }
    private static func referer(for url: String) -> String {
        if url.contains("dmm.co.jp") { return "https://www.dmm.co.jp/" }
        if url.contains("mgstage.com") { return "https://www.mgstage.com/" }
        if url.contains("javdb") { return "https://javdb.com/" }
        if url.contains("javbus") { return "https://www.javbus.com/" }
        return "https://www.google.com/"
    }
}

enum StillImageLoader {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 96 * 1024 * 1024
        c.countLimit = 120
        return c
    }()

    static func load(_ urlString: String,
                     maxPixel: CGFloat) async -> UIImage? {
        let key = "\(urlString)|\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        // 本地剧照引用：直接读文件，不走网络。
        if let localKey = StillLocalStore.key(fromRef: urlString) {
            guard let data = CoverCache.shared.cachedData(
                    for: localKey),
                  let source = CGImageSourceCreateWithData(
                    data as CFData, nil)
            else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary)
            else { return nil }
            let image = UIImage(cgImage: cg)
            cache.setObject(image, forKey: key,
                            cost: Int(image.size.width
                                      * image.size.height * 4))
            return image
        }
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(StillHTTP.userAgent,
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared
            .data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let source = CGImageSourceCreateWithData(
                data as CFData, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary)
        else { return nil }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: key,
                        cost: Int(image.size.width
                                  * image.size.height * 4))
        return image
    }
}

struct StillImageView: View {
    let urlString: String
    var maxPixel: CGFloat = 1400
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    ProgressView()
                }
            }
        }
        .task(id: urlString) {
            image = await StillImageLoader.load(
                urlString, maxPixel: maxPixel)
        }
    }
}

// MARK: - 详情页预告片/剧照横滑大卡（照用户图样式）

struct TrailerStillsSection: View {
    @EnvironmentObject private var store: LibraryStore
    let entry: LibraryEntry
    @State private var pagerIndex: Int?
    @State private var showAll = false
    @State private var showTrailer = false
    @State private var missed: [StillMiss] = []
    @State private var showMissed = false

    private var stills: [String] {
        (entry.metadata?.stillURLs ?? [])
            .filter { !$0.contains("now_printing") }
    }
    private var trailer: String? { entry.metadata?.trailerURL }
    private var total: Int {
        stills.count + (trailer == nil ? 0 : 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("预告片 / 剧照")
                    .font(.system(size: 24, weight: .bold))
                Spacer()
                if total > 0 {
                    Button {
                        showAll = true
                    } label: {
                        Text("全部 \(total) ›")
                            .font(.system(size: 17))
                            .foregroundStyle(.primary)
                    }
                }
            }
            if total == 0 {
                VStack(spacing: 12) {
                    Text("剧照未刮到")
                        .foregroundStyle(.secondary)
                    Text("空着，不瞎加图")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("刮剧照") { scrape(manual: false) }
                            .buttonStyle(.borderedProminent)
                        Button("手动JavDB刮") { scrape(manual: true) }
                            .buttonStyle(.bordered)
                    }
                    .disabled(store.isScraping)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 16))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        if let trailer {
                            Button { showTrailer = true } label: {
                                ZStack {
                                    if let first = stills.first {
                                        StillImageView(urlString: first)
                                            .frame(width: 320, height: 210)
                                            .clipped()
                                    } else {
                                        Color.secondary.opacity(0.2)
                                            .frame(width: 320, height: 210)
                                    }
                                    Circle()
                                        .fill(Color.black.opacity(0.55))
                                        .frame(width: 72, height: 72)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 30))
                                        .foregroundStyle(.white)
                                }
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 18))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("播放预告片 \(trailer)")
                        }
                        ForEach(Array(stills.enumerated()),
                                id: \.offset) { index, url in
                            Button { pagerIndex = index } label: {
                                StillImageView(urlString: url)
                                    .frame(width: 320, height: 210)
                                    .background(Color.secondary
                                        .opacity(0.12))
                                    .clipShape(RoundedRectangle(
                                        cornerRadius: 18))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                HStack(spacing: 12) {
                    Button("重新刮剧照") { scrape(manual: false) }
                    Button("手动JavDB刮") { scrape(manual: true) }
                    if let source = entry.metadata?.stillSource {
                        Spacer()
                        Text(source)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 14))
                .disabled(store.isScraping)
            }
        }
        .task { store.migrateStillsToLocal(entryID: entry.id) }
        .fullScreenCover(item: Binding(
            get: { pagerIndex.map { StillPagerItem(index: $0) } },
            set: { pagerIndex = $0?.index })) { item in
            StillPagerView(stills: stills, startIndex: item.index)
        }
        .sheet(isPresented: $showAll) {
            StillAllGridView(stills: stills, trailer: trailer)
        }
        .sheet(isPresented: $showTrailer) {
            if let trailer, let url = URL(string: trailer) {
                VideoPlayer(player: AVPlayer(url: url))
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: $showMissed) {
            StillMissedListView(missed: missed)
        }
    }

    private func scrape(manual: Bool) {
        store.scrapeStills(entryIDs: [entry.id],
                           manualJavDB: manual) { list in
            if !list.isEmpty {
                missed = list
                showMissed = true
            }
        }
    }
}

struct StillPagerItem: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 全部剧照网格，点开全屏。
struct StillAllGridView: View {
    @Environment(\.dismiss) private var dismiss
    let stills: [String]
    let trailer: String?
    @State private var pagerIndex: Int?
    @State private var showTrailer = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 12),
                    GridItem(.flexible(), spacing: 12),
                    GridItem(.flexible(), spacing: 12),
                ], spacing: 12) {
                    if trailer != nil {
                        Button { showTrailer = true } label: {
                            ZStack {
                                if let first = stills.first {
                                    StillImageView(urlString: first)
                                        .aspectRatio(16.0 / 9.0,
                                                     contentMode: .fit)
                                        .clipped()
                                } else {
                                    Color.secondary.opacity(0.2)
                                        .aspectRatio(16.0 / 9.0,
                                                     contentMode: .fit)
                                }
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 44))
                                    .foregroundStyle(.white)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(Array(stills.enumerated()),
                            id: \.offset) { index, url in
                        Button { pagerIndex = index } label: {
                            StillImageView(urlString: url)
                                .aspectRatio(16.0 / 9.0,
                                             contentMode: .fit)
                                .background(Color.secondary.opacity(0.12))
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .navigationTitle("预告片 / 剧照")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .fullScreenCover(item: Binding(
            get: { pagerIndex.map { StillPagerItem(index: $0) } },
            set: { pagerIndex = $0?.index })) { item in
            StillPagerView(stills: stills, startIndex: item.index)
        }
        .sheet(isPresented: $showTrailer) {
            if let trailer, let url = URL(string: trailer) {
                VideoPlayer(player: AVPlayer(url: url))
                    .ignoresSafeArea()
            }
        }
    }
}

/// 全屏原图：多大显示多大完整不裁切。自研分页手势：
/// 左右滑换图、下滑退出（TabView 分页会被拖动手势抢，
/// 故不用）；放大时分页手势停用，拖动只移图。
struct StillPagerView: View {
    @Environment(\.dismiss) private var dismiss
    let stills: [String]
    @State private var index: Int
    @State private var dragY: CGFloat = 0
    @State private var zoomed = false

    init(stills: [String], startIndex: Int) {
        self.stills = stills
        _index = State(initialValue: startIndex)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1.0 - Double(min(abs(dragY) / 500.0, 0.6)))
                .ignoresSafeArea()
            // 系统分页负责左右滑（自研手势会被缩放拖动抢，
            // 真机滑不动）；下滑退出走 simultaneous 手势，
            // 只认明显竖直拖动，不抢横滑。
            TabView(selection: $index) {
                ForEach(Array(stills.enumerated()),
                        id: \.offset) { i, url in
                    ZoomableStillView(urlString: url,
                                      zoomed: $zoomed)
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .scrollDisabled(zoomed)
            .offset(y: dragY)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard !zoomed else { return }
                        let w = value.translation.width
                        let h = value.translation.height
                        if h > 0, abs(h) > abs(w) * 1.6 {
                            dragY = h
                        }
                    }
                    .onEnded { _ in
                        if dragY > 110 {
                            dismiss()
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) {
                                dragY = 0
                            }
                        }
                    })
            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer()
                    Text("\(index + 1) / \(stills.count)")
                        .foregroundStyle(.white)
                }
                .padding()
                Spacer()
            }
        }
        .onAppear { preload(around: index) }
        .onChange(of: index) { preload(around: $0) }
    }

    private func preload(around i: Int) {
        for j in [i - 1, i + 1] where stills.indices.contains(j) {
            Task {
                _ = await StillImageLoader.load(
                    stills[j], maxPixel: 2600)
            }
        }
    }
}

struct ZoomableStillView: View {
    let urlString: String
    @Binding var zoomed: Bool
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            StillImageView(urlString: urlString, maxPixel: 2600)
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(lastScale * value, 1), 5)
                            zoomed = scale > 1.05
                        }
                        .onEnded { _ in
                            lastScale = scale
                            zoomed = scale > 1.05
                            if scale <= 1 {
                                offset = .zero
                                lastOffset = .zero
                                zoomed = false
                            }
                        })
                .simultaneousGesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            guard scale > 1 else { return }
                            offset = CGSize(
                                width: lastOffset.width
                                    + value.translation.width,
                                height: lastOffset.height
                                    + value.translation.height)
                        }
                        .onEnded { _ in lastOffset = offset })
                .onTapGesture(count: 2) {
                    withAnimation {
                        if scale > 1 {
                            scale = 1; lastScale = 1
                            offset = .zero; lastOffset = .zero
                            zoomed = false
                        } else {
                            scale = 2.5; lastScale = 2.5
                            zoomed = true
                        }
                    }
                }
        }
    }
}

// MARK: - 没刮到竖排清单（点一部/全部手动 JavDB 刮）

struct StillMissedListView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State var missed: [StillMiss]
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("没刮到 \(missed.count) 部，空着没瞎加。"
                         + "点一部手动JavDB刮，或全部刮。")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    if let message {
                        Text(message)
                            .font(.system(size: 14))
                    }
                }
                ForEach(missed) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.code)
                                .font(.system(size: 17, weight: .semibold))
                            Text(item.reason)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("手动刮 ›") {
                            scrape(ids: [item.entryID])
                        }
                        .disabled(store.isScraping)
                    }
                }
            }
            .navigationTitle("没刮到剧照")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("全部手动JavDB刮") {
                        scrape(ids: Set(missed.map { $0.entryID }))
                    }
                    .disabled(store.isScraping || missed.isEmpty)
                }
            }
            .overlay {
                if store.isScraping {
                    ProgressView(store.progressText)
                        .padding()
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }

    private func scrape(ids: Set<String>) {
        store.scrapeStills(entryIDs: ids, manualJavDB: true) { list in
            if list.isEmpty {
                message = "手动JavDB刮到了"
                missed.removeAll { ids.contains($0.entryID) }
                if missed.isEmpty { dismiss() }
            } else {
                // 更新原因，刮到的移出清单。
                let failedIDs = Set(list.map { $0.entryID })
                missed = missed.filter { !ids.contains($0.entryID) }
                    + list
                message = "还有 \(failedIDs.count) 部没刮到，原因在下面"
            }
        }
    }
}

// MARK: - 115 磁力/ed2k 离线添加（凌晨版搬回）

enum Pan115Offline {
    /// 用现有登录 cookie 调 115 离线接口。成功/失败都如实返回。
    static func addTask(link: String, cookie: String) async -> String {
        let trimmed = link.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("magnet:")
                || trimmed.hasPrefix("ed2k://")
                || trimmed.hasPrefix("http")
        else { return "链接格式不对，只支持磁力、ed2k 和 http 链接" }
        guard !cookie.isEmpty else {
            return "还没登录 115，先登录再添加"
        }
        guard let url = URL(string:
            "https://115.com/web/lixian/?ct=lixian&ac=add_task_url")
        else { return "接口地址错误" }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let encoded = trimmed.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? trimmed
        request.httpBody = "url=\(encoded)".data(using: .utf8)
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            let text = String(data: data, encoding: .utf8) ?? ""
            if let http = response as? HTTPURLResponse,
               http.statusCode != 200 {
                return "115 返回错误（\(http.statusCode)），"
                    + "可能登录过期或被风控，请在 115 里确认"
            }
            if text.contains("\"state\":true")
                || text.contains("\"state\": true") {
                let code = CodeExtractor.extract(from: trimmed)
                return "已同步到 115 离线添加"
                    + (code.map { "（识别番号 \($0)）" } ?? "")
            }
            if text.contains("登录") || text.contains("login") {
                return "115 登录已过期，重新登录后再试"
            }
            return "115 没确认添加成功，返回："
                + String(text.prefix(120))
        } catch {
            return "添加失败：\(error.localizedDescription)"
        }
    }
}

struct Pan115AddLinkView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var link = ""
    @State private var working = false
    @State private var message = ""
    var body: some View {
        Form {
            Section("磁力 / ed2k 链接") {
                TextField("粘贴 magnet: 或 ed2k:// 链接",
                          text: $link, axis: .vertical)
                    .lineLimit(3...6)
                    .autocorrectionDisabled()
                if let code = CodeExtractor.extract(from: link) {
                    LabeledContent("识别番号", value: code)
                }
            }
            Section {
                Button {
                    submit()
                } label: {
                    HStack {
                        if working { ProgressView() }
                        Text(working ? "正在同步…" : "同步到 115 离线添加")
                    }
                }
                .disabled(working || link.isEmpty)
                if !message.isEmpty {
                    Text(message).font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("115 添加链接")
    }
    private func submit() {
        working = true
        message = ""
        Task { @MainActor in
            message = await Pan115Offline.addTask(
                link: link, cookie: store.cookie ?? "")
            working = false
        }
    }
}
