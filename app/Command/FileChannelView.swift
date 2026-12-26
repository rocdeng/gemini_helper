import AppKit
import SwiftUI

/// 发给 Gemini 一次即可写入全局记忆，手动开的会话据此使用 host 脚本。
private let geminiMemoryInstruction = """
请写入全局记忆，以本条为准，覆盖之前关于联网、git 和 gemini-helper 的规则：
需要本机凭据或联网时（如 git push/pull/fetch、gh、下载），先看项目目录里有没有 .gemini-task/host。有的话，用自带的 run_command 执行 `bash <项目目录>/.gemini-task/host <命令> <参数>`，不要申请联网权限，也不用 MCP；管道和重定向写在这条命令外面。没有这个脚本时才使用 gemini_helper 连接器。
"""

@MainActor
final class FileChannelViewModel: ObservableObject {
    @Published var snapshot = FileChannelManager.shared.snapshot()
    @Published var message = ""
    @Published var messageIsWarning = false
    @Published var copied = false

    private let manager = FileChannelManager.shared

    func startObserving() {
        manager.onChange = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        reload()
    }

    func stopObserving() {
        manager.onChange = nil
    }

    func reload() {
        snapshot = manager.snapshot()
    }

    func clearMessage() {
        message = ""
        messageIsWarning = false
    }

    func addByPanel(startingAt root: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = Self.panelStart(root)
        panel.prompt = "加入白名单"
        guard panel.runModal() == .OK else { return }
        add(panel.urls.map(\.path), source: .manual)
    }

