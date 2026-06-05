import SwiftUI
import Foundation

let rootPath = URL(fileURLWithPath: Bundle.main.bundlePath)
    .deletingLastPathComponent()
    .path
let userConfigDir = resolveUserConfigDir()
let envPath = "\(userConfigDir)/.env"
let bundledEnvPath = "\(rootPath)/.env"
let bundledEnvExamplePath = "\(rootPath)/.env.example"
let logPath = "\(userConfigDir)/logs/proxy.log"
let errLogPath = "\(userConfigDir)/logs/proxy.err.log"

func resolveUserConfigDir() -> String {
    let manager = FileManager.default
    let preferred = "\(NSHomeDirectory())/Library/Application Support/AutoVisionProxy"
    let fallback = "\(NSHomeDirectory())/.autovision-proxy"

    if manager.fileExists(atPath: preferred) {
        let env = "\(preferred)/.env"
        if manager.isWritableFile(atPath: preferred) &&
            (!manager.fileExists(atPath: env) || manager.isWritableFile(atPath: env)) {
            return preferred
        }
    } else if (try? manager.createDirectory(atPath: preferred, withIntermediateDirectories: true)) != nil,
              manager.isWritableFile(atPath: preferred) {
        return preferred
    }

    try? manager.createDirectory(atPath: fallback, withIntermediateDirectories: true)
    return fallback
}

@main
struct AutoVisionProxyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 980, minHeight: 680)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AutoVisionLifecycle.cleanupSync()
        return .terminateNow
    }
}

enum AutoVisionLifecycle {
    private static let lock = NSLock()
    private static var cleaned = false

    static func cleanupSync() {
        lock.lock()
        if cleaned {
            lock.unlock()
            return
        }
        cleaned = true
        lock.unlock()

        let script = "\(rootPath)/scripts/restore-and-stop.sh"
        guard FileManager.default.isExecutableFile(atPath: script) else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: script)
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()

        // Wait with timeout: block at most 5 seconds then force terminate
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut {
            if process.isRunning { process.terminate() }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(model: model)
            Divider()
            HSplitView {
                SidebarView(model: model)
                    .frame(minWidth: 280, idealWidth: 310, maxWidth: 340)
                MainPanelView(model: model)
                    .frame(minWidth: 640)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            model.load()
            model.refreshStatus()
            model.loadLogs()
        }
    }
}

struct HeaderView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("AutoVision Proxy")
                    .font(.system(size: 18, weight: .semibold))
                Text("为不支持图片的 Claude Code 模型自动补视觉能力")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StatusBadge(running: model.running)
            Button("刷新") {
                model.refreshAll()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}

