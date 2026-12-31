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

/// 手动 JavDB 刮到的剧照预览：确认保存前不下载、不入库，
/// 串了点「不要」一张不存。
struct JavDBStillPreview: Identifiable {
    struct Item: Hashable {
        let large: String
        let thumb: String
    }
    let entryID: String
    let code: String
    /// 临时借名刮削时借的番号（只显示，不进库不进备份）。
    var borrowedCode: String? = nil
    /// 来源渠道名（JavDB / DMM / MGStage 等）。
    var sourceName: String = "JavDB"
    /// 大图/小图成对：预览直接看大图（小图图床被挡），保存复用。
    let items: [Item]
    var urls: [String] { items.map { $0.large } }
    /// 批量手动时预览页多一个「停止批量」按钮。
    var isBatch: Bool = false
    var id: String { entryID }
}

enum JavDBPreviewDecision {
    case save
    case drop
    /// 当前这部不保存，后面不刮，已保存的不受影响。
    case stopBatch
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
            // DMM 占位图有时 200 返回 90x122 小图（约 2.7KB），
            // 太小的绝不是剧照，拒掉防瞎加。
            if http.expectedContentLength > 0,
               http.expectedContentLength < 8000 { return false }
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
        guard let (data, response) = try? await noRedirectSession
            .data(for: request),
              let http = response as? HTTPURLResponse
        else { return false }
        // 占位小图拒绝：206 看 Content-Range 总长，
        // 200 看实际字节数，<8KB 不是剧照。
        if http.statusCode == 206,
           let range = http.value(
               forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last
               .flatMap({ Int64($0) }), total < 8000 {
            return false
        }
        if http.statusCode == 200, data.count < 8000 {
            return false
        }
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
        /// 与 stills 对齐的预览小图（JavDB 手动用，
        /// 没有小图时与大图相同）。
        var thumbs: [String] = []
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
                         run: () async -> (stills: [String]?,
                                            reason: String?))
        var jobs: [Job] = []
        switch k {
        case .censored:
            jobs = [
                ("DMM", { (await dmmStills(code: code), nil) }),
                ("MGStage", { (await mgstageDirectStills(code: code), nil) }),
                ("片商官网", { (await officialStills(code: code), nil) }),
                ("r18.dev", { (await r18Stills(code: code), nil) }),
                ("AVBase", { (await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code), nil) }),
                ("JavBus", { await javBusStills(code: code) }),
                ("MGStage页", { (await mgstagePageStills(code: code), nil) }),
            ]
        case .amateur:
            jobs = [
                ("MGStage", { (await mgstageDirectStills(code: code), nil) }),
                ("MGStage页", { (await mgstagePageStills(code: code), nil) }),
                ("素人维基", { (await amateurWikiStills(code: code), nil) }),
                ("av_neme", { (await avNemeStills(code: code), nil) }),
                ("AVBase", { (await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code), nil) }),
                ("JavBus", { await javBusStills(code: code) }),
                ("DMM", { (await dmmStills(code: code), nil) }),
                ("r18.dev", { (await r18Stills(code: code), nil) }),
            ]
        case .uncensored:
            jobs = [
                ("1pondo", { (await onePondoStills(code: code), nil) }),
                ("AVBase", { (await pageStills(
                    url: "https://www.avbase.net/works/\(code)",
                    base: "https://www.avbase.net", code: code), nil) }),
                ("JavBus", { await javBusStills(code: code) }),
            ]
        case .fc2:
            jobs = [
                ("FC2站", { (await fc2Stills(code: code), nil) }),
            ]
        }
        async let trailerTask = trailer(code: code, kind: k)
        let hits = await withTaskGroup(
            of: (Int, String, [String]?, String?).self
        ) { group in
            for (i, job) in jobs.enumerated() {
                group.addTask {
                    let r = await job.run()
                    return (i, job.name, r.stills, r.reason)
                }
            }
            var collected: [(Int, String, [String]?, String?)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var result = Result()
        for (_, name, stills, reason) in hits {
            if let stills, !stills.isEmpty, result.stills.isEmpty {
                result.stills = stills
                result.source = name
            } else if result.stills.isEmpty {
                result.reasons.append(reason ?? "\(name)没刮到")
            }
        }
        result.trailer = await trailerTask
        if result.stills.isEmpty, result.reasons.isEmpty {
            result.reasons.append("正常渠道没刮到")
        }
        return result
    }

    /// 手动 JavDB：只抓详情页剧照区，番号核对页面，
    /// 刮不到把原因分类标明（网络/VPN、登录过期、
    /// 真没有、未知），不瞎归因。
    static func manualJavDB(code: String) async -> Result {
        func result(
            _ pairs: [(large: String, thumb: String)]
        ) -> Result {
            Result(stills: pairs.map { $0.large },
                   thumbs: pairs.map { $0.thumb },
                   source: "JavDB手动")
        }
        // 先走 App API（与元数据刮削同一条已通的路，
        // 带用户登录 token）；网页版被地区/登录挡时兜底。
        var apiReason: String?
        do {
            let pairs = try await JavDBAPIClient.shared
                .scrapeStills(code: code)
            if !pairs.isEmpty { return result(pairs) }
            apiReason = "JavDB 没有这部"
        } catch {
            apiReason = javDBReason(error)
        }
        do {
            let pairs = try await JavDBScraper()
                .scrapeStills(code: code)
            if !pairs.isEmpty { return result(pairs) }
            return Result(reasons: [
                apiReason ?? "JavDB 没有这部"])
        } catch {
            let webReason = javDBReason(error)
            if let apiReason, apiReason != webReason {
                return Result(reasons: [
                    "\(apiReason)；网页：\(webReason)"])
            }
            return Result(reasons: [webReason])
        }
    }

    /// JavDB 失败原因分类：网络类明确提醒 VPN，
    /// 登录过期、真没有、未知各说各的。
    private static func javDBReason(_ error: Error) -> String {
        let vpn = "网络被挡，可能和 VPN 有关，"
            + "试试开关 VPN 或换节点再刮"
        if let api = error as? JavDBAPIError {
            switch api {
            case .network, .blocked:
                return vpn
            case .loginRequired:
                return "JavDB 登录过期，重新登录后再刮"
            case .notFound:
                return "JavDB 没有这部"
            case .mismatch, .signatureRejected, .server:
                return "未知原因：\(api.localizedDescription)"
            }
        }
        if let web = error as? JavDBError {
            switch web {
            case .network, .blocked:
                return vpn
            case .notFound:
                return "JavDB 没有这部"
            case .parseFailed(let detail):
                if detail.contains("没有剧照") {
                    return "JavDB 详情页没有剧照"
                }
                return "未知原因：\(web.localizedDescription)"
            }
        }
        return "未知原因：\(error.localizedDescription)"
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
        // （GANA=200GANA、LUXU=259LUXU、MIUM=300MIUM、
        // SIRO=456SIRO），两种拼法都验，文件名带完整
        // 番号、错拼 403，不串片。
        let prefixMap = ["gana": "200", "luxu": "259",
                         "mium": "300", "siro": "456"]
        var labelVariants = [label, label.uppercased()]
        if let prefix = prefixMap[label] {
            labelVariants.append(prefix + label)
            labelVariants.append(prefix + label.uppercased())
        }
        // 代码本身带数字前缀时也试裸厂牌名：
        // 456SIRO-1234 实测 shirouto/siro 才通，
        // 带前缀的 label 反而 403。文件名带完整番号
        // 核对，错拼 403 不串片。
        let bareLabel = label.drop(while: { $0.isNumber })
        if !bareLabel.isEmpty, bareLabel.count != label.count {
            labelVariants.append(String(bareLabel))
            labelVariants.append(String(bareLabel).uppercased())
        }
        var segments: [String] = []
        if isPrestigeLabel(code) { segments.append("prestige") }
        if ["siro", "stp", "stn"].contains(label)
            || ["siro", "stp", "stn"].contains(String(bareLabel)) {
            segments.append("shirouto")
        }
        if label.hasSuffix("gana") { segments.append("nanpatv") }
        for extra in ["prestige", "prestigepremium", "shirouto",
                      "nanpatv", "nanpa", "nampatv", "giga",
                      "mgstage", "realworks", "hmp", "bibian",
                      "luxu", "mium"]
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
        let prefixMap = ["GANA": "200", "LUXU": "259",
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
            for url in ["https://www.dmm.co.jp/digital/videoa/-/"
                        + "detail/=/cid=\(variant)/",
                        "https://video.dmm.co.jp/av/content/"
                        + "?id=\(variant)"] {
            if let html = await StillHTTP.fetchHTML(
                url, referer: "https://www.dmm.co.jp/",
                cookie: "age_check_done=1; ckcy=1"),
               pageContainsCode(html, code: code),
                   let stills = await codeMatchedImages(
                html: html, base: "https://www.dmm.co.jp",
                code: code) {
                return stills
            }
            }
        }
        return nil
    }

    private static func r18Stills(code: String) async -> [String]? {
        var urls = ["https://r18.dev/videos/vod/movies/detail/-/"
                    + "dvd_id=\(code)/json"]
        if let cid = FallbackScrapers.contentID(from: code) {
            urls.append("https://r18.dev/videos/vod/movies/"
                        + "detail/-/id=\(cid)/json")
            urls.append("https://r18.dev/videos/vod/movies/"
                        + "detail/-/id=1\(cid)/json")
        }
        for url in urls {
            if let html = await StillHTTP.fetchHTML(
                url, referer: "https://r18.dev/"),
               !html.contains("Just a moment"),
               pageContainsCode(html, code: code),
               let stills = await codeMatchedImages(
                html: html, base: "https://r18.dev", code: code) {
                return stills
            }
        }
        return nil
    }

    /// 通用详情页（AVBase/JavBus）：页面含番号且图片 URL
    /// 带本番号/cid 才收，推荐位其他片的图一律不收。
    private static func pageStills(url: String, base: String,
                                   code: String,
                                   cookie: String? = nil) async -> [String]? {
        guard let html = await StillHTTP.fetchHTML(
            url, referer: base + "/", cookie: cookie),
              !html.contains("driver-verify"),
              pageContainsCode(html, code: code)
        else { return nil }
        return await codeMatchedImages(
            html: html, base: base, code: code)
    }

    /// JavBus：主站现为验证码年龄门（driver-verify），
    /// 镜像 .org 一并试；都挡就如实报原因。
    private static func javBusStills(
        code: String
    ) async -> (stills: [String]?, reason: String?) {
        for base in ["https://www.javbus.com",
                     "https://www.javbus.org"] {
            if let stills = await pageStills(
                url: "\(base)/\(code)", base: base, code: code) {
                return (stills, nil)
            }
        }
        return (nil, "JavBus验证码年龄门挡住")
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
        // 裸 URL（JSON/懒加载 data 属性里没引号包裹的）。
        let barePattern = #"(https?://[^\s"'<>]+\.(?:jpg|jpeg|png|webp)(?:\?[^\s"'<>]*)?)"#
        for m in JavDBScraper.regexMatches(
            pattern: barePattern, in: html,
            options: [.caseInsensitive])
        where m.count > 1 {
            let cleaned = m[1].replacingOccurrences(
                of: "\\/", with: "/")
            if !cleaned.contains("now_printing"),
               !results.contains(cleaned) {
                results.append(cleaned)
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
    /// 手动 JavDB：逐部刮、逐部预览确认，点保存才下载
    /// 存本地入库，点不要一张不存；不静默批量入库。
    private func scrapeStillsManualJavDB(
        ids: [String],
        completion: @escaping ([StillMiss]) -> Void
    ) {
        isScraping = true
        progressText = "JavDB手动刮剧照（0/\(ids.count)）"
        Task { @MainActor in
            var missed: [StillMiss] = []
            var ok = 0
            var stopped = false
            for (offset, id) in ids.enumerated() {
                if !isScraping { break }
                guard let entry = entry(code: id) else { continue }
                progressText = "JavDB手动刮剧照"
                    + "（\(offset)/\(ids.count)） \(entry.code)"
                let result = await StillScraper.manualJavDB(
                    code: entry.code)
                if result.stills.isEmpty {
                    missed.append(StillMiss(
                        entryID: id, code: entry.code,
                        reason: result.reasons
                            .joined(separator: "；")))
                    continue
                }
                let decision = await awaitJavDBStillPreview(
                    JavDBStillPreview(
                        entryID: id,
                        code: entry.code,
                        items: zip(result.stills,
                                   result.thumbs.isEmpty
                                       ? result.stills
                                       : result.thumbs)
                            .map { JavDBStillPreview.Item(
                                large: $0.0, thumb: $0.1) },
                        isBatch: ids.count > 1))
                if decision == .stopBatch {
                    stopped = true
                    break
                }
                guard decision == .save else { continue }
                progressText = "正在保存剧照 \(entry.code)"
                let refs = await StillLocalStore.store(
                    urls: result.stills, code: entry.code)
                if refs.isEmpty {
                    missed.append(StillMiss(
                        entryID: id, code: entry.code,
                        reason: "剧照下载存本地失败（网络/VPN）"))
                } else {
                    applyStills(entryID: id, code: entry.code,
                                refs: refs,
                                source: result.source)
                    ok += 1
                }
                saveCache()
            }
            saveCache()
            isScraping = false
            progressText = (stopped
                ? "已停止批量：保存 \(ok) 部"
                : "JavDB手动刮剧照完成：保存 \(ok) 部")
                + (missed.isEmpty ? ""
                   : "，没刮到 \(missed.count) 部")
            completion(missed)
        }
    }

    /// 临时改名借刮：只借番号刮一次，库里名称/番号/封面/
    /// 演员全不动，借名不保存不进库不进备份，用完扔掉。
    /// 番号核对以借名准，剧照挂回原条目，保存后本地
    /// 文件进备份。正常渠道和手动 JavDB 都先预览确认。
    func scrapeStillsBorrowed(
        entryID: String,
        borrowedCode rawBorrowed: String,
        manualJavDB: Bool,
        completion: @escaping ([StillMiss]) -> Void
    ) {
        let borrowed = rawBorrowed
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard !isScraping, !borrowed.isEmpty,
              let entry = entry(code: entryID) else {
            completion([]); return
        }
        isScraping = true
        progressText = "借名刮剧照 \(entry.code)"
            + "（借 \(borrowed)）"
        Task { @MainActor in
            let result = manualJavDB
                ? await StillScraper.manualJavDB(code: borrowed)
                : await StillScraper.scrape(code: borrowed)
            func miss(_ reason: String) -> [StillMiss] {
                [StillMiss(entryID: entryID, code: entry.code,
                           reason: "借名 \(borrowed)：\(reason)")]
            }
            guard !result.stills.isEmpty else {
                isScraping = false
                progressText = "借名刮剧照没刮到 \(entry.code)"
                completion(miss(result.reasons
                    .joined(separator: "；")))
                return
            }
            let decision = await awaitJavDBStillPreview(
                JavDBStillPreview(
                    entryID: entryID,
                    code: entry.code,
                    borrowedCode: borrowed,
                    sourceName: manualJavDB
                        ? "JavDB" : (result.source ?? "正常渠道"),
                    items: zip(result.stills,
                               result.thumbs.isEmpty
                                   ? result.stills
                                   : result.thumbs)
                        .map { JavDBStillPreview.Item(
                            large: $0.0, thumb: $0.1) },
                    isBatch: false))
            guard decision == .save else {
                isScraping = false
                progressText = "借名剧照未保存 \(entry.code)"
                completion(miss("预览未保存"))
                return
            }
            progressText = "正在保存剧照 \(entry.code)"
            // 本地文件键用原番号，与删除/备份通道一致。
            let refs = await StillLocalStore.store(
                urls: result.stills, code: entry.code)
            isScraping = false
            guard !refs.isEmpty else {
                progressText = "借名剧照保存失败 \(entry.code)"
                completion(miss("剧照下载存本地失败（网络/VPN）"))
                return
            }
            applyStills(entryID: entryID, code: entry.code,
                        refs: refs, source: result.source)
            saveCache()
            progressText = "借名刮剧照完成：保存 1 部"
            completion([])
        }
    }

    private func awaitJavDBStillPreview(
        _ preview: JavDBStillPreview
    ) async -> JavDBPreviewDecision {
        await withCheckedContinuation { continuation in
            javDBPreviewContinuation = continuation
            javDBStillPreview = preview
        }
    }

    func resolveJavDBStillPreview(save: Bool) {
        resolveJavDBStillPreview(decision: save ? .save : .drop)
    }

    func resolveJavDBStillPreview(
        decision: JavDBPreviewDecision
    ) {
        javDBStillPreview = nil
        javDBPreviewContinuation?.resume(returning: decision)
        javDBPreviewContinuation = nil
    }

    private func applyStills(entryID: String, code: String,
                             refs: [String], source: String?) {
        guard let index = entryIndex(identityOrCode: entryID)
        else { return }
        if entries[index].metadata == nil {
            entries[index].metadata = MovieMetadata(
                code: code, title: code, coverURL: nil,
                actresses: [], releaseDate: nil, duration: nil,
                maker: nil, series: nil, tags: [], rating: nil,
                detailURL: nil, scrapedAt: Date(),
                stillURLs: refs, trailerURL: nil,
                stillSource: source)
        } else {
            entries[index].metadata?.stillURLs = refs
            entries[index].metadata?.stillSource = source
        }
    }

    /// 删除这部片的全部剧照：本地文件 + 引用一起清，
    /// 角标随引用消失；影片、封面、预告片不动。
    /// 同一文件仍被其他条目引用时保留文件。
    func deleteStills(entryID: String) {
        guard let index = entryIndex(identityOrCode: entryID)
        else { return }
        let code = entries[index].code
        entries[index].metadata?.stillURLs = nil
        entries[index].metadata?.stillSource = nil
        let stillReferenced = Set(entries.flatMap {
            $0.metadata?.stillURLs ?? []
        }.compactMap { StillLocalStore.key(fromRef: $0) })
        for n in 1...30 {
            let key = "\(code)-still-\(n)"
            if !stillReferenced.contains(key) {
                CoverCache.shared.remove(code: key)
            }
        }
        saveCache()
    }

    func scrapeStills(entryIDs: Set<String>,
                      manualJavDB: Bool,
                      completion: @escaping ([StillMiss]) -> Void) {
        guard !isScanning, !isScraping else {
            completion([]); return
        }
        if manualJavDB {
            let ids = Array(entryIDs)
            guard !ids.isEmpty else { completion([]); return }
            scrapeStillsManualJavDB(ids: ids,
                                    completion: completion)
            return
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
                    // 预览已下载的数据直接存，不重复请求。
                    if let cached = StillImageLoader.dataCache
                        .object(forKey: url as NSString) {
                        return (i, CoverCache.shared.store(
                            data: cached as Data,
                            code: "\(code)-still-\(i + 1)"))
                    }
                    // 与预览共用同一下载函数：请求头、
                    // Referer、超时完全一致。
                    guard case .success(let data) =
                            await StillImageLoader.fetchData(url),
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
}


/// 预览原图加载闸门：同时最多 4 张，分批上，
/// 不让 20 张一起冲图床触发限流。
actor StillLoadGate {
    static let shared = StillLoadGate(limit: 4)
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }
    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            // 名额直接转交队首，running 不变。
            waiters.removeFirst().resume()
        }
    }
}

enum StillImageLoader {
    /// 预览时下载的原图数据缓存：保存剧照直接复用，
    /// 不重复请求 JavDB，减少封控风险。
    static let dataCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 64 * 1024 * 1024
        c.countLimit = 60
        return c
    }()

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 96 * 1024 * 1024
        c.countLimit = 120
        return c
    }()

    /// 本地缓存图同步解码：大图打开时当前页先画出来，
    /// 不等异步任务、不靠手势刷新（黑屏修复）。
    static func syncLocalImage(_ urlString: String,
                               maxPixel: CGFloat) -> UIImage? {
        let key = "\(urlString)|\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let localKey = StillLocalStore.key(fromRef: urlString),
              let data = CoverCache.shared.cachedData(for: localKey),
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

    /// 剧照下载失败原因：预览格子直接显示，
    /// 不再只有“加载失败”四个字。
    enum FetchError: Error {
        case badURL
        case http(Int)
        case timeout
        case network
        case empty
        case decode
        var label: String {
            switch self {
            case .badURL: return "链接无效"
            case .http(let code): return "被拒绝 \(code)"
            case .timeout: return "超时"
            case .network: return "网络断开"
            case .empty: return "空数据"
            case .decode: return "解码失败"
            }
        }
    }

    /// 来源标记：每张图都带。JavDB 相关图床
    /// （含规范化域名 jdforrepam.com）一律 javdb.com，
    /// 此前预览漏带被图床 2 秒拒绝，保存带了能下。
    static func referer(for url: String) -> String {
        if url.contains("dmm.co.jp") {
            return "https://www.dmm.co.jp/"
        }
        if url.contains("mgstage.com") {
            return "https://www.mgstage.com/"
        }
        if url.contains("javdb") || url.contains("jdbstatic")
            || url.contains("jdforrepam") {
            return "https://javdb.com/"
        }
        if url.contains("javbus") {
            return "https://www.javbus.com/"
        }
        return "https://www.google.com/"
    }

    /// 预览与保存共用的唯一下载函数：请求头一致、
    /// Referer 永远带、超时 30 秒。保存能下的图，
    /// 预览走同一条路就能显示。
    static func fetchData(
        _ urlString: String
    ) async -> Result<Data, FetchError> {
        guard let url = URL(string: urlString) else {
            return .failure(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(StillHTTP.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue(referer(for: urlString),
                         forHTTPHeaderField: "Referer")
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.network)
            }
            guard http.statusCode == 200 else {
                return .failure(.http(http.statusCode))
            }
            guard !data.isEmpty else { return .failure(.empty) }
            // JavDB CDN 图片是 XOR 包装数据，必须先解包
            // 才是明文图；此前预览没解包整批解码失败，
            // 保存经 CoverCache.store 解包所以能显示。
            // 明文图（DMM/MGStage 等）原样返回；假数据
            // 魔数校验不过直接报解码失败，不进缓存。
            guard let plain = CoverCache
                .decodeImagePayload(data) else {
                return .failure(.decode)
            }
            return .success(plain)
        } catch let error as URLError
            where error.code == .timedOut {
            return .failure(.timeout)
        } catch {
            return .failure(.network)
        }
    }

    /// 降采样解码；失败用 UIImage(data:) 兜底，
    /// 数据在手里就尽量显示出来。
    private static func decode(_ data: Data,
                               maxPixel: CGFloat) -> UIImage? {
        if let source = CGImageSourceCreateWithData(
            data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) {
                return UIImage(cgImage: cg)
            }
        }
        return UIImage(data: data)
    }

    /// gated=true 时过并发闸门（JavDB 预览原图）；
    /// retries 为失败后自动重试次数。
    static func load(_ urlString: String,
                     maxPixel: CGFloat,
                     cacheData: Bool = true,
                     gated: Bool = false,
                     retries: Int = 0) async -> UIImage? {
        await loadWithReason(urlString, maxPixel: maxPixel,
                             cacheData: cacheData,
                             gated: gated,
                             retries: retries).image
    }

    /// 带失败原因的加载：预览格子显示真实原因
    /// （被拒绝/超时/网络断开/解码失败）。
    static func loadWithReason(
        _ urlString: String,
        maxPixel: CGFloat,
        cacheData: Bool = true,
        gated: Bool = false,
        retries: Int = 0
    ) async -> (image: UIImage?, reason: String?) {
        var attempt = 0
        while true {
            let result: (image: UIImage?, reason: String?)
            if gated {
                await StillLoadGate.shared.acquire()
                result = await loadOnce(urlString,
                                        maxPixel: maxPixel,
                                        cacheData: cacheData)
                await StillLoadGate.shared.release()
            } else {
                result = await loadOnce(urlString,
                                        maxPixel: maxPixel,
                                        cacheData: cacheData)
            }
            if result.image != nil || attempt >= retries
                || Task.isCancelled {
                return result
            }
            attempt += 1
            try? await Task.sleep(
                nanoseconds: 600_000_000)
        }
    }

    private static func loadOnce(
        _ urlString: String,
        maxPixel: CGFloat,
        cacheData: Bool = true
    ) async -> (image: UIImage?, reason: String?) {
        let key = "\(urlString)|\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: key) {
            return (hit, nil)
        }
        // 本地剧照引用：直接读文件，不走网络。
        if let localKey = StillLocalStore.key(fromRef: urlString) {
            guard let data = CoverCache.shared.cachedData(
                    for: localKey),
                  let image = decode(data, maxPixel: maxPixel)
            else { return (nil, FetchError.decode.label) }
            cache.setObject(image, forKey: key,
                            cost: Int(image.size.width
                                      * image.size.height * 4))
            return (image, nil)
        }
        // 先查原图数据缓存：下过的图直接显示，
        // 不重复请求（此前只写不读）。
        if let cached = dataCache.object(
            forKey: urlString as NSString) {
            let data = cached as Data
            if let image = decode(data, maxPixel: maxPixel) {
                cache.setObject(image, forKey: key,
                                cost: Int(image.size.width
                                          * image.size.height * 4))
                return (image, nil)
            }
            return (nil, FetchError.decode.label)
        }
        // 与保存共用同一下载函数。
        let data: Data
        switch await fetchData(urlString) {
        case .success(let fetched):
            data = fetched
        case .failure(let error):
            return (nil, error.label)
        }
        // 预览小图数据不进原图缓存，防止保存时把
        // 小图当原图存；只有原图加载才缓存复用。
        if cacheData {
            dataCache.setObject(data as NSData,
                                forKey: urlString as NSString,
                                cost: data.count)
        }
        guard let image = decode(data, maxPixel: maxPixel)
        else { return (nil, FetchError.decode.label) }
        cache.setObject(image, forKey: key,
                        cost: Int(image.size.width
                                  * image.size.height * 4))
        return (image, nil)
    }
}

