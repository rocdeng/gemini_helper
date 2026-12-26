import Darwin
import Foundation

/// 文件通道：Gemini 自带的 run_command 执行项目里的 `.gemini-task/host` 脚本，脚本把请求写成文件，
/// Helper 在沙箱外执行后写回结果。不经过 MCP，因此不需要 @ 连接器。
///
/// 安全边界：任何能写该项目目录的进程都能提交命令。所以只对白名单里的项目开启
/// （见 `FileChannelManager`，配置放在 Helper 私有状态目录，项目内的进程改不了），删除类命令仍需人工审批。
final class FileCommandChannel: @unchecked Sendable {
    static let scriptName = "host"
    static let maxRequestBytes = 64 * 1024
    static let staleRequestSec: TimeInterval = 60
    static let responseRetentionSec: TimeInterval = 600
    static let maxInFlight = 4

    let project: URL
    private let taskDir: URL
    private let queueDir: URL
    private let runner: CommandRunner
    private let stateDir: URL
    private let serial = DispatchQueue(label: "com.geminihelper.filechannel")
    // 以下状态只在 serial 队列上访问
    private var source: DispatchSourceFileSystemObject?
    private var queueFD: Int32 = -1
    private var inFlight = 0
    private var stopped = false

    init(project: URL, runner: CommandRunner, stateDir: URL) {
        self.project = project
        self.taskDir = project.appendingPathComponent(".gemini-task", isDirectory: true)
        self.queueDir = taskDir.appendingPathComponent("host-queue", isDirectory: true)
        self.runner = runner
        self.stateDir = stateDir
    }

    func start() throws {
        try serial.sync {
            stopped = false
            try setUp()
        }
        serial.async { self.scan() }
        PrivateStorage.logMCP(component: "file", message: "文件通道已开启 project=\(project.path)", stateDir: stateDir)
    }

    func stop() {
        serial.sync {
            stopped = true
            tearDown()
        }
    }

    private func setUp() throws {
        tearDown()
        try Self.ensureRealDirectory(taskDir)
        try Self.ensureRealDirectory(queueDir)

        let taskFD = open(taskDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard taskFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(taskFD) }
        let ignorePath = taskDir.appendingPathComponent(".gitignore").path
        if !FileManager.default.fileExists(atPath: ignorePath) {
            Self.atomicWrite(Data("*\n".utf8), name: ".gitignore", dirFD: taskFD, mode: 0o600)
        }
        guard Self.atomicWrite(Data(Self.script(project: project.path).utf8), name: Self.scriptName, dirFD: taskFD, mode: 0o700) else {
            throw CommandToolError.invalid("写入 host 脚本失败")
        }

        let fd = open(queueDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        queueFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: serial)
        src.setEventHandler { [weak self] in
            guard let self, !self.stopped, let current = self.source else { return }
            if current.data.contains(.delete) || current.data.contains(.rename) {
                self.rebuildLater()
            } else {
                self.scan()
            }
        }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    private func tearDown() {
        source?.cancel()
        source = nil
        queueFD = -1
    }

    /// 队列目录被删除或改名（如 git clean）后重建。
    private func rebuildLater() {
        tearDown()
        serial.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.stopped, self.source == nil else { return }
            do {
                try self.setUp()
                self.scan()
            } catch {
                PrivateStorage.logMCP(component: "file", message: "ERROR 重建文件通道失败: \(error.localizedDescription)", stateDir: self.stateDir)
            }
        }
    }

    private func scan() {
        guard !stopped, queueFD >= 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: queueDir.path) else { return }
        let now = Date().timeIntervalSince1970
        for name in names.sorted() {
            var info = stat()
            guard fstatat(queueFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let age = now - TimeInterval(info.st_mtimespec.tv_sec)
            guard name.hasSuffix(".req") else {
                if age > Self.responseRetentionSec { unlinkat(queueFD, name, 0) }
                continue
            }
            let id = String(name.dropLast(4))
            guard Self.isValidID(id) else { continue }
            // 超过并发上限时先留在目录里，任务结束后会再次扫描
            guard inFlight < Self.maxInFlight else { break }
            claim(name: name, id: id, age: age)
        }
    }

