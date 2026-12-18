import SwiftUI

/// The scan person's bird's-eye plan (ScanPlan): LiDAR floor (pale green = scanned), walls, the walked path, the
/// walker, and dots: 🟤 doors, 🔵 junctions, 🟠 side corridors not walked yet, 🔴 hotspots.
struct ScanMapView: View {
    let snap: ScanPlan.Snapshot
    var labels = false

    static func color(_ k: ScanPlan.Kind) -> Color {
        switch k {
        case .door: return Color(red: 0.55, green: 0.33, blue: 0.13)
        case .junction: return .blue
        case .open: return .orange
        case .hotspot: return .red
        }
    }

    var body: some View {
        Canvas { ctx, size in
            // world box: the image and the path
            var x0 = snap.minX, z0 = snap.minZ
            var x1 = snap.minX + Float(snap.w) * snap.cell, z1 = snap.minZ + Float(snap.h) * snap.cell
            if snap.image == nil, let f = snap.path.first { x0 = f.x; x1 = f.x; z0 = f.y; z1 = f.y }
            for p in snap.path { x0 = min(x0, p.x); x1 = max(x1, p.x); z0 = min(z0, p.y); z1 = max(z1, p.y) }
            let pad: Float = 1.5
            x0 -= pad; z0 -= pad; x1 += pad; z1 += pad
            let k = CGFloat(min(Float(size.width) / max(x1 - x0, 4), Float(size.height) / max(z1 - z0, 4)))
            let ox = (size.width - CGFloat(x1 - x0) * k) / 2, oy = (size.height - CGFloat(z1 - z0) * k) / 2
            func pt(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: ox + CGFloat(p.x - x0) * k, y: oy + CGFloat(p.y - z0) * k) }

            if let img = snap.image {
                let r = CGRect(origin: pt(SIMD2(snap.minX, snap.minZ)), size: CGSize(width: CGFloat(snap.w) * CGFloat(snap.cell) * k,
                                                                                    height: CGFloat(snap.h) * CGFloat(snap.cell) * k))
                ctx.withCGContext { cg in
                    cg.interpolationQuality = .none
                    // CGContext draws images upside down in SwiftUI's flipped space: flip around the rect
                    cg.saveGState()
                    cg.translateBy(x: 0, y: r.maxY + r.minY)
                    cg.scaleBy(x: 1, y: -1)
                    cg.draw(img, in: r)
                    cg.restoreGState()
                }
            }
            if snap.path.count >= 2 {
                var p = Path()
                p.move(to: pt(snap.path[0]))
                for q in snap.path.dropFirst() { p.addLine(to: pt(q)) }
                ctx.stroke(p, with: .color(.blue.opacity(0.75)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
            let r: CGFloat = labels ? 7 : 4.5
            for d in snap.dots {
                let c = pt(d.p)
                let e = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                ctx.fill(Path(ellipseIn: e), with: .color(Self.color(d.kind)))
                ctx.stroke(Path(ellipseIn: e), with: .color(.white), lineWidth: 1.5)
                if labels && (d.kind == .hotspot || d.kind == .open) {
                    ctx.draw(Text(d.label).font(.caption2.bold()).foregroundColor(.black), at: CGPoint(x: c.x, y: c.y - r - 7))
                }
            }
            if let m = snap.me {
                let c = pt(m)
                var a = Path()
                let h = CGFloat(snap.heading), L: CGFloat = labels ? 16 : 11
                a.move(to: CGPoint(x: c.x + sin(h) * L, y: c.y - cos(h) * L))
                a.addLine(to: CGPoint(x: c.x + sin(h + 2.5) * L * 0.6, y: c.y - cos(h + 2.5) * L * 0.6))
                a.addLine(to: CGPoint(x: c.x + sin(h - 2.5) * L * 0.6, y: c.y - cos(h - 2.5) * L * 0.6))
                a.closeSubpath()
                ctx.fill(a, with: .color(.blue))
                ctx.stroke(a, with: .color(.white), lineWidth: 1.5)
            }
        }
        .background(Color(white: 0.97))
    }
}

/// Small plan in the corner while recording; tap for the full screen with the legend.
struct ScanMini: View {
    let snap: ScanPlan.Snapshot
    @State private var full = false

    var body: some View {
        ScanMapView(snap: snap)
            .frame(width: 230, height: 230)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .bottomLeading) {
                Text(summary).font(.caption2.bold()).padding(4).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(4)
            }
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white, lineWidth: 2))
            .shadow(radius: 3)
            .onTapGesture { full = true }
            .fullScreenCover(isPresented: $full) { ScanFull(snap: snap) }
    }

    private var summary: String {
        let open = snap.dots.filter { $0.kind == .open }.count
        return "\(Int(snap.floorM2)) m² scanned" + (open > 0 ? " · \(open) 🟠" : "")
    }
}

struct ScanFull: View {
    let snap: ScanPlan.Snapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Scan coverage · this floor").font(.headline)
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(.borderedProminent)
            }
            HStack(spacing: 14) {
                legend(Color(red: 0.89, green: 0.95, blue: 0.91), "Floor scanned")
                legend(Color(white: 0.29), "Wall")
                legend(.blue, "Walked")
                ForEach([ScanPlan.Kind.door, .junction, .open, .hotspot], id: \.self) { k in
                    legend(ScanMapView.color(k), k == .door ? "Door" : k == .junction ? "Junction" : k == .open ? "Not walked yet" : "Hotspot", dot: true)
                }
                Spacer()
            }.font(.caption)
            ScanMapView(snap: snap, labels: true)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text("\(Int(snap.floorM2)) m² of floor seen by LiDAR · \(snap.dots.filter { $0.kind == .open }.count) side corridors not walked yet · the plan is in the walk's own frame (not north-up)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private func legend(_ c: Color, _ t: String, dot: Bool = false) -> some View {
        HStack(spacing: 4) {
            if dot { Circle().fill(c).frame(width: 10, height: 10) } else { RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 14, height: 10) }
            Text(t)
        }
    }
}
