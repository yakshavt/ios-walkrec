import ARKit
import Foundation

/// 7 Dec (owner): "3D LiDAR data should go to the venue's folder in the scan bucket". At Stop, the walk's LiDAR mesh
/// (ARKit's ARMeshAnchors, world space, metres) is written to a binary PLY file: vertices (float x y z) and faces
/// (3 vertex indices + ARKit's class: 0 none, 1 wall, 2 floor, 3 ceiling, 4 table, 5 seat, 6 window, 7 door).
/// Written anchor by anchor straight to disk, so a big mesh never sits in memory twice. The server keeps it as
/// mesh.ply in the walk's folder (POST /api/jobs/<walk>/mesh); the bucket sync copies it to <venue>/floor<N>/<walk>/.
enum MeshExport {
    struct Result { let url: URL; let vertices: Int; let faces: Int; let bytes: Int; let ms: Int }

    static func write(_ anchors: [ARMeshAnchor]) throws -> Result? {
        let t0 = Date()
        let usable = anchors.filter { $0.geometry.faces.indexCountPerPrimitive == 3 && $0.geometry.vertices.count > 0 }
        let nv = usable.reduce(0) { $0 + $1.geometry.vertices.count }
        let nf = usable.reduce(0) { $0 + $1.geometry.faces.count }
        guard nv > 0, nf > 0 else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("walk-mesh-\(UUID().uuidString.prefix(8)).ply")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        let header = "ply\nformat binary_little_endian 1.0\ncomment Meeneko Scan LiDAR mesh, ARKit world space, metres\n" +
            "element vertex \(nv)\nproperty float x\nproperty float y\nproperty float z\n" +
            "element face \(nf)\nproperty list uchar uint vertex_indices\nproperty uchar classification\nend_header\n"
        try fh.write(contentsOf: Data(header.utf8))

        // vertices: each anchor's local vertices moved into the world
        for a in usable {
            let g = a.geometry, T = a.transform, vb = g.vertices
            let p = vb.buffer.contents().advanced(by: vb.offset)
            var out = Data(capacity: vb.count * 12)
            for i in 0..<vb.count {
                let f = p.advanced(by: i * vb.stride).assumingMemoryBound(to: Float.self)
                let w = T * SIMD4<Float>(f[0], f[1], f[2], 1)
                withUnsafeBytes(of: w.x.bitPattern.littleEndian) { out.append(contentsOf: $0) }
                withUnsafeBytes(of: w.y.bitPattern.littleEndian) { out.append(contentsOf: $0) }
                withUnsafeBytes(of: w.z.bitPattern.littleEndian) { out.append(contentsOf: $0) }
            }
            try fh.write(contentsOf: out)
        }
        // faces: indices shifted by the vertices of the anchors before
        var base: UInt32 = 0
        for a in usable {
            let g = a.geometry, fb = g.faces
            let ip = fb.buffer.contents()
            let isz = fb.bytesPerIndex
            let cls = g.classification
            var out = Data(capacity: fb.count * 14)
            for fi in 0..<fb.count {
                out.append(3)
                for k in 0..<3 {
                    let off = (fi * 3 + k) * isz
                    let v: UInt32 = isz == 4 ? ip.load(fromByteOffset: off, as: UInt32.self)
                                             : UInt32(ip.load(fromByteOffset: off, as: UInt16.self))
                    withUnsafeBytes(of: (v + base).littleEndian) { out.append(contentsOf: $0) }
                }
                var c: UInt8 = 0
                if let cls, fi < cls.count {
                    c = cls.buffer.contents().advanced(by: cls.offset + fi * cls.stride).load(as: UInt8.self)
                }
                out.append(c)
            }
            try fh.write(contentsOf: out)
            base += UInt32(g.vertices.count)
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return Result(url: url, vertices: nv, faces: nf, bytes: bytes, ms: Int(Date().timeIntervalSince(t0) * 1000))
    }
}
