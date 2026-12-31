import Darwin
import Foundation

struct LocalHTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

struct LocalHTTPResponse {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    static func json(_ object: Any, statusCode: Int = 200) -> LocalHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        var payload = data
        payload.append(0x0A)
        return LocalHTTPResponse(
            statusCode: statusCode,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: payload
        )
    }

    static func empty(statusCode: Int) -> LocalHTTPResponse {
        LocalHTTPResponse(statusCode: statusCode, headers: [:], body: Data())
    }

    static func text(_ text: String, statusCode: Int = 200) -> LocalHTTPResponse {
        LocalHTTPResponse(
            statusCode: statusCode,
            headers: ["Content-Type": "text/plain; charset=utf-8"],
            body: Data(text.utf8)
        )
    }

    var reasonPhrase: String {
        switch statusCode {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}

/// Pure Swift loopback-only (127.0.0.1) HTTP/1.1 server using POSIX sockets.
final class LocalHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (LocalHTTPRequest) -> LocalHTTPResponse

    let requestedPort: UInt16
    private(set) var boundPort: UInt16 = 0
    private let handler: Handler
    private let maxBodyBytes: Int
    private var listenFD: Int32 = -1
    private let stateLock = NSLock()
    private var running = false
    private let acceptQueue: DispatchQueue
    private let workerQueue: DispatchQueue

    init(
        port: UInt16,
        label: String = "com.geminihelper.http",
        maxBodyBytes: Int = 4 * 1024 * 1024,
        handler: @escaping Handler
    ) {
        self.requestedPort = port
        self.maxBodyBytes = maxBodyBytes
        self.handler = handler
        self.acceptQueue = DispatchQueue(label: "\(label).accept", qos: .userInitiated)
        self.workerQueue = DispatchQueue(label: "\(label).worker", qos: .userInitiated, attributes: .concurrent)
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            stateLock.unlock()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "创建 socket 失败 (errno=\(err))"])
        }

        // 监听 socket 不能被 Helper 拉起的子进程继承，否则 Helper 退出后端口仍被占用
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "绑定 127.0.0.1:\(requestedPort) 失败 (errno=\(err))"])
        }

        guard Darwin.listen(fd, 128) == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "监听端口失败 (errno=\(err))"])
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &actualLen)
            }
        }
        boundPort = UInt16(bigEndian: actualAddr.sin_port)
        listenFD = fd
        running = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        stateLock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !isRunning { break }
                continue
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var yes: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var rcvTimeout = timeval(tv_sec: 15, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
            var sndTimeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
            workerQueue.async { [weak self] in
                self?.handleConnection(clientFD: clientFD)
            }
        }
    }

    static func isAllowedLoopbackHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return true }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return false }
        if host.hasPrefix("[::1]") {
            let rest = host.dropFirst(5)
            return rest.isEmpty || (rest.hasPrefix(":") && UInt16(rest.dropFirst()) != nil)
        }
        let parts = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let hostname = String(parts[0])
        guard hostname == "127.0.0.1" || hostname == "localhost" else { return false }
        if parts.count == 2 {
            return UInt16(parts[1]) != nil
        }
        return true
    }

    private func handleConnection(clientFD: Int32) {
        defer { close(clientFD) }
        guard let request = readRequest(clientFD: clientFD) else {
            return
        }
        if !Self.isAllowedLoopbackHost(request.header("host")) {
            writeResponse(.empty(statusCode: 403), to: clientFD)
            return
        }
        if let origin = request.header("origin"), !origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            writeResponse(.empty(statusCode: 403), to: clientFD)
            return
        }
        let response = handler(request)
        writeResponse(response, to: clientFD)
    }

    private func readRequest(clientFD: Int32) -> LocalHTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let headerDelimiter = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = recv(clientFD, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                return nil
            }
            buffer.append(contentsOf: chunk[0..<n])
            headerEndRange = buffer.range(of: headerDelimiter)
            if buffer.count > 65_536 && headerEndRange == nil {
                writeResponse(.empty(statusCode: 400), to: clientFD)
                return nil
            }
        }

        guard let delimiterRange = headerEndRange else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<delimiterRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let initialBody = buffer.subdata(in: delimiterRange.upperBound..<buffer.endIndex)
        let transferEncoding = headers["transfer-encoding"]?.lowercased() ?? ""
        if transferEncoding.contains("chunked") {
            guard let decoded = readChunkedBody(clientFD: clientFD, initial: initialBody) else {
                return nil
            }
            return LocalHTTPRequest(method: method, path: path, headers: headers, body: decoded)
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength < 0 || contentLength > maxBodyBytes {
            writeResponse(.empty(statusCode: 413), to: clientFD)
            return nil
        }

        var body = initialBody
        while body.count < contentLength {
            let needed = min(chunk.count, contentLength - body.count)
            let n = recv(clientFD, &chunk, needed, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        if body.count > contentLength {
            body = body.subdata(in: 0..<contentLength)
        }
        return LocalHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func readChunkedBody(clientFD: Int32, initial: Data) -> Data? {
        var raw = initial
        var pos = raw.startIndex
        var decoded = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let crlf = Data("\r\n".utf8)

        func readMore() -> Bool {
            while true {
                let n = recv(clientFD, &buf, buf.count, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                raw.append(contentsOf: buf[0..<n])
                return true
            }
        }

        while true {
            while raw.range(of: crlf, options: [], in: pos..<raw.endIndex) == nil {
                if raw.endIndex - pos > 16_384 { writeResponse(.empty(statusCode: 400), to: clientFD); return nil }
                if !readMore() { return nil }
            }
            guard let lineRange = raw.range(of: crlf, options: [], in: pos..<raw.endIndex) else { return nil }
            let sizeLineData = raw.subdata(in: pos..<lineRange.lowerBound)
            pos = lineRange.upperBound
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else {
                writeResponse(.empty(statusCode: 400), to: clientFD)
                return nil
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                writeResponse(.empty(statusCode: 400), to: clientFD)
                return nil
            }
            if chunkSize == 0 { return decoded }
            if decoded.count + chunkSize > maxBodyBytes {
                writeResponse(.empty(statusCode: 413), to: clientFD)
                return nil
            }
            while raw.endIndex - pos < chunkSize + 2 {
                if !readMore() { return nil }
            }
            decoded.append(raw.subdata(in: pos..<(pos + chunkSize)))
            pos += chunkSize + 2
            if pos > 65_536 {
                raw = Data(raw.dropFirst(pos))
                pos = raw.startIndex
            }
        }
    }

    private func writeResponse(_ response: LocalHTTPResponse, to clientFD: Int32) {
        var headerStr = "HTTP/1.1 \(response.statusCode) \(response.reasonPhrase)\r\n"
        var mergedHeaders = response.headers
        mergedHeaders["Content-Length"] = "\(response.body.count)"
        mergedHeaders["Connection"] = "close"
        for (k, v) in mergedHeaders {
            headerStr += "\(k): \(v)\r\n"
        }
        headerStr += "\r\n"
        var out = Data(headerStr.utf8)
        out.append(response.body)
        out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let sent = send(clientFD, base.advanced(by: offset), remaining, 0)
                if sent < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if sent == 0 { break }
                remaining -= sent
                offset += sent
            }
        }
    }
}
