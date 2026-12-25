import Foundation

/// Stable ESC slot styles shared by the native graph and offline reports.
/// Neither selection order nor the presence of a motor reference changes them.
public struct MotorCurveStyle: Sendable {
    public let light: UInt32
    public let dark: UInt32
    public let dash: [Double]

    public init(index: Int) {
        let styles: [(UInt32, UInt32, [Double])] = [
            (0x0C7263, 0x8EDAC5, []), (0x225BAA, 0x9DBEFC, [9, 4]),
            (0x843FB2, 0xD1ACF6, [1.5, 5]), (0x9A5C00, 0xF7CA73, [11, 4, 2, 4]),
            (0xAB345C, 0xFF9FBB, [5, 3]), (0x066C87, 0x7AD6EB, [7, 4, 2, 4]),
            (0x516723, 0xBDD888, [3, 5]), (0x8B482F, 0xF5B098, [14, 5])
        ]
        let slot = max(0, index)
        let style = styles[slot % styles.count]
        light = style.0
        dark = style.1
        dash = slot < styles.count ? style.2 : style.2 + [Double(2 + slot / styles.count), 3]
    }
}

/// References in the selected occurrences of a shared alert, not a group identity.
public struct MotorGroupSummary: Codable, Sendable {
    public let references: [String]
    public let unresolved: Int
    public let node: Int?

    public var label: String {
        var parts: [String] = []
        if references.isEmpty {
            parts.append("Référence moteur indéterminée")
        } else {
            let names = references.prefix(4).joined(separator: ", ")
            parts.append((references.count == 1 ? "Moteur " : "Moteurs ") + names)
            if references.count > 4 { parts.append("+ \(references.count - 4) autres") }
        }
        if let node { parts.append("CAN \(node)") }
        if !references.isEmpty && unresolved > 0 {
            parts.append(unresolved == 1 ? "1 message sans référence" : "\(unresolved) messages sans référence")
        }
        return parts.joined(separator: " · ")
    }
}

/// Evidence resolved by the analyzer for this recording, never by a fleet name.
public struct MotorReference: Codable, Hashable, Sendable {
    public let reference: String?
    public let index: Int?
    public let node: Int?
    public let function: Int?
    public let parameterValue: Int?
    public let reason: String?
    public var kind: String?
    public var code: Int?

    public var label: String {
        if let reference, reason == nil { return "Moteur \(reference)" }
        return "Référence moteur indéterminée"
    }

    public var explanation: String? {
        switch reason {
        case "missingID": "Identifiant absent ou nul"
        case "invalidID": "Identifiant non reconnu"
        case "duplicateID": "Identifiant partagé par plusieurs moteurs"
        case "changed": "Paramétrage modifié pendant le log"
        case "conflict": "Données moteur contradictoires"
        case "reportedID": "esc_mot_id et références UAVCAN incohérents"
        case "multipleInstances": "Index présent sur plusieurs instances ESC"
        case "noLink": "Index et nœud non associés dans ce log"
        case "unavailable": "Données moteur absentes de cette analyse"
        default: reference == nil ? "Données insuffisantes dans ce log" : nil
        }
    }