struct StatusBadge: View {
    let running: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(running ? Color.green : Color.red)
                .frame(width: 8, height: 8)
            Text(running ? "Running" : "Stopped")
                .font(.system(size: 12, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((running ? Color.green : Color.red).opacity(0.12))
        .clipShape(Capsule())
    }
}

struct SidebarView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("服务控制") {
                VStack(spacing: 12) {
                    ServiceActionButton(
                        title: "启动服务",
                        subtitle: "启动代理并安装独立命令",
                        systemImage: "play.fill",
                        tint: Color(nsColor: .systemGreen),
                        filled: true
                    ) {
                        model.runScript("start-and-enable.sh")
                    }
                    ServiceActionButton(
                        title: "关闭服务",
                        subtitle: "停止代理并移除 claude 命令",
                        systemImage: "power",
                        tint: Color(nsColor: .systemRed),
                        filled: false
                    ) {
                        model.cleanupNow()
                    }
                    if model.running {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("服务运行期间请勿在 cc-switch 切换 Provider，否则代理配置会被覆盖。关闭服务后即可正常切换。")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.orange)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1))
                        .cornerRadius(6)
                    }
                }
                .padding(.top, 4)
            }

            GroupBox("当前链路") {
                VStack(alignment: .leading, spacing: 8) {
                    MetricLine(label: "本地代理", value: "127.0.0.1:8787")
                    MetricLine(label: "当前 Provider", value: model.config["UPSTREAM_PROVIDER_NAME"] ?? "")
                    MetricLine(label: "测试模型", value: model.config["TEST_MODEL"] ?? "")
                    MetricLine(label: "视觉模型", value: model.config["VISION_MODEL"] ?? "")
                    MetricLine(label: "代理模式", value: (model.config["PROXY_MODE", default: "convert"] == "route") ? "路由模式" : "翻译模式")
                }
            }

            GroupBox("测试") {
                VStack(spacing: 10) {
                    Button("测试文本转发") { model.testText() }
                        .frame(maxWidth: .infinity)
                    Button("测试视觉 fallback") { model.testVision() }
                        .frame(maxWidth: .infinity)
                }
            }

            Spacer()
            Text(model.message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(4)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct ServiceActionButton: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let filled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .foregroundStyle(filled ? .white : tint)
                    .background(
                        Circle()
                            .fill(filled ? Color.white.opacity(0.2) : tint.opacity(0.14))
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(filled ? .white : .primary)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(filled ? Color.white.opacity(0.82) : .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(filled ? tint : tint.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(filled ? Color.clear : tint.opacity(0.24), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct MainPanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            ConfigView(model: model)
                .tabItem { Text("配置") }
            CapabilityView(model: model)
                .tabItem { Text("模型能力") }
            LogsView(model: model)
                .tabItem { Text("日志 / 测试") }
            VisionRecordsView(model: model)
                .tabItem { Text("识图记录") }
        }
        .padding(14)
    }
}

struct ConfigView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionPanel(title: "上游 Anthropic 兼容接口") {
                    Text("由 cc-switch 当前 Claude Provider 自动同步，无需手动填写。")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                    FormRow("UPSTREAM_BASE_URL") {
                        TextField("", text: model.binding("UPSTREAM_ANTHROPIC_BASE_URL"))
                            .disabled(true)
                    }
                    FormRow("UPSTREAM_TOKEN") {
                        SecureField("留空不会覆盖；输入后保存会写入 .env", text: model.binding("UPSTREAM_ANTHROPIC_AUTH_TOKEN"))
                            .disabled(true)
                    }
                    FormRow("TEST_MODEL") {
                        TextField("仅用于 App 内测试，不限制 cc-switch 实际主模型", text: model.binding("TEST_MODEL"))
                            .disabled(true)
                    }
                }

                SectionPanel(title: "视觉服务 OpenAI 兼容接口") {
                    FormRow("VISION_BASE_URL") {
                        TextField("", text: model.binding("VISION_BASE_URL"))
                    }
                    FormRow("VISION_API_KEY") {
                        SecureField("留空不会覆盖；输入后保存会写入 .env", text: model.binding("VISION_API_KEY"))
                    }
                    FormRow("VISION_MODEL") {
                        TextField("", text: model.binding("VISION_MODEL"))
                    }
                    FormRow("VISION_MAX_TOKENS") {
                        TextField("", text: model.binding("VISION_MAX_TOKENS"))
                    }
                    FormRow("VISION_TIMEOUT_MS") {
                        TextField("", text: model.binding("VISION_TIMEOUT_MS"))
                    }
                    FormRow("HTTPS_PROXY") {
                        TextField("", text: model.binding("HTTPS_PROXY"))
                    }
                    FormRow("HTTP_PROXY") {
                        TextField("", text: model.binding("HTTP_PROXY"))
                    }
                }

                HStack {
                    Button("保存配置") { model.save() }
                        .keyboardShortcut("s", modifiers: [.command])
                    Button("保存并重启") {
                        model.save()
                        model.runScript("restart-service.sh")
                    }
                    Button("打开配置目录") {
                        try? FileManager.default.createDirectory(atPath: userConfigDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: userConfigDir))
                    }
                }
            }
            .padding(.trailing, 8)
        }
    }
}

struct CapabilityView: View {
    @ObservedObject var model: AppModel

