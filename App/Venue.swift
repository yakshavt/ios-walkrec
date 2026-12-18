import SwiftUI

/// 1 Dec (owner): Meeneko Scan is not hospital-only. Any venue (mall, airport, hospital, office …) with its own
/// metadata, floor names (visitor name + internal note, e.g. "LG" / B1) and hotspot types per venue type.
/// Server: /api/venue-types, /api/venues, /api/venues/<id> (server/room/venues.py).
struct HotspotType: Hashable { let id: String, icon: String, label: String }

struct VenueFloor: Identifiable, Hashable {
    var id = UUID()
    var n: Int
    var name: String
    var internalName: String
}

struct Venue: Identifiable, Hashable {
    var id: String
    var name: String
    var type: String
    var address = "", city = "", country = "", notes = ""
    var meta: [(key: String, value: String)] = []
    var floors: [VenueFloor] = []
    var maps: [String] = []
    var hotspots: [HotspotType] = []
    var geo: [String: Any]? = nil
    var h3 = ""

    static func == (a: Venue, b: Venue) -> Bool { a.id == b.id && a.name == b.name && a.type == b.type && a.maps == b.maps }
    func hash(into h: inout Hasher) { h.combine(id) }

    init(id: String = "", name: String = "", type: String = "hospital") { self.id = id; self.name = name; self.type = type }

    init(_ j: [String: Any]) {
        id = j["id"] as? String ?? ""
        name = j["name"] as? String ?? ""
        type = j["type"] as? String ?? "other"
        address = j["address"] as? String ?? ""
        city = j["city"] as? String ?? ""
        country = j["country"] as? String ?? ""
        notes = j["notes"] as? String ?? ""
        meta = ((j["meta"] as? [String: String]) ?? [:]).sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }
        floors = ((j["floors"] as? [[String: Any]]) ?? []).compactMap { f in
            guard let n = f["n"] as? Int else { return nil }
            return VenueFloor(n: n, name: f["name"] as? String ?? "", internalName: f["internal"] as? String ?? "")
        }
        maps = j["maps"] as? [String] ?? []
        hotspots = Self.types(j["hotspots"])
        geo = j["geo"] as? [String: Any]
        h3 = (j["h3"] as? String) ?? ((j["h3"] as? [String: Any])?["venue"] as? String) ?? ""
    }

    static func types(_ x: Any?) -> [HotspotType] {
        ((x as? [[String: Any]]) ?? []).compactMap { t in
            guard let id = t["id"] as? String else { return nil }
            return HotspotType(id: id, icon: t["icon"] as? String ?? "📍", label: t["label"] as? String ?? id)
        }
    }

    var json: [String: Any] {
        var m: [String: String] = [:]
        for kv in meta where !kv.key.trimmingCharacters(in: .whitespaces).isEmpty { m[kv.key] = kv.value }
        return ["name": name, "type": type, "address": address, "city": city, "country": country, "notes": notes, "meta": m,
                "floors": floors.map { ["n": $0.n, "name": $0.name, "internal": $0.internalName] }]
    }
}

/// Floor names of the picked venue, read by Recorder.floorLabel (nonisolated) on the main thread.
enum VenueFloors {
    nonisolated(unsafe) static var names: [Int: (name: String, internal: String)] = [:]
}

@MainActor
final class VenueStore: ObservableObject {
    @Published var types: [(id: String, name: String, hotspots: [HotspotType])] = []
    @Published var list: [Venue] = []
    @Published var current: Venue? = nil { didSet { applyFloors(); UserDefaults.standard.set(current?.id ?? "", forKey: "venue") } }
    @Published var error = ""

    var hotspots: [HotspotType] {
        if let h = current?.hotspots, !h.isEmpty { return h }
        return Recorder.MARK_TYPES.map { HotspotType(id: $0.id, icon: $0.icon, label: $0.label) }
    }

    func typeName(_ id: String) -> String { types.first { $0.id == id }?.name ?? id.capitalized }

    func load() async {
        if types.isEmpty, let r = try? await Api.get("venue-types"), let t = r["types"] as? [[String: Any]] {
            types = t.compactMap { x in
                guard let id = x["id"] as? String else { return nil }
                return (id, x["name"] as? String ?? id, Venue.types(x["hotspots"]))
            }
        }
        if let r = try? await Api.get("venues"), let l = r["venues"] as? [[String: Any]] { list = l.map(Venue.init) }
        let saved = UserDefaults.standard.string(forKey: "venue") ?? ""
        if current == nil, !saved.isEmpty { await open(saved) }
    }