struct StillImageView: View {
    let urlString: String
    var maxPixel: CGFloat = 1400
    /// 预览小图加载不缓存原图数据；失败显示文字
    /// 不无限转圈（JavDB 预览用）。
    var cacheData: Bool = true
    var showFailure: Bool = false
    /// JavDB 预览：限并发、失败自动重试、点失败图重试。
    var gated: Bool = false
    var retries: Int = 0
    var tapRetry: Bool = false
    @State private var image: UIImage?
    @State private var failed = false
    @State private var failReason: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed, showFailure {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Text(failReason ?? "加载失败")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)
                }
                .frame(minHeight: 90)
                .contentShape(Rectangle())
                .onTapGesture {
                    if tapRetry { attempt += 1 }
                }
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    ProgressView()
                }
                .frame(minHeight: 90)
            }
        }
        .task(id: "\(urlString)|\(attempt)") {
            failed = false
            failReason = nil
            let result = await StillImageLoader.loadWithReason(
                urlString, maxPixel: maxPixel,
                cacheData: cacheData,
                gated: gated, retries: retries)
            image = result.image
            if image == nil {
                failed = true
                failReason = result.reason
            }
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

/// 全屏原图：UIKit UIScrollView 分页（SwiftUI TabView 分页
/// 被子视图拖动手势抢、真机左右滑不动，故换系统滚动分页）。
/// 每页内层 scrollView 负责放大；下滑退出走竖直 pan，
/// 只认明显竖直拖动，不抢横滑。
struct StillPagerView: View {
    @Environment(\.dismiss) private var dismiss
    let stills: [String]
    @State private var index: Int
    @State private var dragY: CGFloat = 0

    init(stills: [String], startIndex: Int) {
        self.stills = stills
        _index = State(initialValue: startIndex)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1.0 - Double(min(abs(dragY) / 500.0, 0.6)))
                .ignoresSafeArea()
            StillPagerUIKit(stills: stills, index: $index,
                            dragY: $dragY) {
                dismiss()
            }
            .ignoresSafeArea()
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
    }
}

