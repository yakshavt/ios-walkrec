import ARKit
import CoreGraphics
import simd
import UIKit

/// 1 Dec (owner): a bird's-eye floor plan for the scan person, like the station viewer, drawn from the LiDAR mesh
/// while walking: where the scan is done, and dots in front of doors, junctions and hotspots.
///
/// ARKit's scene mesh (LiDAR iPads) labels each face floor / wall / door / window / ceiling / table / seat. Faces are
/// dropped onto a CELL_M grid seen from above: floor faces fill the walkable area, wall / door faces between
/// WALL_LO and WALL_HI above the floor draw the walls. The shown floor is the one under the walker.
/// Dots: doorways and side corridors are gaps in the wall beside the walked path (rays cast left and right of it);
/// a side corridor nobody walked into is orange (not scanned yet). Mesh "door" faces add doors the gaps missed.
/// Hotspots (📍 marks, kept signs) sit DOT_FRONT_M in front of the sign, towards the path.
/// Everything stays on the iPad; ARKit's own frame (x right, z back), so it matches the walk and the pins.
final class ScanPlan: @unchecked Sendable {
    static let CELL_M: Float = 0.1
    static let WALL_LO: Float = 0.3, WALL_HI: Float = 2.2
    static let FLOOR_BAND_M: Float = 0.6          // floor faces within this of the walker's floor height
    static let EYE_M: Float = 1.35                // device height above the floor when no floor seen yet
    static let RAY_MAX_M: Float = 4.0
    static let DOOR_MIN_M: Float = 0.6, DOOR_MAX_M: Float = 2.2, SIDE_MAX_M: Float = 14
    static let DOT_FRONT_M: Float = 0.7
    static let MAX_PX = 2400

    struct Cell: Hashable { let x: Int32, z: Int32 }
    struct Hit { let c: Cell; let y: Float }
    enum Kind: String { case door, junction, open, hotspot }
    struct Dot: Identifiable {
        let id = UUID()
        let kind: Kind
        let p: SIMD2<Float>          // plan (x, z)
        let label: String
    }
    struct Snapshot {
        var image: CGImage?
        var minX: Float = 0, minZ: Float = 0, cell: Float = CELL_M, w = 0, h = 0
        var path: [SIMD2<Float>] = []
        var dots: [Dot] = []
        var me: SIMD2<Float>? = nil, heading: Float = 0      // heading: radians, 0 = -z (up on the plan), clockwise
        var floorM2: Float = 0
        var empty: Bool { image == nil && path.count < 2 }
    }

    private let q = DispatchQueue(label: "walkrec.plan", qos: .utility)
    // queue-owned
    private var cells: [UUID: (floor: [Hit], wall: [Hit], door: [Hit])] = [:]
    private var pending: [UUID: ARMeshAnchor] = [:]
    private var path: [SIMD3<Float>] = []
    // 7 Dec: set by the caller, cleared when the snapshot is built. The old queue-owned `busy` could never be true when
    // checked (serial queue), so one snapshot a second piled up once a snapshot took > 1 s: replies came 105 s late,
    // 76 % CPU, and the backlog kept the app busy for minutes after Stop (runs cbd017, e219c5 never saved their map).
    private let flight = NSLock()
    private var inFlight = false

    // MARK: input (any thread)

    func meshChanged(_ anchors: [ARAnchor]) {
        let ms = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !ms.isEmpty else { return }
        q.async { for m in ms { self.pending[m.identifier] = m } }
    }

    func meshRemoved(_ anchors: [ARAnchor]) {
        let ids = anchors.compactMap { ($0 as? ARMeshAnchor)?.identifier }
        guard !ids.isEmpty else { return }
        q.async { for i in ids { self.cells[i] = nil; self.pending[i] = nil } }
    }

    /// The walk, every walk of this AR session (a new walk keeps the old ones: same world, so the plan grows).
    func walked(_ p: SIMD3<Float>) { q.async { if self.path.last.map({ simd_distance($0, p) > 0.2 }) ?? true { self.path.append(p) } } }

    /// AR world reset (jump, restart): the old mesh and path are in another frame.
    func clear() { q.async { self.cells = [:]; self.pending = [:]; self.path = [] } }

    /// Builds a snapshot off the main thread; `done` on the main thread. Skipped while the last one is still running.
    func snapshot(me: SIMD3<Float>?, fwd: SIMD3<Float>?, pins: [(name: String, p: SIMD3<Float>)], done: @escaping (Snapshot) -> Void) {
        flight.lock()
        if inFlight { flight.unlock(); return }        // the last one is still being built: skip this second
        inFlight = true
        flight.unlock()
        q.async {
            let todo = self.pending; self.pending = [:]
            for (id, a) in todo { self.cells[id] = Self.raster(a) }
            let s = self.compose(me: me, fwd: fwd, pins: pins)
            self.flight.lock(); self.inFlight = false; self.flight.unlock()
            DispatchQueue.main.async { done(s) }
        }
    }

