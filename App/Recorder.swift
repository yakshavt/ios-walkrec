import ARKit
import Foundation
import os
import RealityKit
import simd
import Vision

/// Records an AR Navigation Guide walk: a slow look-around turn at the start, then keyframes while walking. Parts of
/// up to PART_FRAMES keyframes upload while you walk (LiDAR parts need no GPU on the server); at the end the parts are
/// joined (/api/routes), checked (/quality) and shared as a guide link for /ar-off/next/.
@MainActor
final class Recorder: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase: Equatable { case ready, turning, recording, finishing, share, sharing, done, failed }

    @Published var phase: Phase = .ready
    @Published var message = "Stand at the start, phone upright, then tap Start."
    @Published var info = ""
    @Published var quality = ""
    @Published var link = ""
    /// 1 Dec: "extend a map". The link (token) of the map this walk extends; "" = a new map. Any link of a map
    /// stands for the whole map, so after a join the new walk's link becomes the one to extend next.
    @Published var extendToken = UserDefaults.standard.string(forKey: "extend") ?? "" {
        didSet { UserDefaults.standard.set(extendToken, forKey: "extend") }
    }
    @Published var maps: [SavedMap] = SavedMap.load()
    /// Every map on the server (any iPad, any day): GET /api/maps, newest first.
    @Published var serverMaps: [ServerMap] = []
    /// Name for a new map (sent as map_name; the map list shows it).
    @Published var mapName = ""
    @Published var mapResult = ""
    /// 1 Dec: live check while turning / starting to walk (extending a map): is this spot on that map?
    @Published var mapCheck = ""
    @Published var sketch: MapSketch?
    /// The floor this walk starts on (0 = ground, -1 = basement 1). Kept between walks.
    @Published var startFloor = UserDefaults.standard.integer(forKey: "floor") {
        didSet { UserDefaults.standard.set(startFloor, forKey: "floor") }
    }
    /// "lift" / "stairs": this walk starts out of that lift / stairs on startFloor, coming from viaFrom; joined there.
    @Published var viaKind = ""
    @Published var viaFrom = 0
    @Published var lidar = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    @Published var showMesh = true { didSet { applyMesh() } }
    /// 1 Dec (owner): bird's-eye plan from the LiDAR mesh for the scan person (ScanPlan.swift)
    let plan = ScanPlan()
    @Published var planSnap = ScanPlan.Snapshot()
    private var lastPlanT = 0.0, planLogs = 0

    weak var arView: ARView?

    static let PART_FRAMES = 24          // one VGGT run on the server (far depth to 30 m, scaled onto LiDAR)
    static let MAX_PARTS = 16            // server limit for one route (1 Dec: 8 stopped a walk at 55 m; 16 ≈ 110 m)
    static let KEY_MOVE_M: Float = 0.45
    static let KEY_TURN_DEG: Float = 12
    static let KEY_MIN_S: Double = 0.3
    static let MAX_TURN_SPEED_DEG: Float = 70      // blur: no keyframe while turning faster
    static let FLOOR_SIN: Float = 0.77             // looking more than ~50 deg down: floor only, no keyframe
    static let TURN_DEG: Float = 330
    /// 1 Dec run 87948a: ARKit said "normal" while positions ran away (15 km "walked" in 18 s, LiDAR depth gone); the
    /// parts gave 0 points and server 500s. Faster than this between two frames is a broken AR world, not walking.
    static let MAX_SPEED_MS: Float = 5
    static let JUMP_MIN_M: Float = 1.0
    static let JUMP_WINDOW_M: Float = 6.0
    private var recent: [(SIMD3<Float>, Double)] = []
    /// 14 Dec run f9194d: begin() resets the AR world, but frames of the OLD world still arrived for a moment and the new
    /// one starts in "limited" tracking (which skips the jump check). One old-world pose went into the walk and a photo:
    /// the server refused the whole 9-part walk ("AR tracking jumped 236 m"). Frames count only after the reset, once
    /// tracking is normal again.
    private var resetAt: Double = 0
    private var settled = true

    private let captureQ = DispatchQueue(label: "walkrec.capture")
    private var part: [Keyframe] = []
    private var partWalk: [[Float]] = []
    private var walks: [[[Float]]] = []
    private var walk: [SIMD3<Float>] = []
    /// 21 Dec: every closed part is saved to a file on the iPad first, then sent from that file. Sending pauses while
    /// offline and carries on when the network is back; after Stop a failure keeps the walk (Retry upload, no new scan).
    /// A part already sent (id) or built is never sent again.
    struct PartFile { let url: URL; var ready = false; var writeFailed = false; var id: String? = nil; var built = false; var round = 0 }
    private var parts: [PartFile] = []
    private var walkID = ""
    private var uploader: Task<Void, Error>?
    private var uploaderGen = 0
    private var uploading = false
    private var lastUploadFail = 0.0
    private var finalWalk: [[Float]] = []
    private var joinedDone = false, qualityDone = false
    /// 21 Dec: a stopped walk is also saved as walk.json next to its parts, so it can be finished after the app was
    /// closed or ended by iOS: "upload" = not built / joined yet, "share" = map ready, not shared yet.
    struct SavedWalk: Codable, Identifiable {
        struct Part: Codable { var id: String?; var built: Bool; var round: Int }
        var walkID: String
        var stage: String
        var savedAt: Double
        var parts: [Part]
        var walks: [[[Float]]]
        var finalWalk: [[Float]]
        var routeWalk: [[Float]]
        var walkLength: Float
        var keyCount: Int
        var marks: [Mark]
        var joinedDone: Bool
        var qualityDone: Bool
        var job: String
        var quality: String
        var extendToken: String
        var viaKind: String
        var viaFrom: Int
        var startFloor: Int
        var mapName: String
        var venue: String
        var endNote: String
        var id: String { walkID }
        var sent: Int { parts.filter { $0.id != nil }.count }
    }
    /// Walks saved by an earlier run of the app that were not finished (home screen: Resume / Discard)
    @Published var pendingWalks: [SavedWalk] = []
    private var savedStage = "upload"
    private var stoppedAt = 0.0
    /// The venue open when the camera was opened (ContentView); kept with the walk so a resumed walk shares to it
    var venueID = ""
    private var walkVenue = ""
    /// After Stop: the upload stopped (no internet, timeout, server error); the walk is kept for Retry upload.
    @Published var uploadPaused = false
    enum WalkError: LocalizedError {
        case tooShort, saveFailed
        var errorDescription: String? { self == .tooShort ? "walk too short" : "the walk could not be saved on this iPad" }
    }
    nonisolated static let pendingRoot: URL = {
        var u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PendingWalks")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return u
    }()
    nonisolated static func walkDir(_ id: String) -> URL { pendingRoot.appendingPathComponent(id) }
    nonisolated static func meshFile(_ id: String) -> URL { pendingRoot.appendingPathComponent("\(id)-mesh.ply") }
    private var capturing = false
    private var lastKey: (pos: SIMD3<Float>, fwd: SIMD3<Float>, t: Double)?
    private var lastFrame: (fwd: SIMD3<Float>, t: Double)?
    private var lastWalkT: Double = 0
    private var lastPos: (p: SIMD3<Float>, t: Double)?
    private var checkToken = "", checkFound = false, checking = false, checkTries = 0, lastCheckT = 0.0
    private var mapPins: [(name: String, p: SIMD3<Float>)] = []
    static let CHECK_TRIES = 14
    private var turnDeg: Float = 0
    private var lastYaw: Float?
    private var turnStart: Double = 0
    private var keyCount = 0
    private var depthShare: [Float] = []
    private var job = ""
    private var walkLength: Float = 0
    /// The walk in the joined route's space (the server's reply to /routes): quality and the link use this, as the web page does.
    private var routeWalk: [[Float]] = []
    /// 📍 Marks (Reception, Lift, Stairs …) tapped while recording: ARKit world point + the part it was recorded in.
    struct Mark: Codable {
        let type: String; var name: String; var p: SIMD3<Float>; let part: Int; var auto = false; var keep = true; var seen = 1
        /// a hand pin's name was typed by the recorder (a sign never renames it)
        var typed = false
        /// a sign read near a hand pin with no name of its own: the pin takes the sign's words (and its spot on the sign)
        var signName: String? = nil, signType: String? = nil, signP: SIMD3<Float>? = nil
        var useSign = false     // 1 Dec (owner): sign text never goes into a hotspot by itself; the recorder ticks it
        var routeP: [Float]? = nil, routeSignP: [Float]? = nil      // the same points in the joined route's space
        var outName: String { useSign ? (signName ?? name) : name }
        var outType: String { useSign && signType != nil && Recorder.GENERIC.contains(type) ? signType! : type }
        /// on the sign when the sign is within SIGN_ON_PIN_M of where the pin was aimed; else where it was tapped
        var onSign: Bool { useSign && signP != nil && Recorder.floorDist(signP!, p) <= Recorder.SIGN_ON_PIN_M }
        var outP: [Float] { onSign ? (routeSignP ?? [signP!.x, signP!.y, signP!.z]) : (routeP ?? [p.x, p.y, p.z]) }
    }
    /// pins of these kinds also take the sign's kind ("Department" + PHARMACY sign -> 💊 Pharmacy)
    static let GENERIC: Set<String> = ["place", "department"]
    static let SIGN_NAMES_PIN_M: Float = 2.5
    /// Pin <-> sign distance across the floor: a sign hangs high on the wall, the pin is often aimed at the door
    /// lower down (30 Nov walk: 2.2 m apart on the floor, 2.6 m in 3D, so the pin was not named). Another floor = far.
    nonisolated static func floorDist(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        abs(a.y - b.y) > 2.5 ? .infinity : simd_length(SIMD2<Float>(a.x - b.x, a.z - b.z))
    }
    static let SIGN_ON_PIN_M: Float = 1.0
    /// Automatic marks: sign text read in the camera (Signs.swift). A sign becomes a mark when seen twice from spots
    /// at least SIGN_SPREAD_M apart (or 3 times); later sightings refine its place. Kept or dropped at Share.
    struct SignCand { let type: String; let name: String; let key: String; var pts: [SIMD3<Float>]; var cams: [SIMD3<Float>]; var mark: Int?; var rejected = false }
    static let SIGN_SAME_M: Float = 2.0
    static let SIGN_SPREAD_M: Float = 0.3
    static let MAX_AUTO = 24
    @Published var autoSigns = true
    private let signs = SignReader()
    private var cands: [SignCand] = []
    private var markAnchors: [Int: AnchorEntity] = [:]
    static let MARK_TYPES: [(id: String, icon: String, label: String)] = [
        ("department", "🏥", "Department"), ("reception", "🛎", "Reception"), ("lift", "🛗", "Lift"), ("stairs", "🪜", "Stairs"),
        ("toilet", "🚻", "Toilet"), ("pharmacy", "💊", "Pharmacy"), ("billing", "🧾", "Billing"), ("emergency", "🚑", "Emergency"),
        ("exit", "🚪", "Exit"), ("place", "📍", "Other")]
    /// 1 Dec: the picked venue's hotspot types (mall: Shop, Food court …), set by ContentView from VenueStore.
    static var venueTypes: [(id: String, icon: String, label: String)] = []
    static func markType(_ id: String) -> (id: String, icon: String, label: String)? {
        venueTypes.first { $0.id == id } ?? MARK_TYPES.first { $0.id == id }
    }
    @Published var marks: [Mark] = []
    /// 7 Dec (owner: many short walks, extended, several floors; "ensure no crash"): why the app ended a walk by itself
    /// (low memory, heat, longest walk). Shown until the next walk; the walk up to there is saved as usual.
    @Published var endNote = ""
    /// Free memory before iOS would end the app; below this the walk is ended and saved (iPad Pro M4: ~3-5 GB at start).
    static let LOW_MEM_MB: Double = 700
    private var lastMemT = 0.0
    /// 7 Dec: the walk's LiDAR mesh, written to a file at Stop; uploaded to the walk once the server named it
    private var meshTask: Task<MeshExport.Result?, Never>?

    override init() {
        super.init()
        // 21 Dec: walks an earlier run stopped but did not finish are offered on the home screen; files of a walk that
        // was never stopped (no walk.json) or lost a part are cleared
        pendingWalks = Self.loadPending()
        if !pendingWalks.isEmpty { Log.shared.add(["ev": "pending_walks", "count": pendingWalks.count]) }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.endEarly("memory_warning") }
        }
    }

    nonisolated static func freeMB() -> Double { Double(os_proc_available_memory()) / 1_048_576 }

    /// End the walk now and save what is recorded (stop()), with a note on why and what to do next.
    private func endEarly(_ why: String) {
        guard phase == .turning || phase == .recording else { return }
        let free = Self.freeMB()
        Log.shared.add(["ev": "auto_stop", "why": why, "free_mb": Int(free), "part": walks.count + 1, "frames": keyCount,
                        "walk_m": Double(walkLength), "thermal": ProcessInfo.processInfo.thermalState.rawValue])
        let enough = !walks.isEmpty || part.count >= 4
        switch why {
        case "longest": endNote = "This walk reached the longest one walk can be (\(Self.MAX_PARTS) parts, \(Int(walkLength)) m)."
        case "heat": endNote = "The iPad got too hot, so the walk was ended here."
        default: endNote = "The iPad was running low on memory, so the walk was ended here."
        }
        endNote += enough ? " Everything up to here is saved: Share it, then tap “Record the next walk from here” and carry on from this spot."
                          : " Too little was recorded to save. Close other apps, wait a moment, then start again."
        Log.shared.flush()
        stop()
    }

    // MARK: session

    func start(_ view: ARView) {
        arView = view
        plan.clear(); planSnap = ScanPlan.Snapshot()          // a new AR session: new frame
        view.session.delegate = self
        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { cfg.frameSemantics.insert(.sceneDepth) }
        // 1 Dec: faces labelled floor / wall / door for the scan plan
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) { cfg.sceneReconstruction = .meshWithClassification }
        else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { cfg.sceneReconstruction = .mesh }
        view.environment.sceneUnderstanding.options.insert(.occlusion)
        view.session.run(cfg)
        applyMesh()
        Log.shared.add(["ev": "start", "build": "walkrec-45", "lidar": lidar, "device": UIDevice.current.model,
                        "os": UIDevice.current.systemVersion])
    }

    private func applyMesh() {
        guard let v = arView else { return }
        if showMesh { v.debugOptions.insert(.showSceneUnderstanding) } else { v.debugOptions.remove(.showSceneUnderstanding) }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        let pose = Capture.portraitPose(frame)
        let tracking: Bool
        if case .normal = frame.camera.trackingState { tracking = true } else { tracking = false }
        let hasDepth = frame.sceneDepth != nil
        // Decide on the main actor; the frame is used there only for a keyframe grab.
        MainActor.assumeIsolated { self.onFrame(frame, pose: pose, t: t, tracking: tracking, hasDepth: hasDepth) }
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { plan.meshChanged(anchors) }
    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { plan.meshChanged(anchors) }
    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) { plan.meshRemoved(anchors) }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            message = "AR failed: \(error.localizedDescription)"
            Log.shared.add(["ev": "ar_failed", "error": error.localizedDescription])
        }
    }

    // MARK: recording

    func begin() {
        // 21 Dec: scanning needs LiDAR (RootView already stops other devices before the home screen)
        guard DeviceSupport.lidar else {
            message = "Meeneko Scan requires a LiDAR-enabled iPhone or iPad for scanning. Please use a compatible device."
            return
        }
        // 7 Dec: a fresh AR world for every walk. The LiDAR mesh (and the plan built from it) otherwise kept growing
        // walk after walk until iOS ended the app. Each walk joins the map by its photos (or at the lift), not by AR.
        if let v = arView, let cfg = v.session.configuration {
            v.session.run(cfg, options: [.resetTracking, .removeExistingAnchors])
            resetAt = ProcessInfo.processInfo.systemUptime; settled = false
        }
        plan.clear(); planSnap = ScanPlan.Snapshot()
        arView?.scene.anchors.filter { $0.name == "crumb" || $0.name == "mark" }.forEach { arView?.scene.removeAnchor($0) }
        endNote = ""; lastMemT = 0
        Log.shared.add(["ev": "walk_begin", "free_mb": Int(Self.freeMB()), "extend": extendToken, "via": viaKind, "floor": startFloor])
        clearParts()
        walkID = String(UUID().uuidString.prefix(12)).lowercased()
        joinedDone = false; qualityDone = false; finalWalk = []; savedStage = "upload"; walkVenue = venueID
        part = []; partWalk = []; walks = []; walk = []; keyCount = 0; depthShare = []
        lastKey = nil; lastFrame = nil; turnDeg = 0; lastYaw = nil; walkLength = 0; lastPos = nil; recent = []
        job = ""; link = ""; quality = ""; routeWalk = []; marks = []; cands = []; markAnchors = [:]
        phase = .turning
        turnStart = 0
        message = "Turn slowly once all the way around, on the spot."
        checkFound = false; checking = false; checkTries = 0; lastCheckT = 0; mapPins = []
        checkToken = viaKind.isEmpty ? extendToken : ""
        mapCheck = !viaKind.isEmpty ? "Joins the map at the \(viaKind) (\(Self.floorLabel(viaFrom)) → \(Self.floorLabel(startFloor)))"
            : checkToken.isEmpty ? "" : "Looking for the map here…"
        if !checkToken.isEmpty {
            let tok = checkToken
            Task {
                guard let m = try? await Api.get("maps/\(tok)"), let pins = m["pins"] as? [[String: Any]] else { return }
                mapPins = pins.compactMap { p in
                    guard let n = p["name"] as? String, let q = p["p"] as? [Double], q.count == 3 else { return nil }
                    return (n, SIMD3<Float>(Float(q[0]), Float(q[1]), Float(q[2])))
                }
            }
        }
        Log.shared.add(["ev": "turn_start"])
    }

    private func onFrame(_ frame: ARFrame, pose: simd_float4x4, t: Double, tracking: Bool, hasDepth: Bool) {
        guard phase == .turning || phase == .recording else { return }
        if !settled {
            // a frame of the old AR world, or the new world still starting up: not part of this walk
            guard t > resetAt, tracking else { info = "Starting AR… hold still"; return }
            settled = true
            Log.shared.add(["ev": "ar_settled", "wait_s": t - resetAt])
        }
        if turnStart == 0 { turnStart = t }
        if t - lastMemT >= 2 {
            lastMemT = t
            let free = Self.freeMB()
            if free > 0 && free < Self.LOW_MEM_MB { endEarly("memory"); return }
            if ProcessInfo.processInfo.thermalState == .critical { endEarly("heat"); return }
            resumeUploads()                                    // parts saved while offline go once it is back
        }
        let pos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let fwd = -SIMD3<Float>(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        defer { lastFrame = (fwd, t) }
        guard tracking else { info = "AR tracking limited: move slower, point at walls with detail"; lastPos = nil; recent = []; return }
        // 1 Dec run e86b96: a 13 cm ARKit pose correction in one frame (1/60 s = 7.6 m/s) ended a good walk. Small snaps
        // are normal; a broken world moves metres (run 87948a: ~10 m per frame). So: a jump of >= JUMP_MIN_M at walking
        // speed impossible, or more than JUMP_WINDOW_M within the last second.
        if let lp = lastPos, t > lp.t {
            let d = simd_distance(lp.p, pos)
            if d >= Self.JUMP_MIN_M && d / Float(t - lp.t) > Self.MAX_SPEED_MS { arJumped(Double(d), dt: t - lp.t); return }
        } else if let p = walk.last, t > lastWalkT {
            // tracking just came back (lastPos was cleared while it was limited): check against the last walk point
            let d = simd_distance(p, pos)
            if d >= Self.JUMP_MIN_M && d / Float(t - lastWalkT) > Self.MAX_SPEED_MS { arJumped(Double(d), dt: t - lastWalkT); return }
        }
        recent.append((pos, t)); recent.removeAll { t - $0.1 > 1.0 }
        if let r = recent.first, simd_distance(r.0, pos) > Self.JUMP_WINDOW_M {
            arJumped(Double(simd_distance(r.0, pos)), dt: t - r.1); return
        }
        lastPos = (pos, t)
        if t - lastWalkT >= 0.25 {
            if let p = walk.last { walkLength += simd_distance(p, pos) }
            walk.append(pos); partWalk.append([pos.x, pos.y, pos.z]); lastWalkT = t
            plan.walked(pos)
        }
        if t - lastPlanT >= 1.0 {
            lastPlanT = t
            let pins = marks.filter(\.keep).map { m in (name: "\(Self.markType(m.outType)?.icon ?? "📍") \(m.outName)", p: m.p) }
            let t0 = Date()
            plan.snapshot(me: pos, fwd: fwd, pins: pins) { [weak self] s in
                guard let self else { return }
                self.planSnap = s
                self.planLogs += 1
                if self.planLogs % 10 == 1 {        // every ~10 s: is the plan growing, how slow, what it found
                    var k: [String: Int] = [:]
                    for d in s.dots { k[d.kind.rawValue, default: 0] += 1 }
                    Log.shared.add(["ev": "plan", "m2": Int(s.floorM2), "w": s.w, "h": s.h, "path": s.path.count, "dots": k,
                                    "ms": Int(Date().timeIntervalSince(t0) * 1000)])
                }
            }
        }
        let yaw = atan2(fwd.x, -fwd.z)
        if phase == .turning {
            if let ly = lastYaw { turnDeg += abs(angleDiff(yaw, ly)) * 180 / .pi }
            lastYaw = yaw
            message = "Turn slowly once all the way around · \(Int(min(turnDeg, Self.TURN_DEG) / Self.TURN_DEG * 100)) %"
            if turnDeg >= Self.TURN_DEG || t - turnStart > 40 {
                phase = .recording
                message = "Now walk to the destination at a calm pace. Tap Stop there."
                Log.shared.add(["ev": "turn", "deg": Int(turnDeg), "s": Int(t - turnStart)])
            }
        }
        var speed: Float = 0
        if let lf = lastFrame, t > lf.t { speed = acos(min(1, max(-1, simd_dot(simd_normalize(lf.fwd), simd_normalize(fwd))))) * 180 / .pi / Float(t - lf.t) }
        let floorOnly = fwd.y < -Self.FLOOR_SIN
        info = "\(keyCount) photos · part \(walks.count + 1) · \(String(format: "%.1f", walkLength)) m" +
            (marks.isEmpty ? "" : " · \(marks.filter { !$0.auto }.count) 📍") +
            (marks.contains { $0.auto } ? " · \(marks.filter { $0.auto }.count) 🪧" : "") +
            (hasDepth || !lidar ? "" : " · no LiDAR depth") + (floorOnly ? " · lift the device" : "") +
            (speed > Self.MAX_TURN_SPEED_DEG ? " · turn slower" : "") +
            (NetworkManager.shared.isConnected ? "" : " · offline: saved here, sends when back online")
        // read during the look-around turn too (30 Nov: the turn ran 40 s while walking; "General Surgery" was missed)
        if autoSigns, hasDepth, !floorOnly, speed <= Self.MAX_TURN_SPEED_DEG {
            signs.maybeRead(frame) { [weak self] s in self?.addSightings(s) }
        }
        // iPhone without LiDAR: photos without depth, like Android (VGGT on the server, scaled by ARKit's points)
        guard hasDepth || !lidar, !capturing, !floorOnly, speed <= Self.MAX_TURN_SPEED_DEG else { return }
        if let k = lastKey {
            let moved = simd_distance(k.pos, pos)
            let turned = acos(min(1, max(-1, simd_dot(simd_normalize(k.fwd), simd_normalize(fwd))))) * 180 / .pi
            guard t - k.t >= Self.KEY_MIN_S, moved >= Self.KEY_MOVE_M || turned >= Self.KEY_TURN_DEG else { return }
        }
        lastKey = (pos, fwd, t)
        capturing = true
        let ok = Capture.grab(frame, queue: captureQ) { [weak self] kf in
            DispatchQueue.main.async { self?.add(kf, at: pos) }
        }
        if !ok { capturing = false }
    }

    /// The AR world broke (a jump no one can walk): the open part spans the jump, so it is dropped; parts already
    /// closed are good and are kept (Stop builds them; record the rest with "Extend" from here). AR restarts.
    private func arJumped(_ m: Double, dt: Double) {
        Log.shared.add(["ev": "ar_jump", "m": m, "dt": dt, "part": walks.count + 1, "walk_m": Double(walkLength), "phase": "\(phase)"])
        part = []; partWalk = partWalk.suffix(1); lastPos = nil; lastKey = nil; recent = []
        plan.clear(); planSnap = ScanPlan.Snapshot()
        // pins of the dropped part: they were tapped in the open part (always the last ones), so earlier indices stay
        let keep = marks.firstIndex { $0.part >= walks.count } ?? marks.count
        for i in keep..<marks.count { markAnchors[i]?.removeFromParent(); markAnchors[i] = nil }
        if keep < marks.count { Log.shared.add(["ev": "ar_jump_pins_dropped", "n": marks.count - keep]) }
        marks.removeSubrange(keep...)
        for c in cands.indices where (cands[c].mark ?? -1) >= keep { cands[c].mark = nil }
        arView?.session.run(arView?.session.configuration ?? ARWorldTrackingConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        if walks.isEmpty {
            phase = .ready
            walk = []; walkLength = 0; keyCount = 0; marks = []; cands = []
            message = "AR lost its place. Stand still for a moment, point at walls with detail, then tap Start again."
        } else {
            message = "AR lost its place: saving the walk up to here. Then pick Extend to record the rest from here."
            phase = .recording
            stop()
        }
    }

    private func add(_ kf: Keyframe?, at pos: SIMD3<Float>) {
        capturing = false
        guard let kf, phase == .turning || phase == .recording else { return }
        part.append(kf)
        keyCount += 1
        checkMap(kf)
        depthShare.append(kf.validShare)
        dropBreadcrumb(pos)
        if part.count >= Self.PART_FRAMES {
            closePart(why: "frames")
            if walks.count >= Self.MAX_PARTS { endEarly("longest") }
        }
    }

    private func closePart(why: String) {
        guard part.count >= 4 else { return }
        let frames = part, w = partWalk.count >= 2 ? partWalk : [partWalk.first ?? [0, 0, 0], partWalk.first ?? [0, 0, 0]]
        walks.append(w)
        part = []; partWalk = partWalk.suffix(1)
        let n = walks.count
        Log.shared.add(["ev": "split", "why": why, "part": n, "frames": frames.count, "walk_m": Double(walkLength),
                                "free_mb": Int(Self.freeMB())])
        // 21 Dec: saved to a file first (kept through a lost connection; the photos leave memory too), then sent from it.
        // The body is the same {"frames": [...]} as before.
        let url = Self.pendingRoot.appendingPathComponent(walkID).appendingPathComponent("part-\(n).json")
        parts.append(PartFile(url: url))
        let wid = walkID
        Task.detached(priority: .utility) { [weak self] in
            var ok = true
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let d = try JSONSerialization.data(withJSONObject: ["frames": frames.map { $0.json() }])
                try d.write(to: url, options: .atomic)
            } catch {
                ok = false
                Log.shared.add(["ev": "part_save_failed", "part": n, "error": error.localizedDescription])
            }
            await self?.partSaved(n - 1, wid: wid, ok: ok)
        }
    }

    private func partSaved(_ i: Int, wid: String, ok: Bool) {
        guard wid == walkID, parts.indices.contains(i) else { return }
        parts[i].ready = ok; parts[i].writeFailed = !ok
        if ok { resumeUploads() }
    }

    /// While recording: send saved parts when online, one at a time. Offline: nothing (checked again every 2 s).
    private func resumeUploads() {
        guard !uploading, phase == .turning || phase == .recording, NetworkManager.shared.isConnected,
              parts.contains(where: { $0.ready && $0.id == nil }),
              ProcessInfo.processInfo.systemUptime - lastUploadFail > 20 else { return }
        startUploads()
    }

    /// The one uploader (a second call while it runs gets the same task: no part is sent twice at once).
    @discardableResult
    private func startUploads() -> Task<Void, Error> {
        if uploading, let u = uploader { return u }
        uploading = true
        uploaderGen += 1
        let gen = uploaderGen, wid = walkID
        let t = Task { [weak self] in
            guard let self else { return }
            defer { if self.uploaderGen == gen { self.uploading = false } }
            do { try await self.uploadLoop(wid) } catch {
                self.lastUploadFail = ProcessInfo.processInfo.systemUptime
                Log.shared.add(["ev": "upload_paused", "error": error.localizedDescription])
                throw error
            }
        }
        uploader = t
        return t
    }

    /// Sends saved parts in order until one is not saved yet, the network is gone, or a send fails (thrown).
    private func uploadLoop(_ wid: String) async throws {
        while wid == walkID, let i = parts.firstIndex(where: { $0.id == nil }), parts[i].ready {
            guard NetworkManager.shared.isConnected else { return }
            let url = parts[i].url, n = i + 1, key = "\(wid)-part-\(n)-\(parts[i].round)"
            let r = try await Api.postFileRetry("jobs", file: url, timeout: 180, key: key) { t, why in
                Log.shared.add(["ev": "upload_retry", "part": n, "try": t, "error": why])
            }
            guard let id = r["id"] as? String else { throw Api.Failure(message: "no job id") }
            guard wid == walkID, parts.indices.contains(i) else { return }
            parts[i].id = id
            persist()
            Log.shared.add(["ev": "part_sent", "part": n])
        }
    }

    /// After Stop: every part saved and sent, or an error (offline, timeout, server) that pauses the walk.
    private func ensureUploaded() async throws {
        while parts.contains(where: { !$0.ready && !$0.writeFailed }) { try await Task.sleep(nanoseconds: 100_000_000) }
        if parts.contains(where: \.writeFailed) { throw WalkError.saveFailed }
        if uploading, let u = uploader { _ = try? await u.value }
        guard parts.contains(where: { $0.id == nil }) else { return }
        guard NetworkManager.shared.isConnected else { throw URLError(.notConnectedToInternet) }
        try await startUploads().value
        if parts.contains(where: { $0.id == nil }) { throw URLError(.notConnectedToInternet) }   // lost on the way
    }

    /// Stops the uploader and deletes this walk's saved parts.
    private func clearParts() {
        uploader?.cancel(); uploader = nil; uploading = false; uploaderGen += 1
        if !walkID.isEmpty { try? FileManager.default.removeItem(at: Self.walkDir(walkID)) }
        if let t = meshTask {                                // a mesh not sent yet goes with the walk
            meshTask = nil
            Task.detached { if let m = await t.value { try? FileManager.default.removeItem(at: m.url) } }
        }
        parts = []; uploadPaused = false
    }

    /// Saves what the stopped walk needs to finish later (walk.json). Only after Stop and until it is shared.
    private func persist() {
        guard !walkID.isEmpty, !finalWalk.isEmpty, [.finishing, .share, .sharing].contains(phase) else { return }
        let s = SavedWalk(walkID: walkID, stage: savedStage, savedAt: stoppedAt,
                          parts: parts.map { .init(id: $0.id, built: $0.built, round: $0.round) },
                          walks: walks, finalWalk: finalWalk, routeWalk: routeWalk, walkLength: walkLength, keyCount: keyCount,
                          marks: marks, joinedDone: joinedDone, qualityDone: qualityDone, job: job, quality: quality,
                          extendToken: extendToken, viaKind: viaKind, viaFrom: viaFrom, startFloor: startFloor, mapName: mapName,
                          venue: walkVenue, endNote: endNote)
        do {
            try FileManager.default.createDirectory(at: Self.walkDir(walkID), withIntermediateDirectories: true)
            try JSONEncoder().encode(s).write(to: Self.walkDir(walkID).appendingPathComponent("walk.json"), options: .atomic)
        } catch {
            Log.shared.add(["ev": "walk_save_failed", "error": error.localizedDescription])
        }
    }

    /// Saved walks from an earlier run that can still be finished: every part not on the server yet has its file.
    private static func loadPending() -> [SavedWalk] {
        let fm = FileManager.default
        try? fm.createDirectory(at: pendingRoot, withIntermediateDirectories: true)
        let items = (try? fm.contentsOfDirectory(at: pendingRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var keep: [SavedWalk] = []
        for u in items where (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            if let d = try? Data(contentsOf: u.appendingPathComponent("walk.json")),
               let s = try? JSONDecoder().decode(SavedWalk.self, from: d), s.walkID == u.lastPathComponent, !s.parts.isEmpty,
               s.stage == "share" || s.parts.indices.allSatisfy({ s.parts[$0].id != nil
                   || fm.fileExists(atPath: u.appendingPathComponent("part-\($0 + 1).json").path) }) {
                keep.append(s)
            } else {
                try? fm.removeItem(at: u)
            }
        }
        let meshes = Set(keep.map { meshFile($0.walkID).lastPathComponent })
        for u in items where (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true && !meshes.contains(u.lastPathComponent) {
            try? fm.removeItem(at: u)
        }
        return keep.sorted { $0.savedAt > $1.savedAt }
    }

    /// Home screen Resume: the saved walk becomes the current one and carries on where it stopped (nothing is scanned again).
    func resumePending(_ s: SavedWalk) {
        reset()
        pendingWalks.removeAll { $0.walkID == s.walkID }
        walkID = s.walkID
        let dir = Self.walkDir(s.walkID)
        parts = s.parts.enumerated().map { i, p in
            PartFile(url: dir.appendingPathComponent("part-\(i + 1).json"), ready: true, id: p.id, built: p.built, round: p.round)
        }
        walks = s.walks; finalWalk = s.finalWalk; routeWalk = s.routeWalk; walkLength = s.walkLength; keyCount = s.keyCount
        walk = s.finalWalk.compactMap { $0.count == 3 ? SIMD3<Float>($0[0], $0[1], $0[2]) : nil }
        part = []; partWalk = []
        marks = s.marks
        joinedDone = s.joinedDone; qualityDone = s.qualityDone; job = s.job; quality = s.quality
        extendToken = s.extendToken; viaKind = s.viaKind; viaFrom = s.viaFrom; startFloor = s.startFloor; mapName = s.mapName
        walkVenue = s.venue; endNote = s.endNote; stoppedAt = s.savedAt; savedStage = s.stage
        let mesh = Self.meshFile(s.walkID)
        if FileManager.default.fileExists(atPath: mesh.path) {
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: mesh.path))?[.size] as? Int) ?? 0
            meshTask = Task { MeshExport.Result(url: mesh, vertices: 0, faces: 0, bytes: bytes, ms: 0) }
        }
        Log.shared.add(["ev": "walk_resumed", "stage": s.stage, "parts": s.parts.count, "sent": s.sent])
        if s.stage == "share" {
            phase = .share
            message = "Map ready. Share it as an AR Navigation Guide."
            sendMesh(to: job)
        } else {
            phase = .finishing
            uploadPaused = true
            message = "Upload paused. The walk is saved on this iPad: tap Retry upload."
            retryFinish()
        }
    }

    /// Home screen Discard: the saved walk and its files are deleted.
    func discardPending(_ s: SavedWalk) {
        pendingWalks.removeAll { $0.walkID == s.walkID }
        try? FileManager.default.removeItem(at: Self.walkDir(s.walkID))
        try? FileManager.default.removeItem(at: Self.meshFile(s.walkID))
        Log.shared.add(["ev": "walk_discarded", "stage": s.stage, "parts": s.parts.count])
    }

    func stop() {
        guard phase == .recording || phase == .turning else { return }
        closePart(why: "end")
        phase = .finishing
        message = "Building the walk on the server…"
        finalWalk = walk.map { [$0.x, $0.y, $0.z] }
        stoppedAt = Date().timeIntervalSince1970
        persist()                                            // 21 Dec: the walk can be finished after a relaunch
        let m = walkLength
        let share = depthShare.isEmpty ? 0 : depthShare.reduce(0, +) / Float(depthShare.count)
        Log.shared.add(["ev": "upload", "parts": walks.count, "frames": keyCount, "walk_m": Double(m), "lidar_share": Double(share)])
        // 7 Dec (owner): the 3D LiDAR mesh goes to the scan bucket too. Written now (before the next walk resets the
        // AR world), off the main thread, straight to a file.
        let anchors = arView?.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        let wid = walkID
        meshTask = anchors.isEmpty ? nil : Task.detached(priority: .utility) {
            do {
                // 21 Dec: kept with the walk (not in tmp) so it is still sent after a relaunch
                guard let m = try MeshExport.write(anchors) else { return nil }
                let dst = Recorder.meshFile(wid)
                try? FileManager.default.removeItem(at: dst)
                guard (try? FileManager.default.moveItem(at: m.url, to: dst)) != nil else { return m }
                return MeshExport.Result(url: dst, vertices: m.vertices, faces: m.faces, bytes: m.bytes, ms: m.ms)
            } catch {
                Log.shared.add(["ev": "mesh_export_failed", "error": error.localizedDescription]); return nil
            }
        }
        runFinish()
    }

    /// Retry upload (button, or Retry in the alert): carries on where the upload stopped; nothing is scanned again.
    func retryFinish() {
        guard phase == .finishing, uploadPaused else { return }
        guard NetworkManager.shared.requireConnection(retry: { [weak self] in self?.retryFinish() }) else { return }
        uploadPaused = false
        message = "Sending the walk to the server…"
        Log.shared.add(["ev": "upload_retry_walk", "parts": parts.count, "sent": parts.filter { $0.id != nil }.count])
        runFinish()
    }

    private func runFinish() {
        // 7 Dec: if the iPad is locked or the app is left anyway, ask iOS for time to finish building (up to ~30 s)
        let bg = UIApplication.shared.beginBackgroundTask(withName: "finish-walk")
        Task {
            await finish()
            UIApplication.shared.endBackgroundTask(bg)
        }
    }

    private func finish() async {
        let walkAll = finalWalk
        do {
            guard !parts.isEmpty, walkAll.count >= 2 else { throw WalkError.tooShort }
            message = "Sending the walk to the server…"
            try await ensureUploaded()
            let ids = parts.compactMap(\.id)
            for i in parts.indices where !parts[i].built {
                guard let id = parts[i].id else { continue }
                message = "Building part \(i + 1) of \(ids.count)…"
                var retried = 0, misses = 0
                while true {
                    let s: [String: Any]
                    do { s = try await Api.get("jobs/\(id)"); misses = 0 } catch {
                        // a dropped poll: ask again; offline, or no answer many times in a row: pause (the walk is kept)
                        misses += 1
                        if !NetworkManager.shared.isConnected || misses >= 8 { throw error }
                        try await Task.sleep(nanoseconds: 2_000_000_000); continue
                    }
                    let st = s["state"] as? String ?? ""
                    if st == "done" { parts[i].built = true; persist(); break }
                    // 15 Dec: a part the shared GPU could not take in time: the server keeps its photos, so ask it to
                    // build the part again (nothing is sent again). Up to 3 times, then the walk stops as before.
                    if st == "failed", s["retry"] as? Bool == true, retried < 3 {
                        retried += 1
                        Log.shared.add(["ev": "part_retry", "part": i + 1, "try": retried])
                        message = "Server busy: trying part \(i + 1) again…"
                        _ = try? await Api.post("jobs/\(id)/retry", [String: Any](), timeout: 30)
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }
                    if st == "failed" {
                        // 21 Dec: Retry upload sends this part again from its saved file (a new job, new key)
                        parts[i].id = nil; parts[i].round += 1
                        throw Api.Failure(message: "part \(i + 1): \(s["error"] as? String ?? "failed")", code: 500)
                    }
                    // a photo-only part waits for the GPU: show its real place in the queue
                    if st == "queued", let q = s["queue"] as? [String: Any], let pos = q["position"] as? Int, pos > 0 {
                        let eta = (q["eta_s"] as? Double).map { $0 >= 60 ? " · about \(Int(($0 / 60).rounded())) min" : " · under a minute" } ?? ""
                        message = "Part \(i + 1) of \(ids.count): waiting for the server, \(pos == 1 ? "next" : "\(pos - 1) ahead")\(eta)"
                    } else {
                        message = "Building part \(i + 1) of \(ids.count)…"
                    }
                    try await Task.sleep(nanoseconds: 700_000_000)
                }
            }
            message = "Map ready"
            if !joinedDone {
                Log.shared.add(["ev": "map_ready", "parts": ids.count])
                if ids.count > 1 {
                    // every pin's point, and the sign point of a pin a sign named, in the order sent
                    var mk: [[String: Any]] = []
                    for m in marks {
                        let part = min(m.part, ids.count - 1)
                        mk.append(["part": part, "p": [m.p.x, m.p.y, m.p.z]])
                        if let q = m.signP { mk.append(["part": part, "p": [q.x, q.y, q.z]]) }
                    }
                    let r = try await Api.postRetry("routes", ["parts": ids, "walks": walks, "feat": "aliked", "marks": mk], tries: 3,
                                                    key: "\(walkID)-route-\(parts.map { String($0.round) }.joined())")
                    if let back = r["marks"] as? [[Double]], back.count == mk.count {
                        var k = 0
                        for i in marks.indices {
                            marks[i].routeP = back[k].map { Float($0) }; k += 1
                            if marks[i].signP != nil { marks[i].routeSignP = back[k].map { Float($0) }; k += 1 }
                        }
                    }
                    job = r["id"] as? String ?? ""
                    if let w = r["walk"] as? [[Double]], w.count >= 2 { routeWalk = w.map { $0.map { Float($0) } } }
                    Log.shared.add(["ev": "joined", "route": job, "joins": r["joins"] ?? []])
                } else {
                    job = ids[0]
                }
                joinedDone = true
                persist()
            }
            if routeWalk.count < 2 { routeWalk = walkAll }
            sendMesh(to: job)
            if !qualityDone {
                let q = try await Api.post("jobs/\(job)/quality", ["walk": routeWalk])
                let ok = q["ok"] as? Bool ?? false
                let cov = q["covered_pct"] as? Double ?? 0
                quality = ok ? "✓ Good walk · \(Int(walkLength)) m" : "⚠︎ Weak stretches · \(Int(cov)) % covered · \(Int(walkLength)) m"
                Log.shared.add(["ev": "quality", "ok": ok, "covered_pct": cov, "weak": q["weak"] ?? [], "start_ok": q["start_ok"] ?? false])
                qualityDone = true
            }
            // the server has every part: the saved photo files are no longer needed (walk.json stays until shared)
            for p in parts { try? FileManager.default.removeItem(at: p.url) }
            savedStage = "share"
            uploadPaused = false
            phase = .share
            persist()
            message = "Map ready. Share it as an AR Navigation Guide."
            watchFarDetail(ids)
        } catch let e as WalkError {
            phase = .failed
            message = "Could not build the walk: \(e.localizedDescription)"
            Log.shared.add(["ev": "failed", "error": e.localizedDescription])
        } catch {
            // 21 Dec: no internet, a timeout or a server error: the walk stays (saved parts + what the server already
            // has); Retry upload carries on from here
            uploadPaused = true
            message = "Upload paused. The walk is saved on this iPad: tap Retry upload."
            Log.shared.add(["ev": "upload_paused_walk", "error": error.localizedDescription,
                            "sent": parts.filter { $0.id != nil }.count, "parts": parts.count])
            NetworkManager.shared.report(error) { [weak self] in self?.retryFinish() }
        }
        Log.shared.flush()
    }

    /// 15 Dec: a LiDAR part is map-ready from LiDAR alone; the server adds far detail (VGGT, beyond LiDAR's ~5 m)
    /// later when its shared GPU is free. Say so while the walk can already be shared and used, and log the outcome.
    private func watchFarDetail(_ ids: [String]) {
        Task { [weak self] in
            var pending = Set(ids)
            var asked = false
            for _ in 0..<240 {                                   // up to ~1 h at 15 s
                for id in pending {
                    guard let s = try? await Api.get("jobs/\(id)"), let far = s["far"] as? [String: Any],
                          let st = far["state"] as? String else { pending.remove(id); continue }    // no far step: nothing to wait for
                    if st == "queued" || st == "running" { continue }
                    pending.remove(id)
                    Log.shared.add(["ev": "far_detail", "job": id, "state": st])
                }
                guard let self else { return }
                if pending.isEmpty {
                    if asked, self.phase == .share, self.message.hasPrefix("Map ready") { self.message = "Map ready · depth for far areas added." }
                    return
                }
                if !asked, self.phase == .share {
                    asked = true
                    self.message = "Map ready. Adding depth for far areas, you can keep using it."
                }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    /// Uploads the mesh written at Stop to walk `job` (its route, or its one part), in the background: the share flow
    /// does not wait for it. The temp file is removed either way.
    private func sendMesh(to job: String) {
        guard let t = meshTask, !job.isEmpty else { return }
        meshTask = nil
        Task.detached(priority: .utility) {
            guard let m = await t.value else { return }
            defer { try? FileManager.default.removeItem(at: m.url) }
            Log.shared.add(["ev": "mesh_export", "walk": job, "vertices": m.vertices, "faces": m.faces, "mb": Double(m.bytes) / 1e6, "ms": m.ms])
            for i in 1...3 {
                await NetworkManager.shared.waitForConnection()     // 21 Dec: offline, the mesh file waits
                do {
                    _ = try await Api.upload("jobs/\(job)/mesh", file: m.url)
                    Log.shared.add(["ev": "mesh_upload", "walk": job, "ok": true, "try": i]); return
                } catch {
                    Log.shared.add(["ev": "mesh_upload", "walk": job, "ok": false, "try": i, "error": error.localizedDescription])
                    try? await Task.sleep(nanoseconds: UInt64(5 * i) * 1_000_000_000)
                }
            }
        }
    }

    func share(from: String, place: String, isPublic: Bool, venue: String = "") {
        let walkAll = routeWalk.count >= 2 ? routeWalk : walk.map { [$0.x, $0.y, $0.z] }
        guard phase == .share, let e = walkAll.last, e.count == 3 else { return }
        let toVenue = walkVenue.isEmpty ? venue : walkVenue   // a resumed walk shares to the venue it was recorded in
        persist()                                             // the sign / pin choices made on this screen
        let end = SIMD3<Float>(e[0], e[1], e[2])
        // 21 Dec: the link needs the server; offline, nothing changes and Retry shares again
        guard NetworkManager.shared.requireConnection(retry: { [weak self] in
            self?.share(from: from, place: place, isPublic: isPublic, venue: venue)
        }) else { return }
        phase = .sharing
        var body: [String: Any] = ["from": from, "to": "", "teaser": "\(from.isEmpty ? "A friend" : from) recorded the way. Follow the blue arrows.",
                                   "days": 30, "kind": "guide", "start_frame": 0, "title": "You've arrived",
                                   "text": "\(from.isEmpty ? "Your friend" : from) is right here.", "code": "",
                                   "gift": [end.x, end.y - 0.45, end.z], "walk": walkAll, "feat": "aliked"]
        let ext = extendToken
        if !ext.isEmpty { body["extend"] = ext } else if !mapName.trimmingCharacters(in: .whitespaces).isEmpty { body["map_name"] = mapName }
        if isPublic && !place.isEmpty { body["public"] = true; body["place"] = place }
        body["floor"] = startFloor
        if !toVenue.isEmpty { body["venue"] = toVenue }                   // 1 Dec: the venue this walk belongs to
        body["src"] = "walkrec"                                        // listed in the iPad's map picker (/api/maps)
        let via = viaKind
        if !ext.isEmpty && !via.isEmpty { body["via"] = ["kind": via, "floor": startFloor, "from_floor": viaFrom] }
        let kept = marks.enumerated().filter { $0.element.keep }
        if !kept.isEmpty {
            body["marks"] = kept.map { _, m -> [String: Any] in ["type": m.outType, "name": m.outName, "p": m.outP] }
        }
        let autos = marks.filter(\.auto)
        if !autos.isEmpty {
            Log.shared.add(["ev": "signs_share", "kept": autos.filter(\.keep).map(\.name), "dropped": autos.filter { !$0.keep }.map(\.name)])
        }
        let named = marks.filter { $0.signName != nil }
        if !named.isEmpty {
            Log.shared.add(["ev": "signs_named_pins", "used": named.filter(\.useSign).map { "\($0.name) -> \($0.signName!)" },
                            "undone": named.filter { !$0.useSign }.map { "\($0.name) -> \($0.signName!)" },
                            "on_sign": named.filter(\.onSign).count])
        }
        let wid = walkID
        Task {
            do {
                // the same key on a retry: a share whose answer was lost is not made twice (server permitting)
                let r = try await Api.post("jobs/\(job)/gifts", body, key: "\(walkID)-share")
                let token = r["token"] as? String ?? ""
                // link and QR only from a confirmed answer that carries the link
                guard !token.isEmpty else { throw Api.Failure(message: "the server did not return a link", code: 502) }
                link = Api.linkBase + token
                phase = .done
                try? FileManager.default.removeItem(at: Self.walkDir(wid))      // shared: nothing left to finish
                message = "Shared. The link opens the visitor app: pick a destination, then follow the route."
                var name = from.isEmpty ? "Walk" : from
                if let last = kept.last?.element.outName, !last.isEmpty { name += " → \(last)" }
                if let mp = r["map"] as? [String: Any] {
                    let joined = mp["joined"] as? Bool ?? false
                    let baseName = serverMaps.first { $0.token == ext }?.name ?? maps.first { $0.token == ext }?.name
                    if joined, let v = mp["via"] as? String {
                        mapResult = "✓ Joined to the map\(baseName.map { " “\($0)”" } ?? "") at the \(mp["pin"] as? String ?? v): \(Self.floorLabel(mp["from_floor"] as? Int ?? viaFrom)) → \(Self.floorLabel(startFloor)). This link now shows every floor."
                        name = (baseName ?? name) + " +1"
                        extendToken = token
                        viaKind = ""
                    } else if joined {
                        mapResult = "✓ Joined to the map\(baseName.map { " “\($0)”" } ?? "") · \(mp["agree"] as? Int ?? 0) photos agree. This link now shows the whole map."
                        name = (baseName ?? name) + " +1"
                        extendToken = token                       // keep merging: the next walk extends this one
                    } else {
                        mapResult = "⚠︎ Not joined to the map (\(mp["why"] as? String ?? "too few photos matched")). It is shared as its own walk. Start the next one where the map already goes, and turn slowly there."
                    }
                    Log.shared.add(["ev": "extend", "base": ext, "token": token, "joined": joined, "agree": mp["agree"] ?? 0,
                                    "via": via, "floor": startFloor])
                }
                // 7 Dec: the typed new-map name stayed after sharing, so the next new map (another venue's walk too) got it
                // ("Surgical ICU floor 2", an Aster place, named a Rajgiri stairs walk). It names one new map only.
                mapName = ""
                SavedMap.add(SavedMap(token: token, name: name, at: Date().timeIntervalSince1970))
                maps = SavedMap.load()
                Log.shared.add(["ev": "shared", "token": token, "kind": "guide", "walk_pts": walkAll.count, "marks": kept.count])
            } catch {
                phase = .share
                message = "Not shared yet. Nothing is lost: tap Share again or Retry."
                Log.shared.add(["ev": "share_failed", "error": error.localizedDescription])
                NetworkManager.shared.report(error) { [weak self] in
                    self?.share(from: from, place: place, isPublic: isPublic, venue: venue)
                }
            }
            Log.shared.flush()
        }
    }

    /// After a walk that ended at a lift / stairs: the next walk starts out of it on `floor` and joins this map there
    /// (floors look alike, so no photo join). This walk's link is the map to extend.
    func continueOnFloor(kind: String, floor: Int) {
        guard let tok = link.components(separatedBy: Api.linkKey).last, !tok.isEmpty else { return }
        extendToken = tok
        viaFrom = startFloor; viaKind = kind; startFloor = floor
        Log.shared.add(["ev": "continue_floor", "kind": kind, "from": viaFrom, "to": floor, "map": tok])
        reset()
        message = "Take the \(kind) to \(Self.floorLabel(floor)). Step out, stand just outside the \(kind), then tap Start."
    }

    func cancelVia() { viaKind = ""; startFloor = viaFrom }

    nonisolated static func floorLabel(_ n: Int) -> String {
        // 1 Dec: the venue's own floor names (visitors see · internal), else the Aster defaults
        if let f = VenueFloors.names[n], !(f.name.isEmpty && f.internal.isEmpty) {
            return [f.internal.isEmpty ? "Floor \(n)" : f.internal, f.name].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return n == 0 ? "B1 · LG (Lower Ground)" : n == 1 ? "Floor 1 · G (Ground)" : n < 0 ? "Basement \(-n)" : "Floor \(n)"
    }

    /// Extending a map: a few photos of the look-around turn (and the first metres) are checked against that map.
    private func checkMap(_ kf: Keyframe) {
        let now = Date().timeIntervalSince1970
        guard !checkToken.isEmpty, !checkFound, !checking, checkTries < Self.CHECK_TRIES, now - lastCheckT > 2.5 else { return }
        checking = true; lastCheckT = now; checkTries += 1
        var j = kf.json()
        j.removeValue(forKey: "depth"); j.removeValue(forKey: "probes")
        j["feat"] = "aliked"
        let tok = checkToken, n = checkTries
        Task {
            let r = try? await Api.post("gifts/\(tok)/locate", j, timeout: 25)
            checking = false
            guard tok == checkToken, !checkFound else { return }
            if let r, r["ok"] as? Bool == true, let c = r["cam_scan"] as? [Double], c.count == 3 {
                checkFound = true
                let here = SIMD3<Float>(Float(c[0]), Float(c[1]), Float(c[2]))
                let near = mapPins.min { Self.floorDist($0.p, here) < Self.floorDist($1.p, here) }
                let d = near.map { Self.floorDist($0.p, here) } ?? .infinity
                mapCheck = "✓ On the map" + (d < 40 ? " · near \(near!.name) (\(Int(d.rounded())) m)" : "") + ". This walk will join here."
                Log.shared.add(["ev": "map_check", "ok": true, "try": n, "inliers": r["inliers"] ?? 0, "near": near?.name ?? "", "near_m": d.isFinite ? Double(d) : -1])
            } else if n >= Self.CHECK_TRIES {
                mapCheck = "⚠︎ Not on the map here yet. Go back to where the old walk passed and turn there, or record on: it will be its own walk."
                Log.shared.add(["ev": "map_check", "ok": false, "tries": n])
            } else {
                mapCheck = "Looking for the map here… (\(n)/\(Self.CHECK_TRIES)) Point at walls and signs the old walk saw."
            }
        }
    }

    func reset() {
        clearParts()                                         // Discard / New walk: the saved parts go too
        phase = .ready
        message = "Stand at the start, phone upright, then tap Start."
        info = ""; quality = ""; link = ""; mapResult = ""; mapCheck = ""; marks = []; cands = []; markAnchors = [:]; endNote = ""
        arView?.scene.anchors.filter { $0.name == "crumb" || $0.name == "mark" }.forEach { arView?.scene.removeAnchor($0) }
    }

    // MARK: marks

    /// Where the centre of the screen hits a real surface (LiDAR mesh / depth); else 1.5 m ahead of the camera.
    func aimPoint() -> (SIMD3<Float>, Bool)? {
        guard let v = arView, let f = v.session.currentFrame else { return nil }
        let c = CGPoint(x: v.bounds.midX, y: v.bounds.midY)
        if let hit = v.raycast(from: c, allowing: .estimatedPlane, alignment: .any).first {
            let t = hit.worldTransform.columns.3
            let p = SIMD3<Float>(t.x, t.y, t.z)
            let cam = f.camera.transform.columns.3
            if simd_distance(p, SIMD3<Float>(cam.x, cam.y, cam.z)) < 12 { return (p, true) }
        }
        let T = f.camera.transform
        let pos = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let fwd = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)
        return (pos + simd_normalize(fwd) * 1.5, false)
    }

    /// 1 Dec (owner): "vision OCR to capture text, edit and add it to the hotspot: saves typing; manual typing still needed".
    /// Reads the text the camera sees now (on-device Vision, nothing leaves the iPad) and returns the lines nearest the
    /// screen centre first, so the sign under the ＋ comes top. The user picks lines into the name field and can edit it.
    func readSignText() async -> [String] {
        guard let f = arView?.session.currentFrame else { return [] }
        let buf = f.capturedImage
        let lines: [(String, Double)] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = true
                req.recognitionLanguages = ["en-US"]
                req.minimumTextHeight = 0.012
                try? VNImageRequestHandler(cvPixelBuffer: buf, orientation: .right).perform([req])
                let out = (req.results ?? []).compactMap { o -> (String, Double)? in
                    guard let c = o.topCandidates(1).first, c.confidence >= 0.3 else { return nil }
                    let t = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard t.count >= 2, t.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
                    let b = o.boundingBox
                    return (t, Double(hypot(b.midX - 0.5, b.midY - 0.5)))
                }
                cont.resume(returning: out)
            }
        }
        var seen = Set<String>(), res: [String] = []
        for (t, _) in lines.sorted(by: { $0.1 < $1.1 }) where seen.insert(t.lowercased()).inserted {
            res.append(String(t.prefix(40)))
            if res.count == 10 { break }
        }
        Log.shared.add(["ev": "ocr", "n": res.count, "top": res.first ?? ""])
        return res
    }

    func addMark(type: String, name: String) {
        guard phase == .turning || phase == .recording, let (p, surface) = aimPoint() else { return }
        let label = Self.markType(type)
        let typed = !name.trimmingCharacters(in: .whitespaces).isEmpty
        let nm = typed ? String(name.trimmingCharacters(in: .whitespaces).prefix(40)) : (label?.label ?? "Place")
        marks.append(Mark(type: type, name: nm, p: p, part: walks.count, typed: typed))
        let i = marks.count - 1
        drawMark(i, text: "\(label?.icon ?? "📍") \(nm)", color: .systemRed)
        Log.shared.add(["ev": "mark", "type": type, "name": nm, "part": walks.count + 1, "surface": surface, "walk_m": Double(walkLength)])
        // a 🪧 sign already found right here names this pin, and its own label goes
        if !typed, let a = marks.indices.filter({ marks[$0].auto && Self.signFits(pin: type, sign: marks[$0].type) && Self.floorDist(marks[$0].p, p) < Self.SIGN_NAMES_PIN_M })
            .min(by: { Self.floorDist(marks[$0].p, p) < Self.floorDist(marks[$1].p, p) }) {
            let sign = marks[a]
            let c = cands.firstIndex { $0.mark == a }
            removeMark(a)                                     // shifts the new pin down one when a < i
            let pin = a < i ? i - 1 : i
            if let c { cands[c].mark = pin; cands[c].rejected = false }      // removeMark marked the sign as refused
            nameBySign(pin, name: sign.name, type: sign.type, at: sign.p, seen: sign.seen)
        }
    }

    /// Undo takes back the last pin placed by hand (30 Nov: it took the newest mark, often a 🪧 sign found meanwhile).
    func removeLastMark() {
        guard let i = marks.lastIndex(where: { !$0.auto }) else { return }
        removeMark(i)
    }

    private func removeMark(_ i: Int) {
        if marks[i].auto, let c = cands.firstIndex(where: { $0.mark == i }) { cands[c].rejected = true }
        marks.remove(at: i)
        if let a = markAnchors.removeValue(forKey: i) { arView?.scene.removeAnchor(a) }
        // later marks moved down one place: their anchors and signs follow
        markAnchors = Dictionary(uniqueKeysWithValues: markAnchors.map { ($0.key > i ? $0.key - 1 : $0.key, $0.value) })
        for c in cands.indices {
            if cands[c].mark == i { cands[c].mark = nil } else if let m = cands[c].mark, m > i { cands[c].mark = m - 1 }
        }
    }

    /// The look-around turn is optional: skip it and start walking (30 Nov: "Skip turn · stop" ended the recording).
    func skipTurn() {
        guard phase == .turning else { return }
        phase = .recording
        message = "Now walk to the destination at a calm pace. Tap Stop there."
        Log.shared.add(["ev": "turn", "deg": Int(turnDeg), "skipped": true])
    }

    /// Sign text seen in the camera: merge with the same sign seen before (same words, within SIGN_SAME_M), make a
    /// mark once it is seen from two spots; a mark already there takes the new sighting into its place (median).
    private func addSightings(_ list: [SignReader.Sighting]) {
        guard phase == .recording || phase == .turning else { return }
        for s in list {
            let key = SignWords.key(s.type, s.name)
            if let i = cands.firstIndex(where: { $0.key == key && simd_distance(median3($0.pts), s.p) < Self.SIGN_SAME_M }) {
                cands[i].pts.append(s.p); cands[i].cams.append(s.cam)
            } else {
                cands.append(SignCand(type: s.type, name: s.name, key: key, pts: [s.p], cams: [s.cam], mark: nil))
            }
            let i = cands.firstIndex { $0.key == key && simd_distance(median3($0.pts), s.p) < Self.SIGN_SAME_M }!
            let c = cands[i]
            if c.rejected { continue }
            let p = median3(c.pts)
            if let m = c.mark {
                marks[m].seen = c.pts.count
                if marks[m].auto { marks[m].p = p; markAnchors[m]?.position = p } else { marks[m].signP = p; relabel(m) }
                continue
            }
            let spread = c.cams.map { simd_distance($0, c.cams[0]) }.max() ?? 0
            guard (c.pts.count >= 2 && spread >= Self.SIGN_SPREAD_M) || c.pts.count >= 3 else { continue }
            guard marks.filter(\.auto).count < Self.MAX_AUTO else { continue }
            // a pin placed by hand right here: a pin with no name of its own takes the sign's words; a named one keeps
            // its name and the sign adds nothing (no second label on the same door)
            let near = marks.indices.filter { !marks[$0].auto && Self.floorDist(marks[$0].p, p) < Self.SIGN_NAMES_PIN_M }
            if let m = near.filter({ !marks[$0].typed && marks[$0].signName == nil && Self.signFits(pin: marks[$0].type, sign: c.type) })
                .min(by: { Self.floorDist(marks[$0].p, p) < Self.floorDist(marks[$1].p, p) }) {
                cands[i].mark = m
                nameBySign(m, name: c.name, type: c.type, at: p, seen: c.pts.count)
                continue
            }
            if near.contains(where: { marks[$0].type == c.type || marks[$0].typed }) { cands[i].rejected = true; continue }
            marks.append(Mark(type: c.type, name: c.name, p: p, part: walks.count, auto: true, keep: false, seen: c.pts.count))   // a suggestion until ticked
            cands[i].mark = marks.count - 1
            let icon = Self.markType(c.type)?.icon ?? "📍"
            drawMark(marks.count - 1, text: "🪧 \(icon) \(c.name)", color: .systemYellow)
            Log.shared.add(["ev": "sign", "type": c.type, "name": c.name, "seen": c.pts.count, "depth_m": Double(s.depth),
                            "spread_m": Double(spread), "part": walks.count + 1, "walk_m": Double(walkLength)])
        }
    }

    /// A sign may name a pin of its own kind, or a generic one (Department / Other).
    static func signFits(pin: String, sign: String) -> Bool { pin == sign || GENERIC.contains(pin) }

    private func nameBySign(_ m: Int, name: String, type: String, at p: SIMD3<Float>, seen: Int) {
        marks[m].signName = name; marks[m].signType = type; marks[m].signP = p; marks[m].seen = seen
        relabel(m)
        Log.shared.add(["ev": "sign_names_pin", "pin": marks[m].name, "sign": name, "type": type,
                        "dist_m": Double(Self.floorDist(marks[m].p, p)), "walk_m": Double(walkLength)])
    }

    /// Redraw a pin's label (and move it onto its sign) after a sign named it or the switch at Share changed.
    func relabel(_ m: Int) {
        guard marks.indices.contains(m) else { return }
        if let a = markAnchors.removeValue(forKey: m) { arView?.scene.removeAnchor(a) }
        let mk = marks[m]
        let icon = Self.markType(mk.outType)?.icon ?? "📍"
        let at = mk.onSign ? mk.signP! : mk.p
        drawMark(m, text: "\(icon) \(mk.outName)", color: mk.signName != nil && mk.useSign ? .systemOrange : .systemRed, at: at)
    }

    private func median3(_ v: [SIMD3<Float>]) -> SIMD3<Float> {
        func med(_ a: [Float]) -> Float { let s = a.sorted(); return s[s.count / 2] }
        return SIMD3<Float>(med(v.map(\.x)), med(v.map(\.y)), med(v.map(\.z)))
    }

    private func drawMark(_ i: Int, text: String, color: UIColor, at: SIMD3<Float>? = nil) {
        guard let v = arView else { return }
        let a = AnchorEntity(world: at ?? marks[i].p)
        a.name = "mark"
        markAnchors[i] = a
        a.addChild(ModelEntity(mesh: .generateSphere(radius: 0.05), materials: [SimpleMaterial(color: color, isMetallic: false)]))
        let t = ModelEntity(mesh: .generateText(text, extrusionDepth: 0.005, font: .systemFont(ofSize: 0.08)),
                            materials: [SimpleMaterial(color: .white, isMetallic: false)])
        t.position = [-0.2, 0.1, 0]
        if #available(iOS 18.0, *) { t.components.set(BillboardComponent()) }
        a.addChild(t)
        v.scene.addAnchor(a)
    }

    // MARK: drawing

    /// A small dot on the floor under each keyframe: shows where photos were taken.
    private func dropBreadcrumb(_ pos: SIMD3<Float>) {
        guard let v = arView else { return }
        let a = AnchorEntity(world: SIMD3<Float>(pos.x, pos.y - 1.2, pos.z))
        a.name = "crumb"
        a.addChild(ModelEntity(mesh: .generateSphere(radius: 0.04), materials: [SimpleMaterial(color: .systemTeal, isMetallic: false)]))
        v.scene.addAnchor(a)
    }

    private func angleDiff(_ a: Float, _ b: Float) -> Float {
        var d = a - b
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return d
    }
}

/// A shared walk the recorder can extend later (newest first, kept on the iPad).
struct ServerMap: Identifiable, Hashable {
    let token: String, name: String, walks: Int, pins: Int, metres: Int, updated: Double
    var venue = ""
    /// 7 Dec: the map's stable visitor link token (its first walk; server field "link"), so shared QR codes keep working as walks are added.
    var link = ""
    var linkToken: String { link.isEmpty ? token : link }
    var id: String { token }
}

extension Recorder {
    /// The picked map from above (for the preview beside the start screen).
    func loadSketch(_ token: String) async {
        sketch = nil
        guard !token.isEmpty, let m = try? await Api.get("maps/\(token)"), token == extendToken else { return }
        sketch = MapSketch(m)
    }

    func loadMaps() async { try? await fetchMaps() }

    /// 21 Dec: the map list, with its error (for the No Internet / server alert and Retry).
    func fetchMaps() async throws {
        let r = try await Api.get("maps")
        guard let list = r["maps"] as? [[String: Any]] else { return }
        serverMaps = list.compactMap { m in
            guard let t = m["token"] as? String else { return nil }
            return ServerMap(token: t, name: m["name"] as? String ?? "Map", walks: m["walks"] as? Int ?? 1, pins: m["pins"] as? Int ?? 0,
                             metres: m["metres"] as? Int ?? 0, updated: m["updated"] as? Double ?? 0, venue: m["venue"] as? String ?? "", link: m["link"] as? String ?? "")
        }
    }
}

struct SavedMap: Codable, Identifiable, Hashable {
    let token: String
    let name: String
    let at: Double
    var id: String { token }

    static func load() -> [SavedMap] {
        guard let d = UserDefaults.standard.data(forKey: "maps"), let m = try? JSONDecoder().decode([SavedMap].self, from: d) else { return [] }
        return m
    }
    static func add(_ m: SavedMap) {
        var all = load().filter { $0.token != m.token }
        all.insert(m, at: 0)
        if let d = try? JSONEncoder().encode(Array(all.prefix(20))) { UserDefaults.standard.set(d, forKey: "maps") }
    }
    /// A guide link or a bare token → token.
    static func token(from text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URLComponents(string: t), let g = u.queryItems?.first(where: { $0.name == "gift" })?.value, !g.isEmpty { return g }
        let ok = t.count >= 8 && t.count <= 40 && t.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return ok ? t : nil
    }
}
