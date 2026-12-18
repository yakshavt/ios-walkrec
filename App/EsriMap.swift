import MapKit
import SwiftUI

/// 7 Dec (owner): "Place on map" uses Esri World Imagery (satellite) instead of Apple's imagery, which is soft and old
/// over Kerala. MKMapView with an Esri tile overlay that replaces Apple's map; past Esri's last level (19, ~0.3 m/px) the
/// tiles are over-zoomed from level 19 so the plan can still be lined up wall by wall.
/// Esri terms: the attribution below must stay on screen; commercial use beyond a pilot needs an ArcGIS account / key.
struct EsriMap: UIViewRepresentable {
    /// Move the map here (a new value each time: "My GPS", reopening a placed venue).
    var goTo: GoTo?
    /// Each map move: the screen centre and metres per screen point.
    let onMove: (CLLocationCoordinate2D, Double) -> Void
    /// Two-finger twist on the map: degrees to turn the plan by.
    let onTwist: (Double) -> Void

    struct GoTo: Equatable {
        let id = UUID()
        let c: CLLocationCoordinate2D
        var metres = 220.0                        // how much of the ground fits the shorter screen side
    }

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIView(context: Context) -> MKMapView {
        let m = LaidOutMap()
        m.delegate = context.coordinator
        m.onLayout = { [weak c = context.coordinator, weak m] in if let c, let m { c.applyPending(m); c.report(m) } }
        m.isRotateEnabled = false                 // north stays up: the twist turns the plan, not the map
        m.isPitchEnabled = false
        m.showsUserLocation = true
        m.showsCompass = false
        m.pointOfInterestFilter = .excludingAll
        m.cameraZoomRange = MKMapView.CameraZoomRange(minCenterCoordinateDistance: 25, maxCenterCoordinateDistance: 3_000_000)
        let t = EsriTiles()
        t.canReplaceMapContent = true
        m.addOverlay(t, level: .aboveLabels)
        let twist = UIRotationGestureRecognizer(target: context.coordinator, action: #selector(Coord.twist(_:)))
        twist.delegate = context.coordinator
        m.addGestureRecognizer(twist)
        return m
    }

    func updateUIView(_ m: MKMapView, context: Context) {
        context.coordinator.parent = self
        if let g = goTo, g != context.coordinator.lastGoTo {
            context.coordinator.lastGoTo = g
            context.coordinator.pending = g
            context.coordinator.applyPending(m)
        }
    }

    final class Coord: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: EsriMap
        var lastGoTo: GoTo?
        var pending: GoTo?
        private var lastAngle: CGFloat = 0
        init(_ p: EsriMap) { parent = p }

        func mapView(_ m: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: t) }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapViewDidChangeVisibleRegion(_ m: MKMapView) { report(m) }
        func mapView(_ m: MKMapView, regionDidChangeAnimated animated: Bool) { report(m) }

        /// 7 Dec: a move asked for before the map had its size is applied on its first layout; then the scale is reported
        /// again (the first draw used the whole-world scale until the user panned).
        func applyPending(_ m: MKMapView) {
            guard let g = pending, m.bounds.width > 10 else { return }
            pending = nil
            m.setRegion(MKCoordinateRegion(center: g.c, latitudinalMeters: g.metres, longitudinalMeters: g.metres), animated: false)
            DispatchQueue.main.async { [weak self, weak m] in if let self, let m { self.report(m) } }
        }

        /// Metres per point measured across the screen's middle row (exact for Mercator at this latitude).
        func report(_ m: MKMapView) {
            let b = m.bounds
            guard b.width > 10 else { return }
            let a = m.convert(CGPoint(x: b.minX, y: b.midY), toCoordinateFrom: m)
            let z = m.convert(CGPoint(x: b.maxX, y: b.midY), toCoordinateFrom: m)
            let metres = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: z.latitude, longitude: z.longitude))
            parent.onMove(m.centerCoordinate, max(metres / Double(b.width), 0.001))
        }

        @objc func twist(_ g: UIRotationGestureRecognizer) {
            if g.state == .began { lastAngle = 0 }
            let d = g.rotation - lastAngle
            lastAngle = g.rotation
            if g.state == .changed { parent.onTwist(Double(d) * 180 / .pi) }
        }

        func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { true }
    }
}

/// MKMapView that says when its size changes.
final class LaidOutMap: MKMapView {
    var onLayout: (() -> Void)?
    private var lastSize = CGSize.zero
    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize { lastSize = bounds.size; onLayout?() }
    }
}

/// Esri World Imagery tiles (z/y/x), over-zoomed from level 19 beyond it.
final class EsriTiles: MKTileOverlay {
    static let maxZ = 19
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = URLCache(memoryCapacity: 40 << 20, diskCapacity: 300 << 20)   // revisits and pans stay fast
        c.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: c)
    }()

    init() {
        super.init(urlTemplate: nil)
        tileSize = CGSize(width: 256, height: 256)
        minimumZ = 1
        maximumZ = 22
    }

    override func url(forTilePath p: MKTileOverlayPath) -> URL {
        URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(p.z)/\(p.y)/\(p.x)")!
    }

    override func loadTile(at p: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        guard p.z > Self.maxZ else {
            Self.session.dataTask(with: url(forTilePath: p)) { d, _, e in result(d, e) }.resume()
            return
        }
        // the level-19 tile that holds this one, then the matching square of it, scaled up
        let k = p.z - Self.maxZ, n = 1 << k
        var parent = p
        parent.z = Self.maxZ; parent.x = p.x >> k; parent.y = p.y >> k
        let sx = p.x - (parent.x << k), sy = p.y - (parent.y << k)
        Self.session.dataTask(with: url(forTilePath: parent)) { d, _, e in
            guard let d, let img = UIImage(data: d)?.cgImage else { return result(nil, e) }
            let side = img.width / n
            guard side > 0, let part = img.cropping(to: CGRect(x: sx * side, y: sy * side, width: side, height: side)) else { return result(nil, e) }
            let out = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: {
                let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
            }()).jpegData(withCompressionQuality: 0.85) { c in
                c.cgContext.interpolationQuality = .medium
                UIImage(cgImage: part).draw(in: CGRect(x: 0, y: 0, width: 256, height: 256))
            }
            result(out, nil)
        }.resume()
    }
}

/// Esri's required credit line.
struct EsriCredit: View {
    var body: some View {
        Text("Powered by Esri · Esri, Maxar, Earthstar Geographics, GIS User Community")
            .font(.system(size: 9)).foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.45), in: Capsule())
    }
}
