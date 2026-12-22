import RealityKit
import SwiftUI

struct ARContainer: UIViewRepresentable {
    let recorder: Recorder

    func makeUIView(context: Context) -> ARView {
        let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        recorder.start(v)
        return v
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) { uiView.session.pause() }
}

struct ContentView: View {
    @StateObject private var rec = Recorder()
    @StateObject private var venues = VenueStore()
    @EnvironmentObject private var auth: AuthStore         // 21 Dec: Sign in with Apple (RootView)
    @State private var confirmSignOut = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var cameraDenied = false               // 21 Dec: camera permission before scanning (CameraPermission)
    @State private var cameraRestricted = false
    @State private var awaitingSettings = false           // sent to Settings: recheck the camera on return
    @State private var from = UserDefaults.standard.string(forKey: "from") ?? ""
    @State private var place = ""
    @State private var isPublic = false
    @State private var marking = false
    @State private var qrBig = false
    @State private var markType = "department"
    @State private var markName = ""
    @State private var ocrLines: [String] = []
    @State private var ocrBusy = false
    @State private var ocrTried = false
    @State private var chosenMap = ""
    @State private var floorSheet = false
    @State private var confirmDiscard = false
    @State private var qrMap: ServerMap?          // 7 Dec: the map whose QR is shown full size (Scanned venues)
    @State private var copiedMap = ""             // the map whose link was just copied (shows "Copied")
    @State private var viaKind = "lift"
    @State private var viaFloor = 1

    enum Screen { case home, venue, scan }
    @State private var screen: Screen = .home
    @State private var creating: Venue? = nil
    @State private var editing: Venue? = nil
    @State private var aligning = false
    @State private var otherMaps = false
    @State private var deletingVenue: Venue? = nil      // 1 Dec: asks before a venue / map is deleted
    @State private var deletingMap: ServerMap? = nil
    @State private var editingPins: ServerMap? = nil    // 7 Dec: hotspots on a saved map (HotspotEditor)
    @State private var discardingWalk: Recorder.SavedWalk? = nil   // 21 Dec: asks before a saved walk is deleted

    /// 1 Dec (owner): the app opens on the venue list, not the camera. Venue -> its maps, floor and scan settings ->
    /// the camera only when scanning.
    var body: some View {
        Group {
            switch screen {
            case .home: home
            case .venue: venueScreen
            case .scan: scanScreen
            }
        }
        .onChange(of: venues.current) { _, v in
            Recorder.venueTypes = (v?.hotspots ?? []).map { ($0.id, $0.icon, $0.label) }
        }
        .sheet(item: $creating) { v in VenueForm(store: venues, venue: v) { screen = .venue } }
        .sheet(item: $editing) { v in VenueForm(store: venues, venue: v) }
        .fullScreenCover(item: $editingPins) { m in
            HotspotEditor(token: m.token, name: m.name, types: venues.hotspots) {
                editingPins = nil
                Task { await rec.loadMaps(); if rec.extendToken == m.token { await rec.loadSketch(m.token) } }
            }
        }
        .fullScreenCover(isPresented: $aligning) {
            if let v = venues.current { AlignView(store: venues, venue: v, serverMaps: mapsOf(v)) }   // 7 Dec: this venue's maps only
        }
    }

    // MARK: home

    private func mapsOf(_ v: Venue?) -> [ServerMap] {
        guard let v else {
            // maps that no venue claims (by the walk's venue or the venue's own list)
            let claimed = Set(venues.list.flatMap(\.maps))
            return rec.serverMaps.filter { $0.venue.isEmpty && !claimed.contains($0.token) }
        }
        return rec.serverMaps.filter { $0.venue == v.id || v.maps.contains($0.token) }
    }

