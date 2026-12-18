import ARKit
import Vision

/// Automatic marks (30 Nov): about once a second the camera image is read for sign text (Vision, English). A line
/// that names a place (SignWords) is put in 3D at the centre of its text box with the LiDAR depth there, so the pin
/// sits on the sign itself. One reading is a sighting; Recorder merges sightings and keeps a sign only once it is
/// seen twice from different spots.
final class SignReader: @unchecked Sendable {
    struct Sighting { let type: String; let name: String; let p: SIMD3<Float>; let cam: SIMD3<Float>; let depth: Float }

    static let EVERY_S = 0.8
    static let MIN_CONF: Float = 0.5
    static let MAX_DEPTH_M: Float = 6       // LiDAR reaches about 5 m; a sign further away is read again closer up

    private let q = DispatchQueue(label: "walkrec.signs", qos: .utility)
    private var busy = false                // main thread only
    private var lastT: Double = 0

    /// Main thread. `done` comes back on the main thread with this frame's sightings (often none).
    func maybeRead(_ frame: ARFrame, done: @escaping ([Sighting]) -> Void) {
        guard !busy, frame.timestamp - lastT >= Self.EVERY_S, let sd = frame.sceneDepth else { return }
        lastT = frame.timestamp
        busy = true
        let img = frame.capturedImage
        let depth = DepthCopy(sd)
        let K = frame.camera.intrinsics
        let T = frame.camera.transform
        let imgW = Float(CVPixelBufferGetWidth(img)), imgH = Float(CVPixelBufferGetHeight(img))
        q.async { [weak self] in
            var out: [Sighting] = []
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["en-US"]
            req.usesLanguageCorrection = true
            req.minimumTextHeight = 0.015
            // the sensor image is landscape; held upright it is turned right (as the keyframes are)
            try? VNImageRequestHandler(cvPixelBuffer: img, orientation: .right).perform([req])
            let cam = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
            for o in req.results ?? [] {
                guard let c = o.topCandidates(1).first, c.confidence >= Self.MIN_CONF, let m = SignWords.match(c.string) else { continue }
                let b = o.boundingBox            // upright image, 0-1, origin bottom-left
                // upright (u, v from top) -> sensor (nx, ny): nx = v, ny = 1 - u
                let nx0 = Float(1 - b.maxY), nx1 = Float(1 - b.minY), ny0 = Float(1 - b.maxX), ny1 = Float(1 - b.minX)
                guard let d = depth.median(nx0, nx1, ny0, ny1), d > 0.3, d <= Self.MAX_DEPTH_M else { continue }
                let px = (nx0 + nx1) / 2 * imgW, py = (ny0 + ny1) / 2 * imgH
                // ARKit camera: +X right, +Y up, looks down -Z (image rows go down)
                let X = (px - K[2][0]) / K[0][0] * d, Y = -(py - K[2][1]) / K[1][1] * d
                let w = T * SIMD4<Float>(X, Y, -d, 1)
                out.append(Sighting(type: m.type, name: m.name, p: SIMD3<Float>(w.x, w.y, w.z), cam: cam, depth: d))
            }
            DispatchQueue.main.async {
                self?.busy = false
                done(out)
            }
        }
    }
}

/// The LiDAR depth map (landscape, metres) and confidence, copied so the frame is not held.
struct DepthCopy {
    let w: Int, h: Int
    let z: [Float32]
    let conf: [UInt8]

    init(_ sd: ARDepthData) {
        let dm = sd.depthMap
        CVPixelBufferLockBaseAddress(dm, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly) }
        w = CVPixelBufferGetWidth(dm); h = CVPixelBufferGetHeight(dm)
        let row = CVPixelBufferGetBytesPerRow(dm), base = CVPixelBufferGetBaseAddress(dm)!
        var z = [Float32](repeating: 0, count: w * h)
        for y in 0..<h {
            let r = base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)
            for x in 0..<w { z[y * w + x] = r[x] }
        }
        self.z = z
        var conf = [UInt8](repeating: 2, count: w * h)
        if let cm = sd.confidenceMap {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
            let crow = CVPixelBufferGetBytesPerRow(cm), cbase = CVPixelBufferGetBaseAddress(cm)!
            for y in 0..<h {
                let r = cbase.advanced(by: y * crow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { conf[y * w + x] = r[x] }
            }
            CVPixelBufferUnlockBaseAddress(cm, .readOnly)
        }
        self.conf = conf
    }

    /// Median depth over the box (sensor coords 0-1), medium/high confidence only; nil when too little is known.
    func median(_ x0: Float, _ x1: Float, _ y0: Float, _ y1: Float) -> Float? {
        let a = max(0, Int(x0 * Float(w))), b = min(w - 1, Int(x1 * Float(w)))
        let c = max(0, Int(y0 * Float(h))), d = min(h - 1, Int(y1 * Float(h)))
        guard a <= b, c <= d else { return nil }
        var v: [Float] = []
        for y in c...d { for x in a...b where conf[y * w + x] >= 1 && z[y * w + x] > 0 { v.append(z[y * w + x]) } }
        guard v.count >= 2 else { return nil }
        v.sort()
        return v[v.count / 2]
    }
}
