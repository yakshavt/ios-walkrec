import AuthenticationServices
import SwiftUI

/// Launch → Apple login → LiDAR check → home (21 Dec). The existing app (ContentView) is reached only signed in, on a
/// LiDAR device; it is not created before, so no AR session or server call starts on the login screen.
struct RootView: View {
    @StateObject private var auth = AuthStore()

    var body: some View {
        Group {
            switch auth.state {
            case .checking:
                ZStack { Color.black.ignoresSafeArea(); ProgressView().tint(.white) }
            case .signedOut:
                LoginView(auth: auth)
            case .signedIn:
                if DeviceSupport.lidar { ContentView().environmentObject(auth) } else { UnsupportedDeviceView(auth: auth) }
            }
        }
        .task { await auth.checkOnLaunch() }
    }
}

struct LoginView: View {
    @ObservedObject var auth: AuthStore

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer()
                Text("Meeneko Scan")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                Text("Scan. Map. Share. Discover.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.top, 10)
                Text("Sign in to create your AR experiences.")
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.top, 44)
                AppleIDButton { auth.signIn() }      // 21 Dec: checks the internet first (NetworkManager)
                .frame(height: 50)
                .disabled(auth.signingIn)
                .frame(maxWidth: 380)
                .padding(.top, 16)
                if let e = auth.error {
                    Text(e)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.top, 12)
                }
                Spacer()
                HStack(spacing: 8) {
                    Link("Privacy Policy", destination: Legal.privacy)
                    Text("·")
                    Link("Terms of Use", destination: Legal.terms)
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.5))
                .tint(.white.opacity(0.5))
                .padding(.bottom, 16)
            }
            .padding(.horizontal, 32)
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Apple's own Sign in with Apple button (ASAuthorizationAppleIDButton), white on the dark screen.
struct AppleIDButton: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let b = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: .white)
        b.cornerRadius = 8
        b.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        return b
    }

    func updateUIView(_ b: ASAuthorizationAppleIDButton, context: Context) { context.coordinator.action = action }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func tap() { action() }
    }
}

/// Signed in on a device without LiDAR: scanning cannot run, so the app stops here (Sign out still works).
struct UnsupportedDeviceView: View {
    @ObservedObject var auth: AuthStore

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44))
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(.yellow)
                Text("Device Not Supported")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .padding(.top, 18)
                Text("Meeneko Scan requires a LiDAR-enabled iPhone or iPad for scanning. Please use a compatible device.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .padding(.top, 10)
                Spacer()
                Button("Sign out") { auth.signOut() }
                    .font(.footnote)
                    .padding(.bottom, 16)
            }
            .padding(.horizontal, 32)
        }
        .environment(\.colorScheme, .dark)
        .onAppear { Log.shared.add(["ev": "device_unsupported", "device": UIDevice.current.model]) }
    }
}