    func open(_ id: String) async {
        guard let r = try? await Api.get("venues/\(id)") else { return }
        current = Venue(r)
    }

    /// Create (no id yet) or update the venue's details. Returns false and sets `error` when the server says no.
    func save(_ v: Venue) async -> Bool {
        do {
            let r = try await Api.post(v.id.isEmpty ? "venues" : "venues/\(v.id)", v.json, timeout: 30)
            current = Venue(r)
            Log.shared.add(["ev": v.id.isEmpty ? "venue_create" : "venue_edit", "venue": current?.id ?? "", "type": v.type])
            await load()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Satellite-map alignment: the frame map's origin on Earth and its forward heading.
    func saveGeo(lat: Double, lon: Double, heading: Double, frame: String) async -> Bool {
        guard let v = current else { return false }
        do {
            let r = try await Api.post("venues/\(v.id)", ["geo": ["lat": lat, "lon": lon, "heading_deg": heading, "frame": frame,
                                                                  "method": "map-align"], "add_map": frame], timeout: 60)
            current = Venue(r)
            Log.shared.add(["ev": "venue_geo", "venue": v.id, "lat": lat, "lon": lon, "heading": heading, "frame": frame])
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func clear() { current = nil }

    /// 1 Dec (owner): delete a venue from the iPad. Soft on the server (venues/trash/, restorable); its maps stay,
    /// under "Maps without a venue".
    func delete(_ v: Venue) async -> Bool {
        do {
            _ = try await Api.post("venues/\(v.id)/delete", [String: Any](), timeout: 30)
            Log.shared.add(["ev": "venue_delete", "venue": v.id, "name": v.name])
            if current?.id == v.id { current = nil }
            if UserDefaults.standard.string(forKey: "venue") == v.id { UserDefaults.standard.removeObject(forKey: "venue") }
            await load()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func applyFloors() {
        var d: [Int: (name: String, internal: String)] = [:]
        for f in current?.floors ?? [] { d[f.n] = (f.name, f.internalName) }
        VenueFloors.names = d
    }
}

/// New venue / edit: name, type, address, metadata (key / value), floors (visitor name + internal note).
struct VenueForm: View {
    @ObservedObject var store: VenueStore
    @State var venue: Venue
    var onSaved: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Venue") {
                    TextField("Name, e.g. Lulu Mall Kochi", text: $venue.name)
                    Picker("Type", selection: $venue.type) {
                        ForEach(store.types, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    TextField("Address", text: $venue.address)
                    TextField("City", text: $venue.city)
                    TextField("Country", text: $venue.country)
                    TextField("Notes", text: $venue.notes, axis: .vertical)
                }
                if let t = store.types.first(where: { $0.id == venue.type }) {
                    Section("Hotspots for a \(t.name.lowercased())") {
                        Text(t.hotspots.map { "\($0.icon) \($0.label)" }.joined(separator: "  ")).font(.callout)
                    }
                }
                Section {
                    ForEach($venue.floors) { $f in
                        HStack {
                            Stepper("\(f.n)", value: $f.n, in: -5...60).frame(width: 120)
                            TextField("Visitors see, e.g. LG", text: $f.name)
                            TextField("Internal, e.g. B1", text: $f.internalName).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { venue.floors.remove(atOffsets: $0) }
                    Button("＋ Floor") {
                        let n = (venue.floors.map(\.n).max() ?? 0) + (venue.floors.isEmpty ? 0 : 1)
                        venue.floors.append(VenueFloor(n: n, name: "", internalName: ""))
                    }
                } header: { Text("Floors (number = the app's floor, 0 = lowest walked)") }
                Section {
                    ForEach(venue.meta.indices, id: \.self) { i in
                        HStack {
                            TextField("Key, e.g. Opening hours", text: Binding(get: { venue.meta[i].key }, set: { venue.meta[i].key = $0 }))
                            TextField("Value", text: Binding(get: { venue.meta[i].value }, set: { venue.meta[i].value = $0 }))
                        }
                    }
                    .onDelete { venue.meta.remove(atOffsets: $0) }
                    Button("＋ Metadata") { venue.meta.append((key: "", value: "")) }
                } header: { Text("Metadata") }
                if !store.error.isEmpty { Text(store.error).foregroundStyle(.red).font(.caption) }
            }
            .navigationTitle(venue.id.isEmpty ? "New venue" : "Edit venue")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") {
                        busy = true
                        Task { if await store.save(venue) { dismiss(); onSaved?() }; busy = false }
                    }.disabled(busy || venue.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .task { if store.types.isEmpty { await store.load() } }
        }
    }
}
