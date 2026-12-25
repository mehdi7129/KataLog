import SwiftUI
import KataLogCore

/// The source text stays selectable, with the recording's motor evidence next to it.
struct MotorLabel: View {
    let motor: MotorReference
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let style = FlightUIStyle(scheme)
        VStack(alignment: .leading, spacing: 4) {
            Text(motor.label)
                .font(.system(size: compact ? 11 : 13, weight: .semibold))
                .foregroundStyle(motor.reference == nil ? style.amber : style.primary)
            if !compact {
                Text(motor.details).font(.system(size: 11)).foregroundStyle(style.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(motor.description)
        .help(motor.description)
    }
}

struct FlightMotorView: View {
    let log: FlightLog
    let showMessages: (MotorReference) -> Void
    let showRPM: (RPMChannel, Double?) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false
    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        let groups = log.motorSummaries
        let motors = log.motorDiagnostics?.motors ?? []
        let channels = RPMChannel.channels(in: log.telemetryCatalogue ?? [])
        if !groups.isEmpty || !motors.isEmpty || !channels.isEmpty {
            FlightPanel(padding: 18) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "fanblades").foregroundStyle(palette.secondary)
                        Text("Moteurs").font(.system(size: 15, weight: .semibold))
                        LibraryHelpButton(title: "Moteurs", text: Self.help)
                        Spacer()
                        if !motors.isEmpty {
                            Button(expanded ? "Masquer les références" : "Références du log") {
                                expanded.toggle()
                            }.controlSize(.small).accessibilityIdentifier("flight.motors.references")
                        }
                    }
                    if !channels.isEmpty {
                        HStack(spacing: 12) {
                            Label("Régime · tr/min", systemImage: "chart.xyaxis.line")
                                .font(.system(size: 12, weight: .medium)).fixedSize()
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(channels) { channel in
                                        let multiple = channels.contains { $0.instance != channel.instance }
                                        Button(channel.name + (multiple ? " · instance \(channel.instance)" : "")) {
                                            showRPM(channel, nil)
                                        }.controlSize(.small).help(channel.label + " · " + channel.details)
                                            .accessibilityLabel("Afficher le régime · \(channel.label) · instance \(channel.instance)")
                                            .accessibilityIdentifier("flight.rpm.\(channel.instance).\(channel.index)")
                                    }
                                }
                            }.scrollIndicators(.hidden)
                        }
                    }
                    ForEach(groups) { group in
                        Divider()
                        HStack(alignment: .center, spacing: 18) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(group.motor.label).font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(group.motor.reference == nil ? palette.amber : palette.primary)
                                if !group.motor.address.isEmpty {
                                    Text(group.motor.address).font(.system(size: 11)).foregroundStyle(palette.secondary)
                                }
                            }
                            .frame(minWidth: 125, alignment: .leading).help(group.motor.description)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(group.summary).font(.system(size: 12, weight: .medium))
                                if let explanation = group.motor.explanation {
                                    Text(explanation).font(.caption).foregroundStyle(palette.secondary)
                                }
                                ForEach(group.faults, id: \.code) { fault in
                                    Text(faultTimes(fault, includeCode: group.faults.count > 1)).font(.system(size: 10)).monospacedDigit()
                                        .foregroundStyle(palette.secondary).help("Source du relevé · torqeedo_error")
                                    if let channel = RPMChannel.matching(group.motor, in: channels) {
                                        Button("Voir le régime à la première alerte") {
                                            showRPM(channel, fault.firstSeconds)
                                        }.controlSize(.small)
                                            .accessibilityIdentifier("flight.rpm.alert.\(channel.index).\(fault.code)")
                                    }
                                }
                            }
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if !group.messages.isEmpty {
                                Button(group.messages.count == 1 ? "Voir le message" : "Voir les \(group.messages.count) messages") {
                                    showMessages(group.motor)
                                }
                                .controlSize(.small).fixedSize()
                                .accessibilityLabel("Voir les messages · \(group.motor.label) · \(group.motor.address)")
                                .accessibilityIdentifier("flight.motors.messages.\(group.motor.index.map(String.init) ?? "unknown")")
                            }
                        }
                    }
                    if expanded {
                        Divider()
                        ForEach(motors, id: \.index) { motor in
                            MotorLabel(motor: motor).textSelection(.enabled)
                        }
                    } else if groups.isEmpty {
                        Text(referenceList(motors))
                            .font(.system(size: 12, weight: .medium)).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func referenceList(_ motors: [MotorReference]) -> String {
        var labels = motors.compactMap(\.reference)
        let unknown = motors.count - labels.count
        if unknown == 1 { labels.append("1 référence indéterminée") }
        if unknown > 1 { labels.append("\(unknown) références indéterminées") }
        return labels.joined(separator: "   ·   ")
    }

    private func faultTimes(_ fault: MotorDiagnostics.Fault, includeCode: Bool) -> String {
        let first = FlightUIFormat.seconds(fault.firstSeconds)
        let range = fault.count > 1 ? "Premier relevé à \(first) · dernier à \(FlightUIFormat.seconds(fault.lastSeconds))" : "Relevé à \(first)"
        return includeCode ? "Code \(fault.code) · \(range)" : range
    }

    private static let help = """
    L’index vient des données ESC, des erreurs Torqeedo ou d’un message de redémarrage du même log. La référence vient du paramètre UAVCAN correspondant. Une valeur absente, partagée ou contradictoire laisse la référence indéterminée.

    Les relevés torqeedo_error et les messages textuels peuvent décrire le même défaut. Les relevés sont comptés en priorité. Une demande de redémarrage ne confirme pas que le moteur a redémarré.
    """
}
