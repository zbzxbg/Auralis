import Foundation

/// 新加的几个歌词源共用的一层薄 HTTP。
///
/// 为什么单独抽：LRC.RED / Unison / QQ 音乐 / 酷狗 每个都要 2 个请求（搜索 + 取词），
/// 四个源各抄一份 URLSession + 信号量 + 状态码判断，出错时的日志格式也会各飘一套。
///
/// ⚠️ 全部是**同步**的：调用方（`CustomLyrics.autoSelectLyrics`）本来就在后台队列上
/// 串行跑整条链路，用信号量等结果是这套代码一贯的写法（见 `LrclibLyricsRepository.perform`）。
/// ⚠️ 不要把这里的东西挪到主线程上调用。
enum LyricsSourceHTTP {

    /// 中文曲库（QQ / 酷狗）要浏览器 UA，否则有些接口直接 403。
    /// LRC.RED / Unison 不挑 UA，一并用它 —— 四个都是网页接口，浏览器身份最不容易被拦。
    /// 版本号跟着当前 iOS 写就行，不必与任何上游保持一致。
    static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15"
        + " (KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1"

    /// 我们自己身份的 UA：应用名 + 版本 + 仓库地址。
    ///
    /// 谁要求它：lrc.red 的条款明写「每次请求都带标识性 User-Agent（应用名、仓库链接）」，
    /// 而这个源的两个请求都落在它那边 —— 检索打 `/api/v1`，正文打 `/s/<isrc>.ttml`。
    /// 两条都必须用这一个，不能伪装成浏览器。
    ///
    /// 地址取自构建期的 `repoSlug`（见 `Auralis.identifyingUserAgent`），
    /// 所以 fork 出去的人发出去的也是他们自己的仓库地址，不是本仓库的。
    static var identifyingUserAgent: String { Auralis.identifyingUserAgent }

    /// 主机站点对应的 UA：`lrc.red` 用标识性的，其余仍用浏览器的。
    ///
    /// 判据按**主机名后缀**而不是包含：只有 lrc.red 要标识身份；QQ / 酷狗 / Unison
    /// 这些网页接口用浏览器身份最不容易被拦。
    static func userAgent(for host: String?) -> String {
        isLrcRed(host: host) ? identifyingUserAgent : browserUserAgent
    }

