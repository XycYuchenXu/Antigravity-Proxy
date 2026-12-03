import AppKit
import Foundation

// 应用内更新：检查 GitHub Release → 下载 zip → 原位替换 app → 重启生效
enum AGPUpdateError: LocalizedError {
    case network(String)
    case noRelease
    case notWritable(String)
    case install(String)

    var errorDescription: String? {
        switch self {
        case .network(let m): return "无法访问 GitHub：\(m)"
        case .noRelease: return "仓库还没有发布 Release（或仓库为私有）。发布 Release 后即可应用内更新。"
        case .notWritable(let p): return "没有写入权限：\(p)。若安装在 /Applications，请用有权限的账户运行。"
        case .install(let m): return "更新安装失败：\(m)"
        }
    }
}

final class AGPUpdateChecker {
    static let repo = ProcessInfo.processInfo.environment["AGP_UPDATE_REPO"] ?? "XycYuchenXu/Antigravity-Proxy"
    static var currentVersion: String { AGP_VERSION }

    struct ReleaseInfo {
        let tag: String
        let version: String
        let zipURL: URL?
        let htmlURL: URL?
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                .split(separator: "-").first.map(String.init)?
                .split(separator: ".").compactMap { Int($0) } ?? []
        }
        let a = parts(remote), b = parts(local)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // API 被限流时的兜底：跟随 github.com/<repo>/releases/latest 的跳转拿 tag（无需令牌、不受 API 限流）
    private static func fetchViaRedirect(completion: @escaping (Result<ReleaseInfo, Error>) -> Void) {
        // GitHub CDN 会按 URL 缓存 /releases/latest 的跳转，加时间戳避免拿到旧 tag
        let stamp = Int(Date().timeIntervalSince1970)
        guard let url = URL(string: "https://github.com/\(repo)/releases/latest?ts=\(stamp)") else {
            completion(.failure(AGPUpdateError.network("URL 无效"))); return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let finish: (Result<ReleaseInfo, Error>) -> Void = { r in DispatchQueue.main.async { completion(r) } }
            if let err = err { finish(.failure(AGPUpdateError.network(err.localizedDescription))); return }
            guard let final = resp?.url, final.path.contains("/releases/tag/") else {
                finish(.failure(AGPUpdateError.network("无法解析 GitHub 跳转"))); return
            }
            let tag = final.lastPathComponent
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard !version.isEmpty else {
                finish(.failure(AGPUpdateError.network("无法解析版本号"))); return
            }
            let zip = URL(string: "https://github.com/\(repo)/releases/download/\(tag)/Antigravity-Proxy-\(version).zip")
            finish(.success(ReleaseInfo(tag: tag, version: version, zipURL: zip, htmlURL: URL(string: "https://github.com/\(repo)/releases/tag/\(tag)"))))
        }.resume()
    }

