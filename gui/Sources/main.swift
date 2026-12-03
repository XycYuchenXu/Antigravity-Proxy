import AppKit
import SwiftUI

// AGP_ROOT 与 AGP_VERSION 由 gui/build.sh 生成的 Generated.swift 提供

// ---------- CLI 桥接（纯后台执行，不阻塞主线程） ----------
// 运行时根目录：环境变量 > 本机安装树 > 构建目录（开发时）
enum AGPRoot {
    static let userSupport = NSHomeDirectory() + "/Library/Application Support/AntigravityProxy"
    static let installedRoot = userSupport + "/app"

    static var bundleEngine: String {
        Bundle.main.bundlePath + "/Contents/Resources/engine"
    }

    static var root: String {
        if let env = ProcessInfo.processInfo.environment["AGP_ROOT"], !env.isEmpty { return env }
        // 标准自包含布局：引擎就在 app 包内，随 app 一起移动
        if FileManager.default.isExecutableFile(atPath: bundleEngine + "/bin/antigravity-proxy") {
            return bundleEngine
        }
        // 兼容旧版用户域安装树
        if FileManager.default.isExecutableFile(atPath: installedRoot + "/bin/antigravity-proxy") {
            return installedRoot
        }
        return AGP_ROOT
    }

    static var cli: String { root + "/bin/antigravity-proxy" }

    static var configFallback: String {
        root == installedRoot ? userSupport + "/config.json" : root + "/etc/config.json"
    }
}

enum AGP {
    static var cli: String { AGPRoot.cli }

    static func run(_ args: [String]) -> String {
        return runProcessWithStatus(cli, args).output
    }

    static func runResult(_ args: [String]) -> (status: Int32, output: String) {
        return runProcessWithStatus(cli, args)
    }

    static func runAsync(_ args: [String], done: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let res = runProcessWithStatus(cli, args)
            DispatchQueue.main.async { done(res.output) }
        }
    }

    static func runAsyncResult(_ args: [String], done: @escaping (Int32, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let res = runProcessWithStatus(cli, args)
            DispatchQueue.main.async { done(res.status, res.output) }
        }
    }

    static func runProcess(_ exe: String, _ args: [String]) -> String {
        return runProcessWithStatus(exe, args).output
    }

    static func runProcessWithStatus(_ exe: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            return (-1, "运行失败: " + error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        return (p.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func configPath() -> String {
        let out = run(["config", "path"])
        return out.isEmpty ? AGPRoot.configFallback : out
    }

    static func logsDirPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityProxy/logs").path
    }
}

enum AppIconLoader {
    static func loadRawAppIcon() -> NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let fallbackPath = AGPRoot.root + "/gui/AppIcon.icns"
        return NSImage(contentsOfFile: fallbackPath)
    }

    static func loadDockIcon() -> NSImage? {
        let bundlePath = Bundle.main.bundlePath
        if bundlePath.hasSuffix(".app") {
            let wsIcon = NSWorkspace.shared.icon(forFile: bundlePath)
            if let copy = wsIcon.copy() as? NSImage, !wsIcon.representations.isEmpty {
                copy.size = NSSize(width: 512, height: 512)
                return copy
            }
        }
        guard let raw = loadRawAppIcon() else { return nil }
        let canvas = NSSize(width: 512, height: 512)
        let scale: CGFloat = 0.858
        let inset = (canvas.width * (1.0 - scale)) / 2.0
        let targetRect = NSRect(x: inset, y: inset, width: canvas.width * scale, height: canvas.height * scale)
        return NSImage(size: canvas, flipped: false) { _ in
            NSGraphicsContext.current?.imageInterpolation = .high
            raw.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
    }

    static func makeStatusBarIcon() -> NSImage? {
        guard let source = loadRawAppIcon() else { return nil }
        let targetSize = NSSize(width: 18, height: 18)
        let img = NSImage(size: targetSize, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        img.isTemplate = false
        return img
    }
}

// ---------- 配置读写 ----------
struct ProxySettingsSnapshot: Equatable {
    var host: String = "127.0.0.1"
    var port: String = "7890"
    var proxyType: String = "auto"
    var disableQuic: Bool = true
    var keychainFlags: Bool = true
    var disableUpdater: Bool = false
    var directFallback: Bool = false
    var updateWatchdog: Bool = true
    var autoDisableSniOnQuit: Bool = true
}

enum AGPConfig {
    static func loadDict(path: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return [:] }
        return dict
    }

    static func saveDict(_ cfg: [String: Any], path: String) -> String {
        do {
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return ""
        } catch {
            return "保存失败: " + error.localizedDescription
        }
    }

    static func nested(_ cfg: [String: Any], _ key: String) -> [String: Any] {
        return cfg[key] as? [String: Any] ?? [:]
    }
}

// ---------- 远端 SSH 隧道 ----------
struct TunnelStatus: Equatable {
    var id: String = "default"
    var name: String = ""
    var state: String = "stopped"
    var host: String = ""
    var port: String = ""
    var user: String = ""
    var pid: String = ""
    var remoteForwardPort: String = ""
    var localProxyPort: String = ""
    var enabled: Bool = true
    var paused: Bool = false

    var isOnline: Bool { state == "online" }

    // 单条隧道对象（tunnel status --json <id>，或聚合数组中的一项）
    static func from(dict: [String: Any]) -> TunnelStatus {
        func text(_ key: String) -> String {
            if let s = dict[key] as? String { return s }
            if let n = dict[key] as? NSNumber { return n.stringValue }
            return ""
        }
        let state = text("state")
        let id = text("id")
        return TunnelStatus(
            id: id.isEmpty ? "default" : id,
            name: text("name"),
            state: state.isEmpty ? "stopped" : state,
            host: text("host"),
            port: text("port"),
            user: text("user"),
            pid: text("pid"),
            remoteForwardPort: text("remote_forward_port"),
            localProxyPort: text("local_proxy_port"),
            enabled: dict["enabled"] as? Bool ?? true,
            paused: dict["paused"] as? Bool ?? false
        )
    }

    // 解析失败返回 nil，由调用方静默降级为 stopped
    static func parse(_ out: String) -> TunnelStatus? {
        guard let data = out.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return TunnelStatus.from(dict: dict)
    }

    // 聚合 JSON：tunnel list --json / tunnel status --json（无 id）
    static func parseAggregate(_ out: String) -> TunnelAggregate? {
        guard let data = out.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let items = dict["tunnels"] as? [[String: Any]] ?? []
        return TunnelAggregate(
            tunnels: items.map { TunnelStatus.from(dict: $0) }
        )
    }
}

struct TunnelAggregate: Equatable {
    var tunnels: [TunnelStatus] = []
}

enum TunnelRemoteEnv: Equatable {
    case unknown
    case present
    case absent
    case unreachable

    var label: String {
        switch self {
        case .unknown: return "未检测"
        case .present: return "已注入"
        case .absent: return "未注入"
        case .unreachable: return "不可达"
        }
    }

    var badgeColor: Color {
        switch self {
        case .unknown: return .secondary
        case .present: return .green
        case .absent: return .orange
        case .unreachable: return .red
        }
    }
}

// 一条隧道的可编辑配置（只含持久化字段，用于「是否与磁盘一致」的比较）
struct TunnelRowConfig: Equatable {
    var id: String = "default"
    var name: String = ""
    var host: String = ""
    var port: String = "22"
    var user: String = ""
    var enabled: Bool = true
    var autoReconnect: Bool = true
}

// 隧道列表里的一行（配置字段 + 运行态）
struct TunnelRow: Identifiable, Equatable {
    var id: String = "default"
    var name: String = ""
    var host: String = ""
    var port: String = "22"
    var user: String = ""
    var enabled: Bool = true
    var autoReconnect: Bool = true
    var paused: Bool = false
    var state: String = "stopped"
    var pid: String = ""
    var remoteForwardPort: String = "7897"
    var localProxyPort: String = "7897"
    var remoteEnv: TunnelRemoteEnv = .unknown
    var isNew: Bool = false

    var isOnline: Bool { state == "online" }

    var config: TunnelRowConfig {
        TunnelRowConfig(
            id: id,
            name: name,
            host: host,
            port: port,
            user: user,
            enabled: enabled,
            autoReconnect: autoReconnect
        )
    }

    // 列表展示名：没填名称时用服务器地址兜底
    var displayName: String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { return trimmedName }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedHost.isEmpty ? "未命名隧道" : trimmedHost
    }

    var targetLabel: String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return "尚未填写服务器" }
        return (trimmedUser.isEmpty ? "" : trimmedUser + "@") + trimmedHost + ":" + (trimmedPort.isEmpty ? "?" : trimmedPort)
    }

    var forwardLabel: String {
        let forward = remoteForwardPort.isEmpty ? "-" : remoteForwardPort
        let local = localProxyPort.isEmpty ? "-" : localProxyPort
        return "远端 127.0.0.1:\(forward) → 本机代理 127.0.0.1:\(local)"
    }
}

// ---------- 目标应用状态 ----------
enum AppRunState: Equatable {
    case notInstalled
    case stopped
    case runningProxied
    case runningDirect

    var label: String {
        switch self {
        case .notInstalled: return "未安装"
        case .stopped: return "未运行"
        case .runningProxied: return "代理运行中"
        case .runningDirect: return "直连运行中"
        }
    }

    var badgeColor: Color {
        switch self {
        case .notInstalled: return .red
        case .stopped: return .secondary
        case .runningProxied: return .green
        case .runningDirect: return .orange
        }
    }

    var isRunning: Bool {
        self == .runningProxied || self == .runningDirect
    }
}

enum ProxyHealthKind: Equatable {
    case loading
    case ok
    case direct
    case unreachable
}

struct AppTargetInfo {
    let target: String          // "desktop" | "gemini"
    let title: String           // "Antigravity" | "Gemini"
    let archLabel: String       // "Electron" | "原生应用"
    let bundleId: String
    let appFileName: String
    var bundlePath: String?
    var version: String?
    var icon: NSImage
    var runState: AppRunState = .stopped
}

// ---------- 共享状态模型 ----------
final class AppModel: ObservableObject {
    @Published var desktopApp: AppTargetInfo
    @Published var geminiApp: AppTargetInfo

    @Published var statusLine: String = "正在检测代理状态…"
    @Published var statusKind: ProxyHealthKind = .loading
    @Published var outputText: String = "（点击「体检 (doctor)」运行只读诊断，或点击「出口 IP」验证当前代理出口）"
    @Published var doctorOutputExpanded: Bool = false
    @Published var busy: Set<String> = []

    // 代理设置表单
    @Published var host: String = "127.0.0.1"
    @Published var port: String = "7890"
    @Published var proxyType: String = "auto"
    @Published var disableQuic: Bool = true
    @Published var keychainFlags: Bool = true
    @Published var disableUpdater: Bool = false
    @Published var directFallback: Bool = false
    @Published var updateWatchdog: Bool = true
    @Published var autoDisableSniOnQuit: Bool = true
    @Published var settingsError: String = ""
    @Published private var savedSnapshot: ProxySettingsSnapshot = ProxySettingsSnapshot()