    // MARK: mesh -> cells

    static func cell(_ x: Float, _ z: Float) -> Cell { Cell(x: Int32((x / CELL_M).rounded(.down)), z: Int32((z / CELL_M).rounded(.down))) }

    private static func raster(_ a: ARMeshAnchor) -> (floor: [Hit], wall: [Hit], door: [Hit]) {
        let g = a.geometry
        let T = a.transform
        let vb = g.vertices, fb = g.faces
        let vp = vb.buffer.contents().advanced(by: vb.offset)
        var V = [SIMD3<Float>](repeating: .zero, count: vb.count)
        for i in 0..<vb.count {
            let f = vp.advanced(by: i * vb.stride).assumingMemoryBound(to: Float.self)
            let w = T * SIMD4<Float>(f[0], f[1], f[2], 1)
            V[i] = SIMD3(w.x, w.y, w.z)
        }
        let ip = fb.buffer.contents()
        let cls = g.classification
        var floor: [Hit] = [], wall: [Hit] = [], door: [Hit] = []
        for fi in 0..<fb.count {
            var idx = [Int](repeating: 0, count: 3)
            for k in 0..<3 {
                let o = (fi * 3 + k) * fb.bytesPerIndex
                idx[k] = fb.bytesPerIndex == 4 ? Int(ip.load(fromByteOffset: o, as: UInt32.self)) : Int(ip.load(fromByteOffset: o, as: UInt16.self))
            }
            let a0 = V[idx[0]], a1 = V[idx[1]], a2 = V[idx[2]]
            var n = simd_cross(a1 - a0, a2 - a0)
            let area = simd_length(n) / 2
            guard area > 1e-6 else { continue }
            n /= area * 2
            var kind = ARMeshClassification.none
            if let c = cls {
                let raw = c.buffer.contents().advanced(by: c.offset + fi * c.stride).load(as: UInt8.self)
                kind = ARMeshClassification(rawValue: Int(raw)) ?? .none
            }
            let yc = (a0.y + a1.y + a2.y) / 3
            switch kind {
            case .floor:
                fill(a0, a1, a2, yc, into: &floor)
            case .wall, .window:
                edges(a0, a1, a2, into: &wall)
            case .door:
                edges(a0, a1, a2, into: &door)
            case .ceiling, .table, .seat:
                continue
            default:                                    // unlabelled: upright faces are walls, level facing-up are floor
                if abs(n.y) < 0.35 { edges(a0, a1, a2, into: &wall) } else if n.y > 0.85 { fill(a0, a1, a2, yc, into: &floor) }
            }
        }
        return (floor, wall, door)
    }

    /// A floor triangle: every cell whose centre is inside it (plus its corners: small faces).
    private static func fill(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ y: Float, into out: inout [Hit]) {
        let s = CELL_M
        let x0 = Int32((min(a.x, b.x, c.x) / s).rounded(.down)), x1 = Int32((max(a.x, b.x, c.x) / s).rounded(.down))
        let z0 = Int32((min(a.z, b.z, c.z) / s).rounded(.down)), z1 = Int32((max(a.z, b.z, c.z) / s).rounded(.down))
        if (x1 - x0) * (z1 - z0) > 4000 { return }
        if x0 == x1 && z0 == z1 { out.append(Hit(c: Cell(x: x0, z: z0), y: y)); return }
        func side(_ p: SIMD2<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>) -> Float { (v.x - u.x) * (p.y - u.z) - (v.z - u.z) * (p.x - u.x) }
        for cx in x0...x1 {
            for cz in z0...z1 {
                let p = SIMD2<Float>((Float(cx) + 0.5) * s, (Float(cz) + 0.5) * s)
                let d1 = side(p, a, b), d2 = side(p, b, c), d3 = side(p, c, a)
                let neg = d1 < 0 || d2 < 0 || d3 < 0, pos = d1 > 0 || d2 > 0 || d3 > 0
                if !(neg && pos) { out.append(Hit(c: Cell(x: cx, z: cz), y: y)) }
            }
        }
        for v in [a, b, c] { out.append(Hit(c: cell(v.x, v.z), y: y)) }
    }

    /// An upright face seen from above is a line: its edges, a point every half cell, each with its own height.
    private static func edges(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, into out: inout [Hit]) {
        for (u, v) in [(a, b), (b, c), (c, a)] {
            let n = max(1, Int(simd_length(SIMD2(v.x - u.x, v.z - u.z)) / (CELL_M / 2)))
            for k in 0...n {
                let p = u + (v - u) * Float(k) / Float(n)
                out.append(Hit(c: cell(p.x, p.z), y: p.y))
            }
        }
    }

