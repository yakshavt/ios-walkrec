import ARKit
import AuthenticationServices
import Foundation
import Security

/// Sign in with Apple (21 Dec). The app opens on the login screen; the home screen only after Apple says yes.
/// The session is Apple's stable user identifier, kept in the Keychain (this device only). At launch Apple is asked
/// whether that Apple ID still authorises the app; a revoked / unknown / transferred credential signs the user out.
/// No server account is made: the scan server still identifies a device only by its X-Scan-Key.
@MainActor
final class AuthStore: ObservableObject {
    enum State: Equatable { case checking, signedOut, signedIn }

    @Published private(set) var state: State = .checking
    /// Shown under the button after a failed sign-in (not after Cancel).
    @Published var error: String?
    /// The name Apple shared on the first sign-in only (it is not sent again later), so it is kept.
    @Published private(set) var name = ""

    private static let userKey = "appleUserID"
    private static let nameKey = "appleName"
    private static let installKey = "authInstalled"
    private var revokedObserver: NSObjectProtocol?

    init() {
        // Keychain items outlive the app; after a delete + reinstall start signed out, as a new install should.
        if !UserDefaults.standard.bool(forKey: Self.installKey) {
            Keychain.delete(Self.userKey); Keychain.delete(Self.nameKey)
            UserDefaults.standard.set(true, forKey: Self.installKey)
        }
        // The user stopped using Apple ID with this app (Settings > Apple ID) while it runs.
        revokedObserver = NotificationCenter.default.addObserver(
            forName: ASAuthorizationAppleIDProvider.credentialRevokedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.signOut(why: "revoked") }
        }
    }

    deinit { if let o = revokedObserver { NotificationCenter.default.removeObserver(o) } }

    /// At launch: the saved Apple user still authorised? Offline (Apple cannot be asked) the saved session is kept, so a
    /// scan in a basement without signal is not locked out.
    func checkOnLaunch() async {
        guard let id = Keychain.get(Self.userKey) else { state = .signedOut; return }
        name = Keychain.get(Self.nameKey) ?? ""
        do {
            let s = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: id)
            switch s {
            case .authorized: state = .signedIn
            case .revoked: signOut(why: "revoked")
            case .notFound: signOut(why: "not_found")
            case .transferred: signOut(why: "transferred")
            @unknown default: state = .signedIn
            }
        } catch {
            state = .signedIn
            Log.shared.add(["ev": "auth_check_failed", "error": error.localizedDescription])
        }
    }

    /// True while Apple's sign-in sheet is up (a second tap does nothing).
    @Published private(set) var signingIn = false
    private var runner: AppleSignInRunner?

    /// 21 Dec: the Sign in with Apple button. Needs the internet: offline, the No Internet alert (Retry signs in again).
    func signIn() {
        guard !signingIn else { return }
        guard NetworkManager.shared.requireConnection(retry: { [weak self] in self?.signIn() }) else { return }
        signingIn = true
        error = nil
        let r = AppleSignInRunner()
        runner = r
        Task {
            defer { signingIn = false; runner = nil }
            do {
                handle(.success(try await r.run()))
            } catch {
                if let a = error as? ASAuthorizationError, a.code == .canceled { return }
                // Apple could not be reached: the network alert rather than an error under the button
                if !NetworkManager.shared.isConnected || NetworkManager.shared.classify(error) == .offline {
                    Log.shared.add(["ev": "sign_in_offline"])
                    NetworkManager.shared.show(.offline, retry: { [weak self] in self?.signIn() })
                    return
                }
                handle(.failure(error))
            }
        }
    }

    /// The Sign in with Apple result.
    func handle(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let auth):
            guard let c = auth.credential as? ASAuthorizationAppleIDCredential else {
                error = "Sign in failed: Apple did not return an Apple ID."; return
            }
            guard Keychain.set(c.user, for: Self.userKey) else {
                error = "Sign in failed: the sign-in could not be saved on this device."; return
            }
            if let n = c.fullName {
                let s = PersonNameComponentsFormatter().string(from: n).trimmingCharacters(in: .whitespaces)
                if !s.isEmpty { name = s; Keychain.set(s, for: Self.nameKey) }
            }
            error = nil
            state = .signedIn
            Log.shared.add(["ev": "sign_in"])
        case .failure(let e):
            if let a = e as? ASAuthorizationError, a.code == .canceled { error = nil; return }   // the user closed the sheet
            error = "Sign in failed: \(e.localizedDescription)"
            Log.shared.add(["ev": "sign_in_failed", "error": e.localizedDescription])
        }
    }

    func signOut(why: String = "user") {
        Keychain.delete(Self.userKey); Keychain.delete(Self.nameKey)
        name = ""; error = nil
        state = .signedOut
        Log.shared.add(["ev": "sign_out", "why": why])
    }
}

/// Runs one Apple ID request with ASAuthorizationController (so the app can check the network first and Retry).
final class AppleSignInRunner: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var cont: CheckedContinuation<ASAuthorization, Error>?

    @MainActor
    func run() async throws -> ASAuthorization {
        let req = ASAuthorizationAppleIDProvider().createRequest()
        req.requestedScopes = [.fullName]
        let c = ASAuthorizationController(authorizationRequests: [req])
        c.delegate = self
        c.presentationContextProvider = self
        return try await withCheckedThrowingContinuation { k in
            cont = k
            c.performRequests()
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        cont?.resume(returning: authorization); cont = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        cont?.resume(throwing: error); cont = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}

/// LiDAR scanning needs ARKit's scene depth and scene mesh: asked of the hardware at run time, no model list.
enum DeviceSupport {
    static let lidar: Bool = ARWorldTrackingConfiguration.isSupported
        && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
}

/// Legal pages linked from the login screen. Replace with the published pages before App Store submission.
enum Legal {
    static let privacy = URL(string: "https://walk.yaksha.io/privacy")!
    static let terms = URL(string: "https://walk.yaksha.io/terms")!
}

/// Small Keychain wrapper: generic passwords of this app, readable after the first unlock, never synced or backed up
/// to another device.
enum Keychain {
    private static let service = "io.yaksha.meenekoscan.auth"

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    @discardableResult
    static func set(_ value: String, for key: String) -> Bool {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ key: String) { SecItemDelete(query(key) as CFDictionary) }
}