    private var proxyMode: Binding<Bool> {
        Binding(
            get: { model.config["PROXY_MODE", default: "convert"] == "route" },
            set: { model.config["PROXY_MODE"] = $0 ? "route" : "convert" }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionPanel(title: "代理模式") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: proxyMode) {
                        HStack(spacing: 8) {
                            Text(proxyMode.wrappedValue ? "路由模式" : "翻译模式")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text(proxyMode.wrappedValue ? "图片直接转发给视觉模型" : "图片先识图再转发给主模型")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(proxyMode.wrappedValue ? Color.orange : Color.blue)
                            .frame(width: 8, height: 8)
                        Text(proxyMode.wrappedValue ? "路由模式：快速模型的图片直接转发给视觉模型，适合视觉模型和主模型能力相近的场景" : "翻译模式：非视觉模型的图片先用视觉模型识图，再把文字描述发给主模型，适合主模型推理能力更强的场景")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            SectionPanel(title: "快速模型 (FAST_MODELS)") {
                Text("路由模式下，这些模型的图片会直接转发给视觉模型，不走识图转换。逗号分隔。")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                TextEditor(text: model.binding("FAST_MODELS"))
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 60)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.25)))
            }

            SectionPanel(title: "原生支持视觉的模型") {
                Text("这些模型会直接透传图片，不走 fallback。逗号分隔。")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                TextEditor(text: model.binding("VISION_NATIVE_MODELS"))
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.25)))
            }

            SectionPanel(title: "不支持视觉的模型") {
                Text("这些模型遇到图片时，会先调用视觉服务识图，再把结果作为文本交给当前请求里的模型。逗号分隔。")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                TextEditor(text: model.binding("NON_VISION_MODELS"))
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.25)))
            }

            HStack {
                Button("保存模型能力") { model.save() }
                Button("保存并重启") {
                    model.save()
                    model.runScript("restart-service.sh")
                }
            }
            Spacer()
        }
    }
}

struct LogsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("刷新日志") { model.loadLogs() }
                Button("清空日志") { model.clearLogs() }
                    .foregroundStyle(.red)
                Button("测试文本转发") { model.testText() }
                Button("测试视觉 fallback") { model.testVision() }
            }
            Text("测试结果")
                .font(.system(size: 13, weight: .semibold))
            ScrollView {
                Text(model.testResult.isEmpty ? "暂无测试结果" : model.testResult)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 150)
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Text("服务日志")
                .font(.system(size: 13, weight: .semibold))
            ScrollView {
                Text(model.logs.isEmpty ? "暂无日志" : model.logs)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

struct VisionRecordsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("刷新识图记录") { model.loadVisionRecords() }
                Text("展示最近 100 条代理识图记录（当前 \(model.visionRecords.count) 条）")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.visionRecords.isEmpty {
                        Text("暂无识图记录")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.visionRecords) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(record.createdAt)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(record.model)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Text(record.description)
                                    .font(.system(size: 12))
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
        .onAppear { model.loadVisionRecords() }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            model.loadVisionRecords()
        }
    }
}

struct SectionPanel<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct FormRow<Field: View>: View {
    let label: String
    @ViewBuilder let field: Field

    init(_ label: String, @ViewBuilder field: () -> Field) {
        self.label = label
        self.field = field()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 180, alignment: .trailing)
            field
        }
    }
}

struct MetricLine: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value.isEmpty ? "-" : value)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

final class AppModel: ObservableObject {
    @Published var config: [String: String] = [:]
    @Published var running = false
    @Published var logs = ""
    @Published var message = ""
    @Published var testResult = ""
    @Published var visionRecords: [VisionRecord] = []

    private let keys = [
        "UPSTREAM_ANTHROPIC_BASE_URL",
        "UPSTREAM_ANTHROPIC_AUTH_TOKEN",
        "UPSTREAM_PROVIDER_ID",
        "UPSTREAM_PROVIDER_NAME",
        "UPSTREAM_MODEL",
        "TEST_MODEL",
        "VISION_BASE_URL",
        "VISION_API_KEY",
        "VISION_MODEL",
        "VISION_MAX_TOKENS",
        "VISION_TIMEOUT_MS",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "NON_VISION_MODELS",
        "VISION_NATIVE_MODELS",
        "FAST_MODELS",
        "PROXY_MODE"
    ]

    func binding(_ key: String) -> Binding<String> {
        Binding(
            get: { self.config[key, default: ""] },
            set: { self.config[key] = $0 }
        )
    }

    func refreshAll() {
        syncCcSwitch(silent: true)
        syncCcSwitchFromDisk()
        load()
        refreshStatus()
        loadLogs()
        loadVisionRecords()
    }

    func syncCcSwitch(silent: Bool = false) {
        localHttp(method: "POST", path: "/admin/sync-cc-switch") { output, error in
            DispatchQueue.main.async {
                if !silent {
                    if let error {
                        self.message = "同步失败：\(error)"
                    } else {
                        self.message = output ?? "已同步"
                    }
                }
                self.load()
            }
        }
    }