    // MARK: compose

    private func compose(me: SIMD3<Float>?, fwd: SIMD3<Float>?, pins: [(name: String, p: SIMD3<Float>)]) -> Snapshot {
        var s = Snapshot()
        // the walker's floor: floor faces near below them, else device height
        let ref = me ?? path.last
        var floorY: Float? = nil
        if let r = ref {
            var ys: [Float] = []
            let rc = Self.cell(r.x, r.z)
            for (_, v) in cells {
                for h in v.floor where abs(h.c.x - rc.x) < 20 && abs(h.c.z - rc.z) < 20 && h.y < r.y - 0.5 && h.y > r.y - 2.2 { ys.append(h.y) }
            }
            if ys.count >= 10 { ys.sort(); floorY = ys[ys.count / 2] } else { floorY = r.y - Self.EYE_M }
        }
        let fy = floorY ?? 0
        var floor = Set<Cell>(), wall = Set<Cell>(), door = Set<Cell>()
        for (_, v) in cells {
            for h in v.floor where floorY == nil || abs(h.y - fy) < Self.FLOOR_BAND_M { floor.insert(h.c) }
            for h in v.wall where floorY == nil || (h.y - fy > Self.WALL_LO && h.y - fy < Self.WALL_HI) { wall.insert(h.c) }
            for h in v.door where floorY == nil || (h.y - fy > Self.WALL_LO && h.y - fy < Self.WALL_HI) { door.insert(h.c) }
        }
        floor.subtract(wall)
        // this floor's walk only (another floor's walk would cross the plan)
        let P = path.filter { floorY == nil || abs($0.y - Self.EYE_M - fy) < 1.6 }.map { SIMD2($0.x, $0.z) }
        s.path = P
        if let m = me { s.me = SIMD2(m.x, m.z) }
        if let f = fwd { s.heading = atan2(f.x, -f.z) }
        s.floorM2 = Float(floor.count) * Self.CELL_M * Self.CELL_M
        let all = floor.union(wall).union(door)
        if !all.isEmpty {
            var x0 = Int32.max, x1 = Int32.min, z0 = Int32.max, z1 = Int32.min
            for c in all { x0 = min(x0, c.x); x1 = max(x1, c.x); z0 = min(z0, c.z); z1 = max(z1, c.z) }
            for p in P { let c = Self.cell(p.x, p.y); x0 = min(x0, c.x); x1 = max(x1, c.x); z0 = min(z0, c.z); z1 = max(z1, c.z) }
            let w = Int(x1 - x0 + 1), h = Int(z1 - z0 + 1)
            if w <= Self.MAX_PX && h <= Self.MAX_PX {
                s.image = Self.paint(w: w, h: h, x0: x0, z0: z0, floor: floor, wall: wall, door: door)
                s.minX = Float(x0) * Self.CELL_M; s.minZ = Float(z0) * Self.CELL_M; s.w = w; s.h = h
            }
        }
        s.dots = dots(P, floor: floor, wall: wall.union(door), door: door, pins: pins, fy: fy)
        return s
    }