    // Gemini OAuth 443 通道状态
    @Published var sniInstalled: Bool = false
    @Published var sniAuthorized: Bool = false
    @Published var sniEnabled: Bool = false
    @Published var sniOrphanedHosts: Bool = false
    @Published var sniNeedsUpdate: Bool = false
    @Published var sniProxyPort: Int = 0
    @Published var sniError: String = ""
    @Published var showUninstallSniConfirm: Bool = false

    // 远端 SSH 隧道（tunnels 数组，schema v3）
    @Published var tunnelRows: [TunnelRow] = []
    @Published var tunnelError: String = ""
    @Published var tunnelOutput: String = ""
    @Published var tunnelOutputExpanded: Bool = false
    @Published var tunnelOutputFailed: Bool = false

    // 与磁盘对齐的行配置（按 id）：行内容与磁盘不一致即显示「未保存」
    private var savedTunnelConfigs: [String: TunnelRowConfig] = [:]
    private var tunnelTimer: Timer?
    private var tunnelStatusRefreshing: Bool = false
    private var tunnelListRefreshing: Bool = false
    private var tunnelRemoteEnvRefreshingIds: Set<String> = []
    private var tunnelRemoteEnvLastProbe: [String: Date] = [:]
    private var tunnelEnsureInFlightIds: Set<String> = []

    private var resolvedConfigPath: String = NSHomeDirectory() + "/Library/Application Support/AntigravityProxy/config.json"
    private var workspaceObservers: [NSObjectProtocol] = []
    private var didAutoHealOrphanOnStartup: Bool = false

    var sniDisplayPort: String {
        if sniProxyPort > 0 { return String(sniProxyPort) }
        return port
    }

    var isSettingsDirty: Bool {
        currentSnapshot != savedSnapshot
    }

    private var currentSnapshot: ProxySettingsSnapshot {
        ProxySettingsSnapshot(
            host: host,
            port: port,
            proxyType: proxyType,
            disableQuic: disableQuic,
            keychainFlags: keychainFlags,
            disableUpdater: disableUpdater,
            directFallback: directFallback,
            updateWatchdog: updateWatchdog,
            autoDisableSniOnQuit: autoDisableSniOnQuit
        )
    }

    var isTunnelBusy: Bool {
        busy.contains { $0.hasPrefix("tunnel") }
    }

    func isTunnelRowBusy(_ id: String) -> Bool {
        busy.contains("tunnel-" + id)
    }

    // 行内容与磁盘不一致（新加的行一定未保存）
    func tunnelRowIsSaved(_ row: TunnelRow) -> Bool {
        savedTunnelConfigs[row.id] == row.config
    }

    var isTunnelDirty: Bool {
        tunnelRows.contains { !tunnelRowIsSaved($0) }
    }

    var tunnelOnlineCount: Int {
        tunnelRows.filter { $0.isOnline }.count
    }

    var tunnelSummaryLabel: String {
        tunnelRows.isEmpty ? "未配置" : "\(tunnelOnlineCount)/\(tunnelRows.count) 在线"
    }

    // 正在跑隧道命令（保存除外），此时不并发刷新状态
    private var isTunnelActionBusy: Bool {
        busy.contains { $0.hasPrefix("tunnel-") && $0 != "tunnel-save" }
    }

    init() {
        self.desktopApp = AppModel.makeInitialInfo(
            target: "desktop",
            title: "Antigravity",
            archLabel: "Electron",
            bundleId: "com.google.antigravity",
            appFileName: "Antigravity.app",
            fallbackSymbol: "chevron.left.forwardslash.chevron.right"
        )
        self.geminiApp = AppModel.makeInitialInfo(
            target: "gemini",
            title: "Gemini",
            archLabel: "原生应用",
            bundleId: "com.google.GeminiMacOS",
            appFileName: "Gemini.app",
            fallbackSymbol: "sparkles"
        )
        setupWorkspaceObservers()
    }