    @ViewBuilder private var home: some View {
        NavigationStack {
            List {
                if !rec.pendingWalks.isEmpty { pendingSection }
                Section {
                    Button { creating = Venue() } label: {
                        Label("Create new venue", systemImage: "plus.circle.fill").font(.headline)
                    }
                    Text("Any venue: hospital, mall, airport, office, campus, hotel …").font(.caption).foregroundStyle(.secondary)
                }
                Section("Scanned venues") {
                    if venues.list.isEmpty { Text("No venues yet: create one to start scanning").foregroundStyle(.secondary) }
                    ForEach(venues.list) { v in
                        // 7 Dec (owner): each map's QR / link right here. The venue part of the row opens the venue;
                        // the map lines below have their own buttons (a button inside the row's button would open the venue)
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                openVenue(v.id)
                            } label: { venueCard(v) }
                            .buttonStyle(.plain)
                            mapLinks(v)
                        }
                        .swipeActions(allowsFullSwipe: false) { Button("Delete") { deletingVenue = v }.tint(.red) }   // no .destructive role: it removes the row before the confirm (1 Dec crash)
                        .contextMenu { Button("Delete venue", systemImage: "trash", role: .destructive) { deletingVenue = v } }
                    }
                }
                if !mapsOf(nil).isEmpty {
                    Section {
                        Button { venues.clear(); openVenue() } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Maps without a venue")
                                Text("\(mapsOf(nil).count) map\(mapsOf(nil).count == 1 ? "" : "s") not in any venue yet").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Meeneko Scan")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if !auth.name.isEmpty { Text("Signed in as \(auth.name)") }
                        Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
                    } label: { Image(systemName: "person.crop.circle") }
                }
            }
            .confirmationDialog("Sign out of Meeneko Scan?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { auth.signOut() }
            } message: { Text("Your venues and maps stay on the server. Sign in again with Apple to continue.") }
            .refreshable { await loadAll() }
            .modifier(DeleteAsk(venue: $deletingVenue, map: $deletingMap, venues: venues, rec: rec))
            .sheet(item: $qrMap) { m in MapQRSheet(map: m) }
            .task { await loadAll() }
            .confirmationDialog("Discard this walk? It is not added to the map.",
                                isPresented: Binding(get: { discardingWalk != nil }, set: { if !$0 { discardingWalk = nil } }),
                                titleVisibility: .visible, presenting: discardingWalk) { w in
                Button("Discard walk", role: .destructive) { rec.discardPending(w) }
                Button("Keep it", role: .cancel) {}
            }
        }
    }

    /// 21 Dec: walks stopped in an earlier run of the app but not uploaded / shared yet. Resume carries on where it stopped.
    @ViewBuilder private var pendingSection: some View {
        Section("Walks not finished") {
            ForEach(rec.pendingWalks) { w in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(Int(w.walkLength)) m walk · \(Self.day(w.savedAt))").font(.headline)
                    if let v = venues.list.first(where: { $0.id == w.venue }) {
                        Text(v.name).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(w.stage == "share" ? "Map ready on the server, not shared yet."
                         : "Saved on this iPad. Upload not finished: \(w.sent) of \(w.parts.count) parts sent.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(w.stage == "share" ? "Resume sharing" : "Resume upload") {
                            rec.resumePending(w)
                            screen = .scan
                        }.buttonStyle(.borderedProminent)
                        Button("Discard", role: .destructive) { discardingWalk = w }.buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func venueCard(_ v: Venue) -> some View {
        let ms = mapsOf(v)
        return HStack(spacing: 12) {
            Text(venues.types.first { $0.id == v.type }?.hotspots.first?.icon ?? "🏢").font(.largeTitle)
            VStack(alignment: .leading, spacing: 3) {
                Text(v.name).font(.headline).foregroundStyle(.primary)
                Text([venues.typeName(v.type), v.city, v.country].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text("\(ms.count) map\(ms.count == 1 ? "" : "s") · \(ms.reduce(0) { $0 + $1.metres }) m · \(ms.reduce(0) { $0 + $1.pins }) hotspots")
                    Text(v.geo == nil ? "not on map" : "📍 on map").foregroundStyle(v.geo == nil ? .orange : .green)
                }.font(.caption)
                if ms.isEmpty {
                    Text("No scanned maps yet").font(.caption).foregroundStyle(.secondary).padding(.top, 2)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    /// 7 Dec (owner): "Share QR / Copy URL in Scanned venues": one line per map with its QR, Copy and Share.
    @ViewBuilder private func mapLinks(_ v: Venue) -> some View {
        let ms = mapsOf(v)
        if !ms.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(ms) { m in
                    let link = Api.linkBase + m.linkToken
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("🗺 \(m.name)").font(.subheadline.bold()).lineLimit(1)
                            Text("\(m.walks) walk\(m.walks == 1 ? "" : "s") · \(m.metres) m · \(m.pins) hotspots · \(Self.day(m.updated))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { qrMap = m } label: { Label("QR", systemImage: "qrcode") }
                        Button {
                            UIPasteboard.general.string = link
                            copiedMap = m.token
                            Task { try? await Task.sleep(nanoseconds: 1_500_000_000); if copiedMap == m.token { copiedMap = "" } }
                        } label: {
                            Label(copiedMap == m.token ? "Copied" : "Copy link", systemImage: copiedMap == m.token ? "checkmark" : "doc.on.doc")
                        }
                        if let u = URL(string: link) {
                            // 14 Dec (iPad): ShareLink in a List row opened its popover at the top of the screen,
                            // clipped to the link title. The sheet now opens from the tapped button.
                            ShareButton(items: [u]) { Label("Share", systemImage: "square.and.arrow.up") }
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(.leading, 52)
        }
    }

    /// 21 Dec: venues and their maps from the server. Offline / failed: the alert (Retry loads again); what is on
    /// screen stays.
    private func loadAll() async {
        guard NetworkManager.shared.requireConnection(retry: { Task { await loadAll() } }) else { return }
        do {
            try await venues.fetch()
            try await rec.fetchMaps()
        } catch {
            NetworkManager.shared.report(error) { Task { await loadAll() } }
        }
    }

    /// A venue tapped on the home screen: its details from the server, then the venue screen.
    private func openVenue(_ id: String) {
        guard NetworkManager.shared.requireConnection(retry: { openVenue(id) }) else { return }
        Task {
            do { try await venues.fetchVenue(id); openVenue() } catch {
                NetworkManager.shared.report(error) { openVenue(id) }
            }
        }
    }

    private func reloadVenue() async {
        guard NetworkManager.shared.requireConnection(retry: { Task { await reloadVenue() } }) else { return }
        do {
            try await rec.fetchMaps()
            if let id = venues.current?.id { try await venues.fetchVenue(id) }
        } catch {
            NetworkManager.shared.report(error) { Task { await reloadVenue() } }
        }
    }

    private func openVenue() {
        // the map to extend must be one of this venue's
        if !rec.extendToken.isEmpty && !mapsOf(venues.current).contains(where: { $0.token == rec.extendToken }) && rec.viaKind.isEmpty {
            rec.extendToken = ""; chosenMap = ""
        }
        screen = .venue
    }

    /// 7 Dec crash (Discard on the share screen): the sign toggles held pin indices; when reset() emptied rec.marks,
    /// SwiftUI still read rec.marks[i] once more and the app stopped (index out of range). These never index past the end.
    private func markFlag(_ i: Int, _ kp: WritableKeyPath<Recorder.Mark, Bool>) -> Binding<Bool> {
        Binding(get: { rec.marks.indices.contains(i) ? rec.marks[i][keyPath: kp] : false },
                set: { v in if rec.marks.indices.contains(i) { rec.marks[i][keyPath: kp] = v } })
    }

    private func markText(_ i: Int, _ f: (Recorder.Mark) -> String) -> String {
        rec.marks.indices.contains(i) ? f(rec.marks[i]) : ""
    }

    // MARK: venue (maps, floor, scan settings)

    @ViewBuilder private var venueScreen: some View {
        NavigationStack {
            List {
                if let v = venues.current {
                    Section {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(v.name).font(.title2.bold())
                            Text([venues.typeName(v.type), v.address, v.city, v.country].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            if !v.meta.isEmpty {
                                Text(v.meta.map { "\($0.key): \($0.value)" }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(v.geo == nil ? "Not on the map yet" : "📍 On the map · H3 \(v.h3)")
                                .font(.caption).foregroundStyle(v.geo == nil ? .orange : .green)
                        }
                        HStack {
                            Button("Edit details") { editing = v }.buttonStyle(.bordered)
                            Button("🛰 Place on satellite map") { aligning = true }.buttonStyle(.bordered)
                            Spacer()
                            Button("Delete venue", systemImage: "trash", role: .destructive) { deletingVenue = v }.buttonStyle(.bordered)
                        }
                    }
                } else {
                    Section { Text("Maps without a venue").font(.title2.bold()) }
                }
                Section("What to scan") {
                    if rec.viaKind.isEmpty {
                        Button { rec.extendToken = ""; chosenMap = "" } label: {
                            HStack { Text("＋ New map"); Spacer(); if rec.extendToken.isEmpty { Image(systemName: "checkmark") } }
                        }
                        if rec.extendToken.isEmpty {
                            TextField("New map name (e.g. Ground floor east wing)", text: $rec.mapName)
                        }
                        ForEach(mapsOf(venues.current)) { m in mapRow(m) }
                        if venues.current != nil {
                            // 7 Dec (owner): another venue's maps never show here; only maps no venue claims yet can be extended into this one
                            if !mapsOf(nil).isEmpty {
                                DisclosureGroup("Maps without a venue (\(mapsOf(nil).count))", isExpanded: $otherMaps) {
                                    ForEach(mapsOf(nil)) { m in mapRow(m) }
                                }
                            }
                        }
                    } else {
                        HStack {
                            Text("\(rec.viaKind == "lift" ? "🛗" : "🪜") Out of the \(rec.viaKind): \(Recorder.floorLabel(rec.viaFrom)) → \(Recorder.floorLabel(rec.startFloor))").bold()
                            Spacer()
                            Button("Cancel") { rec.cancelVia() }.buttonStyle(.bordered)
                        }
                        Text("Start just outside the \(rec.viaKind) on the new floor. This walk joins the map there.").font(.caption).foregroundStyle(.secondary)
                    }
                    if !rec.extendToken.isEmpty {
                        HStack {
                            Spacer()
                            MapPreview(token: rec.extendToken, sketch: rec.sketch,
                                       name: rec.serverMaps.first { $0.token == rec.extendToken }?.name ?? "Map to extend")
                            Spacer()
                        }
                        .task(id: rec.extendToken) { await rec.loadSketch(rec.extendToken) }
                        Text("Start where this map already goes and turn slowly there, so the new walk joins it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if rec.viaKind.isEmpty {
                        Picker("Starts on", selection: $rec.startFloor) {
                            ForEach(Array(-3...20), id: \.self) { Text(Recorder.floorLabel($0)).tag($0) }
                        }
                    }
                }
                Section("Scan settings") {
                    Toggle("Show room mesh", isOn: $rec.showMesh)
                    if rec.lidar { Toggle("Find signs by themselves (🪧 Lift, OPD, Pharmacy …)", isOn: $rec.autoSigns) }
                    TextField("Your name (shown to the visitor)", text: $from)
                    if !rec.lidar { Text("Camera mode (no LiDAR): the server works out depth.").font(.caption).foregroundStyle(.secondary) }
                }
                Section {
                    big(rec.extendToken.isEmpty ? "📷 Open camera · new map" : "📷 Open camera · extend map", tint: .green) {
                        UserDefaults.standard.set(from, forKey: "from")
                        Task { await openScan() }
                    }
                }
            }
            .navigationTitle(venues.current == nil ? "Older maps" : "Venue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { screen = .home } label: { Label("Venues", systemImage: "chevron.left") } }
            }
            .refreshable { await reloadVenue() }
            .alert("Camera Access Needed", isPresented: $cameraDenied) {
                Button("Open Settings") { awaitingSettings = true; CameraPermission.openSettings() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Meeneko Scan requires camera access to scan your surroundings and create AR navigation experiences. Turn on Camera for Meeneko Scan in Settings.")
            }
            .alert("Camera Restricted", isPresented: $cameraRestricted) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Camera access is restricted on this device (Screen Time or device management), so scanning cannot start. Ask the person who manages this device to allow the camera.")
            }
            .onChange(of: scenePhase) { _, phase in
                // back from Settings: camera now allowed -> straight to scanning; still off -> stay here
                guard phase == .active, awaitingSettings else { return }
                awaitingSettings = false
                if CameraPermission.granted { Task { await openScan() } }
            }
            .modifier(DeleteAsk(venue: $deletingVenue, map: $deletingMap, venues: venues, rec: rec) {
                if venues.current == nil { screen = .home }     // the open venue was deleted
            })
        }
    }

    private func mapRow(_ m: ServerMap) -> some View {
        Button {
            chosenMap = m.token; rec.extendToken = m.token
            Log.shared.add(["ev": "extend_pick", "map": m.name, "token": m.token])
            // the next walk starts where the map's last walk ended: take that floor (not for a lift / stairs join)
            Task {
                guard rec.viaKind.isEmpty, let j = try? await Api.get("maps/\(m.token)"), rec.extendToken == m.token,
                      let fl = j["floors"] as? [Int], let e = j["last_end"] as? Int, fl.indices.contains(e) else { return }
                rec.startFloor = fl[e]
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Extend: \(m.name)").lineLimit(1)
                    Text("\(m.walks) walk\(m.walks == 1 ? "" : "s") · \(m.metres) m · \(m.pins) hotspots · \(Self.day(m.updated))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if rec.extendToken == m.token { Image(systemName: "checkmark") }
                // 7 Dec (owner): add / change hotspots on this map without walking again
                Button("📍 Hotspots") { editingPins = m }.buttonStyle(.bordered)
            }
        }
        .swipeActions(allowsFullSwipe: false) { Button("Delete") { deletingMap = m }.tint(.red) }
        .contextMenu {
            Button("Edit hotspots", systemImage: "mappin.and.ellipse") { editingPins = m }
            Button("Delete map", systemImage: "trash", role: .destructive) { deletingMap = m }
        }
    }

    // MARK: scan (camera)

    /// Open camera: camera permission first (the iOS popup only the first time), then the scan screen.
    private func openScan() async {
        let outcome = await CameraPermission.request()
        Log.shared.add(["ev": "camera_permission", "outcome": "\(outcome)"])
        switch outcome {
        case .granted:
            rec.reset()
            rec.venueID = venues.current?.id ?? ""
            screen = .scan
        case .denied: cameraDenied = true
        case .restricted: cameraRestricted = true
        }
    }

    @ViewBuilder private var scanScreen: some View {
        ZStack {
            ARContainer(recorder: rec).ignoresSafeArea()
            if rec.phase == .recording || rec.phase == .turning {
                Text("＋").font(.system(size: 40, weight: .light)).foregroundStyle(.white).shadow(radius: 2).allowsHitTesting(false)
            }
            VStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(venues.current?.name ?? "Meeneko Scan") · \(rec.lidar ? "LiDAR" : "camera")").font(.caption).foregroundStyle(.secondary)
                    Text(rec.message).font(.headline)
                    if !rec.info.isEmpty { Text(rec.info).font(.caption).monospacedDigit() }
                    if !rec.mapCheck.isEmpty { Text(rec.mapCheck).font(.subheadline.bold()).foregroundStyle(rec.mapCheck.hasPrefix("✓") ? .green : rec.mapCheck.hasPrefix("⚠︎") ? .orange : .primary) }
                    if !rec.quality.isEmpty { Text(rec.quality).font(.subheadline) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                HStack(alignment: .top) {
                    // 1 Dec (owner): the scan person's bird's-eye plan (LiDAR floor, walls, path, door / junction / hotspot dots)
                    if !rec.planSnap.empty && [.recording, .turning, .share, .done].contains(rec.phase) { ScanMini(snap: rec.planSnap) }
                    Spacer()
                    if (rec.phase == .ready || rec.phase == .failed || rec.phase == .turning) && !rec.extendToken.isEmpty {
                        MapPreview(token: rec.extendToken, sketch: rec.sketch,
                                   name: rec.serverMaps.first { $0.token == rec.extendToken }?.name ?? "Map to extend")
                            .task(id: rec.extendToken) { await rec.loadSketch(rec.extendToken) }
                    }
                }
                Spacer()
                controls
            }
            .padding()
        }
    }
    @ViewBuilder private var controls: some View {
        VStack(spacing: 10) {
            // 7 Dec: the app ended the walk itself (memory / heat / longest walk): say why and what to do next
            if !rec.endNote.isEmpty && rec.phase != .turning && rec.phase != .recording {
                Label(rec.endNote, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            switch rec.phase {
            case .ready, .failed:
                if !rec.viaKind.isEmpty {
                    Text("\(rec.viaKind == "lift" ? "🛗" : "🪜") Out of the \(rec.viaKind): \(Recorder.floorLabel(rec.viaFrom)) → \(Recorder.floorLabel(rec.startFloor))").bold()
                } else {
                    Text(rec.extendToken.isEmpty ? "New map\(rec.mapName.isEmpty ? "" : ": \(rec.mapName)") · starts on \(Recorder.floorLabel(rec.startFloor))"
                         : "Extending \(rec.serverMaps.first { $0.token == rec.extendToken }?.name ?? "map") · \(Recorder.floorLabel(rec.startFloor))")
                        .font(.subheadline)
                }
                HStack {
                    Button { screen = .venue } label: { Label("Settings", systemImage: "chevron.left") }.buttonStyle(.bordered)
                    big(rec.extendToken.isEmpty ? "Start recording" : "Start recording (extend map)") { rec.begin() }
                }
            case .turning, .recording:
                if marking { markSheet } else {
                    HStack {
                        big("📍 Mark here", tint: .orange) { markName = ""; ocrLines = []; ocrTried = false; markType = venues.hotspots.first?.id ?? "place"; marking = true }
                        if rec.marks.contains(where: { !$0.auto }) { Button("Undo 📍") { rec.removeLastMark() }.buttonStyle(.bordered) }
                    }
                    if rec.phase == .turning { big("Skip turn, start walking", tint: .gray) { rec.skipTurn() } }
                    big("Stop here (destination)", tint: .red) { rec.stop() }
                }
            case .finishing, .sharing:
                // 21 Dec: upload stopped after Stop (no internet / timeout / server): the walk is kept on the iPad
                if rec.uploadPaused {
                    HStack {
                        big("Retry upload", tint: .green) { rec.retryFinish() }
                        Button("Discard", role: .destructive) { confirmDiscard = true }
                            .buttonStyle(.bordered)
                            .confirmationDialog("Discard this walk? It is not added to the map.", isPresented: $confirmDiscard, titleVisibility: .visible) {
                                Button("Discard walk", role: .destructive) { rec.reset() }
                                Button("Keep it", role: .cancel) {}
                            }
                    }
                } else {
                    ProgressView().padding()
                }
            case .share:
                if rec.marks.contains(where: { $0.signName != nil }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("📍 Use the sign's name for these pins?").font(.subheadline.bold())
                        ForEach(rec.marks.indices.filter { rec.marks[$0].signName != nil }, id: \.self) { i in
                            Toggle("\(markText(i) { "\($0.name) → \($0.signName ?? "") (from sign)" })", isOn: markFlag(i, \.useSign))
                                .font(.callout)
                                .onChange(of: rec.marks.indices.contains(i) && rec.marks[i].useSign) { _, _ in rec.relabel(i) }
                        }
                    }
                }
                if rec.marks.contains(where: \.auto) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("🪧 Signs found · tick the ones to add as hotspots").font(.subheadline.bold())
                        ForEach(rec.marks.indices.filter { rec.marks[$0].auto }, id: \.self) { i in
                            Toggle(markText(i) { "\($0.name) · seen \($0.seen)×" }, isOn: markFlag(i, \.keep)).font(.callout)
                        }
                    }
                }
                Toggle("Show to anyone here (What's near me)", isOn: $isPublic)
                if isPublic { TextField("Destination name, e.g. Cafeteria", text: $place).textFieldStyle(.roundedBorder) }
                // 30 Nov: "Show to anyone" with no destination name was quietly shared as private
                let noName = isPublic && place.trimmingCharacters(in: .whitespaces).isEmpty
                if noName { Text("Name the destination to show it to anyone here").font(.caption).foregroundStyle(.orange) }
                big("Share as AR Navigation Guide") {
                    UserDefaults.standard.set(from, forKey: "from")
                    rec.share(from: from, place: place.trimmingCharacters(in: .whitespaces), isPublic: isPublic, venue: venues.current?.id ?? "")
                }.disabled(noName)
                // 7 Dec: Discard crashed the app (the sign toggles read pins it had just cleared); now it also asks first
                Button("Discard", role: .destructive) { confirmDiscard = true }
                    .confirmationDialog("Discard this walk? It is not added to the map.", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Discard walk", role: .destructive) { rec.reset() }
                        Button("Keep it", role: .cancel) {}
                    }
            case .done:
                // 30 Nov: QR next to the link. Visitors scan it off the iPad, or Send QR shares it as a picture
                if let qr = QR.image(rec.link) {
                    Image(uiImage: qr).interpolation(.none).resizable().scaledToFit()
                        .frame(maxWidth: qrBig ? 420 : 200).onTapGesture { qrBig.toggle() }
                    Text(qrBig ? "Tap to make smaller" : "Scan to follow · tap to enlarge").font(.caption).foregroundStyle(.secondary)
                }
                if !rec.mapResult.isEmpty { Text(rec.mapResult).font(.callout) }
                if !rec.endNote.isEmpty {
                    big("Record the next walk from here", tint: .green) { rec.reset(); qrBig = false }
                }
                Text(rec.link).font(.footnote).textSelection(.enabled)
                HStack {
                    if let u = URL(string: rec.link) { ShareLink("Send link", item: u).buttonStyle(.borderedProminent) }
                    if let qr = QR.image(rec.link) {
                        ShareLink(item: QRPicture(img: qr), preview: SharePreview("AR Navigation Guide QR", image: Image(uiImage: qr))) {
                            Label("Send QR", systemImage: "qrcode")
                        }.buttonStyle(.bordered)
                    }
                    Button("Copy") { UIPasteboard.general.string = rec.link }.buttonStyle(.bordered)
                    Button("New walk") { rec.reset(); qrBig = false }.buttonStyle(.bordered)
                    Button("Back to venue") { rec.reset(); qrBig = false; Task { await rec.loadMaps() }; screen = .venue }.buttonStyle(.bordered)
                }
                if floorSheet {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Continue on another floor").font(.subheadline.bold())
                        Picker("By", selection: $viaKind) { Text("🛗 Lift").tag("lift"); Text("🪜 Stairs").tag("stairs") }.pickerStyle(.segmented)
                        Picker("To", selection: $viaFloor) {
                            ForEach(Array((-3...20).filter { $0 != rec.startFloor }), id: \.self) { Text(Recorder.floorLabel($0)).tag($0) }
                        }.pickerStyle(.menu)
                        Text("Stop recording at the \(viaKind) (pin it first if you can). Ride it, step out, then start the next walk there.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Cancel") { floorSheet = false }.buttonStyle(.bordered)
                            big("Next walk on \(Recorder.floorLabel(viaFloor))", tint: .green) {
                                rec.continueOnFloor(kind: viaKind, floor: viaFloor); floorSheet = false; qrBig = false
                            }
                        }
                    }
                } else {
                    big("🛗 Continue on another floor", tint: .green) { viaFloor = rec.startFloor + 1; floorSheet = true }
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .onChange(of: rec.phase) { _, p in
            if p != .turning && p != .recording { marking = false }
            // 7 Dec: the iPad auto-locked while "Building part n of 16…" and iOS ended the app; the walk never became a
            // map. The screen stays on from the turn until the map is shared (or the walk fails / is reset).
            UIApplication.shared.isIdleTimerDisabled = [.turning, .recording, .finishing, .share, .sharing].contains(p)
        }
    }

    private static func day(_ t: Double) -> String {
        let f = DateFormatter(); f.dateFormat = "d MMM HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// Point the centre of the screen at the lift door / sign, pick what it is, Add. Recording goes on meanwhile.
    @ViewBuilder private var markSheet: some View {
        Text("Point the centre at it (＋), then pick").font(.caption).foregroundStyle(.secondary)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 6) {
            ForEach(venues.hotspots, id: \.id) { t in
                Button { markType = t.id } label: {
                    VStack(spacing: 2) { Text(t.icon).font(.title2); Text(t.label).font(.caption2).lineLimit(1) }
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                        .background(markType == t.id ? Color.orange.opacity(0.35) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain)
            }
        }
        HStack {
            TextField("Name (optional), e.g. OPD 2, Lift A", text: $markName).textFieldStyle(.roundedBorder)
            if !markName.isEmpty {
                Button { markName = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Button {
                ocrBusy = true
                Task { ocrLines = await rec.readSignText(); ocrBusy = false; ocrTried = true }
            } label: {
                if ocrBusy { ProgressView() } else { Label("Read sign", systemImage: "text.viewfinder") }
            }.buttonStyle(.bordered).disabled(ocrBusy)
        }
        if !ocrLines.isEmpty {
            Text("Tap lines to add them to the name, then edit if needed").font(.caption2).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ocrLines, id: \.self) { line in
                        Button(line) { pickOCR(line) }.buttonStyle(.bordered).font(.caption)
                    }
                }
            }
        } else if !ocrBusy && ocrTried {
            Text("No text found: move closer to the sign, or type the name").font(.caption2).foregroundStyle(.secondary)
        }
        HStack {
            Button("Cancel") { marking = false }.buttonStyle(.bordered)
            big("Add 📍", tint: .orange) { rec.addMark(type: markType, name: markName); marking = false }
        }
    }

    /// First tap fills the name, later taps add the line after it ("Orthopaedics" + "OPD 2"); a known sign word also
    /// picks the type (SignWords), unless the user already chose one other than the default.
    private func pickOCR(_ line: String) {
        let t = line.trimmingCharacters(in: .whitespaces)
        markName = markName.trimmingCharacters(in: .whitespaces).isEmpty ? t : String((markName + " " + t).prefix(40))
        if markType == venues.hotspots.first?.id || markType == "department" || markType == "place", let m = SignWords.match(t) { markType = m.type }
        Log.shared.add(["ev": "ocr_pick", "line": t, "type": markType])
    }

    private func big(_ title: String, tint: Color = .blue, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
            .buttonStyle(.borderedProminent).tint(tint)
    }
}


/// 1 Dec (owner): "delete venue / map via iPad". Always asks first; the server keeps both (soft delete, restorable).
struct DeleteAsk: ViewModifier {
    @Binding var venue: Venue?
    @Binding var map: ServerMap?
    @ObservedObject var venues: VenueStore
    @ObservedObject var rec: Recorder
    var after: () -> Void = {}
    @State private var failed = ""

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Delete \(venue?.name ?? "venue")?", isPresented: Binding(get: { venue != nil }, set: { if !$0 { venue = nil } }),
                                titleVisibility: .visible, presenting: venue) { v in
                Button("Delete venue", role: .destructive) {
                    Task { if await venues.delete(v) { after() } else { failed = venues.error } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The venue's details, floors and satellite placement are removed. Its maps are kept, under Maps without a venue.")
            }
            .confirmationDialog("Delete \(map?.name ?? "map")?", isPresented: Binding(get: { map != nil }, set: { if !$0 { map = nil } }),
                                titleVisibility: .visible, presenting: map) { m in
                Button("Delete map", role: .destructive) {
                    Task {
                        do {
                            _ = try await Api.post("maps/\(m.token)/delete", [String: Any](), timeout: 30)
                            Log.shared.add(["ev": "map_delete", "map": m.name, "token": m.token])
                            if rec.extendToken == m.token { rec.extendToken = "" }
                            await rec.loadMaps()
                            if let id = venues.current?.id { await venues.open(id) }
                        } catch { failed = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { m in
                Text("\(m.walks) walk\(m.walks == 1 ? "" : "s") · \(m.pins) hotspots. It leaves this iPad's lists and its venue. QR codes and links already shared keep working.")
            }
            .alert("Could not delete", isPresented: Binding(get: { !failed.isEmpty }, set: { if !$0 { failed = "" } })) {
                Button("OK") { failed = "" }
            } message: { Text(failed) }
    }
}


/// 7 Dec (owner): a map's QR full size from Scanned venues: visitors scan it off the iPad, or it is sent as a picture.
struct MapQRSheet: View {
    let map: ServerMap
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        let link = Api.linkBase + map.linkToken
        NavigationStack {
            VStack(spacing: 16) {
                Text(map.name).font(.title2.bold())
                Text("\(map.walks) walk\(map.walks == 1 ? "" : "s") · \(map.metres) m · \(map.pins) hotspots").foregroundStyle(.secondary)
                if let qr = QR.image(link) {
                    Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 420)
                    Text("Scan to open the visitor app").font(.caption).foregroundStyle(.secondary)
                }
                Text(link).font(.footnote).textSelection(.enabled).multilineTextAlignment(.center)
                HStack {
                    if let qr = QR.image(link) {
                        ShareLink(item: QRPicture(img: qr), preview: SharePreview("\(map.name) QR", image: Image(uiImage: qr))) {
                            Label("Send QR", systemImage: "qrcode")
                        }.buttonStyle(.borderedProminent)
                    }
                    if let u = URL(string: link) {
                        ShareLink(item: u) { Label("Send link", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                    }
                    Button {
                        UIPasteboard.general.string = link; copied = true
                    } label: { Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.bordered)
                }
                Spacer()
            }
            .padding()
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }
}


/// The system share sheet, opened from the button that was tapped (on iPad a popover needs that spot).
struct ShareButton<L: View>: View {
    let items: [Any]
    @ViewBuilder let label: () -> L
    @State private var frame: CGRect = .zero
    var body: some View {
        Button { SystemShare.present(items, from: frame) } label: { label() }
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
    }
}

enum SystemShare {
    @MainActor static func present(_ items: [Any], from rect: CGRect) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let win = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              var top = win.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = win
            pop.sourceRect = rect.isEmpty ? CGRect(x: win.bounds.midX, y: win.bounds.midY, width: 1, height: 1) : rect
            pop.permittedArrowDirections = rect.isEmpty ? [] : [.up, .down]
        }
        top.present(vc, animated: true)
    }
}
