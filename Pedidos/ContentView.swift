import SwiftUI
import WebKit
import UIKit
import AudioToolbox
import Vision
import PhotosUI
import AVFoundation

struct ContentView: View {
    var body: some View {
        WebContainer()
            .background(Color(red: 0.231, green: 0.180, blue: 0.165))
    }
}

/// 数据目录: 应用的 Documents/订货单 （在“文件”App 里可见，UIFileSharingEnabled）
enum Store {
    static var dir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("订货单", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static var dataURL: URL { dir.appendingPathComponent("pedidos_data.json") }
    static var backupDir: URL {
        let d = dir.appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: dataURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["orders"] is [Any] else { return nil }
        return obj
    }

    /// 与桌面启动器一致: 带版本号。版本不一致返回 409 + 最新数据。
    static func write(_ body: Data) -> (Int, Data) {
        guard var new = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              new["orders"] is [Any] else { return (400, Data("{\"error\":\"bad format\"}".utf8)) }
        let cur = read()
        let curRev = (cur?["rev"] as? Int) ?? 0
        let clientRev = (new["rev"] as? Int) ?? 0
        if let cur = cur, clientRev != curRev {
            var c = cur; c["rev"] = curRev
            return (409, (try? JSONSerialization.data(withJSONObject: c)) ?? Data())
        }
        lock.lock(); defer { lock.unlock() }
        backup()
        new["rev"] = curRev + 1
        guard let out = try? JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted]) else {
            return (500, Data())
        }
        do { try out.write(to: dataURL, options: .atomic) } catch { return (500, Data()) }
        return (200, Data("{\"ok\":true,\"rev\":\(curRev + 1)}".utf8))
    }

    static let lock = NSLock()
    static func prune() {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? [])
            .filter { $0.hasPrefix("pedidos_") && $0.hasSuffix(".json") }.sorted()
        var keep = Set(files.suffix(40))
        var days: [String: String] = [:]
        for f in files { days[String(f.dropFirst(8).prefix(8))] = f }
        for d in days.keys.sorted().suffix(14) { if let f = days[d] { keep.insert(f) } }
        for f in files where !keep.contains(f) { try? fm.removeItem(at: backupDir.appendingPathComponent(f)) }
    }

    @discardableResult
    static func backup(label: String? = nil, force: Bool = false) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dataURL.path) else { return nil }
        let files = ((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? []).sorted()
        if !force, let last = files.last,
           let attrs = try? fm.attributesOfItem(atPath: backupDir.appendingPathComponent(last).path),
           let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) < 60 { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let name = "pedidos_\(f.string(from: Date()))" + (label.map { "_" + $0 } ?? "") + ".json"
        try? fm.copyItem(at: dataURL, to: backupDir.appendingPathComponent(name))
        prune()
        return name
    }

    static func listBackups() -> [[String: Any]] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? [])
            .filter { $0.hasPrefix("pedidos_") && $0.hasSuffix(".json") }.sorted(by: >)
        return files.map { f in
            let u = backupDir.appendingPathComponent(f)
            let size = ((try? fm.attributesOfItem(atPath: u.path))?[.size] as? Int) ?? 0
            var n = -1
            if let d = try? Data(contentsOf: u), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               let a = o["orders"] as? [Any] { n = a.count }
            let label = f.count > 29 ? String(f.dropFirst(24).dropLast(5)) : ""
            return ["name": f, "size": size, "orders": n, "label": label]
        }
    }

    static func restore(_ name: String) -> (Int, Data) {
        guard !name.contains("/"), !name.contains(".."), name.hasPrefix("pedidos_"),
              let d = try? Data(contentsOf: backupDir.appendingPathComponent(name)),
              var o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["orders"] is [Any] else { return (400, Data("{\"error\":\"bad backup\"}".utf8)) }
        lock.lock(); defer { lock.unlock() }
        let curRev = (read()?["rev"] as? Int) ?? 0
        backup(label: "pre-restore", force: true)
        o["rev"] = curRev + 1
        guard let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]),
              (try? out.write(to: dataURL, options: .atomic)) != nil else { return (500, Data()) }
        return (200, Data("{\"ok\":true,\"rev\":\(curRev + 1)}".utf8))
    }
}