    private static func makeInitialInfo(
        target: String,
        title: String,
        archLabel: String,
        bundleId: String,
        appFileName: String,
        fallbackSymbol: String
    ) -> AppTargetInfo {
        let path = resolveAppPath(appFileName: appFileName)
        let version = path.flatMap { readBundleVersion(appPath: $0) }
        let icon: NSImage
        if let path {
            icon = NSWorkspace.shared.icon(forFile: path)
        } else {
            icon = NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: title) ?? NSImage()
        }
        return AppTargetInfo(
            target: target,
            title: title,
            archLabel: archLabel,
            bundleId: bundleId,
            appFileName: appFileName,
            bundlePath: path,
            version: version,
            icon: icon,
            runState: path == nil ? .notInstalled : .stopped
        )
    }

    private static func resolveAppPath(appFileName: String) -> String? {
        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications")
            .appendingPathComponent(appFileName).path
        let candidates = ["/Applications/" + appFileName, homeApps]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private static func readBundleVersion(appPath: String) -> String? {
        let plistPath = appPath + "/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let bid = app.bundleIdentifier ?? ""
                let bname = app.bundleURL?.lastPathComponent ?? ""
                if bid == "com.google.antigravity" || bid == "com.google.GeminiMacOS" ||
                    bname == "Antigravity.app" || bname == "Gemini.app" {
                    self?.refreshApps()
                }
            }
            workspaceObservers.append(obs)
        }
    }

    func startup() {
        loadSettings()
        refreshApps()
        refreshStatus()
        refreshSniStatus(autoHealOrphan: true)
        refreshTunnelStatus()
        startTunnelTimer()
    }

    func info(for target: String) -> AppTargetInfo {
        target == "desktop" ? desktopApp : geminiApp
    }

    func isBusy(_ key: String) -> Bool {
        busy.contains(key)
    }

    var isAnyDiagnosticBusy: Bool {
        busy.contains("doctor") || busy.contains("ip") || busy.contains("upd-desktop") || busy.contains("upd-gemini") || busy.contains("sni")
    }

    func refreshAll() {
        refreshApps()
        refreshStatus()
        refreshSniStatus()
        refreshTunnelStatus()
    }

    func refreshApps() {
        // 刷新路径与图标（兼容运行期间新安装/卸载）
        desktopApp.bundlePath = AppModel.resolveAppPath(appFileName: desktopApp.appFileName)
        desktopApp.version = desktopApp.bundlePath.flatMap { AppModel.readBundleVersion(appPath: $0) }
        if let p = desktopApp.bundlePath { desktopApp.icon = NSWorkspace.shared.icon(forFile: p) }

        geminiApp.bundlePath = AppModel.resolveAppPath(appFileName: geminiApp.appFileName)
        geminiApp.version = geminiApp.bundlePath.flatMap { AppModel.readBundleVersion(appPath: $0) }
        if let p = geminiApp.bundlePath { geminiApp.icon = NSWorkspace.shared.icon(forFile: p) }

        let desktopInstalled = desktopApp.bundlePath != nil
        let geminiInstalled = geminiApp.bundlePath != nil

        let running = NSWorkspace.shared.runningApplications
        let desktopPids = running.filter {
            $0.bundleIdentifier == desktopApp.bundleId || $0.bundleURL?.lastPathComponent == desktopApp.appFileName
        }.map { $0.processIdentifier }
        let geminiPids = running.filter {
            $0.bundleIdentifier == geminiApp.bundleId || $0.bundleURL?.lastPathComponent == geminiApp.appFileName
        }.map { $0.processIdentifier }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dState = AppModel.computeRunState(installed: desktopInstalled, pids: desktopPids)
            let gState = AppModel.computeRunState(installed: geminiInstalled, pids: geminiPids)
            DispatchQueue.main.async {
                guard let self else { return }
                self.desktopApp.runState = dState
                self.geminiApp.runState = gState
            }
        }
    }

    private static func computeRunState(installed: Bool, pids: [pid_t]) -> AppRunState {
        if !installed { return .notInstalled }
        if pids.isEmpty { return .stopped }
        let pidList = pids.map(String.init).joined(separator: ",")
        let out = AGP.runProcess("/bin/ps", ["-E", "-p", pidList])
        let hasProxy = out.contains("HTTPS_PROXY=") || out.contains("--proxy-server=")
        return hasProxy ? .runningProxied : .runningDirect
    }

    func refreshStatus() {
        if busy.contains("status") { return }
        busy.insert("status")
        AGP.runAsync(["status"]) { [weak self] out in
            guard let self else { return }
            self.busy.remove("status")
            let firstLine = out.components(separatedBy: .newlines).first ?? ""
            if firstLine.isEmpty {
                self.statusLine = "无法获取代理状态"
                self.statusKind = .unreachable
            } else if firstLine.contains("已禁用") || firstLine.contains("port=0") {
                self.statusLine = firstLine
                self.statusKind = .direct
            } else if firstLine.contains("不可达") {
                self.statusLine = firstLine
                self.statusKind = .unreachable
            } else {
                self.statusLine = firstLine
                self.statusKind = .ok
            }
        }
    }

    func loadSettings() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let path = AGP.configPath()
            let cfg = AGPConfig.loadDict(path: path)
            let proxy = AGPConfig.nested(cfg, "proxy")
            let routing = AGPConfig.nested(cfg, "routing")
            let launch = AGPConfig.nested(cfg, "launch")
            let geminiSni = AGPConfig.nested(cfg, "gemini_sni")
            let snap = ProxySettingsSnapshot(
                host: proxy["host"] as? String ?? "127.0.0.1",
                port: String(proxy["port"] as? Int ?? 7890),
                proxyType: proxy["type"] as? String ?? "auto",
                disableQuic: routing["disable_quic"] as? Bool ?? true,
                keychainFlags: launch["keychain_flags"] as? Bool ?? true,
                disableUpdater: launch["disable_updater"] as? Bool ?? false,
                directFallback: launch["direct_fallback"] as? Bool ?? false,
                updateWatchdog: launch["update_watchdog"] as? Bool ?? true,
                autoDisableSniOnQuit: geminiSni["auto_disable_on_quit"] as? Bool ?? true
            )
            // 只读 schema v3 的 tunnels 数组；旧 remote_ssh 的迁移交给 CLI，GUI 不读也不写
            let tunnelItems = cfg["tunnels"] as? [[String: Any]] ?? []
            let tunnelRows = AppModel.tunnelRowsFromConfig(tunnelItems)
            DispatchQueue.main.async {
                guard let self else { return }
                self.resolvedConfigPath = path
                self.applySnapshot(snap)
                self.savedSnapshot = snap
                self.applyTunnelRows(tunnelRows)
                self.settingsError = ""
                self.refreshTunnelStatus()
            }
        }
    }

    // 从 etc/config.json 的 tunnels 数组读出可编辑行（重复 id 只保留第一条）
    private static func tunnelRowsFromConfig(_ items: [[String: Any]]) -> [TunnelRow] {
        func text(_ value: Any?) -> String {
            if let s = value as? String { return s }
            if let n = value as? NSNumber { return n.stringValue }
            return ""
        }
        var rows: [TunnelRow] = []
        var seenIds: Set<String> = []
        for item in items {
            let rawId = text(item["id"])
            let id = rawId.isEmpty ? "default" : rawId
            guard !seenIds.contains(id) else { continue }
            seenIds.insert(id)
            let port = text(item["port"])
            let forward = text(item["remote_forward_port"])
            let local = text(item["local_proxy_port"])
            rows.append(TunnelRow(
                id: id,
                name: text(item["name"]),
                host: text(item["host"]),
                port: port.isEmpty ? "22" : port,
                user: text(item["user"]),
                enabled: item["enabled"] as? Bool ?? true,
                autoReconnect: item["auto_reconnect"] as? Bool ?? true,
                state: "stopped",
                pid: "",
                remoteForwardPort: forward.isEmpty ? "7897" : forward,
                localProxyPort: local.isEmpty ? "7897" : local,
                remoteEnv: .unknown,
                isNew: false
            ))
        }
        return rows
    }

    private func applySnapshot(_ s: ProxySettingsSnapshot) {
        host = s.host
        port = s.port
        proxyType = s.proxyType
        disableQuic = s.disableQuic
        keychainFlags = s.keychainFlags
        disableUpdater = s.disableUpdater
        directFallback = s.directFallback
        updateWatchdog = s.updateWatchdog
        autoDisableSniOnQuit = s.autoDisableSniOnQuit
    }

    func saveSettings() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            settingsError = "代理地址不能为空"
            return
        }
        guard let portInt = Int(trimmedPort), (0...65535).contains(portInt) else {
            settingsError = "端口必须是 0–65535 的整数（0 表示全部直连）"
            return
        }
        settingsError = ""
        host = trimmedHost
        port = String(portInt)

        let snap = currentSnapshot
        let path = resolvedConfigPath
        let isSniOn = sniEnabled
        busy.insert("save")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var cfg = AGPConfig.loadDict(path: path)
            var proxy = AGPConfig.nested(cfg, "proxy")
            proxy["host"] = snap.host
            proxy["port"] = portInt
            proxy["type"] = snap.proxyType
            cfg["proxy"] = proxy

            var routing = AGPConfig.nested(cfg, "routing")
            routing["disable_quic"] = snap.disableQuic
            cfg["routing"] = routing

            var launch = AGPConfig.nested(cfg, "launch")
            launch["keychain_flags"] = snap.keychainFlags
            launch["disable_updater"] = snap.disableUpdater
            launch["direct_fallback"] = snap.directFallback
            launch["update_watchdog"] = snap.updateWatchdog
            cfg["launch"] = launch

            var geminiSni = AGPConfig.nested(cfg, "gemini_sni")
            geminiSni["auto_disable_on_quit"] = snap.autoDisableSniOnQuit
            cfg["gemini_sni"] = geminiSni

            let err = AGPConfig.saveDict(cfg, path: path)
            var sniNote = ""
            if err.isEmpty && isSniOn {
                let res = AGP.run(["gemini-sni", "enable"])
                if !res.isEmpty { sniNote = "\n" + res }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove("save")
                if err.isEmpty {
                    self.savedSnapshot = snap
                    self.outputText = "设置已保存: \(path)\(sniNote)\n（对运行中的应用请点击对应卡片的「重启代理」生效）"
                    self.refreshStatus()
                    self.refreshSniStatus()
                } else {
                    self.settingsError = err
                    self.outputText = err
                }
            }
        }
    }

    func launchApp(_ target: String) {
        let key = target + "-op"
        guard !busy.contains(key) else { return }
        busy.insert(key)
        AGP.runAsync(["launch", target]) { [weak self] out in
            guard let self else { return }
            self.busy.remove(key)
            self.outputText = out
            self.refreshAll()
        }
    }

    func stopApp(_ target: String) {
        let key = target + "-op"
        guard !busy.contains(key) else { return }
        busy.insert(key)
        AGP.runAsync(["stop", target]) { [weak self] out in
            guard let self else { return }
            self.busy.remove(key)
            self.outputText = out
            self.refreshAll()
        }
    }

    func restartWithProxy(_ target: String) {
        let key = target + "-op"
        guard !busy.contains(key) else { return }
        busy.insert(key)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stopOut = AGP.run(["stop", target])
            let launchOut = AGP.run(["launch", target])
            let combined = [stopOut, launchOut].filter { !$0.isEmpty }.joined(separator: "\n")
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove(key)
                self.outputText = combined
                self.refreshAll()
            }
        }
    }


    func runDoctor() {
        guard !busy.contains("doctor") else { return }
        busy.insert("doctor")
        doctorOutputExpanded = true
        outputText = "正在运行六步只读体检…"
        AGP.runAsync(["doctor"]) { [weak self] out in
            guard let self else { return }
            self.busy.remove("doctor")
            self.outputText = out
            self.refreshAll()
        }
    }

    func checkExitIP() {
        guard !busy.contains("ip") else { return }
        busy.insert("ip")
        doctorOutputExpanded = true
        outputText = "正在探测代理出口 IP 与 Gemini API 可达性…"
        AGP.runAsync(["ip"]) { [weak self] out in
            guard let self else { return }
            self.busy.remove("ip")
            self.outputText = out
            self.refreshStatus()
        }
    }

    func revealConfig() {
        NSWorkspace.shared.selectFile(resolvedConfigPath, inFileViewerRootedAtPath: "")
    }

    func openLogsDir() {
        let dir = AGP.logsDirPath()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    func copyOutput() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(outputText, forType: .string)
    }

    // ---------- Gemini OAuth 443 通道 ----------
    func refreshSniStatus(autoHealOrphan: Bool = false) {
        AGP.runAsync(["gemini-sni", "status"]) { [weak self] out in
            guard let self else { return }
            guard let data = out.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return
            }
            let installed = dict["installed"] as? Bool ?? false
            let authorized = dict["authorized"] as? Bool ?? false
            let enabled = dict["enabled"] as? Bool ?? false
            let orphaned = dict["orphaned_hosts"] as? Bool ?? false
            let needsUpd = dict["needs_update"] as? Bool ?? false
            let pport = dict["proxy_port"] as? Int ?? 0

            self.sniInstalled = installed
            self.sniAuthorized = authorized
            self.sniEnabled = enabled
            self.sniOrphanedHosts = orphaned
            self.sniNeedsUpdate = needsUpd
            self.sniProxyPort = pport

            if orphaned {
                if autoHealOrphan && authorized && !self.didAutoHealOrphanOnStartup {
                    self.didAutoHealOrphanOnStartup = true
                    self.toggleSni(false, reasonPrefix: "检测到上次异常退出残留 /etc/hosts 标记块，已自动还原：\n")
                } else {
                    self.outputText = "警告：检测到 /etc/hosts 存在 Gemini 443 残留记录但转发服务未运行，建议点击「立即还原」。"
                }
            }
        }
    }

    private func applySniCommandResult(status: Int32, out: String, prefix: String = "") {
        self.busy.remove("sni")
        self.outputText = prefix + out
        if status == 0 {
            self.sniError = ""
        } else {
            let line = out.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            self.sniError = line ?? "操作失败（exit \(status)）"
        }
        self.refreshAll()
    }

    func installAndEnableSni() {
        guard !busy.contains("sni") else { return }
        busy.insert("sni")
        sniError = ""
        outputText = "正在等待管理员一次性授权并开启 Gemini OAuth 443 通道…"
        AGP.runAsyncResult(["gemini-sni", "install", "--gui", "--enable"]) { [weak self] status, out in
            self?.applySniCommandResult(status: status, out: out)
        }
    }

    func updateSniHelper() {
        guard !busy.contains("sni") else { return }
        busy.insert("sni")
        sniError = ""
        let keepEnabled = sniEnabled
        outputText = "正在更新 /usr/local/lib/agp/ 内的 443 助手二进制…"
        var args = ["gemini-sni", "install", "--gui"]
        if keepEnabled { args.append("--enable") }
        AGP.runAsyncResult(args) { [weak self] status, out in
            self?.applySniCommandResult(status: status, out: out)
        }
    }

    func toggleSni(_ enable: Bool, reasonPrefix: String = "") {
        guard !busy.contains("sni") else { return }
        busy.insert("sni")
        sniError = ""
        outputText = enable ? "正在免密开启 Gemini 443 通道…" : "正在免密关闭 Gemini 443 通道并还原 /etc/hosts…"
        AGP.runAsyncResult(["gemini-sni", enable ? "enable" : "disable"]) { [weak self] status, out in
            self?.applySniCommandResult(status: status, out: out, prefix: reasonPrefix)
        }
    }

    func restoreOrphanedSni() {
        if sniAuthorized {
            toggleSni(false)
            return
        }
        guard !busy.contains("sni") else { return }
        busy.insert("sni")
        sniError = ""
        outputText = "正在请求授权以清理残留 /etc/hosts 标记块…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let inst = AGP.runResult(["gemini-sni", "install", "--gui"])
            let dis = AGP.runResult(["gemini-sni", "disable"])
            let combined = [inst.output, dis.output].filter { !$0.isEmpty }.joined(separator: "\n")
            DispatchQueue.main.async {
                self?.applySniCommandResult(status: dis.status, out: combined)
            }
        }
    }

    func uninstallSni() {
        guard !busy.contains("sni") else { return }
        busy.insert("sni")
        sniError = ""
        outputText = "正在免密撤销 443 助手授权并清理 /usr/local/lib/agp…"
        AGP.runAsyncResult(["gemini-sni", "uninstall"]) { [weak self] status, out in
            self?.applySniCommandResult(status: status, out: out)
        }
    }

    func disableSniSynchronouslyIfNeeded() {
        guard autoDisableSniOnQuit, sniAuthorized, (sniEnabled || sniOrphanedHosts) else { return }
        _ = AGP.run(["gemini-sni", "disable"])
    }

    // ---------- 远端 SSH 隧道（tunnel 子命令，多隧道） ----------
    private func applyTunnelRows(_ rows: [TunnelRow]) {
        tunnelRows = rows
        var saved: [String: TunnelRowConfig] = [:]
        for row in rows { saved[row.id] = row.config }
        savedTunnelConfigs = saved
    }

    // 定时刷新：每 30 秒刷新隧道状态，并按需 ensure（幂等，未在线才拉起）
    private func startTunnelTimer() {
        tunnelTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshTunnelStatus()
            self.ensureTunnelsIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        tunnelTimer = timer
    }

    // tunnel status --json：聚合数组，回填每行的运行态
    func refreshTunnelStatus() {
        if tunnelStatusRefreshing || tunnelListRefreshing || isTunnelActionBusy { return }
        tunnelStatusRefreshing = true
        AGP.runAsync(["tunnel", "status", "--json"]) { [weak self] out in
            guard let self else { return }
            self.tunnelStatusRefreshing = false
            guard let aggregate = TunnelStatus.parseAggregate(out) else { return }
            let wasOnline = Set(self.tunnelRows.filter { $0.isOnline }.map { $0.id })
            self.applyTunnelStatuses(aggregate)
            for row in self.tunnelRows where row.isOnline {
                self.tunnelWantedIds.insert(row.id)
                let force = row.remoteEnv == .unknown || !wasOnline.contains(row.id)
                self.probeRemoteEnvIfDue(id: row.id, force: force)
            }
        }
    }

    // tunnel list --json：刷新列表与守护状态，并清掉磁盘上已不存在的行
    func refreshTunnelList() {
        if tunnelListRefreshing || tunnelStatusRefreshing { return }
        tunnelListRefreshing = true
        AGP.runAsync(["tunnel", "list", "--json"]) { [weak self] out in
            guard let self else { return }
            self.tunnelListRefreshing = false
            guard let aggregate = TunnelStatus.parseAggregate(out) else { return }
            let wasOnline = Set(self.tunnelRows.filter { $0.isOnline }.map { $0.id })
            self.applyTunnelStatuses(aggregate)
            self.syncTunnelRows(with: aggregate)
            for row in self.tunnelRows where row.isOnline {
                self.tunnelWantedIds.insert(row.id)
                let force = row.remoteEnv == .unknown || !wasOnline.contains(row.id)
                self.probeRemoteEnvIfDue(id: row.id, force: force)
            }
        }
    }

    private func applyTunnelStatuses(_ aggregate: TunnelAggregate) {
        var byId: [String: TunnelStatus] = [:]
        for status in aggregate.tunnels { byId[status.id] = status }
        var rows = tunnelRows
        for index in rows.indices {
            guard let status = byId[rows[index].id] else {
                rows[index].state = "stopped"
                rows[index].pid = ""
                rows[index].remoteEnv = .unknown
                continue
            }
            rows[index].state = status.state
            rows[index].pid = status.pid
            if status.state != "online" { rows[index].remoteEnv = .unknown }
            if !status.remoteForwardPort.isEmpty { rows[index].remoteForwardPort = status.remoteForwardPort }
            if !status.localProxyPort.isEmpty { rows[index].localProxyPort = status.localProxyPort }
            // 只回填与磁盘一致的行，避免覆盖用户正在输入的内容
            guard tunnelRowIsSaved(rows[index]) else { continue }
            if !status.host.isEmpty { rows[index].host = status.host }
            if !status.port.isEmpty { rows[index].port = status.port }
            if !status.user.isEmpty { rows[index].user = status.user }
            rows[index].name = status.name
            rows[index].enabled = status.enabled
        rows[index].paused = status.paused
        }
        tunnelRows = rows
    }

    // 已保存但磁盘上消失的行从列表移除（新加未保存的行保留）
    private func syncTunnelRows(with aggregate: TunnelAggregate) {
        let existing = Set(aggregate.tunnels.map { $0.id })
        tunnelRows.removeAll { row in
            !row.isNew && savedTunnelConfigs[row.id] != nil && !existing.contains(row.id) && !isTunnelRowBusy(row.id)
        }
    }

    // 逐条查询远端 ~/.profile 代理块（tunnel remote status <id>）
    // 刚启动时 ssh 可能尚未就绪：遇到“不可达”自动重试 2 次，避免按钮卡在“注入”
    func refreshTunnelRemoteEnv(id: String, attempt: Int = 0) {
        guard !id.isEmpty, !tunnelRemoteEnvRefreshingIds.contains(id) else { return }
        guard tunnelRows.contains(where: { $0.id == id }) else { return }
        tunnelRemoteEnvRefreshingIds.insert(id)
        AGP.runAsync(["tunnel", "remote", "status", id]) { [weak self] out in
            guard let self else { return }
            self.tunnelRemoteEnvRefreshingIds.remove(id)
            guard let index = self.tunnelRows.firstIndex(where: { $0.id == id }) else { return }
            if out.contains("已配置代理块") {
                self.tunnelRows[index].remoteEnv = .present
            } else if out.contains("未配置") {
                self.tunnelRows[index].remoteEnv = .absent
            } else if out.contains("不可达") {
                self.tunnelRows[index].remoteEnv = .unreachable
                if attempt < 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self else { return }
                        guard let row = self.tunnelRows.first(where: { $0.id == id }), row.isOnline else { return }
                        self.refreshTunnelRemoteEnv(id: id, attempt: attempt + 1)
                    }
                }
            }
        }
    }

    // 在线行按节奏重新探测远端环境，保证按钮始终反映真实状态（节流 15s）
    private func probeRemoteEnvIfDue(id: String, force: Bool) {
        let now = Date()
        if !force, let last = tunnelRemoteEnvLastProbe[id], now.timeIntervalSince(last) < 15 { return }
        tunnelRemoteEnvLastProbe[id] = now
        refreshTunnelRemoteEnv(id: id)
    }

    private func setTunnelRemoteEnv(id: String, _ env: TunnelRemoteEnv) {
        guard let index = tunnelRows.firstIndex(where: { $0.id == id }) else { return }
        tunnelRows[index].remoteEnv = env
    }

    // 用户本次会话明确启动过的隧道（离线时不会被自动拉起；打开应用默认断开）
    private var tunnelWantedIds: Set<String> = []

    // 30 秒定时任务：只对「本次会话启动过 + 自动重连 + 未在线」的隧道逐条 ensure
    private func ensureTunnelsIfNeeded() {
        for row in tunnelRows {
            guard tunnelWantedIds.contains(row.id), row.autoReconnect, !row.isOnline else { continue }
            let host = row.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { continue }
            let id = row.id
            guard !tunnelEnsureInFlightIds.contains(id), !isTunnelRowBusy(id) else { continue }
            tunnelEnsureInFlightIds.insert(id)
            AGP.runAsync(["tunnel", "ensure", id]) { [weak self] _ in
                guard let self else { return }
                self.tunnelEnsureInFlightIds.remove(id)
                self.refreshTunnelStatus()
            }
        }
    }
    // 单条隧道的动作：args = tunnel <subcommand...> <id>，不同 id 不混在一次调用里
    private func runTunnelRowAction(
        _ title: String,
        subcommand: [String],
        row: TunnelRow,
        remoteAfter: TunnelRemoteEnv? = nil,
        parseCheckOutput: Bool = false
    ) {
        let id = row.id
        let busyKey = "tunnel-" + id
        guard !busy.contains(busyKey) else { return }
        busy.insert(busyKey)
        if subcommand == ["start"] { setTunnelRemoteEnv(id: id, .unknown) }
        tunnelError = ""
        tunnelOutputFailed = false
        tunnelOutput = "【\(row.displayName)】正在\(title)…"
        let args = ["tunnel"] + subcommand + [id]
        AGP.runAsyncResult(args) { [weak self] status, out in
            guard let self else { return }
            self.busy.remove(busyKey)
            let body = out.isEmpty ? "（无输出，exit \(status)）" : out
            self.tunnelOutput = "【\(row.displayName)】 \(title)（exit \(status)）\n" + body
            self.tunnelOutputFailed = status != 0
            if status != 0 { self.tunnelOutputExpanded = true }
            if parseCheckOutput {
                if out.contains("已注入代理环境") {
                    self.setTunnelRemoteEnv(id: id, .present)
                } else if out.contains("未注入代理环境") || out.contains("未注入") {
                    self.setTunnelRemoteEnv(id: id, .absent)
                }
            }
            if status == 0 {
                self.tunnelError = ""
                switch subcommand.first {
                case "start", "restart": self.tunnelWantedIds.insert(id)
                case "stop": self.tunnelWantedIds.remove(id)
                default: break
                }
                if let after = remoteAfter { self.setTunnelRemoteEnv(id: id, after) }
            } else {
                let lines = out.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let failedLine = lines.first { $0.contains("✘") }
                let firstLine = lines.first { !$0.isEmpty }
                // 自检失败只在输出区标红，不额外弹窗也不写红色提示
                if !parseCheckOutput {
                    self.tunnelError = "【\(row.displayName)】\(title)失败：" + (failedLine ?? firstLine ?? "exit \(status)")
                }
            }
            self.refreshTunnelStatus()
            if let r = self.tunnelRows.first(where: { $0.id == id }), r.isOnline {
                self.refreshTunnelRemoteEnv(id: id)
            }
        }
    }

    // 守护进程是全局的一个 LaunchAgent，守护所有隧道
    private func runTunnelGlobalAction(_ title: String, args: [String]) {
        let busyKey = "tunnel-agent"
        guard !busy.contains(busyKey) else { return }
        busy.insert(busyKey)
        tunnelError = ""
        tunnelOutputFailed = false
        tunnelOutput = "正在\(title)…"
        AGP.runAsyncResult(args) { [weak self] status, out in
            guard let self else { return }
            self.busy.remove(busyKey)
            let body = out.isEmpty ? "（无输出，exit \(status)）" : out
            self.tunnelOutput = "\(title)（exit \(status)）\n" + body
            self.tunnelOutputFailed = status != 0
            if status != 0 { self.tunnelOutputExpanded = true }
            if status == 0 {
                self.tunnelError = ""
            } else {
                let lines = out.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let failedLine = lines.first { $0.contains("✘") }
                let firstLine = lines.first { !$0.isEmpty }
                self.tunnelError = "\(title)失败：" + (failedLine ?? firstLine ?? "exit \(status)")
            }
            self.refreshTunnelList()
        }
    }

    func tunnelStart(_ row: TunnelRow) {
        runTunnelRowAction("启动隧道", subcommand: ["start"], row: row)
    }

    func tunnelStop(_ row: TunnelRow) {
        runTunnelRowAction("停止隧道", subcommand: ["stop"], row: row)
    }

    func tunnelCheck(_ row: TunnelRow) {
        runTunnelRowAction("隧道自检", subcommand: ["check"], row: row, parseCheckOutput: true)
    }

    func tunnelRemoteInstall(_ row: TunnelRow) {
        runTunnelRowAction("注入远端代理环境", subcommand: ["remote", "install"], row: row, remoteAfter: .present)
    }

    func tunnelRemoteUninstall(_ row: TunnelRow) {
        runTunnelRowAction("移除远端代理环境", subcommand: ["remote", "uninstall"], row: row, remoteAfter: .absent)
    }

    // 打开终端执行 ssh-copy-id：密码只在终端输入，GUI 与日志不接触凭据
    func configureSshKey(_ row: TunnelRow) {
        let host = row.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = row.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = row.port.trimmingCharacters(in: .whitespacesAndNewlines)
        let busyKey = "tunnel-key-" + row.id

        func refuse(_ message: String) {
            tunnelError = message
            tunnelOutputFailed = true
            tunnelOutputExpanded = true
            tunnelOutput = message
        }

        guard !host.isEmpty, !user.isEmpty else {
            refuse("请先填写【\(row.displayName)】的「服务器」与「用户」，再配置 SSH 密钥。")
            return
        }
        guard let port = Int(portText), (1...65535).contains(port) else {
            refuse("【\(row.displayName)】SSH 端口必须是 1–65535 的整数，当前为「\(portText)」。")
            return
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._@:-")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              user.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            refuse("服务器或用户名含非法字符，已取消（仅允许字母、数字和 . _ @ : -）。")
            return
        }
        guard !busy.contains(busyKey) else { return }

        let rowId = row.id
        let keyIsSaved = savedTunnelConfigs[rowId] != nil
        busy.insert(busyKey)
        tunnelError = ""
        tunnelOutputFailed = false
        tunnelOutputExpanded = true
        tunnelOutput = "正在准备 SSH 密钥…\n密码只在终端中输入，GUI 与日志不会接触。"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 1) 确保存在密钥（新行尚未写入配置时使用默认密钥）
            let keyArgs = keyIsSaved ? ["tunnel", "keygen", rowId] : ["tunnel", "keygen"]
            let keyRes = AGP.runProcessWithStatus(AGP.cli, keyArgs)
            var keyPath = ""
            for line in keyRes.output.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("KEY=") { keyPath = String(t.dropFirst(4)) }
            }
            if keyRes.status != 0 || keyPath.isEmpty {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy.remove(busyKey)
                    self.tunnelOutputFailed = true
                    self.tunnelError = "准备 SSH 密钥失败"
                    self.tunnelOutput = keyRes.output.isEmpty ? "未拿到 ssh-keygen 输出（exit \(keyRes.status)）" : keyRes.output
                }
                return
            }
            // 2) 显式指定公钥，避免 ssh-copy-id 报 “No identities found”
            let command = "ssh-copy-id -i \(keyPath).pub -p \(port) \(user)@\(host)"
            let escaped = command
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let args = [
                "-e", "tell application \"Terminal\" to activate",
                "-e", "tell application \"Terminal\" to do script \"\(escaped)\""
            ]
            let res = AGP.runProcessWithStatus("/usr/bin/osascript", args)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove(busyKey)
                // osascript 成功时也会打印 tab 引用，故只看退出码
                self.tunnelOutput = "公钥：\(keyPath).pub\n命令：\(command)\n密码只在终端中输入，GUI 与日志不会接触。"
                if res.status == 0 {
                    self.tunnelOutputFailed = false
                    self.tunnelError = ""
                    self.tunnelOutput += "\n已打开终端，请输入远端密码完成公钥安装；完成后点该行「自检」验证（也可先在终端执行 ssh -p \(port) \(user)@\(host) true 确认免密）。"
                } else {
                    self.tunnelOutputFailed = true
                    self.tunnelError = "打开终端失败（osascript exit \(res.status)）"
                    self.tunnelOutput += "\n" + res.output
                    self.tunnelOutput += "\n若提示“未授权发送 Apple 事件”，请到 系统设置 → 隐私与安全性 → 自动化 中允许「Antigravity Proxy」控制「Terminal」。"
                }
            }
        }
    }
    // 只保存单条隧道：仅回写该 id 的条目，不动其他行
    func saveTunnelRow(_ id: String) {
        guard let index = tunnelRows.firstIndex(where: { $0.id == id }) else { return }
        let row = tunnelRows[index]
        let host = row.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = row.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = row.port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            reportTunnelSaveFailure("【\(row.displayName)】服务器地址不能为空")
            return
        }
        guard !user.isEmpty else {
            reportTunnelSaveFailure("【\(row.displayName)】用户名不能为空")
            return
        }
        guard let port = Int(portText), (1...65535).contains(port) else {
            reportTunnelSaveFailure("【\(row.displayName)】端口必须是 1–65535 的整数：\(portText)")
            return
        }
        guard !busy.contains("tunnel-save") else { return }
        busy.insert("tunnel-save")
        let path = resolvedConfigPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var cfg = AGPConfig.loadDict(path: path)
            var list = (cfg["tunnels"] as? [[String: Any]]) ?? []
            if let idx = list.firstIndex(where: { ($0["id"] as? String) == id }) {
                var item = list[idx]
                item["name"] = row.name
                item["host"] = host
                item["port"] = port
                item["user"] = user
                item["auto_reconnect"] = row.autoReconnect
                item["enabled"] = true
                list[idx] = item
            } else {
                list.append([
                    "id": id,
                    "name": row.name,
                    "enabled": true,
                    "host": host,
                    "port": port,
                    "user": user,
                    "identity_file": "",
                    "remote_forward_port": 7897,
                    "local_proxy_port": 7897,
                    "keepalive_seconds": 30,
                    "control_persist": "12h",
                    "auto_reconnect": row.autoReconnect
                ])
            }
            cfg["tunnels"] = list
            let err = AGPConfig.saveDict(cfg, path: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove("tunnel-save")
                guard err.isEmpty else {
                    self.reportTunnelSaveFailure(err)
                    return
                }
                var saved = row
                saved.isNew = false
                if let i = self.tunnelRows.firstIndex(where: { $0.id == id }) {
                    self.tunnelRows[i] = saved
                }
                self.savedTunnelConfigs[id] = saved.config
                self.tunnelError = ""
                self.tunnelOutputFailed = false
                self.tunnelOutput = "已保存【\(saved.displayName)】"
                self.refreshTunnelStatus()
            }
        }
    }

    // 只在点击「添加 SSH 隧道」时追加空白行；未保存前带「未保存」标记
    func addTunnelRow() {
        var stamp = Int(Date().timeIntervalSince1970)
        var newId = "t" + String(stamp)
        while tunnelRows.contains(where: { $0.id == newId }) || savedTunnelConfigs[newId] != nil {
            stamp += 1
            newId = "t" + String(stamp)
        }
        tunnelRows.append(TunnelRow(
            id: newId,
            name: "",
            host: "",
            port: "22",
            user: "",
            enabled: true,
            autoReconnect: true,
            state: "stopped",
            pid: "",
            remoteForwardPort: "7897",
            localProxyPort: "7897",
            remoteEnv: .unknown,
            isNew: true
        ))
        tunnelOutputFailed = false
        tunnelOutput = "已添加一条新隧道（未保存）。填写服务器与用户名后点「保存全部」；新行默认端口 22、远端/本机转发 7897、守护 12h。"
    }

    // 删除：在线的先 stop（避免留下没人管的 ssh 主连接），再从列表移除并保存
    func deleteTunnelRow(_ id: String) {
        guard let row = tunnelRows.first(where: { $0.id == id }) else { return }
        let busyKey = "tunnel-" + id
        guard !busy.contains(busyKey), !busy.contains("tunnel-save") else { return }
        if row.isOnline {
            busy.insert(busyKey)
            tunnelError = ""
            tunnelOutputFailed = false
            tunnelOutput = "【\(row.displayName)】隧道在线，先停止再删除…"
            AGP.runAsyncResult(["tunnel", "stop", id]) { [weak self] status, out in
                guard let self else { return }
                self.busy.remove(busyKey)
                if status != 0 {
                    self.tunnelOutputFailed = true
                    self.tunnelOutputExpanded = true
                    self.tunnelOutput = "【\(row.displayName)】停止失败（exit \(status)），仍继续从列表移除\n" + (out.isEmpty ? "" : out)
                }
                self.removeTunnelRow(id)
            }
        } else {
            removeTunnelRow(id)
        }
    }

    private func removeTunnelRow(_ id: String) {
        tunnelRows.removeAll { $0.id == id }
        savedTunnelConfigs.removeValue(forKey: id)
        saveTunnelSettings()
    }

    private func reportTunnelSaveFailure(_ message: String) {
        tunnelError = message
        tunnelOutputFailed = true
        tunnelOutputExpanded = true
        tunnelOutput = "保存失败：" + message
    }

    // 保存全部：读整份 dict → 覆盖 "tunnels" 数组 → saveDict；未在 UI 暴露的字段原样保留
    func saveTunnelSettings() {
        guard !busy.contains("tunnel-save") else { return }
        var normalizedRows: [TunnelRow] = []
        normalizedRows.reserveCapacity(tunnelRows.count)
        for (index, row) in tunnelRows.enumerated() {
            var normalized = row
            normalized.name = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.host = row.host.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.user = row.user.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.port = row.port.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = "第 \(index + 1) 条隧道"
            guard !normalized.host.isEmpty else {
                reportTunnelSaveFailure(label + "服务器地址不能为空")
                return
            }
            guard !normalized.user.isEmpty else {
                reportTunnelSaveFailure(label + "用户名不能为空")
                return
            }
            guard let port = Int(normalized.port), (1...65535).contains(port) else {
                reportTunnelSaveFailure(label + "端口必须是 1–65535 的整数（当前「\(normalized.port)」）")
                return
            }
            normalized.port = String(port)
            normalized.isNew = false
            normalizedRows.append(normalized)
        }
        let rowsToSave = normalizedRows
        let path = resolvedConfigPath
        busy.insert("tunnel-save")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var cfg = AGPConfig.loadDict(path: path)
            var existing: [String: [String: Any]] = [:]
            for item in (cfg["tunnels"] as? [[String: Any]] ?? []) {
                if let id = item["id"] as? String, !id.isEmpty { existing[id] = item }
            }
            var output: [[String: Any]] = []
            output.reserveCapacity(rowsToSave.count)
            for row in rowsToSave {
                var item = existing[row.id] ?? [:]
                item["id"] = row.id
                item["name"] = row.name
                item["enabled"] = true
                item["host"] = row.host
                item["port"] = Int(row.port) ?? 22
                item["user"] = row.user
                item["auto_reconnect"] = row.autoReconnect
                // 未在 UI 暴露的字段：已有行原样保留，新行补默认值
                if item["identity_file"] == nil { item["identity_file"] = "" }
                if item["keepalive_seconds"] == nil { item["keepalive_seconds"] = 30 }
                if item["control_persist"] == nil { item["control_persist"] = "12h" }
                if item["remote_forward_port"] == nil { item["remote_forward_port"] = 7897 }
                if item["local_proxy_port"] == nil { item["local_proxy_port"] = 7897 }
                output.append(item)
            }
            cfg["tunnels"] = output
            let err = AGPConfig.saveDict(cfg, path: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove("tunnel-save")
                guard err.isEmpty else {
                    self.reportTunnelSaveFailure(err)
                    return
                }
                var saved: [String: TunnelRowConfig] = [:]
                for row in rowsToSave { saved[row.id] = row.config }
                self.tunnelRows = rowsToSave
                self.savedTunnelConfigs = saved
                self.tunnelError = ""
                self.tunnelOutputFailed = false
                self.tunnelOutput = "已保存 \(rowsToSave.count) 条远端 SSH 隧道配置: \(path)"
                self.refreshTunnelList()
            }
        }
    }
}

