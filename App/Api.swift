import Foundation
import UIKit

/// The /ar-off/ room server on GridShare (walk.yaksha.io). Same API as the web page.
enum Api {
    static let base = URL(string: "https://walk.yaksha.io/api/")!
    /// 1 Dec (owner): a shared link opens the visitor app (destination search + list, Amala UI flow), not the bare
    /// AR guide; the app's Start AR still opens /ar-off/next/ for the walk.
    static let linkKey = "?g="
    /// 7 Dec: /visit/ = the same visitor app, venue-neutral; its look (Rajagiri, Aster, neutral) comes from the map's venue.
    static let linkBase = "https://walk.yaksha.io/visit/" + linkKey

    struct Failure: LocalizedError {
        let message: String
        var code = 0                       // HTTP status (0: not from the server)
        var retryAfter: Double? = nil      // 429: seconds the server asked us to wait
        var errorDescription: String? { message }
    }

    /// 15 Dec: one random key per install, sent as X-Scan-Key. The scan server limits parts in flight and parts per
    /// hour per key (429 + Retry-After) so one device cannot fill the shared GPU queue. Not a secret, not personal.
    static let scanKey: String = {
        let k = "scanKey"
        if let v = UserDefaults.standard.string(forKey: k) { return v }
        let v = "ios-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(v, forKey: k)
        return v
    }()

    /// 21 Dec: `key` is sent as Idempotency-Key: the same operation sent again after a lost answer (timeout, dropped
    /// connection) carries the same key, so a server that honours it does not create the part / venue / link twice.
    private static func request(_ path: String, timeout: TimeInterval, key: String? = nil) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        r.setValue(scanKey, forHTTPHeaderField: "x-scan-key")
        if let key { r.setValue(key, forHTTPHeaderField: "idempotency-key") }
        return r
    }

    static func post(_ path: String, _ body: Any, timeout: TimeInterval = 120, key: String? = nil) async throws -> [String: Any] {
        var r = request(path, timeout: timeout, key: key)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(r)
    }

    static func get(_ path: String, timeout: TimeInterval = 30) async throws -> [String: Any] {
        try await send(request(path, timeout: timeout))
    }

    /// 1 Dec run ac43c3: mobile data dropped during part 1's upload and the whole walk was lost ("cancelled").
    /// Network errors and server 5xx are tried again (2, 4, 8, 16, 30 s apart); a 4xx answer is final.
    /// 15 Dec: except 429 (this device has too many parts waiting): wait the server's Retry-After and send again,
    /// up to 20 times (~ an hour at most), without using up the network-error tries.
    static func postRetry(_ path: String, _ body: Any, timeout: TimeInterval = 180, tries: Int = 6, key: String? = nil,
                          onRetry: (@Sendable (Int, String) -> Void)? = nil) async throws -> [String: Any] {
        try await retrying(tries: tries, onRetry: onRetry) { try await post(path, body, timeout: timeout, key: key) }
    }

    /// 21 Dec: postRetry with a JSON body read from a file (a walk part saved on the iPad before it is sent).
    static func postFileRetry(_ path: String, file: URL, timeout: TimeInterval = 180, tries: Int = 6, key: String? = nil,
                              onRetry: (@Sendable (Int, String) -> Void)? = nil) async throws -> [String: Any] {
        try await retrying(tries: tries, onRetry: onRetry) {
            try await upload(path, file: file, timeout: timeout, contentType: "application/json", key: key)
        }
    }

    private static func retrying(tries: Int, onRetry: (@Sendable (Int, String) -> Void)?,
                                 _ attempt: () async throws -> [String: Any]) async throws -> [String: Any] {
        var wait: UInt64 = 2
        var i = 0, limited = 0
        while true {
            do { return try await attempt() } catch {
                let msg = error.localizedDescription
                let f = error as? Failure
                if Task.isCancelled { throw error }
                if f?.code == 429, limited < 20 {
                    limited += 1
                    onRetry?(-limited, msg)
                    let s = min(max(f?.retryAfter ?? 10, 2), 300)
                    try await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
                    continue
                }
                i += 1
                let final4xx = f.map { (400..<500).contains($0.code) } ?? false
                if final4xx || i >= tries { throw error }
                onRetry?(i, msg)
                try await Task.sleep(nanoseconds: wait * 1_000_000_000)
                wait = min(wait * 2, 30)
            }
        }
    }

    /// 7 Dec: a file sent as the request body, read from disk (the LiDAR mesh can be tens of MB; not held in memory).
    static func upload(_ path: String, file: URL, timeout: TimeInterval = 600, contentType: String = "application/octet-stream",
                       key: String? = nil) async throws -> [String: Any] {
        var r = request(path, timeout: timeout, key: key)
        r.httpMethod = "POST"
        r.setValue(contentType, forHTTPHeaderField: "content-type")
        let (data, resp) = try await URLSession.shared.upload(for: r, fromFile: file)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw failure(code, data, resp) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func failure(_ code: Int, _ data: Data, _ resp: URLResponse) -> Failure {
        let ra = ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init)
        return Failure(message: "server \(code): \(String(data: data.prefix(160), encoding: .utf8) ?? "")", code: code, retryAfter: ra)
    }

    private static func send(_ r: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw failure(code, data, resp) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// Phone events to the server's logs/client.jsonl (same as the web page's log), app "walkrec".
final class Log {
    static let shared = Log()
    let run = String(UUID().uuidString.prefix(6)).lowercased()
    private var queue: [[String: Any]] = []
    private let lock = NSLock()
    private let t0 = Date()
    private var timer: Timer?

    private init() {
        DispatchQueue.main.async {
            self.timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in self.flush() }
        }
    }

    func add(_ e: [String: Any]) {
        var e = e
        e["run"] = run
        e["t"] = Int(Date().timeIntervalSince(t0) * 1000)
        e["app"] = "walkrec"
        lock.lock(); queue.append(e); lock.unlock()
    }

    func flush() {
        lock.lock(); let batch = Array(queue.prefix(150)); queue.removeFirst(batch.count); lock.unlock()   // server takes <= 200 / 64 KB
        guard !batch.isEmpty else { return }
        // 1 Dec: a failed post (Wi-Fi drop) used to lose the events; put them back for the next flush.
        Task {
            if (try? await Api.post("log", batch, timeout: 20)) == nil {
                self.lock.lock(); self.queue = Array((batch + self.queue).suffix(2000)); self.lock.unlock()
            }
        }
    }
}
