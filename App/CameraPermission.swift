import AVFoundation
import UIKit

/// 21 Dec: camera permission asked only when a scan is about to start (Open camera), never at launch or at login.
/// ARKit would ask by itself once the AR view opens; asking first lets a refusal end in an alert with Open Settings
/// instead of a black camera screen.
enum CameraPermission {
    enum Outcome { case granted, denied, restricted }

    /// Already allowed: .granted at once. Not asked yet: the iOS popup, then its answer. Else denied / restricted.
    static func request() async -> Outcome {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .granted
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video) ? .granted : .denied
        case .restricted: return .restricted
        case .denied: return .denied
        @unknown default: return .denied
        }
    }

    static var granted: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    /// This app's page in iOS Settings, where the Camera switch is.
    @MainActor static func openSettings() {
        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
    }
}
