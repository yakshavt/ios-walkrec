import Foundation

/// Hospital sign text -> mark type + name (30 Nov, automatic marks). Only short lines that name a place count;
/// "NO PARKING", "PUSH", long notices and anything not in the word list are ignored. Plain Foundation: tested on the
/// Mac with `swift` (scripts in docs/plans/ios-lidar-recorder.md).
enum SignWords {
    /// (type, words): a word matches whole words of the line (case-insensitive); multi-word entries match as a phrase.
    static let table: [(type: String, words: [String])] = [
        ("emergency", ["emergency", "casualty", "trauma", "accident and emergency", "a&e"]),
        ("reception", ["reception", "enquiry", "inquiry", "information", "help desk", "front office", "registration"]),
        ("lift", ["lift", "lifts", "elevator", "elevators"]),
        ("stairs", ["stairs", "staircase", "stairway", "steps"]),
        ("toilet", ["toilet", "toilets", "washroom", "washrooms", "restroom", "restrooms", "gents", "ladies", "wc"]),
        ("pharmacy", ["pharmacy", "dispensary", "medical store", "medicines", "drug store"]),
        ("billing", ["billing", "bill counter", "cash", "cashier", "payment", "accounts", "insurance", "tpa"]),
        ("exit", ["exit", "way out"]),            // 1 Dec (owner): no Fire Exit hotspots
        ("department", ["opd", "op", "radiology", "x-ray", "xray", "ct", "mri", "ultrasound", "usg", "scan", "laboratory", "lab",
                        "blood bank", "cardiology", "neurology", "orthopaedics", "orthopedics", "ortho", "paediatrics",
                        "pediatrics", "gynaecology", "gynecology", "obstetrics", "ent", "ophthalmology", "eye", "dental",
                        "dermatology", "skin", "oncology", "nephrology", "dialysis", "urology", "gastroenterology",
                        "pulmonology", "physiotherapy", "icu", "nicu", "picu", "ccu", "micu", "sicu", "ward", "operation theatre",
                        "theatre", "ot", "consultation", "clinic", "labour room", "maternity", "vaccination", "immunisation",
                        "immunization", "medicine", "surgery", "psychiatry", "endoscopy", "cath lab", "ecg", "echo", "dietary",
                        "admission", "discharge", "canteen", "cafeteria", "chapel", "atm"]),
    ]
    static let refuse = ["fire exit", "fire escape", "no ", "do not", "don't", "not ", "push", "pull", "caution", "danger", "warning", "silence", "keep",
                         "only", "staff only", "authorised", "authorized", "prohibited"]
    static let maxChars = 32
    static let maxWords = 5

    /// The mark for one recognised line, or nil. Name keeps the sign's own words ("OPD 2", "Lift A"), title-cased.
    static func match(_ raw: String) -> (type: String, name: String)? {
        // arrows and symbols off ("Toilets →"), spaces squeezed
        let kept = String(raw.map { $0.isLetter || $0.isNumber || $0 == "&" || $0 == "-" ? $0 : " " })
        let line = kept.split(separator: " ").joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "-& "))
        guard line.count >= 2, line.count <= maxChars else { return nil }
        let low = " " + line.lowercased() + " "
        if refuse.contains(where: { low.contains(" " + $0) }) { return nil }
        let tokens = low.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "&" && $0 != "-" }).map(String.init)
        guard !tokens.isEmpty, tokens.count <= maxWords else { return nil }
        // letters must be most of it: "OPD 12" yes, a phone number or a date no
        let letters = line.filter(\.isLetter).count
        guard letters >= 2, Double(letters) >= 0.5 * Double(line.filter { !$0.isWhitespace }.count) else { return nil }
        for (type, words) in table {
            for w in words {
                let hit = w.contains(" ") ? low.contains(" " + w + " ") : tokens.contains(w)
                if hit { return (type, name(line)) }
            }
        }
        return nil
    }

    static func name(_ line: String) -> String {
        let short = ["opd", "op", "ct", "mri", "usg", "ent", "icu", "nicu", "picu", "ccu", "micu", "sicu", "ot", "ecg", "atm", "wc", "tpa", "a&e"]
        return line.split(separator: " ").map { w -> String in
            let l = w.lowercased()
            if short.contains(l) { return l.uppercased() }
            if w.count <= 2, w.allSatisfy(\.isLetter) { return String(w).uppercased() }   // "Lift A", "Block B"
            return l.prefix(1).uppercased() + l.dropFirst()
        }.joined(separator: " ")
    }

    /// Same sign seen again: compare names without case and spaces.
    static func key(_ type: String, _ name: String) -> String { type + ":" + name.lowercased().filter { $0.isLetter || $0.isNumber } }
}