    public var address: String {
        [node.map { "CAN \($0)" }, index.map { "index \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    public var details: String {
        var parts = [address]
        if let function { parts.append("fonction \(function)") }
        if let index, (0...3).contains(index), parameterValue != nil || reason == "missingID" {
            parts.append("UAVCAN\(index)_M_ID" + (parameterValue.map { " = \($0)" } ?? " absent"))
        }
        if let explanation { parts.append(explanation) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    public var description: String { [label, details].filter { !$0.isEmpty }.joined(separator: " · ") }

    fileprivate var identity: MotorReference {
        var value = self
        value.kind = nil
        value.code = nil
        return value
    }
}

/// One logged occurrence. A matched text echo is evidence for the binary
/// observation. The optional sample time is a real retained esc_status row.
public struct MotorEvent: Codable, Hashable, Sendable {
    public let index: Int
    public let node: Int
    public let code: Int?
    public let kind: String
    public let timeSeconds: Double
    public let source: String
    public let sourceInstance: Int?
    public let messageSeconds: Double?
    public let messageSource: String?
    public let text: String?
    public let sampleSeconds: Double?
    public let sampleOmitted: Bool

    public var isRestart: Bool { kind == "restart" }
    public var title: String {
        if isRestart { return "Demande de redémarrage" }
        let label = code.map { "Code \($0)" } ?? "Alerte"
        return text?.lowercased().hasSuffix(" motor high current") == true ? label + " · surintensité" : label
    }
}

public struct MotorFaultRun: Codable, Sendable {
    public let code: Int
    public let count: Int
    public let firstSeconds: Double
    public let lastSeconds: Double
    public let constantRPM: Int?
    public let source: String
}

public struct MotorDiagnostics: Codable, Sendable {
    public struct Fault: Codable, Sendable {
        public let motor: MotorReference
        public let code: Int
        public let count: Int
        public let firstSeconds: Double
        public let lastSeconds: Double
    }
    public let motors: [MotorReference]
    public let faults: [Fault]
}

public extension LogMessage {
    var identifiedText: String { motor.map { $0.description + "\n" + text } ?? text }

    func matchesFlightSearch(_ query: String, motor selected: MotorReference? = nil) -> Bool {
        if let selected, motor?.identity != selected.identity { return false }
        return query.isEmpty || text.localizedCaseInsensitiveContains(query) ||
        family.localizedCaseInsensitiveContains(query) || motor?.description.localizedCaseInsensitiveContains(query) == true
    }
}

/// Counts from torqeedo_error and text are two views of the same signals.
/// A reboot request is separate and never establishes that the reboot succeeded.
public struct MotorSummary: Identifiable, Sendable {
    public var id: MotorReference { motor }
    public let motor: MotorReference
    public fileprivate(set) var faults: [MotorDiagnostics.Fault] = []
    public fileprivate(set) var messages: [LogMessage] = []

    public var summary: String {
        let errors = Dictionary(grouping: messages.filter { $0.motor?.kind == "error" }, by: { $0.motor?.code })
        var parts: [String] = []
        for code in Set(faults.map(\.code)).union(errors.keys.compactMap { $0 }).sorted() {
            let texts = errors[code] ?? []
            let count = faults.first { $0.code == code }?.count
            let highCurrent = !texts.isEmpty && texts.allSatisfy {
                $0.text.lowercased().hasSuffix("torqeedo: err:\(code) motor high current")
            }
            let total = count ?? texts.count
            let title = highCurrent ? "\(total) surintensité\(total > 1 ? "s" : "") (code \(code))" : "Code \(code) × \(total)"
            parts.append(title)
            if let count, !texts.isEmpty, count != texts.count {
                parts.append("\(count) relevé\(count > 1 ? "s" : "") et \(texts.count) message\(texts.count > 1 ? "s" : "") pour ce code")
            }
        }
        let resets = messages.filter { $0.motor?.kind == "restart" }.count
        if resets > 0 { parts.append(resets == 1 ? "1 demande de redémarrage" : "\(resets) demandes de redémarrage") }
        if parts.isEmpty, let message = messages.first { parts.append(message.title) }
        return parts.joined(separator: " · ")
    }
}

public extension FlightLog {
    var motorSummaries: [MotorSummary] {
        var groups: [MotorReference: MotorSummary] = [:]
        for fault in motorDiagnostics?.faults ?? [] {
            let key = fault.motor.identity
            groups[key, default: MotorSummary(motor: key)].faults.append(fault)
        }
        for message in messages {
            guard let key = message.motor?.identity else { continue }
            groups[key, default: MotorSummary(motor: key)].messages.append(message)
        }
        return groups.values.sorted {
            ($0.motor.index ?? Int.max, $0.motor.node ?? Int.max) < ($1.motor.index ?? Int.max, $1.motor.node ?? Int.max)
        }
    }
}
