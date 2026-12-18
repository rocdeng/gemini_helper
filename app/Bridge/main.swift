import Darwin
import Foundation

private let startupRetrySeconds: TimeInterval = 10.0
private let startupRetryIntervalUs: useconds_t = 250_000
private let logMaxBytes: Int64 = 5_000_000

private var stateDir: URL {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_HELPER_STATE_DIR"], !custom.isEmpty {
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/gemini-helper", isDirectory: true)
}

private let logDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
}()

private var logDirPrepared = false

private func logBridge(_ message: String) {
    let dir = stateDir
    if !logDirPrepared {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        logDirPrepared = true
    }
    let logURL = dir.appendingPathComponent("mcp.log")
    if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
       let size = (attrs[.size] as? NSNumber)?.int64Value,
       size > logMaxBytes {
        let backup = dir.appendingPathComponent("mcp.log.1")
        _ = rename(logURL.path, backup.path)
    }
    let ts = logDateFormatter.string(from: Date())
    let line = "[\(ts)] [bridge] \(message)\n"
    let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    _ = fchmod(fd, 0o600)
    let data = Data(line.utf8)
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        _ = write(fd, base, rawBuf.count)
    }
}

private struct BridgeConfig: Decodable {
    let url: String
    let token: String
}

private enum BridgeError: Error, LocalizedError {
    case missingConfig(String)
    case httpStatus(Int, String)
    case connectionRefused(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig(let m): return m
        case .httpStatus(let code, let m): return "HTTP \(code): \(m)"
        case .connectionRefused(let m): return m
        case .network(let m): return m
        }
    }
}

private func loadConfig() throws -> BridgeConfig {
    let path = stateDir.appendingPathComponent("server.json")
    guard FileManager.default.fileExists(atPath: path.path) else {
        throw BridgeError.missingConfig("本机协助服务尚未启动（缺少 server.json），请先在菜单栏启动 Gemini Helper 服务")
    }
    let data = try Data(contentsOf: path)
    let cfg = try JSONDecoder().decode(BridgeConfig.self, from: data)
    guard !cfg.url.isEmpty, !cfg.token.isEmpty else {
        throw BridgeError.missingConfig("本机服务配置无效（缺少 url 或 token）")
    }
    return cfg
}

private func loadConfigReady(deadline: Date) throws -> BridgeConfig {
    var waiting = false
    while true {
        do {
            return try loadConfig()
        } catch {
            if Date() >= deadline {
                throw error
            }
            if !waiting {
                logBridge("WARN 等待本机服务生成配置")
                waiting = true
            }
            usleep(startupRetryIntervalUs)
        }
    }
}

private let noProxySession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.timeoutIntervalForRequest = 3600
    cfg.timeoutIntervalForResource = 3600
    return URLSession(configuration: cfg)
}()