// ---------- 统一卡片样式 ----------
struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
            )
    }
}

extension View {
    func cardStyle() -> some View {
        modifier(CardModifier())
    }
}

// ---------- 主视图 ----------
struct ContentView: View {
    @ObservedObject var model: AppModel

    private let toggleColumns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    var body: some View {
        // 默认窗口首屏完整展示（隧道行变多时由外层 ScrollView 承接滚动）
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                headerSection
                appsRowSection
                geminiSniSection
                tunnelSection
                settingsSection
                doctorSection
                footerSection
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 640, idealWidth: 700, maxWidth: .infinity,
               minHeight: 640, idealHeight: 685, maxHeight: .infinity,
               alignment: .topLeading)
        .alert("撤销 Gemini 443 通道授权？", isPresented: $model.showUninstallSniConfirm) {
            Button("确认撤销并清理", role: .destructive) {
                model.uninstallSni()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将免密关闭 443 转发、还原 /etc/hosts，并移除 /etc/sudoers.d/agp-gemini-sni 与 /usr/local/lib/agp/。")
        }
    }

    // 1. 顶部栏（GUI 图标 + 标题 + 版本 + 代理状态 + 刷新按钮）
    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            if let appIcon = AppIconLoader.loadDockIcon() ?? NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 36, height: 36)
                    .shadow(color: Color.black.opacity(0.12), radius: 2, y: 1)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Antigravity Proxy")
                        .font(.title3)
                        .fontWeight(.bold)
                    Text("v\(AGP_VERSION)")
                        .font(.caption2)
                        .fontWeight(.medium)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 8, height: 8)
                    Text(model.statusLine)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            if model.isBusy("status") {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 16, height: 16)
            }

            Button("刷新状态") {
                model.refreshAll()
            }
            .disabled(model.isBusy("status"))
        }
        .frame(maxWidth: .infinity)
    }

    private var statusDotColor: Color {
        switch model.statusKind {
        case .loading: return .gray
        case .ok: return .green
        case .direct: return .orange
        case .unreachable: return .red
        }
    }

    // 2. 双应用卡片行（严格等宽、内含原生应用图标）
    private var appsRowSection: some View {
        HStack(spacing: 10) {
            appCard(model.desktopApp)
            appCard(model.geminiApp)
        }
        .frame(maxWidth: .infinity)
    }

    private func appCard(_ info: AppTargetInfo) -> some View {
        let opKey = info.target + "-op"
        let isOpBusy = model.isBusy(opKey)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: info.icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 42, height: 42)
                    .shadow(color: Color.black.opacity(0.14), radius: 2, y: 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(subtitleText(for: info))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                statusBadge(info.runState)
            }

            // 两个动作按钮等宽、居中，两侧与中间留白，不占满整行
            HStack(spacing: 12) {
                primaryButton(for: info, busy: isOpBusy)
                    .frame(width: 132)
                Button(action: { model.stopApp(info.target) }) {
                    buttonLabel("退出", busy: false)
                }
                .buttonStyle(.bordered)
                .frame(width: 132)
                .disabled(isOpBusy || !info.runState.isRunning)
            }
            .frame(maxWidth: .infinity)
        }
        .cardStyle()
    }

    private func subtitleText(for info: AppTargetInfo) -> String {
        if let ver = info.version, !ver.isEmpty {
            return "\(info.archLabel) · v\(ver)"
        }
        return info.archLabel
    }

    private func statusBadge(_ state: AppRunState) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(state.badgeColor)
                .frame(width: 7, height: 7)
            Text(state.label)
                .font(.caption2)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(state.badgeColor.opacity(0.14)))
        .foregroundColor(state == .stopped ? .secondary : state.badgeColor)
        .fixedSize()
    }

    @ViewBuilder
    private func primaryButton(for info: AppTargetInfo, busy: Bool) -> some View {
        switch info.runState {
        case .notInstalled:
            Button(action: {}) {
                buttonLabel("未安装", busy: false)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
            .disabled(true)
        case .stopped:
            Button(action: { model.launchApp(info.target) }) {
                buttonLabel("代理启动", busy: busy)
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            .disabled(busy)
        case .runningDirect:
            Button(action: { model.restartWithProxy(info.target) }) {
                buttonLabel("切回代理", busy: busy)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .frame(maxWidth: .infinity)
            .disabled(busy)
        case .runningProxied:
            Button(action: { model.restartWithProxy(info.target) }) {
                buttonLabel("重启代理", busy: busy)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
            .disabled(busy)
        }
    }

    private func buttonLabel(_ title: String, busy: Bool) -> some View {
        HStack(spacing: 5) {
            if busy {
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 12, height: 12)
            }
            Text(title)
        }
        .frame(maxWidth: .infinity)
    }

    // 3. Gemini OAuth 443 免密通道卡片（仅 2 个 OAuth 域名；不改应用包、不开 TUN）
    private var geminiSniSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Gemini OAuth 443 通道")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        sniBadge
                        if model.sniAuthorized && model.sniNeedsUpdate {
                            Text("有新版本")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange.opacity(0.16)))
                                .foregroundColor(.orange)
                        }
                    }
                    Text("仅放行 www.googleapis.com · oauth2.googleapis.com → 127.0.0.1:\(model.sniDisplayPort)（不改应用包、不开 TUN）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if model.isBusy("sni") {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(width: 14, height: 14)
                    }

                    if model.sniOrphanedHosts {
                        Button("立即还原") {
                            model.restoreOrphanedSni()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(model.isBusy("sni"))
                    } else if !model.sniAuthorized {
                        Button("授权并开启") {
                            model.installAndEnableSni()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy("sni"))
                    } else if model.sniNeedsUpdate {
                        Button("更新助手") {
                            model.updateSniHelper()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(model.isBusy("sni"))

                        Button("撤销授权") {
                            model.showUninstallSniConfirm = true
                        }
                        .disabled(model.isBusy("sni"))
                    } else {
                        Toggle("", isOn: Binding(
                            get: { model.sniEnabled },
                            set: { val in model.toggleSni(val) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(model.isBusy("sni"))

                        Button("撤销授权") {
                            model.showUninstallSniConfirm = true
                        }
                        .disabled(model.isBusy("sni"))
                    }
                }
            }

            if !model.sniError.isEmpty {
                Text(model.sniError)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .cardStyle()
    }

    private var sniBadge: some View {
        let label: String
        let color: Color
        if model.sniOrphanedHosts {
            label = "异常残留"
            color = .orange
        } else if !model.sniAuthorized {
            label = "未授权"
            color = .secondary
        } else if model.sniEnabled {
            label = "已开启"
            color = .green
        } else {
            label = "已关闭"
            color = .secondary
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption2)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundColor(color == .secondary ? .secondary : color)
        .fixedSize()
    }

    // 4. 代理设置卡片（输入框充满整行 + 两列对齐开关网格）
    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("代理设置")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                if model.isSettingsDirty {
                    Text("未保存")
                        .font(.caption2)
                        .fontWeight(.medium)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                        .foregroundColor(.orange)
                }
                Spacer()
                Button("打开配置") {
                    model.revealConfig()
                }
                if model.isSettingsDirty {
                    Button("保存") {
                        model.saveSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy("save"))
                } else {
                    Button("保存") {
                        model.saveSettings()
                    }
                    .disabled(model.isBusy("save"))
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text("地址")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    TextField("127.0.0.1", text: $model.host)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity)
                }
                HStack(spacing: 6) {
                    Text("端口")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    TextField("7897", text: $model.port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 82)
                }
                HStack(spacing: 6) {
                    Text("协议")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Picker("", selection: $model.proxyType) {
                        Text("auto").tag("auto")
                        Text("socks5").tag("socks5")
                        Text("http").tag("http")
                        Text("mixed").tag("mixed")
                    }
                    .labelsHidden()
                    .frame(width: 96)
                }
            }
            .frame(maxWidth: .infinity)

            if !model.settingsError.isEmpty {
                Text(model.settingsError)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Divider()

            LazyVGrid(columns: toggleColumns, alignment: .leading, spacing: 6) {
                Toggle("禁用 QUIC（防 UDP 绕过）", isOn: $model.disableQuic)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("向 Antigravity 注入 --disable-quic，使 HTTP/3 回落 TCP 走代理")

                Toggle("更新重启看护（自动恢复代理）", isOn: $model.updateWatchdog)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("应用内更新重启若丢失代理环境，自动结束新实例并用代理重开")

                Toggle("禁用钥匙串弹窗（Antigravity）", isOn: $model.keychainFlags)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("注入 --use-mock-keychain --password-store=basic 避免重复授权弹窗")

                Toggle("代理不可达时直连兜底", isOn: $model.directFallback)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("本地代理端口不可达时允许自动降级为直连启动")

                Toggle("禁用应用内更新（Antigravity）", isOn: $model.disableUpdater)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("设置 ELECTRON_NO_UPDATER=1，防止应用自动后台下载更新")

                Toggle("退出 GUI 时自动还原 443 通道", isOn: $model.autoDisableSniOnQuit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("退出 Antigravity Proxy 时免密关闭 443 透传并清除 /etc/hosts 标记块")
            }
            .font(.caption)
        }
        .cardStyle()
    }

    // 5. 远端 SSH 隧道卡片（多隧道：逐条编辑、逐条操作；保存/守护为全局）
    private var tunnelSection: some View {
        let tunnelBusy = model.isTunnelBusy

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("远端 SSH 隧道")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                tunnelSummaryBadge
                if model.isTunnelDirty {
                    Text("未保存")
                        .font(.caption2)
                        .fontWeight(.medium)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                        .foregroundColor(.orange)
                }
                if tunnelBusy {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 14, height: 14)
                }
                Spacer(minLength: 8)
                Text("每条隧道一条独立 ssh 连接：远端 127.0.0.1 → 本机代理")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 6) {
                Button("添加 SSH 隧道") {
                    model.addTunnelRow()
                }
                .disabled(model.isBusy("tunnel-save"))
                .help("在列表末尾追加一条空白隧道，填写后点「保存全部」")

                if model.isTunnelDirty {
                    Button("保存全部") {
                        model.saveTunnelSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy("tunnel-save"))
                } else {
                    Button("保存全部") {
                        model.saveTunnelSettings()
                    }
                    .disabled(model.isBusy("tunnel-save") || model.tunnelRows.isEmpty)
                }

                Button("刷新") {
                    model.refreshTunnelList()
                    model.refreshTunnelStatus()
                }
                .disabled(tunnelBusy)

                Spacer(minLength: 4)

            }
            .controlSize(.small)

            if model.tunnelRows.isEmpty {
                Text("尚未配置隧道。点「添加 SSH 隧道」新建一条，填写服务器与用户名后点「保存全部」。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach($model.tunnelRows) { rowBinding in
                    tunnelRowView(rowBinding)
                }
            }

            if !model.tunnelError.isEmpty {
                Text(model.tunnelError)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            DisclosureGroup(isExpanded: $model.tunnelOutputExpanded) {
                ScrollView {
                    Text(model.tunnelOutput.isEmpty ? "（暂无输出）" : model.tunnelOutput)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(model.tunnelOutputFailed ? Color.red : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .textSelection(.enabled)
                }
                .frame(minHeight: 96, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(model.tunnelOutputFailed ? Color.red.opacity(0.55) : Color.primary.opacity(0.12),
                                lineWidth: 0.75)
                )
                .padding(.top, 4)
            } label: {
                Text(model.tunnelOutputFailed ? "命令输出（失败）" : "命令输出")
                    .font(.caption)
                    .foregroundColor(model.tunnelOutputFailed ? .red : .secondary)
            }
        }
        .cardStyle()
    }
    // 单条隧道行：第一行是启用开关 + 名称/服务器/端口/用户，第二行是逐条操作与状态
    private func tunnelRowView(_ row: Binding<TunnelRow>) -> some View {
        let value = row.wrappedValue
        let rowBusy = model.isTunnelRowBusy(value.id)
        let hostEmpty = value.host.trimmingCharacters(in: .whitespaces).isEmpty
        let userEmpty = value.user.trimmingCharacters(in: .whitespaces).isEmpty
        let canRun = !hostEmpty && !userEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if !model.tunnelRowIsSaved(value) {
                    Text("未保存")
                        .font(.caption2)
                        .fontWeight(.medium)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                        .foregroundColor(.orange)
                        .fixedSize()
                }

                tunnelRowNameField(row)
                tunnelRowHostField(row)
                    .disabled(value.isOnline)
                    .help(value.isOnline ? "运行中不可修改服务器，请先停止" : "SSH 服务器地址")
                tunnelRowPortField(row)
                    .disabled(value.isOnline)
                tunnelRowUserField(row)
                    .disabled(value.isOnline)
            }

            HStack(spacing: 6) {
                tunnelRowButton(value.isOnline ? "停止" : "启动",
                                disabled: rowBusy || (!value.isOnline && !canRun),
                                prominent: !value.isOnline,
                                help: value.isOnline ? "tunnel stop <id>（停止后挂起，自动重连不再拉起）" : (value.paused ? "已挂起：点击手动恢复（tunnel start <id>）" : "tunnel start <id>")) {
                    if value.isOnline { model.tunnelStop(value) } else { model.tunnelStart(value) }
                }
                tunnelRowButton("自检", disabled: rowBusy || !canRun || !value.isOnline,
                                help: "tunnel check <id>：4 项自检，退出码非 0 只在输出区标红") { model.tunnelCheck(value) }
                tunnelRowButton(value.remoteEnv == .present ? "移除远端环境" : "注入远端环境",
                                disabled: rowBusy || !canRun || !value.isOnline,
                                help: value.remoteEnv == .present
                                    ? "tunnel remote uninstall <id>：仅删除远端 ~/.profile 代理块"
                                    : "tunnel remote install <id>：在远端 ~/.profile 写入代理块") {
                    if value.remoteEnv == .present { model.tunnelRemoteUninstall(value) } else { model.tunnelRemoteInstall(value) }
                }
                tunnelRowButton("配置密钥", disabled: rowBusy || !canRun,
                                help: "在终端执行 ssh-copy-id，密码只在终端输入") { model.configureSshKey(value) }
                tunnelRowButton("保存", disabled: rowBusy || model.isBusy("tunnel-save"),
                                help: "只保存这一条隧道（写回 tunnels 数组）") { model.saveTunnelRow(value.id) }
                tunnelRowButton("删除", disabled: rowBusy || model.isBusy("tunnel-save"),
                                help: "在线时先 tunnel stop <id>，再从列表移除并保存") { model.deleteTunnelRow(value.id) }

                Spacer(minLength: 4)

                tunnelStateBadge(value)
                tunnelRemoteEnvBadge(value)

                Toggle("自动重连", isOn: row.autoReconnect)
                    .font(.caption)
                    .controlSize(.mini)
                    .help("开启后 30 秒定时任务对该隧道调用 tunnel ensure（幂等，仅未在线时拉起）")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func tunnelRowButton(
        _ title: String,
        disabled: Bool,
        prominent: Bool = false,
        help: String = "",
        action: @escaping () -> Void
    ) -> some View {
        Group {
            if prominent {
                Button(title, action: action)
                    .buttonStyle(.borderedProminent)
            } else {
                Button(title, action: action)
            }
        }
        .controlSize(.small)
        .disabled(disabled)
        .help(help)
    }

    private func tunnelRowLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize()
    }

    private func tunnelRowNameField(_ row: Binding<TunnelRow>) -> some View {
        HStack(spacing: 4) {
            tunnelRowLabel("名称")
            TextField("可选", text: row.name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 104)
        }
    }

    private func tunnelRowHostField(_ row: Binding<TunnelRow>) -> some View {
        HStack(spacing: 4) {
            tunnelRowLabel("服务器")
            TextField("IP / 域名", text: row.host)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    private func tunnelRowPortField(_ row: Binding<TunnelRow>) -> some View {
        HStack(spacing: 4) {
            tunnelRowLabel("端口")
            TextField("22", text: row.port)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 52)
        }
    }

    private func tunnelRowUserField(_ row: Binding<TunnelRow>) -> some View {
        HStack(spacing: 4) {
            tunnelRowLabel("用户")
            TextField("用户名", text: row.user)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 88)
        }
    }

    private var tunnelSummaryBadge: some View {
        let online = model.tunnelOnlineCount
        let total = model.tunnelRows.count
        let color: Color = total == 0 ? .secondary : (online == total ? .green : (online > 0 ? .orange : .secondary))
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(model.tunnelSummaryLabel)
                .font(.caption2)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundColor(color == .secondary ? .secondary : color)
        .fixedSize()
    }

    private func tunnelStateBadge(_ row: TunnelRow) -> some View {
        let color: Color = row.isOnline ? .green : (row.paused ? .orange : .secondary)
        let label = row.isOnline ? "在线" : (row.paused ? "已暂停" : "未运行")
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundColor(color)
        .fixedSize()
        .help(row.paused ? "已手动停止：自动重连不会拉起，点「启动」恢复" : "\(row.targetLabel) · \(row.forwardLabel)")
    }

    private func tunnelRemoteEnvBadge(_ row: TunnelRow) -> some View {
        let color = row.remoteEnv.badgeColor
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text("远端环境 \(row.remoteEnv.label)")
                .font(.caption2)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundColor(row.remoteEnv == .unknown ? .secondary : color)
        .fixedSize()
        .help("注入/移除远端环境只影响该隧道的远端 ~/.profile 代理块")
    }

    // 6. 诊断与输出卡片（默认折叠，展开时最高 200，避免首屏滚动）
    private var doctorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("诊断与输出")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                if model.isAnyDiagnosticBusy {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 14, height: 14)
                }
                Spacer()
                Button("出口 IP") {
                    model.checkExitIP()
                }
                .disabled(model.isBusy("ip"))

                Button("体检 (doctor)") {
                    model.runDoctor()
                }
                .disabled(model.isBusy("doctor"))

                Button("复制") {
                    model.copyOutput()
                }
                .disabled(model.outputText.isEmpty)

                Button("清空") {
                    model.outputText = ""
                }
                .disabled(model.outputText.isEmpty)
            }

            DisclosureGroup(isExpanded: $model.doctorOutputExpanded) {
                ScrollView {
                    Text(model.outputText.isEmpty ? " " : model.outputText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .textSelection(.enabled)
                }
                .frame(minHeight: 90, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
                .padding(.top, 4)
            } label: {
                Text(model.doctorOutputExpanded ? "收起诊断输出" : "展开诊断输出")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .cardStyle()
    }

    // 7. 底部状态提示与日志入口
    private var footerSection: some View {
        HStack(alignment: .center) {
            Text("关闭窗口仅收起到右上角菜单栏 · 修改设置后请重启对应应用生效")
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer()
            Button("打开日志目录") {
                model.openLogsDir()
            }
            .font(.caption2)
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity)
    }
}

// ---------- AppKit 引导：主窗口 + 常驻菜单栏 ----------
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model = AppModel()
    var window: NSWindow?
    var statusItem: NSStatusItem?
    private var updateProgressWindow: UpdateProgressWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 685),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Antigravity Proxy"
        win.minSize = NSSize(width: 640, height: 640)
        win.maxSize = NSSize(width: 1000, height: 1080)
        win.contentView = NSHostingView(rootView: ContentView(model: model))
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win

        applyDockIcon()
        setupMainMenu()
        setupStatusItem()
        model.startup()
        presentDisclaimerIfNeeded()
    }

    func applyDockIcon() {
        if let icon = AppIconLoader.loadDockIcon() {
            NSApp.applicationIconImage = icon
            NSApp.dockTile.display()
        }
    }

    // macOS 顶部菜单栏（应用菜单 / 编辑菜单），手动创建的 NSApplication 默认没有主菜单
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "Antigravity Proxy")
        let about = NSMenuItem(title: "应用信息…", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        let license = NSMenuItem(title: "协议信息（BSD-2-Clause）…", action: #selector(showLicense), keyEquivalent: "")
        license.target = self
        appMenu.addItem(license)
        let disclaimer = NSMenuItem(title: "免责声明…", action: #selector(showDisclaimerMenu), keyEquivalent: "")
        disclaimer.target = self
        appMenu.addItem(disclaimer)
        let update = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdatesAction), keyEquivalent: "")
        update.target = self
        appMenu.addItem(update)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Antigravity Proxy", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Antigravity Proxy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "打开主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = AppIconLoader.makeStatusBarIcon() {
            item.button?.image = img
        } else if let img = NSImage(systemSymbolName: "arrow.triangle.swap", accessibilityDescription: "Antigravity Proxy") {
            img.isTemplate = true
            item.button?.image = img
        } else {
            item.button?.title = "AGP"
        }
        item.button?.toolTip = "Antigravity Proxy（点击打开菜单）"
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        // 先放最小可用项，保证即使 delegate 回调异常菜单也不为空；打开时再整体重建
        let showItem = NSMenuItem(title: "打开主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 GUI", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    private func menuIcon(from source: NSImage) -> NSImage {
        let copy = (source.copy() as? NSImage) ?? source
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        model.refreshApps()
        model.refreshSniStatus()
        menu.removeAllItems()

        let showItem = NSMenuItem(title: "打开主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let statusSummary = NSMenuItem(title: "状态: \(model.statusLine)", action: nil, keyEquivalent: "")
        statusSummary.isEnabled = false
        menu.addItem(statusSummary)

        menu.addItem(.separator())
        addAppItems(menu: menu, info: model.desktopApp)
        menu.addItem(.separator())
        addAppItems(menu: menu, info: model.geminiApp)
        menu.addItem(.separator())

        let doctorItem = NSMenuItem(title: "体检 (doctor)", action: #selector(runDoctorAction), keyEquivalent: "")
        doctorItem.target = self
        menu.addItem(doctorItem)

        let ipItem = NSMenuItem(title: "检查出口 IP", action: #selector(checkIPAction), keyEquivalent: "")
        ipItem.target = self
        menu.addItem(ipItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: "应用信息（v\(AGP_VERSION)）…", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let licenseItem = NSMenuItem(title: "协议信息（BSD-2-Clause）…", action: #selector(showLicense), keyEquivalent: "")
        licenseItem.target = self
        menu.addItem(licenseItem)

        let disclaimerItem = NSMenuItem(title: "免责声明…", action: #selector(showDisclaimerMenu), keyEquivalent: "")
        disclaimerItem.target = self
        menu.addItem(disclaimerItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdatesAction), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 GUI", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addAppItems(menu: NSMenu, info: AppTargetInfo) {
        let header = NSMenuItem(title: "\(info.title)（\(info.runState.label)）", action: nil, keyEquivalent: "")
        header.image = menuIcon(from: info.icon)
        header.isEnabled = false
        menu.addItem(header)

        switch info.runState {
        case .notInstalled:
            break
        case .stopped:
            let launch = NSMenuItem(title: "  代理启动", action: #selector(launchAppAction(_:)), keyEquivalent: "")
            launch.target = self
            launch.representedObject = info.target
            menu.addItem(launch)
        case .runningDirect:
            let restart = NSMenuItem(title: "  切回代理（退出并重开）", action: #selector(restartAppAction(_:)), keyEquivalent: "")
            restart.target = self
            restart.representedObject = info.target
            menu.addItem(restart)
            let stop = NSMenuItem(title: "  退出应用", action: #selector(stopAppAction(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = info.target
            menu.addItem(stop)
        case .runningProxied:
            let restart = NSMenuItem(title: "  重启代理", action: #selector(restartAppAction(_:)), keyEquivalent: "")
            restart.target = self
            restart.representedObject = info.target
            menu.addItem(restart)
            let stop = NSMenuItem(title: "  退出应用", action: #selector(stopAppAction(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = info.target
            menu.addItem(stop)
        }

        if info.target == "gemini" {
            let sniTitle: String
            let sniAction: Selector
            let sniState: NSControl.StateValue
            if model.sniOrphanedHosts {
                sniTitle = "  443 OAuth 通道：异常残留（点击还原）"
                sniAction = #selector(restoreSniAction)
                sniState = .mixed
            } else if !model.sniAuthorized {
                sniTitle = "  443 OAuth 通道：未授权（点击授权开启）"
                sniAction = #selector(installSniAction)
                sniState = .off
            } else if model.sniNeedsUpdate {
                sniTitle = "  443 OAuth 通道：有新版本（点击更新助手）"
                sniAction = #selector(updateSniAction)
                sniState = .mixed
            } else if model.sniEnabled {
                sniTitle = "  443 OAuth 通道：已开启（点击免密关闭）"
                sniAction = #selector(toggleSniOffAction)
                sniState = .on
            } else {
                sniTitle = "  443 OAuth 通道：已关闭（点击免密开启）"
                sniAction = #selector(toggleSniOnAction)
                sniState = .off
            }
            let sniItem = NSMenuItem(title: sniTitle, action: sniAction, keyEquivalent: "")
            sniItem.target = self
            sniItem.state = sniState
            sniItem.isEnabled = !model.isBusy("sni")
            menu.addItem(sniItem)
        }
    }

    @objc func installSniAction() {
        model.installAndEnableSni()
    }

    @objc func updateSniAction() {
        model.updateSniHelper()
    }

    @objc func toggleSniOnAction() {
        model.toggleSni(true)
    }

    @objc func toggleSniOffAction() {
        model.toggleSni(false)
    }

    @objc func restoreSniAction() {
        model.restoreOrphanedSni()
    }

    @objc func launchAppAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String else { return }
        model.launchApp(target)
    }

    @objc func restartAppAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String else { return }
        model.restartWithProxy(target)
    }

    @objc func stopAppAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String else { return }
        model.stopApp(target)
    }

    @objc func runDoctorAction() {
        showMainWindow()
        model.runDoctor()
    }

    @objc func checkIPAction() {
        showMainWindow()
        model.checkExitIP()
    }

    @objc func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        applyDockIcon()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.refreshAll()
    }

    // ---------- 免责声明 / 应用信息 / 协议 / 更新 ----------
    static let disclaimerText = """
    本工具仅用于在你自己的设备上为 AI 桌面应用配置本地代理与远端 SSH 隧道：不提供任何代理线路，不修改应用本体，也不替代任何官方客户端。

    关于 443 端口与管理员授权（重要）
    Gemini 的 OAuth 443 透传通道需要在 /etc/hosts 写入回环映射、在 /usr/local 安装助手进程，并写入 sudoers 白名单以便免密启停。启用该通道时，系统会要求你输入管理员密码。是否执行、执行后的任何后果（包括但不限于系统改动、网络行为与合规风险）由你自行决定并承担；如不接受，请不要启用该通道。

    其他风险
    代理与隧道会改变应用的网络出口，可能影响账号安全策略与所在地区法律法规；请自行评估并遵守 Antigravity / Gemini / Google 的服务条款以及当地法律。

    本软件按 BSD-2-Clause 许可“按原样”提供，不附带任何担保。
    """

    private var userConfigPath: String { AGP.configPath() }

    private var disclaimerAccepted: Bool {
        let cfg = AGPConfig.loadDict(path: userConfigPath)
        let ui = AGPConfig.nested(cfg, "ui")
        return ui["disclaimer_accepted"] as? Bool ?? false
    }

    private func markDisclaimerAccepted() {
        let path = userConfigPath
        var cfg = AGPConfig.loadDict(path: path)
        var ui = AGPConfig.nested(cfg, "ui")
        ui["disclaimer_accepted"] = true
        cfg["ui"] = ui
        _ = AGPConfig.saveDict(cfg, path: path)
    }

    private func presentDisclaimerIfNeeded() {
        guard !disclaimerAccepted else { return }
        showDisclaimer(interactive: true)
    }

    private func showDisclaimer(interactive: Bool) {
        let alert = NSAlert()
        alert.messageText = "使用前须知与免责声明"
        alert.informativeText = AppDelegate.disclaimerText
        alert.alertStyle = .warning
        if interactive {
            alert.addButton(withTitle: "已阅读并同意")
            alert.addButton(withTitle: "不同意并退出")
            if alert.runModal() == .alertFirstButtonReturn {
                markDisclaimerAccepted()
            } else {
                NSApp.terminate(nil)
            }
        } else {
            alert.addButton(withTitle: "我知道了")
            alert.runModal()
        }
    }

    @objc func showDisclaimerMenu() {
        showDisclaimer(interactive: false)
    }

    @objc func showAbout() {
        let credits = NSMutableAttributedString(string:
            "基于 yuaotian/antigravity-proxy（Windows 原版）与 OpsinTech/AntigravityProxyLauncher 的思路重写，\nBSD-2-Clause License\n\nhttps://github.com/\(AGPUpdateChecker.repo)")
        credits.addAttribute(.font, value: NSFont.systemFont(ofSize: 11), range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Antigravity Proxy",
            .applicationVersion: AGP_VERSION,
            .credits: credits,
            .applicationIcon: NSApp.applicationIconImage as Any
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showLicense() {
        var path = Bundle.main.bundlePath + "/Contents/Resources/LICENSE.txt"
        if !FileManager.default.fileExists(atPath: path) {
            path = AGPRoot.root + "/LICENSE"
        }
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return
        }
        let a = NSAlert()
        a.messageText = "BSD-2-Clause License"
        a.informativeText = "许可证未随应用附带，可在仓库 LICENSE 文件查看。"
        a.runModal()
    }

    @objc func checkForUpdatesAction() {
        let current = AGP_VERSION
        AGPUpdateChecker.fetchLatest { [weak self] result in
            guard self != nil else { return }
            switch result {
            case .failure(let err):
                let a = NSAlert()
                a.messageText = "检查更新失败"
                a.informativeText = err.localizedDescription
                a.runModal()
            case .success(let fetched):
                // 调试入口：AGP_UPDATE_TEST=1 时把任何已发布版本当作“新版本”，用于演示进度窗口
                var info = fetched
                if ProcessInfo.processInfo.environment["AGP_UPDATE_TEST"] == "1" {
                    info = AGPUpdateChecker.ReleaseInfo(
                        tag: "v9.9.9", version: "9.9.9",
                        zipURL: fetched.zipURL, htmlURL: fetched.htmlURL)
                }
                guard AGPUpdateChecker.isNewer(info.version, than: current) else {
                    let a = NSAlert()
                    a.messageText = "已是最新版本"
                    a.informativeText = "当前 v\(current)，GitHub 最新 \(info.tag)。"
                    a.runModal()
                    return
                }
                guard let zip = info.zipURL else {
                    let a = NSAlert()
                    a.messageText = "发现新版本 \(info.tag)"
                    a.informativeText = "该 Release 没有 .zip 附件，无法应用内更新。"
                    a.addButton(withTitle: "打开发布页")
                    a.addButton(withTitle: "取消")
                    if a.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(info.htmlURL ?? URL(string: "https://github.com/\(AGPUpdateChecker.repo)/releases")!)
                    }
                    return
                }
                let confirm = NSAlert()
                confirm.messageText = "发现新版本 \(info.tag)"
                confirm.informativeText = "当前 v\(current)。下载并原位替换应用，完成后重启生效。"
                confirm.addButton(withTitle: "更新并重启")
                confirm.addButton(withTitle: "稍后")
                guard confirm.runModal() == .alertFirstButtonReturn else { return }
                let progress = UpdateProgressWindowController(
                    versionText: "当前 v\(current) → 新版本 \(info.tag)",
                    onRestart: { [weak self] in
                        self?.model.disableSniSynchronouslyIfNeeded()
                        AGPUpdateChecker.relaunch()
                    },
                    onClose: { }
                )
                self?.updateProgressWindow = progress
                progress.show()
                progress.start(zipURL: zip)
            }
        }
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    // 关闭窗口 = 收起到状态栏（不退出进程、不结束代理中的应用）
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        model.disableSniSynchronouslyIfNeeded()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
delegate.applyDockIcon()
app.activate(ignoringOtherApps: true)
app.run()