    private func claim(name: String, id: String, age: TimeInterval) {
        let fd = openat(queueFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= off_t(Self.maxRequestBytes) else {
            unlinkat(queueFD, name, 0)
            respond(id: id, stdout: "", stderr: "请求无效或超过 64 KB\n", exitCode: 125)
            return
        }
        let data = (try? handle.read(upToCount: Self.maxRequestBytes)) ?? Data()
        // 删除成功才算认领；脚本放弃等待时会把文件改名，这里就不再执行
        guard unlinkat(queueFD, name, 0) == 0 else { return }
        guard age <= Self.staleRequestSec else {
            respond(id: id, stdout: "", stderr: "请求已过期，未执行\n", exitCode: 125)
            return
        }
        guard let request = Self.parseRequest(data) else {
            respond(id: id, stdout: "", stderr: "请求格式错误\n", exitCode: 125)
            return
        }
        guard let cwd = try? runner.resolveCwd(request.cwd, extraRoots: [project]), Self.isInside(cwd.path, project.path) else {
            respond(id: id, stdout: "", stderr: "工作目录必须在 \(project.path) 内\n", exitCode: 125)
            return
        }
        inFlight += 1
        PrivateStorage.logMCP(component: "file", message: "收到请求 id=\(id) cmd=\(request.command) cwd=\(cwd.path)", stateDir: stateDir)
        let arguments: [String: Any] = ["command": request.command, "args": request.args, "cwd": cwd.path]
        nonisolated(unsafe) let unsafeArguments = arguments
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.runner.runFromFileChannel(arguments: unsafeArguments, project: self.project)
            let payload = outcome.payload
            var stdout = payload["stdout"] as? String ?? ""
            var stderr = payload["stderr"] as? String ?? ""
            var exitCode = (payload["exit_code"] as? Int32).map(Int.init) ?? 126
            if let error = payload["error"] as? String {
                stderr += error + "\n"
                exitCode = 126
            }
            if (payload["timed_out"] as? Bool) == true {
                stderr += "命令超时\n"
                exitCode = 124
            }
            if (payload["stdout_truncated"] as? Bool) == true { stdout = "[输出过长，仅保留结尾]\n" + stdout }
            if exitCode < 0 || exitCode > 255 { exitCode = 1 }
            let result = (stdout, stderr, exitCode)
            self.serial.async {
                self.inFlight -= 1
                self.respond(id: id, stdout: result.0, stderr: result.1, exitCode: result.2)
                self.scan()
            }
        }
    }

    /// `.exit` 最后写入，脚本以它出现作为完成标志。
    private func respond(id: String, stdout: String, stderr: String, exitCode: Int) {
        guard queueFD >= 0 else { return }
        Self.atomicWrite(Data(stdout.utf8), name: "\(id).out", dirFD: queueFD, mode: 0o600)
        Self.atomicWrite(Data(stderr.utf8), name: "\(id).err", dirFD: queueFD, mode: 0o600)
        Self.atomicWrite(Data("\(exitCode)\n".utf8), name: "\(id).exit", dirFD: queueFD, mode: 0o600)
    }

    /// 删除 Helper 在项目里生成的脚本和请求目录。`.gemini-task` 下的派活记录保留。
    static func removeGeneratedFiles(project: URL) {
        let taskDir = project.appendingPathComponent(".gemini-task", isDirectory: true)
        var info = stat()
        guard lstat(taskDir.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return }
        try? FileManager.default.removeItem(at: taskDir.appendingPathComponent(scriptName))
        try? FileManager.default.removeItem(at: taskDir.appendingPathComponent("host-queue", isDirectory: true))
    }

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// 请求格式：NUL 分隔的 cwd、命令、参数，每项以 NUL 结尾。
    static func parseRequest(_ data: Data) -> (cwd: String, command: String, args: [String])? {
        guard data.last == 0 else { return nil }
        var fields: [String] = []
        for chunk in data.dropLast().split(separator: 0, omittingEmptySubsequences: false) {
            guard let text = String(data: Data(chunk), encoding: .utf8) else { return nil }
            fields.append(text)
        }
        guard fields.count >= 2, !fields[1].isEmpty else { return nil }
        return (fields[0], fields[1], Array(fields.dropFirst(2)))
    }