struct StillPagerUIKit: UIViewRepresentable {
    let stills: [String]
    @Binding var index: Int
    @Binding var dragY: CGFloat
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> StillPagerScrollView {
        let scroll = StillPagerScrollView()
        scroll.isPagingEnabled = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = .clear
        scroll.delegate = context.coordinator
        scroll.contentInsetAdjustmentBehavior = .never
        context.coordinator.outer = scroll
        scroll.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.layoutPages()
        }
        for (i, url) in stills.enumerated() {
            let page = UIScrollView()
            page.minimumZoomScale = 1
            page.maximumZoomScale = 4
            page.showsHorizontalScrollIndicator = false
            page.showsVerticalScrollIndicator = false
            page.backgroundColor = .clear
            page.delegate = context.coordinator
            page.tag = i
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFit
            imageView.tag = 100
            // 当前页和邻页同步从本地缓存画好再呈现，
            // 打开大图不黑屏；其余页异步补。
            if abs(i - index) <= 1 {
                imageView.image = StillImageLoader.syncLocalImage(
                    url, maxPixel: 2600)
            }
            page.addSubview(imageView)
            scroll.addSubview(page)
            context.coordinator.pages.append(page)
            if imageView.image == nil {
                Task { @MainActor in
                    if let image = await StillImageLoader.load(
                        url, maxPixel: 2600) {
                        imageView.image = image
                        imageView.setNeedsDisplay()
                        page.setNeedsLayout()
                    }
                }
            }
            let doubleTap = UITapGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.doubleTapped(_:)))
            doubleTap.numberOfTapsRequired = 2
            page.addGestureRecognizer(doubleTap)
        }
        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.panned(_:)))
        pan.delegate = context.coordinator
        scroll.addGestureRecognizer(pan)
        context.coordinator.dismissPan = pan
        return scroll
    }

    func updateUIView(_ scroll: StillPagerScrollView,
                      context: Context) {
        context.coordinator.parent = self
        context.coordinator.layoutPages()
        if !context.coordinator.isDismissDragging {
            scroll.transform = CGAffineTransform(
                translationX: 0, y: dragY)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate,
                             UIGestureRecognizerDelegate {
        var parent: StillPagerUIKit
        weak var outer: StillPagerScrollView?
        weak var dismissPan: UIPanGestureRecognizer?
        var pages: [UIScrollView] = []
        var lastSize: CGSize = .zero
        var isDismissDragging = false

        init(parent: StillPagerUIKit) { self.parent = parent }

        /// 每次布局都确保页框/图框/偏移就位，不只靠
        /// SwiftUI update 时机（此前图框为零、黑屏，
        /// 滑动触发布局才显出来）。
        func layoutPages() {
            guard let outer else { return }
            let size = outer.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let sizeChanged = lastSize != size
            if sizeChanged { lastSize = size }
            let contentSize = CGSize(
                width: size.width * CGFloat(parent.stills.count),
                height: size.height)
            if outer.contentSize != contentSize {
                outer.contentSize = contentSize
            }
            for (i, page) in pages.enumerated() {
                let frame = CGRect(
                    x: size.width * CGFloat(i), y: 0,
                    width: size.width, height: size.height)
                if page.frame != frame { page.frame = frame }
                if page.zoomScale <= 1.01 {
                    if page.contentSize != size {
                        page.contentSize = size
                    }
                    if let imageView = page.viewWithTag(100),
                       imageView.frame.size != size {
                        imageView.frame = CGRect(
                            origin: .zero, size: size)
                    }
                }
            }
            if sizeChanged, !outer.isDragging,
               !outer.isDecelerating {
                outer.contentOffset = CGPoint(
                    x: size.width * CGFloat(parent.index), y: 0)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            scrollView.viewWithTag(100)
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            guard scrollView === outer,
                  scrollView.bounds.width > 0 else { return }
            let page = Int(round(
                scrollView.contentOffset.x / scrollView.bounds.width))
            let clamped = min(max(page, 0), parent.stills.count - 1)
            if parent.index != clamped { parent.index = clamped }
            for (i, p) in pages.enumerated() where i != clamped {
                p.setZoomScale(1, animated: false)
            }
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let imageView = scrollView.viewWithTag(100)
            else { return }
            let w = max((scrollView.bounds.width
                         - scrollView.contentSize.width) / 2, 0)
            let h = max((scrollView.bounds.height
                         - scrollView.contentSize.height) / 2, 0)
            imageView.center = CGPoint(
                x: scrollView.contentSize.width / 2 + w,
                y: scrollView.contentSize.height / 2 + h)
            outer?.isScrollEnabled = scrollView.zoomScale <= 1.01
        }

        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let page = gesture.view as? UIScrollView
            else { return }
            if page.zoomScale > 1.01 {
                page.setZoomScale(1, animated: true)
            } else {
                page.setZoomScale(2.5, animated: true)
            }
        }

        /// 只认明显向下的竖直拖动：横滑不误触，
        /// 放大状态不触发下滑退出。
        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === dismissPan,
                  let pan = gestureRecognizer
                    as? UIPanGestureRecognizer,
                  let outer else { return true }
            let v = pan.velocity(in: outer)
            let zoom = pages[safe: parent.index]?.zoomScale ?? 1
            return zoom <= 1.01 && v.y > 0
                && abs(v.y) > abs(v.x) * 1.4
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            // 下滑手势不与分页/放大拖动同时识别，
            // 方向判定赢了就只跟手下滑。
            gestureRecognizer !== dismissPan
                && other !== dismissPan
        }

        /// 图片直接跟手指走：位移即时写 transform，
        /// 背景渐淡由 dragY 同步；够距离松手退出，
        /// 不够弹回原位。
        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            guard let outer else { return }
            let t = gesture.translation(in: outer)
            switch gesture.state {
            case .began:
                isDismissDragging = true
                outer.panGestureRecognizer.isEnabled = false
            case .changed:
                let y = max(t.y, 0)
                outer.transform = CGAffineTransform(
                    translationX: 0, y: y)
                parent.dragY = y
                outer.contentOffset.x = outer.bounds.width
                    * CGFloat(parent.index)
            case .ended, .cancelled, .failed:
                isDismissDragging = false
                outer.panGestureRecognizer.isEnabled = true
                let y = max(t.y, 0)
                let velocity = gesture.velocity(in: outer).y
                if y > 110 || (y > 40 && velocity > 900) {
                    parent.onDismiss()
                } else {
                    UIView.animate(
                        withDuration: 0.25, delay: 0,
                        options: [.curveEaseOut]) {
                        outer.transform = .identity
                    }
                    withAnimation(.easeOut(duration: 0.25)) {
                        parent.dragY = 0
                    }
                }
            default:
                break
            }
        }
    }
}