    func syncCcSwitchFromDisk() {
        let dbPath = "\(NSHomeDirectory())/.cc-switch/cc-switch.db"
        guard FileManager.default.fileExists(atPath: dbPath) else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            "-json",
            dbPath,
            "select id,name,settings_config from providers where app_type='claude' and is_current=1 limit 1;"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard
                let rows = try? JSONDecoder().decode([CcSwitchProvider].self, from: data),
                let provider = rows.first,
                let settingsData = provider.settings_config.data(using: .utf8),
                let settings = try? JSONDecoder().decode(CcSwitchSettings.self, from: settingsData)
            else { return }

            let env = settings.env
            let baseUrl = env["ANTHROPIC_BASE_URL", default: ""]
            let token = env["ANTHROPIC_AUTH_TOKEN", default: ""]
            guard !baseUrl.isEmpty, !baseUrl.contains("127.0.0.1:8787"), token != "local-any-token" else { return }

            let model = env["ANTHROPIC_MODEL"]
                ?? env["ANTHROPIC_DEFAULT_SONNET_MODEL"]
                ?? env["ANTHROPIC_DEFAULT_OPUS_MODEL"]
                ?? env["ANTHROPIC_DEFAULT_HAIKU_MODEL"]
                ?? ""

            config["UPSTREAM_PROVIDER_ID"] = provider.id
            config["UPSTREAM_PROVIDER_NAME"] = provider.name
            config["UPSTREAM_ANTHROPIC_BASE_URL"] = baseUrl
            config["UPSTREAM_ANTHROPIC_AUTH_TOKEN"] = token
            config["UPSTREAM_MODEL"] = model
            config["TEST_MODEL"] = model
            save()
        } catch {
            return
        }
    }

    func load() {
        ensureUserEnvFile()
        var next: [String: String] = [:]
        guard let text = try? String(contentsOfFile: envPath) else {
            config = next
            message = "未找到 .env"
            return
        }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let range = trimmed.range(of: "=") else { continue }
            let key = String(trimmed[..<range.lowerBound])
            let value = String(trimmed[range.upperBound...])
            next[key] = value
        }
        for key in keys where next[key] == nil {
            next[key] = ""
        }
        config = next
        message = "配置已加载"
    }

    func save() {
        ensureUserEnvFile()
        let old = (try? String(contentsOfFile: envPath)) ?? ""
        var seen = Set<String>()
        var lines: [String] = []

        for line in old.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let range = trimmed.range(of: "=") else {
                lines.append(line)
                continue
            }
            let key = String(trimmed[..<range.lowerBound])
            if keys.contains(key) {
                seen.insert(key)
                let value = config[key, default: ""]
                if value.isEmpty && (key == "VISION_API_KEY" || key == "UPSTREAM_ANTHROPIC_AUTH_TOKEN") {
                    lines.append(line)
                } else {
                    lines.append("\(key)=\(value)")
                }
            } else {
                lines.append(line)
            }
        }

        for key in keys where !seen.contains(key) {
            let value = config[key, default: ""]
            if !value.isEmpty {
                lines.append("\(key)=\(value)")
            }
        }

        do {
            try lines.joined(separator: "\n").write(toFile: envPath, atomically: true, encoding: .utf8)
            message = "配置已保存"
        } catch {
            message = "保存失败：\(error.localizedDescription)"
        }
    }

    private func ensureUserEnvFile() {
        let manager = FileManager.default
        try? manager.createDirectory(atPath: userConfigDir, withIntermediateDirectories: true)
        guard !manager.fileExists(atPath: envPath) else { return }

        if manager.fileExists(atPath: bundledEnvPath) {
            try? manager.copyItem(atPath: bundledEnvPath, toPath: envPath)
        } else if manager.fileExists(atPath: bundledEnvExamplePath) {
            try? manager.copyItem(atPath: bundledEnvExamplePath, toPath: envPath)
        } else {
            try? "".write(toFile: envPath, atomically: true, encoding: .utf8)
        }
    }

    func refreshStatus() {
        localHttp(method: "GET", path: "/health", timeoutSeconds: 2, retries: 4) { output, error in
            DispatchQueue.main.async {
                let serviceRunning = error == nil && (output ?? "").contains("\"ok\":true")
                self.running = serviceRunning
            }
        }
    }

    private func cliWrapperInstalled() -> Bool {
        let wrapper = "\(rootPath)/scripts/claude-autovision.sh"
        for path in [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(NSHomeDirectory())/.local/bin/claude"
        ] {
            if let text = try? String(contentsOfFile: path), text.contains(wrapper) {
                return true
            }
        }
        return false
    }

    func loadLogs() {
        let out = tail(logPath, lines: 140)
        let err = tail(errLogPath, lines: 140)
        logs = ["# proxy.log", out, "", "# proxy.err.log", err].joined(separator: "\n")
    }

    func clearLogs() {
        postAdmin(path: "/admin/clear-logs") {
            self.loadLogs()
        }
    }

    func loadVisionRecords() {
        localHttp(method: "GET", path: "/admin/vision-records") { output, _ in
            let decoded = output
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(VisionRecordsResponse.self, from: $0) }
            DispatchQueue.main.async {
                if let records = decoded?.records {
                    self.visionRecords = records
                } else {
                    self.visionRecords = self.loadVisionRecordsFromDisk()
                }
            }
        }
    }

    private func loadVisionRecordsFromDisk() -> [VisionRecord] {
        let path = "\(userConfigDir)/data/vision-records.jsonl"
        guard let text = try? String(contentsOfFile: path) else { return [] }
        let decoder = JSONDecoder()
        return text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(100)
            .compactMap { line -> VisionRecord? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(VisionRecord.self, from: data)
            }
            .reversed()
    }

    func runScript(_ name: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "\(rootPath)/scripts/\(name)")
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "已执行"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.refreshAll()
            }
        } catch {
            message = "执行失败：\(error.localizedDescription)"
        }
    }

    func cleanupNow() {
        runScript("restore-and-stop.sh")
    }

    func runClaudeAutovision() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [
            "-a",
            "Terminal",
            "\(rootPath)/scripts/claude-autovision.sh"
        ]
        do {
            try process.run()
            message = "已打开 Claude Code（AutoVision 环境）"
        } catch {
            message = "启动失败：\(error.localizedDescription)"
        }
    }

    func testText() {
        postAdmin(path: "/admin/test-text")
    }

    func testVision() {
        postAdmin(path: "/admin/test-vision") {
            self.loadVisionRecords()
        }
    }

    func postAdmin(path: String, completion: (() -> Void)? = nil) {
        testResult = "testing..."
        localHttp(method: "POST", path: path, timeoutSeconds: 240) { output, error in
            DispatchQueue.main.async {
                if let error {
                    self.testResult = error
                } else {
                    self.testResult = output ?? ""
                }
                self.loadLogs()
                self.refreshStatus()
                completion?()
            }
        }
    }

    private func localHttp(
        method: String,
        path: String,
        timeoutSeconds: Int = 30,
        retries: Int = 1,
        completion: @escaping (_ output: String?, _ error: String?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            var lastError = ""
            for attempt in 1...max(1, retries) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                process.arguments = [
                    "--noproxy", "*",
                    "-sS",
                    "--max-time", "\(timeoutSeconds)",
                    "-X", method,
                    "http://127.0.0.1:8787\(path)"
                ]

                let outputPipe = Pipe()
                let errorPipe = Pipe()
                process.standardOutput = outputPipe
                process.standardError = errorPipe

                do {
                    try process.run()
                    process.waitUntilExit()
                    let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let errorOutput = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    if process.terminationStatus == 0 {
                        completion(output, nil)
                        return
                    }
                    lastError = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    lastError = error.localizedDescription
                }

                if attempt < max(1, retries) {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
            completion(nil, lastError)
        }
    }

    private func tail(_ file: String, lines: Int) -> String {
        guard let text = try? String(contentsOfFile: file) else { return "" }
        return text.components(separatedBy: .newlines).suffix(lines).joined(separator: "\n")
    }
}

struct VisionRecordsResponse: Decodable {
    let records: [VisionRecord]
}

struct CcSwitchProvider: Decodable {
    let id: String
    let name: String
    let settings_config: String
}

struct CcSwitchSettings: Decodable {
    let env: [String: String]
}

struct VisionRecord: Decodable, Identifiable {
    let id: String
    let createdAt: String
    let model: String
    let description: String
}