    private static func paint(w: Int, h: Int, x0: Int32, z0: Int32, floor: Set<Cell>, wall: Set<Cell>, door: Set<Cell>) -> CGImage? {
        var px = [UInt32](repeating: 0, count: w * h)                 // RGBA, premultiplied, little-endian ABGR
        func put(_ c: Cell, _ rgba: UInt32) {
            let i = Int(c.z - z0) * w + Int(c.x - x0)
            if i >= 0 && i < px.count { px[i] = rgba }
        }
        for c in floor { put(c, 0xFF_E8_F2_E4) }        // pale green: floor seen = scanned
        for c in wall { put(c, 0xFF_4A_4A_4A) }         // dark grey walls
        for c in door { put(c, 0xFF_2E_6B_B0) }         // brown doors (ABGR)
        let data = Data(bytes: px, count: px.count * 4) as CFData
        guard let prov = CGDataProvider(data: data) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: dots

    /// Rays left and right of the walked path: the wall beside it, and gaps in that wall (doorways, side corridors).
    private func dots(_ P: [SIMD2<Float>], floor: Set<Cell>, wall: Set<Cell>, door: Set<Cell>,
                      pins: [(name: String, p: SIMD3<Float>)], fy: Float) -> [Dot] {
        var out: [Dot] = []
        // the path every 0.25 m
        var S: [SIMD2<Float>] = []
        for p in P where S.last.map({ simd_distance($0, p) >= 0.25 }) ?? true { S.append(p) }
        func wallNear(_ p: SIMD2<Float>) -> Bool {
            let c = Self.cell(p.x, p.y)
            for dx in Int32(-1)...1 { for dz in Int32(-1)...1 where wall.contains(Cell(x: c.x + dx, z: c.z + dz)) { return true } }
            return false
        }
        func cast(_ o: SIMD2<Float>, _ d: SIMD2<Float>) -> Float? {
            var t: Float = 0.3
            while t <= Self.RAY_MAX_M { if wallNear(o + d * t) { return t }; t += Self.CELL_M }
            return nil
        }
        func walkedNear(_ p: SIMD2<Float>, _ r: Float) -> Bool { P.contains { simd_distance($0, p) < r } }
        if S.count >= 5 {
            for side: Float in [-1, 1] {
                var hit: [Float?] = [], nrm: [SIMD2<Float>] = []
                for i in S.indices {
                    let a = S[max(0, i - 2)], b = S[min(S.count - 1, i + 2)]
                    var t = b - a
                    let L = simd_length(t)
                    if L < 0.2 { hit.append(nil); nrm.append(.zero); continue }
                    t /= L
                    let n = SIMD2<Float>(-t.y, t.x) * side
                    nrm.append(n)
                    hit.append(cast(S[i], n))
                }
                var i = 0
                while i < S.count {
                    // a wall beside the path, then a stretch where it is gone (or much further away), then a wall again
                    guard i > 0, let base = hit[i - 1], nrm[i] != .zero, hit[i].map({ $0 > base + 1.0 }) ?? true else { i += 1; continue }
                    var j = i
                    while j < S.count, hit[j].map({ $0 > base + 1.0 }) ?? true, nrm[j] != .zero { j += 1 }
                    let closes = j < S.count && hit[j].map { abs($0 - base) < 0.6 } == true
                    let len = simd_distance(S[i], S[max(i, j - 1)]) + 0.25
                    let mid = (i + j - 1) / 2
                    let n = nrm[mid]
                    let at = S[mid] + n * max(0, base - Self.DOT_FRONT_M)
                    // only with floor seen through the gap (else it is a hole in the mesh, not an opening)
                    let through = S[mid] + n * (base + 0.6)
                    let seen = floor.contains(Self.cell(through.x, through.y)) || walkedNear(through, 1.0)
                    if seen && closes && len >= Self.DOOR_MIN_M && len <= Self.DOOR_MAX_M {
                        out.append(Dot(kind: .door, p: at, label: "Doorway"))
                    } else if seen && len > Self.DOOR_MAX_M && len <= Self.SIDE_MAX_M {
                        let beyond = S[mid] + n * (base + 2.0)
                        let walked = walkedNear(beyond, 1.5)
                        out.append(Dot(kind: walked ? .junction : .open, p: S[mid], label: walked ? "Junction" : "Not walked yet"))
                    }
                    i = max(j, i + 1)
                }
            }
        }
        // doors ARKit labelled that no gap found: groups of door cells
        var left = door
        while let c0 = left.first {
            var comp: [Cell] = [], stack = [c0]
            left.remove(c0)
            while let c = stack.popLast() {
                comp.append(c)
                for dx in Int32(-1)...1 { for dz in Int32(-1)...1 {
                    let n = Cell(x: c.x + dx, z: c.z + dz)
                    if left.remove(n) != nil { stack.append(n) }
                } }
            }
            guard comp.count >= 5 else { continue }
            let cx = comp.reduce(SIMD2<Float>.zero) { $0 + SIMD2((Float($1.x) + 0.5) * Self.CELL_M, (Float($1.z) + 0.5) * Self.CELL_M) } / Float(comp.count)
            let p = toward(cx, P)
            if !out.contains(where: { $0.kind == .door && simd_distance($0.p, p) < 1.2 }) { out.append(Dot(kind: .door, p: p, label: "Door")) }
        }
        // the same junction found from both sides / neighbouring samples: one dot
        var merged: [Dot] = []
        for d in out where !merged.contains(where: { $0.kind == d.kind && simd_distance($0.p, d.p) < (d.kind == .door ? 0.8 : 2.5) }) { merged.append(d) }
        // hotspots: in front of the sign, towards the walked path
        for pin in pins where abs(pin.p.y - fy) < 3.5 {
            merged.append(Dot(kind: .hotspot, p: toward(SIMD2(pin.p.x, pin.p.z), P), label: pin.name))
        }
        return merged
    }

    /// DOT_FRONT_M from a wall point towards the nearest walked point (on the walkway in front of it).
    private func toward(_ p: SIMD2<Float>, _ P: [SIMD2<Float>]) -> SIMD2<Float> {
        guard let q = P.min(by: { simd_distance($0, p) < simd_distance($1, p) }) else { return p }
        let d = simd_distance(q, p)
        return d <= Self.DOT_FRONT_M ? q : p + (q - p) / d * Self.DOT_FRONT_M
    }
}
