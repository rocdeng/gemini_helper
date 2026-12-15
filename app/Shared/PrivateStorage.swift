import Foundation
import Security

enum PrivateStorage {
    static let logMaxBytes: Int64 = 5_000_000

    static var defaultStateDir: URL {
        if let custom = ProcessInfo.processInfo.environment["GEMINI_HELPER_STATE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/gemini-helper", isDirectory: true)
    }

    static var defaultDockStateDir: URL {
        if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_STATE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultStateDir.appendingPathComponent("dock", isDirectory: true)
    }

    @discardableResult
    static func ensurePrivateDir(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    static func writePrivateData(_ data: Data, to url: URL) throws {
        try ensurePrivateDir(url.deletingLastPathComponent())
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer {
            if FileManager.default.fileExists(atPath: temp.path) {
                try? FileManager.default.removeItem(at: temp)
            }
        }
        do {
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var remaining = rawBuf.count
                var offset = 0
                while remaining > 0 {
                    let written = write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    remaining -= written
                    offset += written
                }
            }
            _ = fsync(fd)
            _ = fchmod(fd, 0o600)
            close(fd)
        } catch {
            close(fd)
            throw error
        }
        if rename(temp.path, url.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func writePrivateText(_ text: String, to url: URL) throws {
        try writePrivateData(Data(text.utf8), to: url)
    }

    static func rotateIfLarge(_ url: URL, maxBytes: Int64 = logMaxBytes) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > maxBytes else { return }
        let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".1")
        _ = rename(url.path, backup.path)
    }

    static func appendPrivateLine(_ line: String, to url: URL, rotate: Bool = false) {
        let writeBody = {
            if rotate {
                rotateIfLarge(url)
            }
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            _ = fchmod(fd, 0o600)
            let data = Data(line.utf8)
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var remaining = rawBuf.count
                var offset = 0
                while remaining > 0 {
                    let written = write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    remaining -= written
                    offset += written
                }
            }
        }
        do {
            try ensurePrivateDir(url.deletingLastPathComponent())
            if rotate {
                let lockURL = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".lock")
                try withFileLock(lockURL, shared: false) {
                    writeBody()
                }
            } else {
                writeBody()
            }
        } catch {
            return
        }
    }

    static func loadOrCreateToken(in stateDir: URL = defaultStateDir) -> String {
        let tokenURL = stateDir.appendingPathComponent("token")
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32,
           existing.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token: String
        if status == errSecSuccess {
            token = Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        } else {
            token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        }
        _ = try? ensurePrivateDir(stateDir)
        _ = try? writePrivateText(token, to: tokenURL)
        return token
    }

    private static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let logQueue = DispatchQueue(label: "com.geminihelper.storage.log")

    static func logMCP(component: String, message: String, stateDir: URL = defaultStateDir) {
        logQueue.sync {
            let ts = logDateFormatter.string(from: Date())
            let logURL = stateDir.appendingPathComponent("mcp.log")
            appendPrivateLine("[\(ts)] [\(component)] \(message)\n", to: logURL, rotate: true)
        }
    }

    static func logRequest(request: [String: Any], result: [String: Any], durationMS: Int, stateDir: URL = defaultStateDir) {
        logQueue.sync {
            let entry: [String: Any] = [
                "ts": Date().timeIntervalSince1970,
                "duration_ms": durationMS,
                "request": request,
                "result": result,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: entry, options: []),
                  let text = String(data: data, encoding: .utf8) else { return }
            let logURL = stateDir.appendingPathComponent("request-log.jsonl")
            appendPrivateLine(text + "\n", to: logURL, rotate: true)
        }
    }

    static func jsonString(from object: Any, pretty: Bool = false) -> String {
        let options: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys] : []
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options),
              let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }

    static func withFileLock<T>(_ lockURL: URL, shared: Bool = false, body: () throws -> T) throws -> T {
        try ensurePrivateDir(lockURL.deletingLastPathComponent())
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        let op = shared ? LOCK_SH : LOCK_EX
        while flock(fd, op) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}