    static func fetchLatest(completion: @escaping (Result<ReleaseInfo, Error>) -> Void) {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            completion(.failure(AGPUpdateError.network("URL 无效"))); return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let finish: (Result<ReleaseInfo, Error>) -> Void = { r in
                DispatchQueue.main.async { completion(r) }
            }
            if let err = err {
                fetchViaRedirect { r in
                    if case .failure = r {
                        DispatchQueue.main.async { completion(.failure(AGPUpdateError.network(err.localizedDescription))) }
                    } else {
                        completion(r)
                    }
                }
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                fetchViaRedirect(completion: completion); return
            }
            if http.statusCode == 404 { finish(.failure(AGPUpdateError.noRelease)); return }
            if http.statusCode == 403 {
                fetchViaRedirect(completion: completion)
                return
            }
            guard http.statusCode == 200, let data = data else {
                finish(.failure(AGPUpdateError.network("HTTP \(http.statusCode)"))); return
            }
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                finish(.failure(AGPUpdateError.network("响应格式异常"))); return
            }
            var zip: URL?
            var html: URL?
            if let h = obj["html_url"] as? String { html = URL(string: h) }
            for a in (obj["assets"] as? [[String: Any]] ?? []) {
                guard let n = a["name"] as? String, n.lowercased().hasSuffix(".zip"),
                      let u = a["browser_download_url"] as? String else { continue }
                zip = URL(string: u)
                break
            }
            finish(.success(ReleaseInfo(tag: tag, version: tag, zipURL: zip, htmlURL: html)))
        }.resume()
    }

    static func download(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        URLSession.shared.downloadTask(with: url) { tmp, resp, err in
            let finish: (Result<URL, Error>) -> Void = { r in DispatchQueue.main.async { completion(r) } }
            if let err = err { finish(.failure(AGPUpdateError.network(err.localizedDescription))); return }
            guard let tmp = tmp else { finish(.failure(AGPUpdateError.network("下载失败"))); return }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("agp-update-\(UUID().uuidString).zip")
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                finish(.success(dest))
            } catch {
                finish(.failure(AGPUpdateError.install(error.localizedDescription)))
            }
        }.resume()
    }

    static func install(from zip: URL,
                        phase: ((String, Double) -> Void)? = nil,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let finish: (Result<Void, Error>) -> Void = { r in DispatchQueue.main.async { completion(r) } }
            var cleanup: [URL] = [zip]
            do {
                let work = FileManager.default.temporaryDirectory
                    .appendingPathComponent("agp-update-\(UUID().uuidString)")
                cleanup.append(work)
                try? FileManager.default.removeItem(at: work)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zip.path, work.path]
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else {
                    throw AGPUpdateError.install("解压失败（ditto 退出码 \(unzip.terminationStatus)）")
                }
                let items = try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
                guard let newApp = items.first(where: { $0.pathExtension == "app" }) else {
                    throw AGPUpdateError.install("压缩包里没有 .app")
                }
                phase?("替换应用", 0.6)
                let target = URL(fileURLWithPath: Bundle.main.bundlePath)
                let parent = target.deletingLastPathComponent()
                guard FileManager.default.isWritableFile(atPath: parent.path) else {
                    throw AGPUpdateError.notWritable(parent.path)
                }
                let backup = parent.appendingPathComponent(".agp-backup-\(Int(Date().timeIntervalSince1970)).app")
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.moveItem(at: target, to: backup)
                do {
                    try FileManager.default.moveItem(at: newApp, to: target)
                } catch {
                    try? FileManager.default.moveItem(at: backup, to: target)
                    throw AGPUpdateError.install(error.localizedDescription)
                }
                try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.removeItem(at: work)
                try? FileManager.default.removeItem(at: zip)
                phase?("清理完成", 1.0)
                finish(.success(()))
            } catch {
                // 失败/中断时不留下下载包与解压目录
                for u in cleanup { try? FileManager.default.removeItem(at: u) }
                finish(.failure(error))
            }
        }
    }

    // 兜底清理：启动时删除超过 1 小时的更新临时文件与替换备份
    static func cleanupStaleArtifacts() {
        let fm = FileManager.default
        let ttl: TimeInterval = 3600
        let now = Date()
        func purge(_ dir: URL, prefix: String) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            for u in items where u.lastPathComponent.hasPrefix(prefix) {
                let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                if now.timeIntervalSince(m) > ttl { try? fm.removeItem(at: u) }
            }
        }
        purge(fm.temporaryDirectory, prefix: "agp-update-")
        let parent = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent()
        purge(parent, prefix: ".agp-backup-")
    }

    static func relaunch() {
        let target = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", target]
        try? p.run()
        // 先走正常退出；若被阻塞（例如处于 accessory 状态），1.8s 后强制结束旧进程，
        // 避免旧版本以“app is running in the background”留在 Dock
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSApp.terminate(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            exit(0)
        }
    }
}

// 带进度的下载器（URLSession delegate 回调 URLSessionDownloadDelegate）
final class AGPDownloader: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((Double) -> Void)?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?

    func start(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        self.completion = completion
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 120
        let t = session!.downloadTask(with: req)
        task = t
        t.resume()
    }

    func cancel() {
        task?.cancel()
        finish(.failure(AGPUpdateError.network("已取消")))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("agp-update-\(UUID().uuidString).zip")
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            finish(.success(dest))
        } catch {
            finish(.failure(AGPUpdateError.install(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            finish(.failure(AGPUpdateError.network(error.localizedDescription)))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let c = completion
        completion = nil
        session?.finishTasksAndInvalidate()
        session = nil
        DispatchQueue.main.async { c?(result) }
    }
}
