// MEENEKO Walk Recorder (KGB Trust research, 30 Nov 2026): records AR Navigation Guide walks with LiDAR depth
// (ARKit sceneDepth + RealityKit) and shares them as /ar-off/next/ links. Separate from the Waypin hospital app.
import SwiftUI

@main
struct WalkRecorderApp: App {
    init() { _ = NetworkManager.shared }    // 21 Dec: connectivity monitor running from launch
    var body: some Scene {
        WindowGroup { RootView() }       // 21 Dec: Apple login → LiDAR check → ContentView
    }
}
