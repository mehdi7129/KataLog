import Foundation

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