/// app://local/...  内置页面与 /api/data 接口
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let path = url.path
        func send(_ code: Int, _ data: Data, _ mime: String) {
            let h = ["Content-Type": mime, "Content-Length": "\(data.count)", "Cache-Control": "no-store"]
            let r = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: h)!
            task.didReceive(r); task.didReceive(data); task.didFinish()
        }
        func readBody() -> Data? {
            var body = task.request.httpBody
            if body == nil, let s = task.request.httpBodyStream {
                s.open(); var d = Data(); let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)
                while s.hasBytesAvailable { let n = s.read(buf, maxLength: 65536); if n <= 0 { break }; d.append(buf, count: n) }
                buf.deallocate(); s.close(); body = d
            }
            return body
        }
        let json = "application/json; charset=utf-8"
        if path == "/api/pick-photo" {
            if let d = try? Data(contentsOf: Store.dir.appendingPathComponent("pending-camera.jpg")) {
                send(200, d, "image/jpeg")
            } else { send(404, Data(), "text/plain") }
            return
        }
        if path == "/api/backups" {
            let d = (try? JSONSerialization.data(withJSONObject: ["list": Store.listBackups()])) ?? Data("{\"list\":[]}".utf8)
            send(200, d, json); return
        }
        if path == "/api/snapshot" {
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "label" }?.value ?? "manual"
            let label = String(q.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(20))
            Store.lock.lock(); let n = Store.backup(label: label.isEmpty ? "manual" : label, force: true); Store.lock.unlock()
            send(200, Data("{\"ok\":true,\"name\":\"\(n ?? "")\"}".utf8), json); return
        }
        if path == "/api/restore" {
            let name = ((try? JSONSerialization.jsonObject(with: readBody() ?? Data())) as? [String: Any])?["name"] as? String ?? ""
            let (code, out) = Store.restore(name)
            send(code, out, json); return
        }
        if path == "/api/data" {
            if task.request.httpMethod == "POST" {
                let body = readBody()
                let (code, out) = Store.write(body ?? Data())
                send(code, out, "application/json; charset=utf-8")
            } else if let o = Store.read(), let d = try? JSONSerialization.data(withJSONObject: o) {
                send(200, d, "application/json; charset=utf-8")
            } else {
                send(200, Data("{\"orders\":[],\"fresh\":true,\"rev\":0}".utf8), "application/json; charset=utf-8")
            }
            return
        }
        if path == "/api/ocr" {
            // 本地文字识别（iOS Vision，不联网）。请求体为 JPEG 原始数据，返回 {"lines":[{"t":"文字","c":0.9}]}
            guard let body = readBody(), let img = UIImage(data: body)?.cgImage else { send(400, Data("{\"error\":\"bad image\"}".utf8), json); return }
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = false
                req.recognitionLanguages = ["es-ES", "en-US"]
                let h = VNImageRequestHandler(cgImage: img, options: [:])
                try? h.perform([req])
                let obs = (req.results as? [VNRecognizedTextObservation]) ?? []
                let lines: [[String: Any]] = obs.compactMap { o in
                    guard let c = o.topCandidates(1).first else { return nil }
                    let b = o.boundingBox
                    return ["t": c.string, "c": Double(c.confidence), "x": Double(b.midX), "y": Double(1 - b.midY)]
                }
                let d = (try? JSONSerialization.data(withJSONObject: ["lines": lines])) ?? Data("{\"lines\":[]}".utf8)
                send(200, d, json)
            }
            return
        }
        if path == "/api/shop" {
            // 官网商品搜索代理：/api/shop?q=名称 → [{n,t,c}]（名称、缩略图相对路径、分类）
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
            guard !q.isEmpty, var comps = URLComponents(string: "https://saphirus.com.ar/wp-json/wc/store/v1/products") else { send(400, Data("[]".utf8), json); return }
            comps.queryItems = [URLQueryItem(name: "search", value: String(q.prefix(80))), URLQueryItem(name: "per_page", value: "12")]
            guard let remote = comps.url else { send(400, Data("[]".utf8), json); return }
            var rq = URLRequest(url: remote, timeoutInterval: 20)
            rq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: rq) { d, r, _ in
                guard let d = d, (r as? HTTPURLResponse)?.statusCode == 200,
                      let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { send(502, Data("[]".utf8), json); return }
                let base = "https://saphirus.com.ar/wp-content/uploads/"
                let out: [[String: Any]] = arr.compactMap { x in
                    guard let n = x["name"] as? String else { return nil }
                    let im = (x["images"] as? [[String: Any]])?.first
                    var t = (im?["thumbnail"] as? String) ?? (im?["src"] as? String) ?? ""
                    if t.hasPrefix(base) { t = String(t.dropFirst(base.count)) }
                    let cats = ((x["categories"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
                    return ["n": n, "t": t, "c": cats.joined(separator: "|")]
                }
                send(200, (try? JSONSerialization.data(withJSONObject: out)) ?? Data("[]".utf8), json)
            }.resume()
            return
        }
        if path == "/api/webimg" {
            // 网络商品图搜索：/api/webimg?q=关键词 → [{u:原图,t:缩略图,w,h,s:来源,n:标题}]
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
            guard !q.isEmpty else { send(400, Data("[]".utf8), json); return }
            let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1"
            func get(_ u: URL, _ headers: [String: String] = [:], _ cb: @escaping (Data?) -> Void) {
                var rq = URLRequest(url: u, timeoutInterval: 20)
                rq.setValue(ua, forHTTPHeaderField: "User-Agent")
                headers.forEach { rq.setValue($1, forHTTPHeaderField: $0) }
                URLSession.shared.dataTask(with: rq) { d, r, _ in cb((r as? HTTPURLResponse)?.statusCode == 200 ? d : nil) }.resume()
            }
            var c1 = URLComponents(string: "https://duckduckgo.com/")!
            c1.queryItems = [URLQueryItem(name: "q", value: String(q.prefix(100)))]
            get(c1.url!) { d in
                guard let d = d, let html = String(data: d, encoding: .utf8),
                      let r = html.range(of: "vqd=\"[0-9-]+\"", options: .regularExpression) else { send(502, Data("[]".utf8), json); return }
                let vqd = html[r].replacingOccurrences(of: "vqd=\"", with: "").replacingOccurrences(of: "\"", with: "")
                var c2 = URLComponents(string: "https://duckduckgo.com/i.js")!
                c2.queryItems = [URLQueryItem(name: "q", value: String(q.prefix(100))), URLQueryItem(name: "o", value: "json"),
                                 URLQueryItem(name: "l", value: "ar-es"), URLQueryItem(name: "vqd", value: vqd),
                                 URLQueryItem(name: "f", value: ",,,,,"), URLQueryItem(name: "p", value: "1")]
                get(c2.url!, ["Referer": "https://duckduckgo.com/"]) { d2 in
                    guard let d2 = d2, let o = (try? JSONSerialization.jsonObject(with: d2)) as? [String: Any],
                          let res = o["results"] as? [[String: Any]] else { send(502, Data("[]".utf8), json); return }
                    let out: [[String: Any]] = res.prefix(40).compactMap { x in
                        guard let u = x["image"] as? String, u.hasPrefix("http") else { return nil }
                        return ["u": u, "t": (x["thumbnail"] as? String) ?? u, "w": (x["width"] as? Int) ?? 0, "h": (x["height"] as? Int) ?? 0,
                                "s": (x["source"] as? String) ?? "", "n": (x["title"] as? String) ?? ""]
                    }
                    send(200, (try? JSONSerialization.data(withJSONObject: out)) ?? Data("[]".utf8), json)
                }
            }
            return
        }
        if path == "/api/fetchimg" {
            // 把网络图下载并缩放后转成 JPEG(base64),避免页面跨域/超大图。/api/fetchimg?u=图片地址
            let u = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "u" }?.value ?? ""
            guard let remote = URL(string: u), remote.scheme == "https" || remote.scheme == "http" else { send(400, Data(), "text/plain"); return }
            var rq = URLRequest(url: remote, timeoutInterval: 25)
            rq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: rq) { d, r, _ in
                guard let d = d, (r as? HTTPURLResponse)?.statusCode == 200, d.count < 15_000_000, let img = UIImage(data: d) else { send(502, Data(), "text/plain"); return }
                let m: CGFloat = 800, sc = min(1, m / max(img.size.width, img.size.height))
                let sz = CGSize(width: img.size.width * sc, height: img.size.height * sc)
                let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true; fmt.opaque = true
                let out = UIGraphicsImageRenderer(size: sz, format: fmt).jpegData(withCompressionQuality: 0.88) { ctx in
                    UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: sz)); img.draw(in: CGRect(origin: .zero, size: sz))
                }
                send(200, out, "image/jpeg")
            }.resume()
            return
        }
        if path == "/api/ai" {
            // 转发到用户配置的 OpenAI 兼容接口（绕开页面跨域限制）。请求体 JSON：{url,key,body}
            guard let o = (try? JSONSerialization.jsonObject(with: readBody() ?? Data())) as? [String: Any],
                  let u = o["url"] as? String, let remote = URL(string: u), remote.scheme == "https" || remote.scheme == "http",
                  let b = o["body"] else { send(400, Data("{\"error\":\"bad request\"}".utf8), json); return }
            var rq = URLRequest(url: remote, timeoutInterval: 90)
            rq.httpMethod = "POST"
            rq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let k = o["key"] as? String, !k.isEmpty { rq.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
            rq.httpBody = try? JSONSerialization.data(withJSONObject: b)
            URLSession.shared.dataTask(with: rq) { d, r, e in
                let code = (r as? HTTPURLResponse)?.statusCode ?? 502
                if let d = d { send(code, d, json) }
                else { send(502, Data("{\"error\":{\"message\":\"\(e?.localizedDescription.replacingOccurrences(of: "\"", with: "'") ?? "network")\"}}".utf8), json) }
            }.resume()
            return
        }
        if path == "/api/img" {
            // 官方商品图代理：本机磁盘缓存，供页面画布（海报/表格）使用，避免跨域
            let rel = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "p" }?.value ?? ""
            let ok = !rel.isEmpty && !rel.contains("..") && rel.range(of: "^[A-Za-z0-9_./%-]+$", options: .regularExpression) != nil
            func mime(_ r: String) -> String { r.hasSuffix(".webp") ? "image/webp" : (r.hasSuffix(".png") ? "image/png" : "image/jpeg") }
            guard ok else { send(400, Data(), "text/plain"); return }
            let cacheDir = Store.dir.appendingPathComponent("imgcache", isDirectory: true)
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let fname = rel.replacingOccurrences(of: "/", with: "_")
            let f = cacheDir.appendingPathComponent(fname)
            if let d = try? Data(contentsOf: f), d.count > 0 { send(200, d, mime(rel)); return }
            guard let remote = URL(string: "https://saphirus.com.ar/wp-content/uploads/" + rel) else { send(400, Data(), "text/plain"); return }
            var rq = URLRequest(url: remote, timeoutInterval: 20)
            rq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: rq) { d, r, _ in
                if let d = d, let h = r as? HTTPURLResponse, h.statusCode == 200, d.count > 0 {
                    try? d.write(to: f, options: .atomic)
                    send(200, d, mime(rel))
                } else { send(502, Data(), "text/plain") }
            }.resume()
            return
        }
        let name = (path == "/" || path.isEmpty) ? "pedidos.html" : String(path.dropFirst())
        let found = Bundle.main.url(forResource: "Web/" + name, withExtension: nil)
            ?? Bundle.main.url(forResource: name, withExtension: nil)
        if let f = found, let d = try? Data(contentsOf: f) {
            // 拆分后的 pedidos.css / pedidos.js 等静态文件必须按扩展名给 MIME，
            // 否则 WebKit 会拒绝执行/应用 application/octet-stream 的脚本与样式。
            let mime: String
            switch (name as NSString).pathExtension.lowercased() {
            case "html": mime = "text/html; charset=utf-8"
            case "css": mime = "text/css; charset=utf-8"
            case "js": mime = "text/javascript; charset=utf-8"
            case "json": mime = "application/json; charset=utf-8"
            case "jpg", "jpeg": mime = "image/jpeg"
            case "png": mime = "image/png"
            case "webp": mime = "image/webp"
            default: mime = "application/octet-stream"
            }
            send(200, d, mime)
        } else {
            send(404, Data("not found".utf8), "text/plain")
        }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

