import CoreLocation
import MapKit
import SwiftUI

/// 1 Dec (owner): place the venue on Earth by aligning its walked paths over the satellite map. The paths sit in the
/// middle of the screen; pan the satellite under them and turn them until the corridors lie on the building.
/// Saved: the frame map's origin (lat, lon) and the true bearing of its forward axis -> server makes the OGC GeoPose
/// and the H3 cells (server/room/venues.py), for the outdoor GeoPose hand-over later.
struct AlignView: View {
    @ObservedObject var store: VenueStore
    let venue: Venue
    let serverMaps: [ServerMap]
    @Environment(\.dismiss) private var dismiss
    @StateObject private var gps = GPSFix()

    @State private var frame = ""
    @State private var nodes: [SIMD2<Double>] = []          // frame floor plan: (x, z)
    @State private var nodeFloor: [Int] = []
    @State private var chains: [[Int]] = []
    @State private var pins: [(name: String, node: Int)] = []
    @State private var floor = 0
    @State private var heading = 0.0
    @State private var centre = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    @State private var goTo: EsriMap.GoTo? = nil              // 7 Dec: Esri satellite map (EsriMap.swift)
    @State private var placed = false
    @State private var busy = false
    @State private var note = ""
    @State private var mpp = 1.0                             // metres per screen point (from the map's span)
    @State private var mid = SIMD2<Double>.zero              // the paths' middle on the shown floor (cached)
    /// The scanned floor plan per floor (server: /api/maps/<token>/plan, walls + floor from the walks' depth).
    @State private var plans: [Int: ScanPlanImage] = [:]
    @State private var planNote = ""
    @State private var showPaths = false

    private static let R = 6378137.0