/// 布局回调滚动视图：bounds 一定就排页，不等手势。
final class StillPagerScrollView: UIScrollView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - JavDB 剧照预览确认（保存才入库）

struct JavDBStillPreviewView: View {
    @EnvironmentObject private var store: LibraryStore
    let preview: JavDBStillPreview

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preview.code
                         + (preview.borrowedCode.map {
                             " · 借名 \($0)" } ?? "")
                         + " · 来源 \(preview.sourceName)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Text("刮到 \(preview.items.count) 张剧照")
                        .font(.system(size: 22, weight: .bold))
                    Text("先看对不对，确认了才保存，串了就不要")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVGrid(columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ], spacing: 10) {
                        ForEach(Array(preview.items.enumerated()),
                                id: \.offset) { index, item in
                            // 预览直接加载原图：小图图床被挡，
                            // 原图图床通。按原图比例完整显示，
                            // 不裁切，格子不整齐没事。
                            // 加载过的原图进内存缓存，保存复用。
                            StillImageView(
                                urlString: item.large,
                                maxPixel: 720,
                                cacheData: true,
                                showFailure: true,
                                gated: true,
                                retries: 1,
                                tapRetry: true)
                                .background(Color.secondary
                                    .opacity(0.12))
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 10))
                                .overlay(alignment: .bottomTrailing) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Color.black.opacity(0.55),
                                            in: Capsule())
                                        .padding(5)
                                }
                        }
                    }
                }
                if preview.isBatch {
                    Button(role: .destructive) {
                        store.resolveJavDBStillPreview(
                            decision: .stopBatch)
                    } label: {
                        Text("停止批量")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
                HStack(spacing: 12) {
                    Button {
                        store.resolveJavDBStillPreview(save: false)
                    } label: {
                        Text("不要")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(.red)
                    Button {
                        store.resolveJavDBStillPreview(save: true)
                    } label: {
                        Text("保存剧照")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
            .navigationTitle("\(preview.sourceName) 剧照")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - 没刮到竖排清单（点一部/全部手动 JavDB 刮）

struct StillMissedListView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State var missed: [StillMiss]
    @State private var message: String?
    /// 临时改名借刮的目标条目与借名输入。
    @State private var renameItem: StillMiss?
    @State private var renameText: String = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("没刮到 \(missed.count) 部，空着没瞎加。"
                         + "点一部手动JavDB刮，或改名重刮，或全部刮。")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    if let message {
                        Text(message)
                            .font(.system(size: 14))
                    }
                }
                ForEach(missed) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.code)
                            .font(.system(size: 17, weight: .semibold))
                        Text(item.reason)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("手动刮 ›") {
                                scrape(ids: [item.entryID])
                            }
                            .buttonStyle(.borderedProminent)
                            Button("改名重刮") {
                                renameText = item.code
                                renameItem = item
                            }
                            .buttonStyle(.bordered)
                        }
                        .controlSize(.small)
                        .disabled(store.isScraping)
                    }
                    .padding(.vertical, 2)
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
                if store.isScraping
                    && store.javDBStillPreview == nil {
                    ProgressView(store.progressText)
                        .padding()
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .onAppear {
            store.javDBPreviewHostInMissedList = true
        }
        .onDisappear {
            store.javDBPreviewHostInMissedList = false
        }
        .sheet(item: Binding(
            get: { store.javDBStillPreview },
            set: { if $0 == nil {
                store.resolveJavDBStillPreview(save: false)
            } }
        )) { preview in
            JavDBStillPreviewView(preview: preview)
                .environmentObject(store)
                .interactiveDismissDisabled(true)
        }
        .sheet(item: $renameItem) { item in
            NavigationStack {
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(item.code) 临时改名")
                        .font(.system(size: 22, weight: .bold))
                    TextField("借用的番号", text: $renameText)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(size: 17))
                    Text("只借名刮一次，库里名称、番号、封面、"
                         + "演员全不动，借名用完扔掉，"
                         + "不进库不进备份。刮到的剧照挂回"
                         + "这部，保存后进备份。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("正常渠道刮") {
                            startBorrowed(item: item,
                                          manualJavDB: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                        Button("手动 JavDB 刮") {
                            startBorrowed(item: item,
                                          manualJavDB: true)
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(renameText
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        .isEmpty)
                    Spacer()
                }
                .padding(16)
                .navigationTitle("改名重刮")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { renameItem = nil }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private func startBorrowed(item: StillMiss,
                               manualJavDB: Bool) {
        let borrowed = renameText
        renameItem = nil
        // 等改名弹窗收起再刮，避免与预览弹窗抢呈现。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            store.scrapeStillsBorrowed(
                entryID: item.entryID,
                borrowedCode: borrowed,
                manualJavDB: manualJavDB) { list in
                if list.isEmpty {
                    message = "\(item.code) 借名剧照已保存"
                    missed.removeAll {
                        $0.entryID == item.entryID
                    }
                    if missed.isEmpty { dismiss() }
                } else {
                    missed = missed.map {
                        $0.entryID == item.entryID
                            ? list[0] : $0
                    }
                    message = "\(item.code) 还没刮到，原因在下面"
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