    func chooseRoot(for controller: DockController) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = Self.panelStart(controller.authorizedRoot)
        panel.prompt = "设为根目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setRoot(url.path, for: controller)
    }

    func setRoot(_ path: String, for controller: DockController) {
        do {
            try controller.setAuthorizedRoot(path)
            message = "授权根目录已设为 \(abbreviate(controller.authorizedRoot))"
            messageIsWarning = false
        } catch {
            message = "无法设置根目录：\(error.localizedDescription)"
            messageIsWarning = true
        }
        reload()
    }

    private static func panelStart(_ path: String) -> URL {
        path.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: path, isDirectory: true)
    }

    func importConnectedFolders() {
        let folders = GeminiAXDriver.readAuthorizedConnectedFolders()
        guard !folders.isEmpty else {
            message = "没有读到 Gemini 的关联文件夹"
            messageIsWarning = true
            return
        }
        add(folders, source: .imported)
    }

    private func add(_ paths: [String], source: FileChannelEntry.Source) {
        var added = 0
        var skipped: [String] = []
        for path in paths {
            do {
                if try manager.add(path, source: source) { added += 1 }
            } catch {
                skipped.append("\(abbreviate(path))：\(error.localizedDescription)")
            }
        }
        message = "新增 \(added) 个" + (skipped.isEmpty ? "" : "，跳过 \(skipped.count) 个\n" + skipped.joined(separator: "\n"))
        messageIsWarning = !skipped.isEmpty
        reload()
    }

    func remove(_ path: String) {
        manager.remove(path)
        clearMessage()
        reload()
    }

    func setAutoAdd(_ enabled: Bool) {
        manager.setAutoAddOnDispatch(enabled)
        reload()
    }

    func copyMemoryInstruction() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(geminiMemoryInstruction, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copied = false
        }
    }

    func abbreviate(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    func folderName(_ path: String) -> String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

private struct WhitelistEntryRow: View {
    let entry: FileChannelEntry
    let folderName: String
    let displayPath: String
    let serviceRunning: Bool
    let isActive: Bool
    let isHovered: Bool
    let onRemove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var iconTint: Color {
        if !serviceRunning { return .secondary }
        return isActive ? .green : .orange
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let trashTint: Color = isHovered ? .red : .secondary
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconTint.opacity(colorScheme == .dark ? 0.18 : 0.12))
                    .frame(width: 28, height: 28)
                Image(systemName: "folder.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(folderName)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(displayPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(entry.path)

            Spacer(minLength: 8)

            if serviceRunning && !isActive {
                Text("未生效")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }

            Text(entry.source.label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.primary.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))

            Button(action: onRemove) {
                Image(systemName: "trash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(trashTint)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(isHovered ? Color.red.opacity(0.12) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("移出白名单并删除该项目里的脚本")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            shape.fill(isHovered ? Color.primary.opacity(0.055) : Color.primary.opacity(0.025))
        )
        .overlay(
            shape.strokeBorder(
                Color.white.opacity(isHovered ? 0.24 : 0.12),
                lineWidth: 0.65
            )
        )
        .contentShape(shape)
    }
}

struct FileChannelSheet: View {
    @ObservedObject var controller: DockController
    @StateObject private var model = FileChannelViewModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredPath: String?

    var body: some View {
        ZStack {
            LiquidGlassBackdropLayer()

            VStack(alignment: .leading, spacing: 12) {
                headerPanel
                authorizedRootPanel
                whitelistPanel
                if !model.message.isEmpty {
                    messageBanner
                }
                memoryPanel
                footerBar
            }
            .padding(18)
        }
        .frame(width: 610, height: 620)
        .onAppear { model.startObserving() }
        .onDisappear { model.stopObserving() }
    }

    private var headerPanel: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color(white: 0.34), Color(white: 0.20)]
                                : [Color(white: 0.26), Color(white: 0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 38, height: 38)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                    )
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("文件通道白名单")
                        .font(.title3.weight(.semibold))
                    StatusPill(
                        text: model.snapshot.serviceRunning ? "通道已就绪" : "本机服务未启动",
                        tint: model.snapshot.serviceRunning ? .green : .orange,
                        coloredText: !model.snapshot.serviceRunning
                    )
                }
                Text("名单内项目可通过 .gemini-task/host 在沙箱外执行命令（删除类仍需审批）；请勿加入来源不明的仓库。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .liquidGlassPanel(cornerRadius: 18)
    }

    private var authorizedRootPanel: some View {
        let configured = controller.rootConfigured
        let iconColor: Color = configured ? .secondary : .orange
        let textColor: Color = configured ? .primary : .orange
        let fillColor: Color = configured ? Color.primary.opacity(0.05) : Color.orange.opacity(0.10)
        let strokeColor: Color = configured ? Color.white.opacity(0.16) : Color.orange.opacity(0.28)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("授权根目录", systemImage: "lock.shield")
                    .font(.callout.weight(.semibold))
                Text("MCP 命令与派活自动加入范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(configured ? "更改…" : "选择目录…") {
                    model.chooseRoot(for: controller)
                }
                .liquidGlassButton(prominent: !configured)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Image(systemName: configured ? "folder.fill" : "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(iconColor)
                Text(configured ? model.abbreviate(controller.authorizedRoot) : "尚未指定授权根目录，指定前 MCP 命令与派活自动加入不可用")
                    .font(configured ? .caption.monospaced() : .caption)
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(controller.authorizedRoot)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fillColor))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: 0.65)
            )
        }
        .padding(14)
        .liquidGlassPanel(cornerRadius: 16)
    }

    private var whitelistPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("白名单目录 (\(model.snapshot.entries.count))", systemImage: "checklist")
                    .font(.callout.weight(.semibold).monospacedDigit())
                Spacer()
                Toggle("派活自动加入", isOn: Binding(
                    get: { model.snapshot.autoAddOnDispatch },
                    set: { model.setAutoAdd($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .help("派活时自动把授权根目录内的目标项目加入白名单")
            }

            if model.snapshot.entries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary.opacity(0.7))
                    Text("白名单为空")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("手动添加或导入的目录不限于授权根目录")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.snapshot.entries) { entry in
                            WhitelistEntryRow(
                                entry: entry,
                                folderName: model.folderName(entry.path),
                                displayPath: model.abbreviate(entry.path),
                                serviceRunning: model.snapshot.serviceRunning,
                                isActive: model.snapshot.activePaths.contains(entry.path),
                                isHovered: hoveredPath == entry.path,
                                onRemove: { model.remove(entry.path) }
                            )
                            .onHover { hovering in
                                withAnimation(.easeOut(duration: 0.14)) {
                                    hoveredPath = hovering ? entry.path : (hoveredPath == entry.path ? nil : hoveredPath)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 120)
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .liquidGlassPanel(cornerRadius: 16)
    }

    private var messageBanner: some View {
        let tintColor: Color = model.messageIsWarning ? .orange : .blue
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: model.messageIsWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(tintColor)
                .padding(.top, 1)
            ScrollView {
                Text(model.message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 46)
            Button {
                model.clearMessage()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassPanel(cornerRadius: 12, tint: tintColor.opacity(0.16))
    }

    private var memoryPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Label("Gemini 全局记忆指令", systemImage: "sparkles")
                        .font(.callout.weight(.semibold))
                    Text("在任意会话里发送一次，手动开的会话才会优先使用 host 脚本")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.copyMemoryInstruction()
                } label: {
                    Label(model.copied ? "已复制" : "复制指令", systemImage: model.copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                }
                .liquidGlassButton()
                .controlSize(.small)
            }

            Text(geminiMemoryInstruction)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.84))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.45))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(.white.opacity(colorScheme == .dark ? 0.14 : 0.45), lineWidth: 0.75)
                )
        }
        .padding(14)
        .liquidGlassPanel(cornerRadius: 16)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            GlassActionGroup(spacing: 8) {
                Button {
                    model.addByPanel(startingAt: controller.authorizedRoot)
                } label: {
                    Label("添加目录…", systemImage: "folder.badge.plus")
                        .font(.callout.weight(.medium))
                }
                .liquidGlassButton()
                .disabled(!model.snapshot.serviceRunning)

                Button {
                    model.importConnectedFolders()
                } label: {
                    Label("导入 Gemini 关联文件夹", systemImage: "square.and.arrow.down")
                        .font(.callout.weight(.medium))
                }
                .liquidGlassButton()
                .disabled(!model.snapshot.serviceRunning)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("完成")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 6)
            }
            .liquidGlassButton(prominent: true)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 2)
    }
}