    /// 这个主机是不是 lrc.red（含它的镜像子域）。
    ///
    /// 两个地方要它：UA 的选择（上面）与署名（`lyricsUrl` 指向这里时要写它的名字）。
    /// 判据只有一份 —— 两处各写一套的话，改了域名就会只剩一半生效。
    static func isLrcRed(host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "lrc.red" || host.hasSuffix(".lrc.red")
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    static func getJSON(
        _ url: URL,
        headers: [String: String] = [:],
        tag: String
    ) -> Any? {
        guard let data = send(URLRequest(url: url), headers: headers, tag: tag) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func postJSON(
        _ url: URL,
        body: Any,
        headers: [String: String] = [:],
        tag: String
    ) -> Any? {
        guard JSONSerialization.isValidJSONObject(body),
              let payload = try? JSONSerialization.data(withJSONObject: body) else {
            writeDetailedLog("[\(tag)] request body is not JSON-serialisable")
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = payload

        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json"

        guard let data = send(request, headers: allHeaders, tag: tag) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func getText(
        _ url: URL,
        headers: [String: String] = [:],
        tag: String
    ) -> String? {
        guard let data = send(URLRequest(url: url), headers: headers, tag: tag) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 对某个状态码**退避重试**的 GET + JSON。
    ///
    /// 给谁用：Unison 的 `503 LOOKUP_PENDING` —— 服务端还在给这首曲子匹配歌词，
    /// 官方文档写的是 "Try again in a few seconds"（带 `Retry-After`）。这不是"没有词"，
    /// 以前一次 503 就被当成查无此歌。
    ///
    /// 等多久：优先听 `Retry-After`（秒），夹在 0.5～2.5s 之间；没有这个头就按 `delays` 依次给。
    /// 重试次数用完仍是那个状态 ⇒ nil（与其它失败一样交给调用方）。
    /// 总预算最多几秒：单源取词整条链路都在同步路径上（见文件头）。
    static func getJSONRetrying(
        _ url: URL,
        headers: [String: String] = [:],
        tag: String,
        when retryStatus: Int,
        delays: [TimeInterval]
    ) -> Any? {
        let host = url.host ?? "?"
        for attempt in 0...delays.count {
            let response = perform(URLRequest(url: url), headers: headers, tag: tag)
            let pending = response.status == retryStatus
            if !pending || attempt == delays.count {
                guard (200..<300).contains(response.status), let body = response.body else {
                    if response.status != 0 {
                        writeDetailedLog("[\(tag)] \(host) answered \(response.status)")
                    }
                    return nil
                }
                return try? JSONSerialization.jsonObject(with: body)
            }

            let delay = response.retryAfter.map { min(max($0, 0.5), 2.5) } ?? delays[attempt]
            writeDetailedLog(
                "[\(tag)] \(host) answered \(response.status) — retrying in \(delay)s"
                    + " (attempt \(attempt + 1)/\(delays.count + 1))"
            )
            Thread.sleep(forTimeInterval: delay)
        }
        return nil
    }

    /// 查字典用的小工具：`dig(root, ["req", "data", "lyric"])`。
    /// 中间任何一层不是字典就返回 nil（JSON 的形状经常随接口版本变）。
    static func dig(_ root: Any?, _ path: [String]) -> Any? {
        var current = root
        for key in path {
            guard let dictionary = current as? [String: Any] else { return nil }
            current = dictionary[key]
        }
        return current
    }

    private struct Response {
        let body: Data?
        /// 0 = 没拿到 HTTP 响应（超时 / 网络错误）。
        let status: Int
        /// `Retry-After` 头里的秒数（没有、或不是秒数 ⇒ nil）。
        let retryAfter: TimeInterval?
    }

    /// 发一次请求。超时 / 网络错误在这里记日志并返回 `status == 0`；状态码的语义交给调用方。
    private static func perform(
        _ original: URLRequest,
        headers: [String: String],
        tag: String
    ) -> Response {
        var request = original
        request.setValue(
            userAgent(for: request.url?.host),
            forHTTPHeaderField: "User-Agent"
        )
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let host = request.url?.host ?? "?"

        let semaphore = DispatchSemaphore(value: 0)
        var body: Data?
        var status = 0
        var retryAfter: TimeInterval?
        var failure: Error?

        session.dataTask(with: request) { responseData, response, taskError in
            body = responseData
            if let http = response as? HTTPURLResponse {
                status = http.statusCode
                retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            }
            failure = taskError
            semaphore.signal()
        }.resume()

        if semaphore.wait(timeout: .now() + 10) == .timedOut {
            writeDetailedLog("[\(tag)] \(host) timed out")
            return Response(body: nil, status: 0, retryAfter: nil)
        }
        if let failure {
            writeDetailedLog("[\(tag)] \(host) failed: \(failure.localizedDescription)")
            return Response(body: nil, status: 0, retryAfter: nil)
        }
        return Response(body: body, status: status, retryAfter: retryAfter)
    }

    /// 2xx 才算成功，其它一律 nil（状态码记一行日志）。
    private static func send(
        _ original: URLRequest,
        headers: [String: String],
        tag: String
    ) -> Data? {
        let response = perform(original, headers: headers, tag: tag)
        guard response.status != 0 else { return nil }
        guard (200..<300).contains(response.status), let body = response.body else {
            writeDetailedLog("[\(tag)] \(original.url?.host ?? "?") answered \(response.status)")
            return nil
        }
        return body
    }
}
