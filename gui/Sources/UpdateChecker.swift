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

    // 私有仓库需要凭据：优先环境变量，其次本机 gh CLI 的登录令牌
    static func authToken() -> String? {
        let env = ProcessInfo.processInfo.environment
        for key in ["AGP_UPDATE_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
            if let v = env[key], !v.isEmpty { return v }
        }
        let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            if let token = tokenFromGh(path) { return token }
        }
        if let which = ProcessInfo.processInfo.environment["PATH"], !which.isEmpty,
           let token = tokenFromGh("gh") {
            return token
        }
        return nil
    }

    private static func tokenFromGh(_ executable: String) -> String? {
        let p = Process()
        if executable.contains("/") {
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = ["auth", "token"]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["gh", "auth", "token"]
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    static func fetchLatest(completion: @escaping (Result<ReleaseInfo, Error>) -> Void) {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            completion(.failure(AGPUpdateError.network("URL 无效"))); return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token = authToken() {
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let finish: (Result<ReleaseInfo, Error>) -> Void = { r in
                DispatchQueue.main.async { completion(r) }
            }
            if let err = err { finish(.failure(AGPUpdateError.network(err.localizedDescription))); return }
            guard let http = resp as? HTTPURLResponse else {
                finish(.failure(AGPUpdateError.network("无响应"))); return
            }
            if http.statusCode == 404 { finish(.failure(AGPUpdateError.noRelease)); return }
            if http.statusCode == 403 {
                finish(.failure(AGPUpdateError.network("HTTP 403（私有仓库需登录令牌：设置 GH_TOKEN 或安装 gh 并登录，或改用公开仓库）")))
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

    static func install(from zip: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let finish: (Result<Void, Error>) -> Void = { r in DispatchQueue.main.async { completion(r) } }
            do {
                let work = FileManager.default.temporaryDirectory
                    .appendingPathComponent("agp-update-\(UUID().uuidString)")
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
                finish(.success(()))
            } catch {
                finish(.failure(error))
            }
        }
    }

    static func relaunch() {
        let target = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", target]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            NSApp.terminate(nil)
        }
    }
}
