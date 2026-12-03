import SwiftUI
import AppKit

// 应用内更新的进度窗口：下载（确定进度）+ 安装（阶段进度）
final class UpdateProgressModel: ObservableObject {
    enum Phase {
        case downloading
        case installing
        case done
        case failed
    }

    @Published var phase: Phase = .downloading
    @Published var versionText: String = ""
    @Published var downloadProgress: Double = 0
    @Published var installProgress: Double = 0
    @Published var installStage: String = "等待下载完成"
    @Published var detail: String = ""
    @Published var errorText: String?

    var canClose: Bool { phase == .done || phase == .failed }
}

struct UpdateProgressView: View {
    @ObservedObject var model: UpdateProgressModel
    var onRestart: () -> Void
    var onClose: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(.headline)
            Text(model.versionText)
                .font(.subheadline)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("下载")
                    Spacer()
                    Text(model.phase == .downloading ? "\(Int(model.downloadProgress * 100))%" : "100%")
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
                ProgressView(value: model.downloadProgress)
                    .progressViewStyle(.linear)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("安装")
                    Spacer()
                    Text(model.installStage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ProgressView(value: model.installProgress)
                    .progressViewStyle(.linear)
            }

            if let error = model.errorText {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.detail.isEmpty {
                Text(model.detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if model.phase == .downloading {
                    Button("取消下载", action: onCancel)
                } else if model.phase == .installing {
                    ProgressView().controlSize(.small)
                } else if model.phase == .done {
                    Button("立即重启", action: onRestart)
                        .keyboardShortcut(.defaultAction)
                    Button("稍后", action: onClose)
                } else {
                    Button("关闭", action: onClose)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var titleText: String {
        switch model.phase {
        case .downloading: return "正在下载更新"
        case .installing: return "正在安装更新"
        case .done: return "更新完成"
        case .failed: return "更新失败"
        }
    }
}

final class UpdateProgressWindowController {
    private(set) var window: NSWindow!
    private let model = UpdateProgressModel()
    private var downloader: AGPDownloader?
    private var onRestart: (() -> Void)?
    private var onClose: (() -> Void)?

    init(versionText: String, onRestart: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onRestart = onRestart
        self.onClose = onClose
        model.versionText = versionText

        let view = UpdateProgressView(
            model: model,
            onRestart: { [weak self] in self?.handleRestart() },
            onClose: { [weak self] in self?.handleClose() },
            onCancel: { [weak self] in self?.cancelDownload() }
        )
        let hosting = NSHostingView(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 260),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.title = "Antigravity Proxy 更新"
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.center()
        self.window = win
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handleRestart() {
        window.close()
        onRestart?()
    }

    private func handleClose() {
        window.close()
        onClose?()
    }

    private func cancelDownload() {
        downloader?.cancel()
        model.phase = .failed
        model.errorText = "已取消下载"
    }

    // 开始下载 + 安装；失败在窗口内展示
    func start(zipURL: URL) {
        model.phase = .downloading
        model.detail = "连接 GitHub…"
        let d = AGPDownloader()
        downloader = d
        d.onProgress = { [weak self] p in
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.downloadProgress = p
                self.model.detail = String(format: "已下载 %.1f%%", p * 100)
            }
        }
        d.start(zipURL) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                self.model.phase = .failed
                self.model.errorText = err.localizedDescription
            case .success(let zip):
                self.model.downloadProgress = 1
                self.model.phase = .installing
                self.model.installStage = "解压中"
                self.model.installProgress = 0.05
                self.model.detail = "准备替换应用…"
                AGPUpdateChecker.install(from: zip, phase: { [weak self] stage, progress in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.model.installStage = stage
                        self.model.installProgress = progress
                    }
                }) { [weak self] r2 in
                    guard let self else { return }
                    switch r2 {
                    case .failure(let err):
                        self.model.phase = .failed
                        self.model.errorText = err.localizedDescription
                    case .success:
                        self.model.phase = .done
                        self.model.installProgress = 1
                        self.model.installStage = "完成"
                        self.model.detail = "新版本已就位，重启应用后生效。"
                    }
                }
            }
        }
    }
}
