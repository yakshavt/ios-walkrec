import SwiftUI

/// 1 Dec (owner): "if I select a map, show the last preview on the right side: an easy visual clue".
/// The map picked to extend: the last photo of its newest walk (where it ended, usually where the next walk starts)
/// and the map from above with that end marked. Data: /api/maps/<token> and /api/maps/<token>/last.jpg.
struct MapSketch: Equatable {
    var pts: [CGPoint] = []          // floor plan: x right, -z up
    var edges: [(Int, Int)] = []
    var floors: [Int] = []
    var end: Int? = nil
    var pins: [(name: String, node: Int)] = []

    static func == (a: MapSketch, b: MapSketch) -> Bool { a.pts == b.pts && a.end == b.end }

    init() {}
    init(_ m: [String: Any]) {
        let nodes = (m["nodes"] as? [[Double]]) ?? []
        pts = nodes.map { CGPoint(x: $0[0], y: -$0[2]) }
        edges = ((m["edges"] as? [[Int]]) ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        floors = (m["floors"] as? [Int]) ?? []
        end = m["last_end"] as? Int
        pins = ((m["pins"] as? [[String: Any]]) ?? []).compactMap { p in
            guard let n = p["name"] as? String, let i = p["node"] as? Int else { return nil }
            return (n, i)
        }
    }
}

struct MapPreview: View {
    let token: String
    let sketch: MapSketch?
    let name: String
    /// 1 Dec (owner): tap a hotspot (pin dot) on the mini map: it turns yellow and the photo shows that spot.
    @State private var picked: Int? = nil

    private var photoURL: URL {
        if let i = picked, let s = sketch, i < s.pins.count {
            var c = URLComponents(url: Api.base.appendingPathComponent("maps/\(token)/photo.jpg"), resolvingAgainstBaseURL: false)!
            c.queryItems = [URLQueryItem(name: "node", value: String(s.pins[i].node)), URLQueryItem(name: "pin", value: String(i))]
            return c.url!
        }
        return Api.base.appendingPathComponent("maps/\(token)/last.jpg")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.caption.bold()).lineLimit(1)
            AsyncImage(url: photoURL) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else if phase.error != nil {
                    Color.gray.opacity(0.3).overlay(Text("No photo").font(.caption2))
                } else {
                    Color.gray.opacity(0.2).overlay(ProgressView())
                }
            }
            .frame(width: 170, height: 220).clipped()
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .id(photoURL)
            .overlay(alignment: .bottomLeading) {
                Text(picked.flatMap { i in sketch.map { "📍 \($0.pins[i].name)" } } ?? "Last walk ended here").font(.caption2.bold()).padding(4)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(4)
            }
            if let s = sketch, s.pts.count >= 2 {
                Canvas { ctx, size in draw(s, ctx, size) }
                    .frame(width: 170, height: 130)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { pt in tap(s, pt, CGSize(width: 170, height: 130)) }
                Text(picked == nil ? "● end of the last walk · tap a dot to see that spot" : "Tap the yellow dot again for the last walk")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    /// The end's floor only (other floors would draw on top of it), fitted into the box, north up.
    private func layout(_ s: MapSketch, _ size: CGSize) -> (on: (Int) -> Bool, at: (Int) -> CGPoint)? {
        let f = s.end.flatMap { $0 < s.floors.count ? s.floors[$0] : nil }
        let on = { (i: Int) -> Bool in f == nil || i >= s.floors.count || s.floors[i] == f! }
        let use = s.pts.indices.filter(on)
        guard !use.isEmpty else { return nil }
        let xs = use.map { s.pts[$0].x }, ys = use.map { s.pts[$0].y }
        let x0 = xs.min()!, y0 = ys.min()!
        let w = max(xs.max()! - x0, 1), h = max(ys.max()! - y0, 1)
        let k = min((size.width - 16) / w, (size.height - 16) / h)
        let ox = (size.width - w * k) / 2, oy = (size.height - h * k) / 2
        return (on, { i in CGPoint(x: ox + (s.pts[i].x - x0) * k, y: size.height - (oy + (s.pts[i].y - y0) * k)) })
    }

    /// The pin dot nearest the tap (within 24 pt) is picked; tapping the picked one again goes back to the last walk.
    private func tap(_ s: MapSketch, _ pt: CGPoint, _ size: CGSize) {
        guard let (on, at) = layout(s, size) else { return }
        let hit = s.pins.indices.filter { s.pins[$0].node < s.pts.count && on(s.pins[$0].node) }
            .map { ($0, hypot(at(s.pins[$0].node).x - pt.x, at(s.pins[$0].node).y - pt.y)) }
            .min { $0.1 < $1.1 }
        if let (i, d) = hit, d < 24 { picked = picked == i ? nil : i } else { picked = nil }
    }

    private func draw(_ s: MapSketch, _ ctx: GraphicsContext, _ size: CGSize) {
        guard let (on, at) = layout(s, size) else { return }
        var path = Path()
        for (a, b) in s.edges where on(a) && on(b) && a < s.pts.count && b < s.pts.count {
            path.move(to: at(a)); path.addLine(to: at(b))
        }
        ctx.stroke(path, with: .color(.cyan), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        for (i, p) in s.pins.enumerated() where p.node < s.pts.count && on(p.node) && i != picked {
            let c = at(p.node)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.orange))
        }
        if let e = s.end, e < s.pts.count {
            let c = at(e)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 7, y: c.y - 7, width: 14, height: 14)), with: .color(.white))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.green))
        }
        if let i = picked, i < s.pins.count, s.pins[i].node < s.pts.count {          // the picked hotspot: big yellow
            let c = at(s.pins[i].node)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18)), with: .color(.black.opacity(0.6)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 7, y: c.y - 7, width: 14, height: 14)), with: .color(.yellow))
        }
    }
}
