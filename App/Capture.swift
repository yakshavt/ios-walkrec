import ARKit
import CoreImage
import Foundation

/// One keyframe as the server takes it: portrait JPEG, its camera (ARKit world, WebXR axes: looks down -Z, +Y up),
/// lens, and the LiDAR depth + confidence rotated alike.
struct Keyframe {
    let jpeg: Data
    let pose: simd_float4x4
    let K: (fx: Float, fy: Float, cx: Float, cy: Float)
    let depthW: Int, depthH: Int
    let mm: Data          // raw deflate of UInt16 millimetres, row-major, portrait (empty: no LiDAR)
    let conf: Data        // raw deflate of UInt8 0/1/2
    let validShare: Float // share of depth pixels with medium/high confidence
    /// Phones without LiDAR (iPhone 13, 30 Nov): ARKit's own tracked points seen in this photo, [u, v, metres] in
    /// JPEG pixels, like ARCore's hit-tests on Android. The server scales VGGT's depth with them.
    var probes: [[Float]] = []

    func json() -> [String: Any] {
        var m: [Float] = []
        for c in 0..<4 { for r in 0..<4 { m.append(pose[c][r]) } }    // column-major, like WebXR
        var j: [String: Any] = ["jpeg": jpeg.base64EncodedString(), "refFromCamera": m,
                                "intrinsics": ["fx": K.fx, "fy": K.fy, "cx": K.cx, "cy": K.cy]]
        if !mm.isEmpty { j["depth"] = ["w": depthW, "h": depthH, "mm": mm.base64EncodedString(), "conf": conf.base64EncodedString()] }
        if !probes.isEmpty { j["probes"] = probes }
        return j
    }
}

enum Capture {
    static let ci = CIContext()
    /// Portrait output width (the 1440 px short side of the sensor image scaled to this).
    static let outW: CGFloat = 600
    /// The sensor image is landscape (ARKit camera: +X along its long side). Rotated 90 deg clockwise to portrait,
    /// the camera's axes become X' = Y, Y' = -X, Z' = Z.
    static let toPortrait = simd_float4x4(columns: (SIMD4<Float>(0, 1, 0, 0), SIMD4<Float>(-1, 0, 0, 0),
                                                    SIMD4<Float>(0, 0, 1, 0), SIMD4<Float>(0, 0, 0, 1)))

    static func portraitPose(_ frame: ARFrame) -> simd_float4x4 { frame.camera.transform * toPortrait }

    /// Depth copied now (cheap), the JPEG made on `queue`; `done` on that queue. Returns false without LiDAR depth.
    static func grab(_ frame: ARFrame, queue: DispatchQueue, done: @escaping (Keyframe?) -> Void) -> Bool {
        let sd = frame.sceneDepth
        let (dw, dh, mmRaw, confRaw, share) = sd.map(rotatedDepth) ?? (0, 0, Data(), Data(), 0)
        let img = frame.capturedImage
        let H = CGFloat(CVPixelBufferGetHeight(img))            // 1440 (short side)
        let s = outW / H
        let k = frame.camera.intrinsics                          // landscape: k[0][0] fx, k[1][1] fy, k[2][0] cx, k[2][1] cy
        let K = (fx: k[1][1] * Float(s), fy: k[0][0] * Float(s), cx: (Float(H) - k[2][1]) * Float(s), cy: k[2][0] * Float(s))
        let pose = portraitPose(frame)
        let image = CIImage(cvPixelBuffer: img).oriented(.right).transformed(by: CGAffineTransform(scaleX: s, y: s))
        let probes = sd == nil ? featureProbes(frame, pose: pose, K: K, w: Float(outW), h: Float(CGFloat(CVPixelBufferGetWidth(img)) * s)) : []
        queue.async {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8]
            guard let jpeg = ci.jpegRepresentation(of: image, colorSpace: cs, options: q) else { return done(nil) }
            var mm = Data(), cf = Data()
            if sd != nil {
                guard let a = try? (mmRaw as NSData).compressed(using: .zlib) as Data,
                      let b = try? (confRaw as NSData).compressed(using: .zlib) as Data else { return done(nil) }
                mm = a; cf = b
            }
            done(Keyframe(jpeg: jpeg, pose: pose, K: K, depthW: dw, depthH: dh, mm: mm, conf: cf, validShare: share, probes: probes))
        }
        return true
    }

    /// Up to 8 of ARKit's tracked points in view, spread over the photo, as [u, v, depth] (portrait JPEG pixels):
    /// the same as Android's ARCore hit-tests. Camera looks down -Z, +Y up (portrait pose).
    static func featureProbes(_ frame: ARFrame, pose: simd_float4x4, K: (fx: Float, fy: Float, cx: Float, cy: Float),
                              w: Float, h: Float) -> [[Float]] {
        guard let pts = frame.rawFeaturePoints?.points, !pts.isEmpty else { return [] }
        let inv = pose.inverse
        var grid: [Int: [Float]] = [:]                 // one point per cell of a 4 x 4 grid, the nearest wins
        for p in pts {
            let c = inv * SIMD4<Float>(p.x, p.y, p.z, 1)
            let z = -c.z
            guard z > 0.3, z < 30 else { continue }
            let u = K.cx + K.fx * c.x / z, v = K.cy - K.fy * c.y / z
            guard u >= 0, u < w, v >= 0, v < h else { continue }
            let cell = Int(u / w * 4) * 4 + Int(v / h * 4)
            if let old = grid[cell], old[2] <= z { continue }
            grid[cell] = [u, v, z]
        }
        return Array(grid.values.prefix(8))
    }

    /// LiDAR map rotated 90 deg clockwise like the image: new (x', y') = old (y', h - 1 - x').
    private static func rotatedDepth(_ sd: ARDepthData) -> (Int, Int, Data, Data, Float) {
        let dm = sd.depthMap
        CVPixelBufferLockBaseAddress(dm, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly) }
        let w = CVPixelBufferGetWidth(dm), h = CVPixelBufferGetHeight(dm)
        let drow = CVPixelBufferGetBytesPerRow(dm)
        let dbase = CVPixelBufferGetBaseAddress(dm)!
        var cbase: UnsafeMutableRawPointer? = nil
        var crow = 0
        let cm = sd.confidenceMap
        if let cm {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
            cbase = CVPixelBufferGetBaseAddress(cm)
            crow = CVPixelBufferGetBytesPerRow(cm)
        }
        defer { if let cm { CVPixelBufferUnlockBaseAddress(cm, .readOnly) } }
        let nw = h, nh = w
        var mm = [UInt16](repeating: 0, count: nw * nh)
        var conf = [UInt8](repeating: 0, count: nw * nh)
        var good = 0
        for yp in 0..<nh {
            for xp in 0..<nw {
                let x = yp, y = h - 1 - xp
                let z = dbase.advanced(by: y * drow).assumingMemoryBound(to: Float32.self)[x]
                let c: UInt8 = cbase.map { $0.advanced(by: y * crow).assumingMemoryBound(to: UInt8.self)[x] } ?? 2
                let i = yp * nw + xp
                mm[i] = z.isFinite && z > 0 ? UInt16(min(65535, Int(z * 1000))) : 0
                conf[i] = c
                if c >= 1 && z > 0.2 && z < 5.5 { good += 1 }
            }
        }
        let mmData = mm.withUnsafeBufferPointer { Data(buffer: $0) }       // little-endian on Apple silicon
        return (nw, nh, mmData, Data(conf), Float(good) / Float(nw * nh))
    }
}