private func postRequest(config: BridgeConfig, bodyData: Data) throws -> String {
    guard let url = URL(string: config.url) else {
        throw BridgeError.missingConfig("无效服务 URL: \(config.url)")
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = bodyData

    let sem = DispatchSemaphore(value: 0)
    var respData: Data?
    var respHTTP: HTTPURLResponse?
    var respError: Error?

    let task = noProxySession.dataTask(with: req) { data, response, error in
        respData = data
        respHTTP = response as? HTTPURLResponse
        respError = error
        sem.signal()
    }
    task.resume()
    sem.wait()

    if let err = respError as NSError? {
        if err.domain == NSURLErrorDomain && (err.code == NSURLErrorCannotConnectToHost || err.code == NSURLErrorNetworkConnectionLost) {
            throw BridgeError.connectionRefused(err.localizedDescription)
        }
        throw BridgeError.network(err.localizedDescription)
    }
    guard let http = respHTTP else {
        throw BridgeError.network("未收到 HTTP 响应")
    }
    if http.statusCode == 403 {
        throw BridgeError.httpStatus(403, "Forbidden")
    }
    if http.statusCode < 200 || http.statusCode >= 300 {
        throw BridgeError.httpStatus(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
    }
    guard let data = respData, !data.isEmpty else { return "" }
    return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

private func postRequestReady(config initialConfig: BridgeConfig, bodyData: Data, deadline: Date) throws -> String {
    var config = initialConfig
    var waiting = false
    while true {
        do {
            return try postRequest(config: config, bodyData: bodyData)
        } catch BridgeError.connectionRefused(let msg) {
            if Date() >= deadline {
                throw BridgeError.connectionRefused(msg)
            }
            if !waiting {
                logBridge("WARN 本机服务尚未监听，等待启动")
                waiting = true
            }
            usleep(startupRetryIntervalUs)
            if let refreshed = try? loadConfig() {
                config = refreshed
            }
        }
    }
}

@discardableResult
private func writeLine(_ text: String) -> Bool {
    let line = text + "\n"
    return line.withCString { cstr in
        let len = strlen(cstr)
        let written = fwrite(cstr, 1, len, stdout)
        fflush(stdout)
        return written == len
    }
}

private func writeJSONLine(_ obj: [String: Any]) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          let text = String(data: data, encoding: .utf8) else {
        return false
    }
    return writeLine(text)
}

// Ignore SIGPIPE so closed stdout returns write error cleanly instead of killing process.
signal(SIGPIPE, SIG_IGN)

let pid = ProcessInfo.processInfo.processIdentifier
let bridgeStartedAt = Date()
logBridge("桥接进程启动 pid=\(pid)")

// 统计本进程转发的请求数，退出日志里用于判断这次连接是否真的用过
private let requestCountLock = NSLock()
nonisolated(unsafe) private var forwardedRequestCount = 0

private func noteForwardedRequest() {
    requestCountLock.lock()
    forwardedRequestCount += 1
    requestCountLock.unlock()
}

private func bridgeLifetimeSummary() -> String {
    requestCountLock.lock()
    let count = forwardedRequestCount
    requestCountLock.unlock()
    let seconds = Int(Date().timeIntervalSince(bridgeStartedAt).rounded())
    return "运行 \(seconds) 秒，转发 \(count) 个请求"
}

// Gemini 在每轮对话结束后会用信号终止 Bridge，这条路径不会走到 stdin 关闭的日志，单独记录。
// SIGKILL 无法捕获，被它杀掉时日志里只会有启动、没有退出。
private let signalNames: [Int32: String] = [SIGTERM: "SIGTERM", SIGINT: "SIGINT", SIGHUP: "SIGHUP"]
nonisolated(unsafe) private var signalSources: [DispatchSourceSignal] = []
for (signum, signame) in signalNames {
    signal(signum, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signum, queue: .global(qos: .utility))
    source.setEventHandler {
        logBridge("桥接被终止 pid=\(pid) signal=\(signame)，\(bridgeLifetimeSummary())（Gemini 主动结束本轮的 MCP 客户端，属正常行为）")
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }

    guard let rawData = trimmed.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
        logBridge("ERROR 请求 JSON 解析失败")
        if !writeJSONLine([
            "jsonrpc": "2.0",
            "id": NSNull(),
            "error": ["code": -32700, "message": "请求 JSON 解析失败"],
        ]) {
            break
        }
        continue
    }

    let method = parsed["method"] as? String ?? "nil"
    let reqID = parsed["id"]
    let hasID = reqID != nil && !(reqID is NSNull)
    noteForwardedRequest()

    do {
        let deadline = Date().addingTimeInterval(hasID ? startupRetrySeconds : 0)
        let config = try loadConfigReady(deadline: deadline)
        let body: String
        do {
            body = try postRequestReady(config: config, bodyData: rawData, deadline: deadline)
        } catch BridgeError.httpStatus(403, _) {
            logBridge("WARN 收到 403，重读 server.json 后自动重试")
            let refreshed = try loadConfig()
            if refreshed.token == config.token && refreshed.url == config.url {
                throw BridgeError.httpStatus(403, "Forbidden")
            }
            body = try postRequest(config: refreshed, bodyData: rawData)
        }
        if !body.isEmpty {
            if !writeLine(body) {
                logBridge("WARN stdout 管道已关闭 pid=\(pid)")
                break
            }
        }
    } catch {
        logBridge("ERROR 转发失败 method=\(method) id=\(reqID ?? "nil"): \(error.localizedDescription)")
        if !hasID { continue }
        if !writeJSONLine([
            "jsonrpc": "2.0",
            "id": reqID ?? NSNull(),
            "error": ["code": -32603, "message": "本地协助服务不可用: \(error.localizedDescription)"],
        ]) {
            break
        }
    }
}

logBridge("桥接已断开 pid=\(pid)，\(bridgeLifetimeSummary())（Gemini 关闭了 stdin，属正常行为）")