    private static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func ensureRealDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw CommandToolError.invalid("\(url.path) 不是普通目录")
        }
    }

    /// 相对目录 fd 写临时文件再改名：即使目标名被换成符号链接，也只会替换链接本身。
    @discardableResult
    private static func atomicWrite(_ data: Data, name: String, dirFD: Int32, mode: mode_t) -> Bool {
        let temp = ".\(name).\(UUID().uuidString).tmp"
        let fd = openat(dirFD, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
        } catch {
            unlinkat(dirFD, temp, 0)
            return false
        }
        guard renameat(dirFD, temp, dirFD, name) == 0 else {
            unlinkat(dirFD, temp, 0)
            return false
        }
        return true
    }

    static func script(project: String) -> String {
        let quoted = "'" + project.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        #!/bin/bash
        # 由 Gemini Helper 生成，请勿修改。在沙箱外执行命令：bash .gemini-task/host <命令> [参数...]
        project=\(quoted)
        queue="$project/.gemini-task/host-queue"
        if [ $# -eq 0 ]; then echo "用法: bash $0 <命令> [参数...]" >&2; exit 2; fi
        case "$PWD" in
          "$project"|"$project"/*) cwd="$PWD" ;;
          *) cwd="$project" ;;
        esac
        id="$(date +%s)-$$-$RANDOM$RANDOM"
        printf '%s\\0' "$cwd" "$@" > "$queue/$id.tmp" && mv "$queue/$id.tmp" "$queue/$id.req" || { echo "无法写入请求" >&2; exit 125; }
        ticks=0
        while [ ! -f "$queue/$id.exit" ]; do
          sleep 0.2
          ticks=$((ticks+1))
          if [ "$ticks" -eq 50 ] && [ -f "$queue/$id.req" ] && mv "$queue/$id.req" "$queue/$id.abandoned" 2>/dev/null; then
            echo "Gemini Helper 未响应，命令未执行。请确认 Helper 服务已启动。" >&2
            exit 125
          fi
          if [ "$ticks" -ge 2250 ]; then echo "等待结果超时（450 秒）" >&2; exit 124; fi
        done
        cat "$queue/$id.out"
        cat "$queue/$id.err" >&2
        exit "$(cat "$queue/$id.exit")"

        """
    }
}

/// 白名单里的一个项目目录。
struct FileChannelEntry: Identifiable, Equatable, Sendable {
    enum Source: String, Sendable {
        case manual, imported = "import", dispatch

        var label: String {
            switch self {
            case .manual: return "手动"
            case .imported: return "导入"
            case .dispatch: return "派活自动加入"
            }
        }
    }

    let path: String
    let source: Source
    var id: String { path }
}

/// 管理文件通道白名单：持久化到 `file-channel.json`，并随本机命令服务启停各项目的监听。
final class FileChannelManager: @unchecked Sendable {
    static let shared = FileChannelManager()
    static let configName = "file-channel.json"

    struct Snapshot: Sendable {
        let entries: [FileChannelEntry]
        let activePaths: Set<String>
        let autoAddOnDispatch: Bool
        let serviceRunning: Bool
    }

    private let stateDir: URL
    private let lock = NSLock()
    private var runner: CommandRunner?
    private var channels: [String: FileCommandChannel] = [:]
    private var entries: [FileChannelEntry] = []
    private var autoAddOnDispatch = true
    private var changeHandler: (@Sendable () -> Void)?

    init(stateDir: URL = PrivateStorage.defaultStateDir) {
        self.stateDir = stateDir
        load()
    }

    var onChange: (@Sendable () -> Void)? {
        get { lock.withLock { changeHandler } }
        set { lock.withLock { changeHandler = newValue } }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(entries: entries, activePaths: Set(channels.keys), autoAddOnDispatch: autoAddOnDispatch, serviceRunning: runner != nil)
        }
    }

    /// 本机命令服务启动后调用。
    func attach(runner: CommandRunner) {
        lock.withLock {
            stopAllLocked()
            self.runner = runner
            for entry in entries { startLocked(entry.path) }
        }
        notify()
    }

    func detach() {
        lock.withLock {
            stopAllLocked()
            runner = nil
        }
        notify()
    }

    func setAutoAddOnDispatch(_ enabled: Bool) {
        lock.withLock {
            autoAddOnDispatch = enabled
            saveLocked()
        }
        notify()
    }

    /// 加入白名单。返回 false 表示已经在名单里。
    @discardableResult
    func add(_ path: String, source: FileChannelEntry.Source) throws -> Bool {
        let added = try lock.withLock { try addLocked(path, source: source) }
        if added { notify() }
        return added
    }

    /// 移出白名单，并删除项目里由 Helper 生成的脚本和请求目录。
    func remove(_ path: String) {
        lock.withLock {
            channels.removeValue(forKey: path)?.stop()
            entries.removeAll { $0.path == path }
            saveLocked()
            FileCommandChannel.removeGeneratedFiles(project: URL(fileURLWithPath: path))
        }
        PrivateStorage.logMCP(component: "file", message: "已移出白名单 project=\(path)", stateDir: stateDir)
        notify()
    }

    /// 派活前调用。返回 true 表示该目录的脚本可用，可以写进任务消息。
    func prepareForDispatch(_ dir: String) -> Bool {
        var changed = false
        let ready: Bool = lock.withLock {
            guard runner != nil, let canonical = try? Self.directoryPath(dir) else { return false }
            if !entries.contains(where: { $0.path == canonical }) {
                guard autoAddOnDispatch, (try? addLocked(canonical, source: .dispatch)) == true else { return false }
                changed = true
            } else if channels[canonical] == nil {
                startLocked(canonical)
                changed = true
            }
            return channels[canonical] != nil
        }
        if changed { notify() }
        return ready
    }

    private func addLocked(_ path: String, source: FileChannelEntry.Source) throws -> Bool {
        guard let runner else { throw CommandToolError.invalid("请先启动本机命令服务") }
        let canonical = try resolveEntry(path, source: source, runner: runner)
        guard !entries.contains(where: { $0.path == canonical }) else { return false }
        let channel = FileCommandChannel(project: URL(fileURLWithPath: canonical), runner: runner, stateDir: stateDir)
        try channel.start()
        channels[canonical] = channel
        entries.append(FileChannelEntry(path: canonical, source: source))
        entries.sort { $0.path < $1.path }
        saveLocked()
        return true
    }

    /// 手动添加和导入的目录即视为授权；派活自动加入仍限于授权根目录内。
    private func resolveEntry(_ path: String, source: FileChannelEntry.Source, runner: CommandRunner) throws -> String {
        if source == .dispatch {
            return try runner.resolveCwd(path).path
        }
        return try Self.directoryPath(path)
    }

    /// 规范化并校验白名单目录。家目录及其上级范围过大，一律拒绝。
    static func directoryPath(_ raw: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> String {
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CommandToolError.invalid("不是已存在的目录")
        }
        let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = url.path.hasSuffix("/") ? url.path : url.path + "/"
        guard url.path != homePath, !homePath.hasPrefix(prefix) else {
            throw CommandToolError.invalid("范围过大，不能加入家目录或它的上级目录")
        }
        return url.path
    }

    private func startLocked(_ path: String) {
        guard let runner, channels[path] == nil, let entry = entries.first(where: { $0.path == path }) else { return }
        do {
            let canonical = try resolveEntry(path, source: entry.source, runner: runner)
            // 授权针对目录本身：之后被换成指向别处的符号链接时不再生效
            guard canonical == path else { throw CommandToolError.invalid("目录已指向其他位置：\(canonical)") }
            let channel = FileCommandChannel(project: URL(fileURLWithPath: canonical), runner: runner, stateDir: stateDir)
            try channel.start()
            channels[path] = channel
        } catch {
            PrivateStorage.logMCP(component: "file", message: "ERROR 无法开启文件通道 \(path): \(error.localizedDescription)", stateDir: stateDir)
        }
    }

    private func stopAllLocked() {
        channels.values.forEach { $0.stop() }
        channels = [:]
    }

    private func notify() {
        onChange?()
    }

    private func load() {
        let url = stateDir.appendingPathComponent(Self.configName)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        autoAddOnDispatch = object["autoAddOnDispatch"] as? Bool ?? true
        entries = (object["projects"] as? [Any] ?? []).compactMap { item in
            // 兼容早期的纯字符串格式
            if let path = item as? String { return FileChannelEntry(path: path, source: .manual) }
            guard let dict = item as? [String: Any], let path = dict["path"] as? String else { return nil }
            let source = (dict["source"] as? String).flatMap(FileChannelEntry.Source.init(rawValue:)) ?? .manual
            return FileChannelEntry(path: path, source: source)
        }
    }

    private func saveLocked() {
        let object: [String: Any] = [
            "autoAddOnDispatch": autoAddOnDispatch,
            "projects": entries.map { ["path": $0.path, "source": $0.source.rawValue] },
        ]
        do {
            try PrivateStorage.ensurePrivateDir(stateDir)
            try PrivateStorage.writePrivateData(
                JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                to: stateDir.appendingPathComponent(Self.configName)
            )
        } catch {
            PrivateStorage.logMCP(component: "file", message: "ERROR 保存白名单失败: \(error.localizedDescription)", stateDir: stateDir)
        }
    }
}
