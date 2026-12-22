import Foundation
import Network
import UIKit

/// 21 Dec: one connectivity monitor for the whole app (NWPathMonitor), and the one place that shows the
/// "No Internet Connection" / timeout / server-error alerts. Sign in, venues, map lists, walk upload and sharing need
/// the server; LiDAR scanning itself works offline. At most one of these alerts is on screen at a time.
@MainActor
final class NetworkManager: ObservableObject {
    static let shared = NetworkManager()

    /// Live: false as soon as iOS reports no usable path (Wi-Fi off, no signal, airplane mode).
    @Published private(set) var isConnected = true

    enum Issue: Equatable { case offline, timeout, server(String), other(String) }

    private let monitor = NWPathMonitor()
    private weak var shown: UIAlertController?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.isConnected != ok else { return }
                self.isConnected = ok
                Log.shared.add(["ev": "network", "online": ok])
            }
        }
        monitor.start(queue: DispatchQueue(label: "walkrec.network", qos: .utility))
    }

    /// Before a server operation: true when online; else the No Internet alert (Retry runs `retry`) and false.
    @discardableResult
    func requireConnection(retry: @escaping () -> Void, cancel: (() -> Void)? = nil) -> Bool {
        if isConnected { return true }
        show(.offline, retry: retry, cancel: cancel)
        return false
    }

    /// A server operation failed: the alert for its kind of failure (Retry runs `retry`). Cancellation shows nothing.
    func report(_ error: Error, retry: @escaping () -> Void, cancel: (() -> Void)? = nil) {
        guard let issue = classify(error) else { return }
        Log.shared.add(["ev": "net_alert", "issue": "\(issue)"])
        show(issue, retry: retry, cancel: cancel)
    }

    /// What went wrong: no internet, a timeout, the server, or something else. nil: cancelled (no alert).
    func classify(_ error: Error) -> Issue? {
        if error is CancellationError { return nil }
        if let u = error as? URLError {
            switch u.code {
            case .cancelled: return nil
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
                return .offline
            case .timedOut:
                return isConnected ? .timeout : .offline
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .badServerResponse:
                return isConnected ? .server("The server could not be reached.") : .offline
            default:
                return isConnected ? .other(u.localizedDescription) : .offline
            }
        }
        if let f = error as? Api.Failure { return .server(f.message) }
        if !isConnected { return .offline }
        return .other(error.localizedDescription)
    }

    func show(_ issue: Issue, retry: @escaping () -> Void, cancel: (() -> Void)? = nil) {
        // one alert at a time: a second failure while one is up is not stacked on top
        if let a = shown, a.presentingViewController != nil { return }
        guard let top = Self.topController(), !(top is UIAlertController) else { return }
        let (title, message) = Self.text(issue)
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in cancel?() })
        let r = UIAlertAction(title: "Retry", style: .default) { _ in retry() }
        a.addAction(r)
        a.preferredAction = r
        shown = a
        top.present(a, animated: true)
    }

    private static func text(_ issue: Issue) -> (String, String) {
        switch issue {
        case .offline:
            return ("No Internet Connection",
                    "An internet connection is required to complete this operation. Please check your Wi-Fi or mobile data connection and try again.")
        case .timeout:
            return ("Request Timed Out", "The server took too long to respond. Nothing has been lost. Tap Retry to try again.")
        case .server(let m):
            return ("Server Error", "The server could not complete this operation. Nothing has been lost. Tap Retry to try again.\n\n\(m.prefix(140))")
        case .other(let m):
            return ("Operation Failed", "\(m.prefix(140))\n\nTap Retry to try again.")
        }
    }

    /// The view controller on top (over sheets and full-screen covers), to present the alert from.
    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }

    /// Until the network is back (or the task is cancelled).
    func waitForConnection() async {
        while !isConnected && !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000_000) }
    }
}
