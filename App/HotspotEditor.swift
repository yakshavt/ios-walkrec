import SwiftUI

/// 7 Dec (owner): hotspots on a saved map without walking again. The map from above, one floor at a time:
/// tap a dot to rename / retype / delete it, tap the walked line to add one there. The photo taken nearest that
/// spot shows what is there. Server: POST /api/maps/<token>/pins (add at a map node, edit / delete pin i).
struct HotspotEditor: View {
    let token: String
    let name: String
    let types: [HotspotType]
    let done: () -> Void

    struct Pin { let name: String; let type: String; let node: Int; let floor: Int; let editable: Bool }

    @State private var pts: [CGPoint] = []          // floor plan: x right, -z up
    @State private var edges: [(Int, Int)] = []
    @State private var floors: [Int] = []
    @State private var pins: [Pin] = []
    @State private var floor = 0
    @State private var loading = true
    @State private var error = ""
    @State private var zoom: CGFloat = 1
    @State private var zoomNow: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panNow: CGSize = .zero

    // the open panel: an existing pin, or a new one at a node
    @State private var pickedPin: Int? = nil
    @State private var newAt: Int? = nil
    @State private var editName = ""
    @State private var editType = "place"
    @State private var busy = false
    @State private var note = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if loading {
                    ProgressView("Loading the map…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !error.isEmpty && pts.isEmpty {
                    Text(error).foregroundStyle(.red).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if floorList.count > 1 {
                        Picker("Floor", selection: $floor) {
                            ForEach(floorList, id: \.self) { Text(Recorder.floorLabel($0)).tag($0) }
                        }
                        .pickerStyle(.segmented).padding([.horizontal, .top])
                        .onChange(of: floor) { _, _ in close(); zoom = 1; pan = .zero }
                    }
                    GeometryReader { geo in
                        Canvas { ctx, size in draw(ctx, size) }
                            .background(Color.black.opacity(0.85))
                            .contentShape(Rectangle())
                            .gesture(SimultaneousGesture(
                                MagnifyGesture().onChanged { zoomNow = $0.magnification }
                                    .onEnded { _ in zoom = min(8, max(1, zoom * zoomNow)); zoomNow = 1 },
                                DragGesture(minimumDistance: 12).onChanged { panNow = $0.translation }
                                    .onEnded { _ in pan.width += panNow.width; pan.height += panNow.height; panNow = .zero }))
                            .onTapGesture(coordinateSpace: .local) { tap($0, geo.size) }
                    }
                    panel
                }
            }
            .navigationTitle("Hotspots · \(name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { done() } }
                ToolbarItem(placement: .topBarTrailing) {
                    if zoom != 1 || pan != .zero { Button("Fit") { zoom = 1; pan = .zero } }
                }
            }
            .task { await load() }
        }
    }

    private var floorList: [Int] { Array(Set(floors)).sorted() }

    // MARK: panel

    @ViewBuilder private var panel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let node = pickedPin.map({ pins[$0].node }) ?? newAt {
                HStack(alignment: .top, spacing: 12) {
                    AsyncImage(url: photoURL(node)) { p in
                        if let img = p.image { img.resizable().scaledToFill() }
                        else if p.error != nil { Color.gray.opacity(0.3).overlay(Text("No photo").font(.caption2)) }
                        else { Color.gray.opacity(0.2).overlay(ProgressView()) }
                    }
                    .frame(width: 150, height: 190).clipped().clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(newAt != nil ? "New hotspot here" : "Hotspot").font(.headline)
                        if let i = pickedPin, !pins[i].editable {
                            Text("This lift / stairs dot comes from joining the floors. Change the pin on the floor it came from.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            TextField("Name, e.g. Pharmacy 2", text: $editName).textFieldStyle(.roundedBorder)
                            Picker("Type", selection: $editType) {
                                ForEach(typeChoices, id: \.id) { Text("\($0.icon) \($0.label)").tag($0.id) }
                            }.pickerStyle(.menu)
                            HStack {
                                Button(newAt != nil ? "Add hotspot" : "Save") { Task { await save() } }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(busy || editName.trimmingCharacters(in: .whitespaces).isEmpty)
                                if pickedPin != nil {
                                    Button("Delete", role: .destructive) { Task { await remove() } }.buttonStyle(.bordered).disabled(busy)
                                }
                                Button("Cancel") { close() }.buttonStyle(.bordered)
                                if busy { ProgressView() }
                            }
                        }
                    }
                }
            } else {
                Text("Tap an orange dot to change that hotspot. Tap the blue line to add one there (the photo shows that spot). Pinch to zoom.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !note.isEmpty { Text(note).font(.callout).foregroundStyle(note.hasPrefix("✓") ? .green : .orange) }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
    }

    private var typeChoices: [HotspotType] {
        var t = types.isEmpty ? Recorder.MARK_TYPES.map { HotspotType(id: $0.id, icon: $0.icon, label: $0.label) } : types
        if !t.contains(where: { $0.id == editType }) {      // keep a pin's own type even if this venue type lacks it
            let m = Recorder.markType(editType)
            t.append(HotspotType(id: editType, icon: m?.icon ?? "📍", label: m?.label ?? editType))
        }
        return t
    }

    private func photoURL(_ node: Int) -> URL {
        var c = URLComponents(url: Api.base.appendingPathComponent("maps/\(token)/photo.jpg"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "node", value: String(node))] + (pickedPin.map { [URLQueryItem(name: "pin", value: String($0))] } ?? [])
        return c.url!
    }

    private func close() { pickedPin = nil; newAt = nil; editName = ""; note = "" }

    // MARK: server

    private func load() async {
        loading = pts.isEmpty
        do {
            let m = try await Api.get("maps/\(token)", timeout: 40)
            let nodes = (m["nodes"] as? [[Double]]) ?? []
            pts = nodes.map { CGPoint(x: $0[0], y: -$0[2]) }
            edges = ((m["edges"] as? [[Any]]) ?? []).compactMap { e in
                guard e.count >= 2, let a = (e[0] as? Int) ?? (e[0] as? Double).map(Int.init),
                      let b = (e[1] as? Int) ?? (e[1] as? Double).map(Int.init) else { return nil }
                return (a, b)
            }
            floors = (m["floors"] as? [Int]) ?? Array(repeating: 0, count: pts.count)
            pins = ((m["pins"] as? [[String: Any]]) ?? []).compactMap { p in
                guard let n = p["name"] as? String, let i = p["node"] as? Int else { return nil }
                return Pin(name: n, type: p["type"] as? String ?? "place", node: i, floor: p["floor"] as? Int ?? 0,
                           editable: (p["mark"] as? Int ?? -1) >= 0)
            }
            if loading, let e = m["last_end"] as? Int, floors.indices.contains(e) { floor = floors[e] }
            else if !floorList.contains(floor) { floor = floorList.first ?? 0 }
            error = ""
        } catch {
            self.error = "Could not load the map: \(error.localizedDescription)"
        }
        loading = false
    }

    private func save() async {
        busy = true; defer { busy = false }
        let nm = editName.trimmingCharacters(in: .whitespaces)
        let body: [String: Any]
        if let n = newAt { body = ["add": ["node": n, "type": editType, "name": nm]] }
        else if let i = pickedPin { body = ["edit": ["pin": i, "type": editType, "name": nm]] }
        else { return }
        await send(body, ok: newAt != nil ? "✓ Added \(nm)" : "✓ Saved \(nm)")
    }

    private func remove() async {
        guard let i = pickedPin else { return }
        busy = true; defer { busy = false }
        await send(["delete": ["pin": i]], ok: "✓ Deleted \(pins[i].name)")
    }

    private func send(_ body: [String: Any], ok: String) async {
        do {
            let r = try await Api.post("maps/\(token)/pins", body, timeout: 40)
            Log.shared.add(["ev": "pin_edit", "map": token, "did": r["did"] ?? ""])
            close()
            await load()
            note = ok
        } catch {
            note = "⚠︎ \(error.localizedDescription)"
        }
    }

    // MARK: drawing

    /// This floor's points fitted into the view (north up), then zoom and pan.
    private func layout(_ size: CGSize) -> ((Int) -> Bool, (Int) -> CGPoint)? {
        let on = { (i: Int) -> Bool in i < floors.count ? floors[i] == floor : true }
        let use = pts.indices.filter(on)
        guard !use.isEmpty else { return nil }
        let xs = use.map { pts[$0].x }, ys = use.map { pts[$0].y }
        let x0 = xs.min()!, y0 = ys.min()!
        let w = max(xs.max()! - x0, 1), h = max(ys.max()! - y0, 1)
        let z = zoom * zoomNow
        let k = min((size.width - 60) / w, (size.height - 60) / h) * z
        let cx = size.width / 2 + pan.width + panNow.width, cy = size.height / 2 + pan.height + panNow.height
        return (on, { i in CGPoint(x: cx + (pts[i].x - x0 - w / 2) * k, y: cy - (pts[i].y - y0 - h / 2) * k) })
    }

    private func tap(_ p: CGPoint, _ size: CGSize) {
        guard let (on, at) = layout(size) else { return }
        note = ""
        let hit = pins.indices.filter { pins[$0].node < pts.count && on(pins[$0].node) }
            .map { ($0, hypot(at(pins[$0].node).x - p.x, at(pins[$0].node).y - p.y)) }
            .min { $0.1 < $1.1 }
        if let (i, d) = hit, d < 26 {
            pickedPin = i; newAt = nil; editName = pins[i].name; editType = pins[i].type
            return
        }
        let near = pts.indices.filter(on).map { ($0, hypot(at($0).x - p.x, at($0).y - p.y)) }.min { $0.1 < $1.1 }
        if let (n, d) = near, d < 34 {
            newAt = n; pickedPin = nil; editName = ""
            editType = typeChoices.first?.id ?? "place"
        } else {
            close()
        }
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        guard let (on, at) = layout(size) else { return }
        var path = Path()
        for (a, b) in edges where a < pts.count && b < pts.count && on(a) && on(b) {
            path.move(to: at(a)); path.addLine(to: at(b))
        }
        ctx.stroke(path, with: .color(.cyan), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        for (i, q) in pins.enumerated() where q.node < pts.count && on(q.node) {
            let c = at(q.node), sel = i == pickedPin
            let r: CGFloat = sel ? 10 : 7
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r - 2, y: c.y - r - 2, width: 2 * r + 4, height: 2 * r + 4)), with: .color(.black.opacity(0.6)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(sel ? .yellow : .orange))
            let icon = Recorder.markType(q.type)?.icon ?? "📍"
            ctx.draw(Text("\(icon) \(q.name)").font(.caption.bold()).foregroundStyle(.white), at: CGPoint(x: c.x + 12, y: c.y), anchor: .leading)
        }
        if let n = newAt, n < pts.count {
            let c = at(n)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 11, y: c.y - 11, width: 22, height: 22)), with: .color(.black.opacity(0.6)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18)), with: .color(.green))
            ctx.draw(Text("＋").font(.headline).foregroundStyle(.white), at: c)
        }
    }
}