    var body: some View {
        ZStack(alignment: .top) {
            // walkrec-28: the paths are a screen overlay (fixed at the centre), not map overlays. Rebuilding MapPolylines on
            // every camera frame froze the main thread (Cancel did not respond).
            ZStack(alignment: .bottomLeading) {
                EsriMap(goTo: goTo, onMove: { c, m in centre = c; mpp = m; if goTo != nil { placed = true } }, onTwist: { d in turn(d) })
                Canvas { ctx, size in drawPaths(ctx, size) }.allowsHitTesting(false)
                EsriCredit().padding(.leading, 8).padding(.bottom, 190)
            }
            .ignoresSafeArea()

            VStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("🛰 Place \(venue.name) on the map").font(.headline)
                    Text("Drag the satellite until the scanned walls (dark) and floor (pale) lie on the building. Twist with two fingers (or the buttons) to turn the plan. Zoom in close.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Picker("Map", selection: $frame) {
                            ForEach(mapChoices, id: \.token) { Text($0.name).tag($0.token) }
                        }.pickerStyle(.menu)
                        if Set(nodeFloor).count > 1 {
                            Picker("Floor", selection: $floor) {
                                ForEach(Array(Set(nodeFloor)).sorted(), id: \.self) { Text(Recorder.floorLabel($0)).tag($0) }
                            }.pickerStyle(.menu)
                        }
                        Toggle("Paths", isOn: $showPaths).toggleStyle(.button)
                        Spacer()
                        Button(gps.busy ? "📍 Finding…" : "📍 My GPS") { gps.start() }.buttonStyle(.bordered)
                    }
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.orange) }
                    if !gps.status.isEmpty { Text(gps.status).font(.caption).foregroundStyle(.secondary) }
                    if !planNote.isEmpty { Text(planNote).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                Spacer()
                VStack(spacing: 8) {
                    HStack {
                        Text("Turn \(Int(heading.rounded()))°").monospacedDigit().frame(width: 90, alignment: .leading)
                        Button("−5") { turn(-5) }.buttonStyle(.bordered)
                        Button("−1") { turn(-1) }.buttonStyle(.bordered)
                        Slider(value: $heading, in: 0...359.9)
                        Button("+1") { turn(1) }.buttonStyle(.bordered)
                        Button("+5") { turn(5) }.buttonStyle(.bordered)
                    }
                    HStack {
                        Button("Cancel") { dismiss() }.buttonStyle(.bordered)
                        Button {
                            save()
                        } label: {
                            Text(busy ? "Saving…" : "Save place on map").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).tint(.green).disabled(busy || nodes.isEmpty || !placed)
                    }
                    if !store.error.isEmpty { Text(store.error).font(.caption).foregroundStyle(.red) }
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
            .padding()
        }
        .task {
            frame = (venue.geo?["frame"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? serverMaps.first?.token ?? ""   // serverMaps = this venue's maps only (7 Dec)
            if let h = venue.geo?["heading_deg"] as? Double { heading = h }
            await loadFrame()
            if let la = venue.geo?["lat"] as? Double, let lo = venue.geo?["lon"] as? Double {
                // already placed: open where it was (the paths' middle on screen)
                let (e, n) = Self.enu(centroid, heading)
                let c = CLLocationCoordinate2D(latitude: la + Self.deg(n / Self.R), longitude: lo + Self.deg(e / (Self.R * cos(la * .pi / 180))))
                show(c)
            } else {
                gps.start()
            }
        }
        // the first pick is loaded by .task above; only a later pick from the menu loads again (was loading twice)
        .onChange(of: frame) { old, _ in if !old.isEmpty { Task { await loadFrame() } } }
        .onChange(of: floor) { _, _ in rebuildChains(allEdges) }
        .onChange(of: gps.fix) { _, c in if let c { show(c) } }
    }

    private var mapChoices: [(token: String, name: String)] {
        var out: [(token: String, name: String)] = []
        for t in venue.maps where !out.contains(where: { $0.token == t }) {
            if let m = serverMaps.first(where: { $0.token == t }) { out.append((t, m.name)) }   // skips deleted maps
        }
        for m in serverMaps where !out.contains(where: { $0.token == m.token }) { out.append((m.token, m.name)) }
        return out
    }

    private func show(_ c: CLLocationCoordinate2D) {
        centre = c
        placed = true
        goTo = EsriMap.GoTo(c: c)
    }

    private func turn(_ d: Double) { heading = ((heading + d).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }

    /// The paths' middle (frame x, z): it stays at the screen centre while the user pans.
    private var centroid: SIMD2<Double> { mid }

    private func computeMid() -> SIMD2<Double> {
        let own = nodes.indices.filter { nodeFloor[safe: $0] == floor }
        guard !own.isEmpty else { return .zero }
        return own.reduce(SIMD2<Double>.zero) { $0 + nodes[$1] } / Double(own.count)
    }

    /// Screen point of frame node i: the middle sits at the screen centre, north up, `mpp` metres per point.
    private func screen(_ i: Int, _ size: CGSize) -> CGPoint {
        let (e, n) = Self.enu(nodes[i] - mid, heading)
        return CGPoint(x: size.width / 2 + e / mpp, y: size.height / 2 - n / mpp)
    }

    private func drawPaths(_ ctx: GraphicsContext, _ size: CGSize) {
        guard !nodes.isEmpty else { return }
        if let pl = plans[floor] {
            // map frame -> screen: centre + rotate(heading) * (p - mid) / mpp (same as screen(_:_:))
            var c = ctx
            c.translateBy(x: size.width / 2, y: size.height / 2)
            c.rotate(by: .degrees(heading))
            c.scaleBy(x: 1 / mpp, y: 1 / mpp)
            c.translateBy(x: -mid.x, y: -mid.y)
            c.draw(Image(uiImage: pl.image).interpolation(.none),
                   in: CGRect(x: pl.minX, y: pl.minZ, width: Double(pl.w) * pl.cell, height: Double(pl.h) * pl.cell))
        }
        if !showPaths && plans[floor] != nil {
            drawPins(ctx, size)
            return
        }
        var p = Path()
        for c in chains where c.count >= 2 {
            p.move(to: screen(c[0], size))
            for i in c.dropFirst() { p.addLine(to: screen(i, size)) }
        }
        ctx.stroke(p, with: .color(.yellow), style: StrokeStyle(lineWidth: plans[floor] == nil ? 4 : 2, lineCap: .round, lineJoin: .round))
        drawPins(ctx, size)
    }

    private func drawPins(_ ctx: GraphicsContext, _ size: CGSize) {
        for pin in pins where pin.node < nodes.count && nodeFloor[safe: pin.node] == floor {
            let c = screen(pin.node, size)
            let r = CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)
            ctx.fill(Path(ellipseIn: r), with: .color(.orange))
            ctx.stroke(Path(ellipseIn: r), with: .color(.white), lineWidth: 1.5)
            ctx.draw(Text(pin.name).font(.caption2.bold()).foregroundColor(.white), at: CGPoint(x: c.x, y: c.y - 13))
        }
    }

    /// Frame (x right, z back) -> metres east / north, forward (-z) at `h` degrees from true north (venues.frame_to_enu).
    static func enu(_ p: SIMD2<Double>, _ h: Double) -> (Double, Double) {
        let t = h * .pi / 180, f = -p.y, r = p.x
        return (r * cos(t) + f * sin(t), -r * sin(t) + f * cos(t))
    }

    static func deg(_ rad: Double) -> Double { rad * 180 / .pi }

    /// The frame origin on Earth for the current screen centre and heading.
    private var origin: CLLocationCoordinate2D {
        let (e, n) = Self.enu(centroid, heading)
        let lat = centre.latitude - Self.deg(n / Self.R)
        return CLLocationCoordinate2D(latitude: lat, longitude: centre.longitude - Self.deg(e / (Self.R * cos(lat * .pi / 180))))
    }

    private func coord(_ i: Int) -> CLLocationCoordinate2D {
        let o = origin
        let (e, n) = Self.enu(nodes[i], heading)
        return CLLocationCoordinate2D(latitude: o.latitude + Self.deg(n / Self.R),
                                      longitude: o.longitude + Self.deg(e / (Self.R * cos(o.latitude * .pi / 180))))
    }

    private func loadFrame() async {
        guard !frame.isEmpty else { note = "No map yet: record a walk in this venue first"; return }
        guard let m = try? await Api.get("maps/\(frame)") else { note = "Could not load the map"; return }
        let raw = (m["nodes"] as? [[Double]]) ?? []
        nodes = raw.map { SIMD2($0[0], $0[2]) }
        let fl = (m["floors"] as? [Int]) ?? []
        nodeFloor = fl.count == nodes.count ? fl : Array(repeating: 0, count: nodes.count)
        let start = (m["start"] as? Int) ?? 0
        floor = nodeFloor[safe: start] ?? 0
        pins = ((m["pins"] as? [[String: Any]]) ?? []).compactMap { p in
            guard let n = p["name"] as? String, let i = p["node"] as? Int else { return nil }
            return (n, i)
        }
        let edges = ((m["edges"] as? [[Int]]) ?? []).filter { $0.count == 2 && $0[0] < nodes.count && $0[1] < nodes.count }
        note = nodes.isEmpty ? "This map has no paths" : ""
        rebuildChains(edges)
        await loadPlans()
    }

    @State private var allEdges: [[Int]] = []

    private func loadPlans() async {
        plans = [:]
        planNote = "Building the scanned floor plan…"
        let f = frame
        guard let r = try? await Api.get("maps/\(f)/plan", timeout: 120), f == frame,
              let fl = r["floors"] as? [String: [String: Any]] else {
            planNote = "No scanned floor plan: showing the walked paths"; showPaths = true; return
        }
        var out: [Int: ScanPlanImage] = [:]
        for (k, p) in fl {
            guard let n = Int(k), let b = p["png"] as? String, let d = Data(base64Encoded: b), let img = UIImage(data: d),
                  let x = p["minX"] as? Double, let z = p["minZ"] as? Double, let c = p["cell"] as? Double,
                  let w = p["w"] as? Int, let h = p["h"] as? Int else { continue }
            out[n] = ScanPlanImage(image: img, minX: x, minZ: z, cell: c, w: w, h: h, m2: p["floor_m2"] as? Int ?? 0)
        }
        plans = out
        if out.isEmpty { planNote = "No scanned floor plan: showing the walked paths"; showPaths = true }
        else { planNote = ""; Log.shared.add(["ev": "align_plan", "frame": f, "floors": out.keys.sorted(), "m2": out.values.map(\.m2)]) }
    }

    /// Edges -> polylines (a walk's edges run i -> i+1), only the shown floor.
    private func rebuildChains(_ edges: [[Int]]) {
        allEdges = edges
        var out: [[Int]] = []
        for e in edges where nodeFloor[safe: e[0]] == floor && nodeFloor[safe: e[1]] == floor {
            if var last = out.last, last.last == e[0] { last.append(e[1]); out[out.count - 1] = last } else { out.append(e) }
        }
        chains = out
        mid = computeMid()
    }

    private func save() {
        busy = true
        let o = origin
        Task {
            if await store.saveGeo(lat: o.latitude, lon: o.longitude, heading: heading, frame: frame) { dismiss() }
            busy = false
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// One GPS fix to start the map near the walker ("📍 My GPS"). Waits for a usable accuracy (≤ 30 m, else the best in 10 s).
@MainActor
final class GPSFix: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var fix: CLLocationCoordinate2D? = nil
    @Published var busy = false
    @Published var status = ""
    private let lm = CLLocationManager()
    private var best: CLLocation? = nil
    private var timer: Timer? = nil

    func start() {
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyBest
        best = nil; busy = true; status = "Finding your GPS position…"
        switch lm.authorizationStatus {
        case .notDetermined: lm.requestWhenInUseAuthorization()
        case .denied, .restricted: busy = false; status = "Location is off for Meeneko Scan: Settings › Privacy › Location Services"; return
        default: break
        }
        lm.startUpdatingLocation()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finish() }
        }
    }

    private func finish() {
        lm.stopUpdatingLocation(); timer?.invalidate(); timer = nil
        busy = false
        guard let b = best else { status = "No GPS fix: go near a window or outside and try again"; return }
        status = "GPS ±\(Int(b.horizontalAccuracy.rounded())) m (blue dot)"
        fix = b.coordinate
        Log.shared.add(["ev": "align_gps", "acc_m": b.horizontalAccuracy])
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) {
        guard let x = l.last, x.horizontalAccuracy > 0 else { return }
        Task { @MainActor in
            guard self.busy else { return }
            if self.best == nil || x.horizontalAccuracy < self.best!.horizontalAccuracy { self.best = x }
            if x.horizontalAccuracy <= 30 { self.finish() }
        }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Task { @MainActor in
            switch m.authorizationStatus {
            case .denied, .restricted:
                if self.busy { self.busy = false; self.status = "Location is off for Meeneko Scan: Settings › Privacy › Location Services" }
            case .authorizedWhenInUse, .authorizedAlways:
                if self.busy { m.startUpdatingLocation() }
            default: break
            }
        }
    }
}

extension CLLocationCoordinate2D: @retroactive Equatable {
    public static func == (a: Self, b: Self) -> Bool { a.latitude == b.latitude && a.longitude == b.longitude }
}

struct ScanPlanImage {
    let image: UIImage
    let minX, minZ, cell: Double
    let w, h, m2: Int
}