struct WebContainer: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(SchemeHandler(), forURLScheme: "app")
        let uc = WKUserContentController()
        uc.add(context.coordinator, name: "native")
        uc.addUserScript(WKUserScript(source: "window.__NATIVE__=true;window.__BUILD__=\"" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") + "\";", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = uc
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.uiDelegate = context.coordinator
        wv.navigationDelegate = context.coordinator
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.isOpaque = false
        wv.backgroundColor = UIColor(red: 0.984, green: 0.957, blue: 0.918, alpha: 1)
        wv.scrollView.backgroundColor = wv.backgroundColor
        context.coordinator.web = wv
        wv.load(URLRequest(url: URL(string: "app://local/pedidos.html")!))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, PHPickerViewControllerDelegate {
        weak var web: WKWebView?
        private var picking = false
        private var pickGeneration = 0
        private weak var activePicker: UIViewController?
        private var recovering = false

        // 此回调属于 WKNavigationDelegate；进程退出不等同于已证实内存压力。
        private var pickContext: [String: Any] = [:]
        private var pendingPick: String?
        private var pageReady = false
        private var recoveryAttempts = 0
        private weak var recoveryLabel: UILabel?
        private func cameraLog(_ stage: String) {
            let line = "\(Date()) \(stage)\n"
            let url = Store.dir.appendingPathComponent("camera-diagnostic.log")
            if !FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: url) }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        }
        private func showRecovery(_ text: String) {
            guard let web = web else { return }
            let label = recoveryLabel ?? UILabel()
            label.text = text; label.textAlignment = .center; label.numberOfLines = 0
            label.font = .systemFont(ofSize: 17); label.textColor = .darkGray
            label.backgroundColor = UIColor(red: 0.984, green: 0.957, blue: 0.918, alpha: 1)
            label.frame = web.bounds; label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if label.superview == nil { web.addSubview(label) }
            recoveryLabel = label
        }
        private func recoverPage() {
            guard let web = web else { return }
            recovering = true; pageReady = false; recoveryAttempts += 1
            cameraLog("reload attempt \(recoveryAttempts)")
            showRecovery("照片处理中，正在恢复订单…")
            web.load(URLRequest(url: URL(string: "app://local/pedidos.html")!))
            let attempt = recoveryAttempts
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self = self, !self.pageReady, self.recoveryAttempts == attempt else { return }
                self.cameraLog("page ready timeout")
                if self.recoveryAttempts < 2 { self.recoverPage() }
                else { self.showRecovery("订单页面未能恢复。\n照片已暂存，请退出后重新打开 App。\n诊断日志：文件 → 订货单 → camera-diagnostic.log") }
            }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            cameraLog("web process terminated; picking=\(picking)")
            pageReady = false; recovering = true
            // Do NOT rebuild a WebContent process while the camera still owns its full-resolution buffers.
            if picking { showRecovery("照片处理中，等待相机完成…"); return }
            recoverPage()
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            cameraLog("navigation finished")
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            cameraLog("navigation failed: \(error.localizedDescription)")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            cameraLog("navigation provisional failed: \(error.localizedDescription)")
        }
        private func deliverPendingPick() {
            guard pageReady, let json = pendingPick else { return }
            web?.evaluateJavaScript("void window.__resumeNativePick(\(json))") { [weak self] _, error in
                if let error = error { self?.cameraLog("delivery JS failed: \(error.localizedDescription)"); self?.recoverPage() }
                else { self?.cameraLog("delivery JS accepted") }
            }
        }

        override init() {
            super.init()
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkUpdate(manual: false)
            }
        }

        // ---------- 原生拍照 / 相册（缩图后以 dataURL 回传，避免网页进程吃大图） ----------
        func presentPicker() {
            guard !picking else { return }
            cameraLog("picker requested")
            recoveryAttempts = 0
            picking = true
            pickGeneration += 1
            let generation = pickGeneration
            guard let top = topVC(), top.viewIfLoaded?.window != nil else {
                finishPick(error: "⚠ 无法打开选图，请重试"); return
            }
            web?.endEditing(true)
            let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                sheet.addAction(UIAlertAction(title: "拍照", style: .default) { _ in
                    // 先结束 actionSheet 的转场，再从稳定的 presenter 打开相机。
                    top.dismiss(animated: true) {
                        guard self.picking, generation == self.pickGeneration else { return }
                        self.openCamera(from: top, generation: generation)
                    }
                })
            }
            sheet.addAction(UIAlertAction(title: "照片图库", style: .default) { _ in
                top.dismiss(animated: true) {
                    guard self.picking, generation == self.pickGeneration else { return }
                    var c = PHPickerConfiguration(); c.filter = .images; c.selectionLimit = 1
                    let p = PHPickerViewController(configuration: c); p.delegate = self
                    self.showPicker(p, from: top)
                }
            })
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in self.finishPick() })
            sheet.popoverPresentationController?.sourceView = top.view
            sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 1, height: 1)
            activePicker = sheet
            top.present(sheet, animated: true)
        }
        private func openCamera(from top: UIViewController, generation: Int) {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async {
                        guard self.picking, generation == self.pickGeneration else { return }
                        if granted { self.openCamera(from: top, generation: generation) }
                        else { self.finishPick(error: "⚠ 相机权限未开启，请在系统设置中允许访问相机") }
                    }
                }
            case .authorized:
                let p = UIImagePickerController()
                p.sourceType = .camera; p.cameraCaptureMode = .photo; p.delegate = self
                p.modalPresentationStyle = .fullScreen
                showPicker(p, from: top)
            default:
                finishPick(error: "⚠ 相机权限未开启，请在系统设置中允许访问相机")
            }
        }
        private func showPicker(_ picker: UIViewController, from top: UIViewController) {
            guard top.viewIfLoaded?.window != nil, top.presentedViewController == nil else {
                finishPick(error: "⚠ 选图窗口暂时无法打开，请重试"); return
            }
            activePicker = picker
            picker.isModalInPresentation = true
            top.present(picker, animated: true)
        }
        private func finishPick(url: String? = nil, error: String? = nil) {
            picking = false
            activePicker = nil
            let payload: [String: Any] = ["context": pickContext, "url": url as Any? ?? NSNull(), "error": error as Any? ?? NSNull()]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            pendingPick = json
            cameraLog("photo staged; recovering=\(recovering), ready=\(pageReady)")
            if recovering || !pageReady { recoverPage() } else { deliverPendingPick() }
        }
        func deliver(_ img: UIImage?, generation: Int) {
            guard picking, generation == pickGeneration else { return }
            guard let img = img, img.size.width > 0, img.size.height > 0 else {
                finishPick(error: "⚠ 读取照片失败，请重试"); return
            }
            let m: CGFloat = 1600, s = min(1, m / max(img.size.width, img.size.height))
            let sz = CGSize(width: img.size.width * s, height: img.size.height * s)
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            let out = UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: sz)) }
            guard let jpg = out.jpegData(compressionQuality: 0.85) else {
                finishPick(error: "⚠ 照片转换失败，请重试"); return
            }
            let file = Store.dir.appendingPathComponent("pending-camera.jpg")
            do { try jpg.write(to: file, options: .atomic) }
            catch { finishPick(error: "⚠ 照片暂存失败，请重试"); return }
            finishPick(url: "api/pick-photo")
        }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard activePicker === picker else { cameraLog("camera callback ignored: picker mismatch"); return }
            cameraLog("use photo tapped; native delegate received")
            let img = info[.originalImage] as? UIImage
            let generation = pickGeneration
            picker.dismiss(animated: true) {
                self.cameraLog("camera dismissed")
                // Let dismissal finish and camera buffers drain before JPEG processing.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    autoreleasepool { self.deliver(img, generation: generation) }
                }
            }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard activePicker === picker else { return }
            picker.dismiss(animated: true) { self.finishPick() }
        }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard activePicker === picker else { return }
            let generation = pickGeneration
            picker.dismiss(animated: true) {
                guard self.picking, generation == self.pickGeneration else { return }
                guard let r = results.first else { self.finishPick(); return }
                guard r.itemProvider.canLoadObject(ofClass: UIImage.self) else {
                    self.finishPick(error: "⚠ 不支持这张图片"); return
                }
                r.itemProvider.loadObject(ofClass: UIImage.self) { o, _ in
                    DispatchQueue.main.async { self.deliver(o as? UIImage, generation: generation) }
                }
            }
        }

        // ---------- 版本检查（GitHub 最新 Release，标签 build-N，N 即 IPA 的 CFBundleVersion） ----------
        var lastCheck = Date.distantPast
        func jsToast(_ msg: String) {
            guard let d = try? JSONSerialization.data(withJSONObject: [msg], options: []),
                  let arr = String(data: d, encoding: .utf8) else { return }
            web?.evaluateJavaScript("try{toast(\(arr)[0])}catch(e){}", completionHandler: nil)
        }
        func topVC() -> UIViewController? {
            guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return nil }
            var top = root; while let p = top.presentedViewController { top = p }
            return top
        }
        func checkUpdate(manual: Bool) {
            if !manual && Date().timeIntervalSince(lastCheck) < 600 { return }
            lastCheck = Date()
            guard let url = URL(string: "https://api.github.com/repos/leohenshuai/pedidos-ios/releases/latest") else { return }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                guard let self = self else { return }
                guard let data = data,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = j["tag_name"] as? String, tag.hasPrefix("build-"),
                      let latest = Int(tag.dropFirst("build-".count)) else {
                    if manual { DispatchQueue.main.async { self.jsToast("⚠ 检查失败，请确认网络") } }
                    return
                }
                let cur = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
                let skipped = UserDefaults.standard.integer(forKey: "skipVersion")
                if latest <= cur {
                    if manual { DispatchQueue.main.async { self.jsToast("✓ 已是最新版本（build \(cur)）") } }
                    return
                }
                if !manual && latest == skipped { return }
                var link = j["html_url"] as? String ?? ""
                if let assets = j["assets"] as? [[String: Any]],
                   let a = assets.first(where: { ($0["name"] as? String ?? "").hasSuffix(".ipa") }),
                   let u = a["browser_download_url"] as? String { link = u }
                var notes = (j["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if notes.hasPrefix("Unsigned IPA") { notes = "" }
                DispatchQueue.main.async { self.promptUpdate(latest, cur, link, notes) }
            }.resume()
        }
        func promptUpdate(_ latest: Int, _ cur: Int, _ link: String, _ notes: String) {
            guard let top = topVC(), !(top is UIAlertController) else { return }
            let msg = "当前 build \(cur)，最新 build \(latest)。\n下载后需用 TrollStore / AltStore / Sideloadly 重新签名安装；覆盖安装不会丢数据（请用同一证书）。" + (notes.isEmpty ? "" : "\n\n" + notes)
            let a = UIAlertController(title: "发现新版本", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "下载", style: .default) { _ in
                if let u = URL(string: link) { UIApplication.shared.open(u) }
            })
            a.addAction(UIAlertAction(title: "跳过此版本", style: .destructive) { _ in
                UserDefaults.standard.set(latest, forKey: "skipVersion")
            })
            a.addAction(UIAlertAction(title: "稍后", style: .cancel))
            top.present(a, animated: true)
        }

        let light = UIImpactFeedbackGenerator(style: .light)
        let medium = UIImpactFeedbackGenerator(style: .medium)
        let select = UISelectionFeedbackGenerator()
        let notify = UINotificationFeedbackGenerator()

        func fx(_ kind: String, haptic: Bool, sound: Bool) {
            if haptic {
                switch kind {
                case "tick": light.impactOccurred()
                case "sel": select.selectionChanged()
                case "add": medium.impactOccurred()
                case "warn": notify.notificationOccurred(.warning)
                case "ok": notify.notificationOccurred(.success)
                default: light.impactOccurred()
                }
            }
            if sound {
                // 系统自带键盘/锁屏类短音，随静音开关和系统音量
                let id: SystemSoundID
                switch kind {
                case "tick": id = 1104
                case "sel": id = 1104
                case "add": id = 1057
                case "warn": id = 1053
                case "ok": id = 1025
                default: id = 1104
                }
                AudioServicesPlaySystemSound(id)
            }
        }

        func userContentController(_ uc: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let d = m.body as? [String: Any], let type = d["type"] as? String else { return }
            if type == "checkUpdate" { checkUpdate(manual: true); return }
            if type == "fx" {
                fx(d["kind"] as? String ?? "tick", haptic: d["haptic"] as? Bool ?? true, sound: d["sound"] as? Bool ?? true)
                return
            }
            if type == "theme" {
                let mode = d["mode"] as? String ?? "auto"
                let dark = d["dark"] as? Bool ?? false
                DispatchQueue.main.async {
                    let bg = dark ? UIColor(red: 0.09, green: 0.075, blue: 0.063, alpha: 1)
                                  : UIColor(red: 0.984, green: 0.957, blue: 0.918, alpha: 1)
                    self.web?.backgroundColor = bg
                    self.web?.scrollView.backgroundColor = bg
                    let style: UIUserInterfaceStyle = mode == "dark" ? .dark : (mode == "light" ? .light : .unspecified)
                    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.forEach { $0.overrideUserInterfaceStyle = style }
                }
                return
            }
            if type == "pickReady" {
                cameraLog("JS boot ready")
                recoveryAttempts = 0
                recoveryLabel?.removeFromSuperview()
                pageReady = true
                if recovering && !picking && pendingPick == nil { jsToast("页面已恢复") }
                recovering = false
                deliverPendingPick()
                return
            }
            if type == "cameraStage" {
                cameraLog("JS: " + (d["stage"] as? String ?? "unknown")); return
            }
            if type == "pickAck" {
                cameraLog("photo acknowledged")
                pendingPick = nil
                return
            }
            if type == "pickImage" {
                guard !picking, pendingPick == nil else { return }
                pickContext = d["context"] as? [String: Any] ?? [:]
                DispatchQueue.main.async { self.presentPicker() }
                return
            }
            if type == "shareText", let text = d["text"] as? String {
                DispatchQueue.main.async {
                    let vc = UIActivityViewController(activityItems: [text], applicationActivities: nil)
                    guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
                    var top = root; while let p = top.presentedViewController { top = p }
                    vc.popoverPresentationController?.sourceView = top.view
                    vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 1, height: 1)
                    top.present(vc, animated: true)
                }
                return
            }
            guard type == "save",
                  let name = d["name"] as? String, let b64 = d["b64"] as? String,
                  let data = Data(base64Encoded: b64) else { return }
            let safe = name.replacingOccurrences(of: "/", with: "_")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(safe)
            try? data.write(to: url, options: .atomic)
            DispatchQueue.main.async {
                let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
                var top = root; while let p = top.presentedViewController { top = p }
                vc.popoverPresentationController?.sourceView = top.view
                vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 1, height: 1)
                top.present(vc, animated: true)
            }
        }

        // 原生 confirm()/alert()/prompt() 支持（WKWebView 默认不弹）
        func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            a.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController?.present(a, animated: true)
        }
        func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController?.present(a, animated: true)
        }
    }
}
