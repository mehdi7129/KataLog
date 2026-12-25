import Charts
import SwiftUI
import KataLogCore

enum RPMFormat {
    static func value(_ value: Double) -> String {
        guard let integer = Int(exactly: value) else { return "—" }
        return integer.formatted(.number.locale(Locale(identifier: "fr_FR"))).replacingOccurrences(of: "-", with: "−")
    }

    static func extrema(_ range: ClosedRange<Double>) -> String {
        func signed(_ rpm: Double) -> String { (rpm > 0 ? "+" : "") + value(rpm) }
        return "Min \(signed(range.lowerBound)) · Max \(signed(range.upperBound))"
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.6f", value).replacingOccurrences(of: ".", with: ",") + " s"
    }

    static func clock(_ value: Double, fraction: Bool = true) -> String {
        guard let ms = Int(exactly: (abs(value) * 1000).rounded()) else { return "—" }
        let prefix = value < 0 ? "−" : ""
        let time = String(format: "%02ld:%02ld:%02ld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60)
        return prefix + time + (fraction ? String(format: ",%03ld", ms % 1000) : "")
    }
}

/// The style is tied to the ESC slot, never to order in the active set.
private struct MotorInk {
    let style: MotorCurveStyle
    let dark: Bool
    init(index: Int, dark: Bool) {
        style = MotorCurveStyle(index: index)
        self.dark = dark
    }
    var color: Color { Color(hex: dark ? style.dark : style.light) }
    var stroke: StrokeStyle {
        StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round, dash: style.dash.map { CGFloat($0) })
    }
    var sample: some View {
        Path { path in path.move(to: .init(x: 0, y: 4)); path.addLine(to: .init(x: 28, y: 4)) }
            .stroke(color, style: stroke).frame(width: 28, height: 8)
    }
}

// The last selected motor cannot be deselected. Keep its reading just as
// legible as the others while exposing the disabled state to VoiceOver.
private struct MotorChoiceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct MotorComparisonView: View {
    let channels: [RPMChannel]
    let motors: MotorSelection
    let needsSource: Bool
    private var selection: Set<Int> { motors.indices }
    @ObservedObject var study: FlightStudyStore
    let domain: ClosedRange<Double>
    @Binding var pinned: Bool
    @Binding var activeEvent: MotorEvent?
    let change: (Set<Int>) -> Void
    @State private var separate = false
    @State private var showEvents = true
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    private var style: FlightUIStyle { FlightUIStyle(scheme) }
    private var timeline: MotorTimeline { study.timeline }
    private var split: Bool { separate && timeline.traces.count > 1 }
    private var all: Set<Int> { Set(channels.prefix(4).map(\.index)) }
    private var warningColor: Color { Color(hex: style.dark ? 0xFFAC87 : 0xA74119) }

    var body: some View {
        FlightPanel(padding: 16) {
            if needsSource {
                FlightEmptyState(symbol: "externaldrive.badge.questionmark", title: "Voies ESC à vérifier",
                                 detail: "Cette ancienne analyse ne distingue pas les voies renseignées. Rétablissez l’accès au fichier ULog original, puis rouvrez la fiche du log.")
                    .accessibilityIdentifier("analysis.rpm.needs-source")
            } else if channels.isEmpty {
                FlightEmptyState(symbol: "fanblades", title: "Aucun régime enregistré",
                                 detail: "Aucune voie esc_status renseignée avec un champ esc_rpm dans ce catalogue.")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Text("Comparer").font(.system(size: 14, weight: .semibold))
                        Text("\(selection.count) sur \(channels.count)").font(.callout).foregroundStyle(style.secondary)
                        Button(channels.count <= 4 ? "Tous" : "Les 4 premiers") { change(all) }
                            .disabled(selection == all).accessibilityIdentifier("analysis.rpm.all")
                        Spacer()
                        Picker("Disposition des courbes", selection: $separate) {
                            Text("Superposées").tag(false)
                            Text("Séparées").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("analysis.rpm.layout")
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 100), spacing: 10),
                                             count: min(channels.count, 4)), spacing: 10) {
                        ForEach(channels) { channel in motorButton(channel) }
                    }
                    Divider()
                    if study.isLoading {
                        let height = separate && selection.count > 1 ? 135 * selection.count : 245
                        Text("Lecture des régimes enregistrés…")
                            .font(.callout).foregroundStyle(style.secondary)
                            .frame(maxWidth: .infinity, minHeight: CGFloat(height + 90))
                            .background(style.raised, in: RoundedRectangle(cornerRadius: 10))
                    } else if !timeline.times.isEmpty || !timeline.events.isEmpty {
                        readout
                        graphs
                        instructions
                        if showEvents { occurrences }
                        coverage
                    } else if study.errorMessage == nil {
                        Text("Aucun relevé dans cette fenêtre. Modifiez les bornes ou choisissez « Tout le log ».")
                            .font(.callout).foregroundStyle(style.secondary)
                    }
                }
            }
        }
    }

    private func motorButton(_ channel: RPMChannel) -> some View {
        let ink = MotorInk(index: channel.index, dark: style.dark)
        let selected = selection.contains(channel.index)
        let trace = timeline.trace(channel.index)
        let value = study.selectedTime.flatMap { trace?.value(at: $0) }.map(RPMFormat.value) ?? "—"
        let extrema = trace?.observed.map(RPMFormat.extrema)
        let next = motors.toggling(channel.index)
        let blocked = selection == next
        return Button {
            change(next)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Text(channel.name).font(.system(size: 14, weight: .semibold))
                    ink.sample
                    Spacer(minLength: 1)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 15))
                }.foregroundStyle(selected ? ink.color : style.secondary)
                if channel.reference == nil {
                    Text("Réf. indéterminée").font(.caption).foregroundStyle(style.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if selected {
                        Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit().minimumScaleFactor(0.65)
                        Text("tr/min").font(.caption).foregroundStyle(style.secondary)
                    } else {
                        Text(blocked ? "4 au maximum" : "Ajouter").font(.callout).foregroundStyle(style.secondary)
                    }
                }.lineLimit(1).frame(height: 26)
                if selected {
                    Text(extrema ?? " ")
                        .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.76)
                        .foregroundStyle(style.secondary)
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(selected ? ink.color.opacity(style.dark ? 0.09 : 0.065) : style.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? ink.color.opacity(0.72) : style.border))
            .contentShape(Rectangle())
        }.buttonStyle(MotorChoiceStyle()).disabled(blocked)
            .help([channel.label, channel.details, extrema.map { $0 + " tr/min dans la fenêtre" }]
                .compactMap { $0 }.joined(separator: " · "))
            .accessibilityLabel(channel.label)
            .accessibilityHint([extrema.map { $0 + " tr/min dans la fenêtre" }, channel.details]
                .compactMap { $0 }.joined(separator: ". "))
            .accessibilityValue(selected ? "\(value) tr/min, sélectionné" : "Ajouter")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("analysis.rpm.motor.\(channel.index)")
    }

    private var readout: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(study.selectedTime.map { RPMFormat.clock($0) } ?? "Choisir un instant")
                .font(.system(size: 16, weight: .semibold))
            if let time = study.selectedTime {
                Text(RPMFormat.seconds(time)).font(.callout).foregroundStyle(style.secondary)
            }
            if pinned {
                Button {
                    pinned = false
                    activeEvent = nil
                    focused = true
                } label: {
                    Label("Libérer", systemImage: "pin.slash")
                }
                .buttonStyle(.plain).font(.callout).foregroundStyle(style.green)
                .help("Instant fixé. Libérer le curseur pour reprendre le survol.")
                .accessibilityIdentifier("analysis.rpm.unpin")
            }
            Spacer()
            Text("Échelle auto ±\(RPMFormat.value(timeline.scale)) tr/min")
                .font(.callout).foregroundStyle(style.secondary).lineLimit(1).minimumScaleFactor(0.85)
                .help("Graduations communes adaptées à la fenêtre. Min et Max indiquent les régimes observés par moteur. Un signe négatif indique une rotation inverse.")
            Toggle("Alertes Torqeedo", isOn: $showEvents).toggleStyle(.checkbox)
                .tint(style.green).font(.callout).accessibilityIdentifier("analysis.rpm.alerts")
        }.monospacedDigit()
    }

    private var graphs: some View {
        VStack(spacing: 8) {
            if split {
                ForEach(timeline.traces) { trace in
                    graph([trace], last: trace.id == timeline.traces.last?.id)
                }
            } else { graph(timeline.traces, last: true) }
        }
        .focusable().focused($focused)
        .onKeyPress(.leftArrow) { step(false); return .handled }
        .onKeyPress(.rightArrow) { step(true); return .handled }
        .onKeyPress(.home) { setCursor(timeline.times.first, lock: true); return .handled }
        .onKeyPress(.end) { setCursor(timeline.times.last, lock: true); return .handled }
        .onKeyPress(.escape) { pinned = false; activeEvent = nil; return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Régimes signés en tr/min")
        .accessibilityValue(accessibleReading)
        .accessibilityHint("Utilisez les flèches gauche et droite pour parcourir les relevés enregistrés.")
        .accessibilityAdjustableAction { direction in step(direction == .increment) }
        .accessibilityIdentifier("analysis.rpm.chart")
    }

    private var accessibleReading: String {
        guard let time = study.selectedTime else { return "Choisir un instant" }
        return ([RPMFormat.seconds(time)] + timeline.traces.map { trace in
            trace.name + " " + (trace.value(at: time).map(RPMFormat.value) ?? "—") + " tr/min"
        }).joined(separator: ", ")
    }

    private func graph(_ traces: [MotorTrace], last: Bool) -> some View {
        let markers = showEvents ? timeline.events.filter { event in traces.contains { $0.index == event.index } } : []
        return MotorPlot(traces: traces, domain: domain, scale: timeline.scale, separate: split, last: last,
                         markers: markers, cursor: study.selectedTime, pinned: pinned, select: { time, clicked in
            if clicked { focused = true }
            if clicked || !pinned { setCursor(timeline.snapped(time), lock: clicked && !pinned) }
        }, jump: jump)
    }

    private func setCursor(_ time: Double?, lock: Bool) {
        pinned = lock
        activeEvent = nil
        if study.selectedTime != time { study.selectedTime = time }
    }
    private func step(_ forward: Bool) {
        setCursor(timeline.step(from: study.selectedTime, forward: forward), lock: true)
    }
    private func jump(_ event: MotorEvent) {
        focused = true
        pinned = true
        activeEvent = event
        study.selectedTime = event.sampleSeconds ?? event.timeSeconds
    }

    private var instructions: some View {
        Group {
            if showEvents, let event = activeEvent {
                let label = event.isRestart ? "Demande" : "Alerte"
                let sample = event.sampleSeconds.map { "Relevé le plus proche à \(RPMFormat.clock($0))" }
                    ?? (event.sampleOmitted ? "Relevé hors budget · zoomez" : "Aucun relevé assez proche")
                let name = timeline.trace(event.index)?.name ?? ""
                Text("\(name) · \(label) à \(RPMFormat.clock(event.timeSeconds)) · \(sample)")
                    .foregroundStyle(warningColor)
            } else if let time = study.selectedTime, !timeline.traces.contains(where: { $0.value(at: time) != nil }) {
                Text(timeline.limitedCursor ? "Curseur limité aux points tracés. Zoomez pour retrouver les relevés."
                     : "Aucun relevé assez proche dans ce segment. Utilisez ← → pour atteindre un relevé.")
            } else {
                Text(pinned ? "Instant fixé. ← → pour changer de relevé · Échap ou clic pour libérer."
                     : "Survolez pour comparer · Cliquez pour fixer l’instant · ← → pour parcourir les relevés.")
            }
        }.font(.system(size: 11)).monospacedDigit().foregroundStyle(style.secondary)
            .frame(maxWidth: .infinity).multilineTextAlignment(.center)
    }

    @ViewBuilder private var occurrences: some View {
        let alerts = timeline.events.filter { !$0.isRestart }
        let restarts = timeline.events.filter(\.isRestart)
        Divider()
        if alerts.isEmpty && restarts.isEmpty {
            Text("Aucun signalement Torqeedo associé à cette sélection dans la fenêtre.")
                .font(.callout).foregroundStyle(style.secondary)
        } else {
            if !alerts.isEmpty { eventRow(alerts, restart: false) }
            if !restarts.isEmpty { eventRow(restarts, restart: true) }
        }
        ForEach(timeline.traces) { trace in
            let runs = trace.series.motorFaultRuns ?? []
            if let run = runs.first, runs.count == 1 {
                Text("\(trace.name) · \(runDescription(run))").font(.caption).foregroundStyle(style.secondary)
            } else if runs.count > 1 {
                Text("\(trace.name) · \(runs.count) séquences de défaut ESC dans les détails techniques.")
                    .font(.caption).foregroundStyle(style.secondary)
            }
            ForEach(trace.series.motorWarnings ?? [], id: \.self) { warning in
                Text("\(trace.name) · \(warning)").font(.caption).foregroundStyle(style.amber)
            }
        }
    }

    private func eventRow(_ events: [MotorEvent], restart: Bool) -> some View {
        let single = Set(events.map(\.index)).count == 1 && Set(events.map(\.title)).count == 1
        let title = restart ? "Demandes de redémarrage" : "Alertes Torqeedo"
        let name = timeline.trace(events[0].index)?.name ?? ""
        let label = single ? "\(name) · \(events[0].title)" : title
        return HStack(spacing: 10) {
            Text("\(label) × \(events.count)").font(.system(size: 12, weight: .medium))
                .foregroundStyle(restart ? style.secondary : warningColor).fixedSize(horizontal: false, vertical: true)
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(Array(events.enumerated()), id: \.offset) { offset, event in
                        let motor = timeline.trace(event.index)?.name ?? ""
                        let clock = RPMFormat.clock(event.timeSeconds)
                        let current = activeEvent == event
                        Button { jump(event) } label: {
                            Text(single ? clock : "\(motor) · \(clock)")
                                .font(.system(size: 11, weight: .medium)).monospacedDigit()
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .foregroundStyle(current ? warningColor : style.primary)
                                .background(style.raised, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(current ? warningColor : style.border))
                        }.buttonStyle(.plain)
                            .help("\(motor) · \(event.title) · \(RPMFormat.seconds(event.timeSeconds)) · \(event.source)")
                            .accessibilityLabel("\(motor) · \(event.title) à \(clock)")
                            .accessibilityIdentifier("analysis.rpm.\(event.kind).\(offset)")
                    }
                }.padding(1)
            }
        }
    }

    private var coverage: some View {
        let total = timeline.traces.reduce(0) { $0 + ($1.series.validSampleCount ?? 0) }
        let displayed = study.response?.displayedPointCount ?? 0
        let lost = timeline.traces.contains { ($0.series.omittedSegmentCount ?? 0) + ($0.series.omittedExtremaCount ?? 0) > 0 }
        let gaps = timeline.traces.contains { $0.series.completeWindow == false }
        let equal = Set(timeline.traces.map { $0.series.points.count })
        let detail = equal.count == 1 && timeline.traces.count > 1 ? " · \(equal.first ?? 0) par moteur" : ""
        let format = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "fr_FR"))
        let label = displayed == total ? "\(displayed.formatted(format)) relevés\(detail) · sans réduction"
            : "\(displayed.formatted(format)) sur \(total.formatted(format)) relevés · réduction min/max"
        return HStack {
            Text(label + (lost ? " · pertes de segments ou de pics" : gaps ? " · couverture partielle" : ""))
                .foregroundStyle(lost ? style.amber : style.secondary)
            Spacer()
            Text(timeline.limitedCursor ? "Curseur limité au tracé · zoomez" : "Curseur sur les relevés source")
                .foregroundStyle(timeline.limitedCursor ? style.amber : style.secondary)
        }.font(.system(size: 11)).monospacedDigit()
    }
}

private func runDescription(_ run: MotorFaultRun) -> String {
    let value = run.constantRPM.map { " à \(RPMFormat.value(Double($0))) tr/min" } ?? ""
    let count = run.count == 1 ? "1 relevé ESC" : "\(run.count) relevés ESC consécutifs"
    return "Défaut code \(run.code) · \(count)\(value) · \(RPMFormat.clock(run.firstSeconds)) – \(RPMFormat.clock(run.lastSeconds))"
}

struct MotorTechnicalDetails: View {
    let series: [TelemetrySeries]
    var body: some View {
        FlightPanel(padding: 16) {
            DisclosureGroup("Détails techniques et couverture") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Horloge esc_status.timestamp · échantillons réels. Un tiret indique une mesure indisponible. Les graduations sont communes aux moteurs. Min et Max sont les extrêmes enregistrés dans la fenêtre. Les régimes négatifs indiquent la rotation inverse.")
                    Text("Sur un tracé réduit, un relevé source peut se trouver en dehors de la ligne qui relie les points conservés. Zoomez pour examiner le passage. Le tableau et l’export reprennent les points du tracé.")
                    Text("Les messages Torqeedo de même index, nœud et code à ±50 ms sont rapprochés un à un des occurrences binaires, dans l’ordre du log. Les séquences ESC et les demandes de redémarrage sont distinctes des alertes. Une demande ne confirme pas un redémarrage.")
                    ForEach(series) { curve in
                        Divider()
                        Text(curve.label).fontWeight(.semibold)
                        if let details = curve.motor?.details { Text(details) }
                        Text("\(curve.source) · \(curve.type ?? "") · \(curve.sourceConversion ?? "")")
                            .font(.system(size: 11, design: .monospaced))
                        Text("\(curve.points.count) affichés · \(curve.validSampleCount ?? 0) valides · \(curve.inactiveSampleCount ?? 0) hors voie · \(curve.segmentCount ?? 0) segments")
                        Text(FlightStudyPresentation.coverage(curve))
                        if let gap = curve.gapSeconds, let tolerance = curve.sampleToleranceSeconds {
                            Text("Coupure au-delà de \(RPMFormat.seconds(gap)) · proximité maximale \(RPMFormat.seconds(tolerance))")
                        }
                        ForEach(Array((curve.motorEvents ?? []).enumerated()), id: \.offset) { _, event in
                            Text("\(event.title) · \(RPMFormat.seconds(event.timeSeconds)) · \(event.source)" +
                                 (event.messageSeconds.map { " · message à \(RPMFormat.seconds($0))" } ?? "") +
                                 (event.sampleSeconds.map { " · relevé à \(RPMFormat.seconds($0))" } ?? " · relevé indisponible"))
                        }
                        ForEach(Array((curve.motorFaultRuns ?? []).enumerated()), id: \.offset) { _, run in
                            Text("\(runDescription(run)) · \(run.source)")
                        }
                    }
                }.font(.system(size: 11)).monospacedDigit().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }.font(.system(size: 13, weight: .medium))
                .accessibilityIdentifier("analysis.rpm.details")
        }
    }
}


private struct MotorPlot: View {
    let traces: [MotorTrace]
    let domain: ClosedRange<Double>
    let scale: Double
    let separate: Bool
    let last: Bool
    let markers: [MotorEvent]
    let cursor: Double?
    let pinned: Bool
    let select: (Double, Bool) -> Void
    let jump: (MotorEvent) -> Void
    @State private var compactAxis = true
    @Environment(\.colorScheme) private var scheme
    private var style: FlightUIStyle { FlightUIStyle(scheme) }
    private var warning: Color { Color(hex: style.dark ? 0xFFAC87 : 0xA74119) }
    private var ticks: [Double] { separate ? [-scale, 0, scale] : [-scale, -scale / 2, 0, scale / 2, scale] }

    @ViewBuilder private func marker(_ group: MotorMarkerGroup) -> some View {
        if group.events.count == 1, let event = group.events.first {
            let name = traces.first { $0.index == event.index }?.name ?? ""
            Button { jump(event) } label: {
                Image(systemName: event.isRestart ? "arrow.clockwise" : "arrowtriangle.down.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(event.isRestart ? style.secondary : warning)
                    .frame(width: 18, height: 20).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help("\(name) · \(event.title) · \(RPMFormat.seconds(event.timeSeconds))")
                .accessibilityLabel("\(name) · \(event.title) à \(RPMFormat.clock(event.timeSeconds))")
                .accessibilityIdentifier("analysis.rpm.marker.\(group.id)")
        } else {
            Menu {
                ForEach(Array(group.events.enumerated()), id: \.offset) { _, event in
                    let name = traces.first { $0.index == event.index }?.name ?? ""
                    Button("\(name) · \(event.title) · \(RPMFormat.clock(event.timeSeconds))") { jump(event) }
                }
            } label: { Text("\(group.events.count)") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(minWidth: 22, minHeight: 20).fixedSize()
            .overlay {
                // A native menu label alone loses its custom background.
                Text("\(group.events.count)").font(.caption.bold()).monospacedDigit()
                    .foregroundStyle(style.card).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(warning, in: Capsule())
                    .fixedSize().allowsHitTesting(false).accessibilityHidden(true)
            }
            .accessibilityLabel("\(group.events.count) signalements rapprochés")
            .accessibilityIdentifier("analysis.rpm.group.\(group.id)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                if separate, let trace = traces.first {
                    let ink = MotorInk(index: trace.index, dark: style.dark)
                    Text(trace.name).foregroundStyle(ink.color)
                    ink.sample
                }
                Text("tr/min").foregroundStyle(style.secondary)
            }.font(.system(size: 11, weight: .semibold))
            Chart {
                RuleMark(y: .value("Zéro", 0)).foregroundStyle(style.secondary.opacity(0.78))
                ForEach(traces) { trace in
                    let ink = MotorInk(index: trace.index, dark: style.dark)
                    LinePlot(trace.plot, x: .value("Temps", \.time), y: .value("tr/min", \.value),
                             series: .value("Voie et segment", \.segmentKey))
                        .foregroundStyle(ink.color).lineStyle(ink.stroke)
                    if !trace.isolated.isEmpty {
                        PointPlot(trace.isolated, x: .value("Temps", \.time), y: .value("tr/min", \.value))
                            .foregroundStyle(ink.color).symbolSize(18)
                    }
                }
                ForEach(Array(markers.enumerated()), id: \.offset) { _, event in
                    RuleMark(x: .value("Signalement", event.timeSeconds))
                        .foregroundStyle((event.isRestart ? style.secondary : warning).opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 5]))
                }
                if let cursor, domain.contains(cursor) {
                    RuleMark(x: .value("Instant", cursor)).foregroundStyle(style.primary.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1.25, dash: [4, 3]))
                    ForEach(traces) { trace in
                        if let value = trace.value(at: cursor) {
                            PointMark(x: .value("Instant", cursor), y: .value("tr/min", value))
                                .symbolSize(106).foregroundStyle(style.card)
                            PointMark(x: .value("Instant", cursor), y: .value("tr/min", value))
                                .symbolSize(54).foregroundStyle(MotorInk(index: trace.index, dark: style.dark).color)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: domain, range: .plotDimension(padding: 0))
            .chartYScale(domain: (-scale * 1.12)...(scale * 1.12))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: compactAxis ? 4 : 6)) { value in
                    AxisGridLine().foregroundStyle(style.border)
                    if last, let time = value.as(Double.self) {
                        let anchor: UnitPoint = time == domain.lowerBound ? .topLeading :
                            time == domain.upperBound ? .topTrailing : .top
                        AxisValueLabel(centered: false, anchor: anchor,
                                       collisionResolution: .greedy(minimumSpacing: 8)) {
                            Text(RPMFormat.clock(time, fraction: domain.upperBound - domain.lowerBound < 8))
                                .font(.system(size: 10)).monospacedDigit().foregroundStyle(style.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: ticks) { value in
                    AxisGridLine().foregroundStyle(style.border)
                    if let rpm = value.as(Double.self) {
                        AxisValueLabel {
                            Text(RPMFormat.value(rpm)).font(.system(size: 10)).monospacedDigit()
                                .foregroundStyle(style.secondary).frame(minWidth: 43, alignment: .trailing)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let frame = proxy.plotFrame {
                        let area = geometry[frame]
                        ZStack(alignment: .topLeading) {
                            Rectangle().fill(.clear).contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    guard !pinned, case .active(let point) = phase, area.contains(point),
                                          let time: Double = proxy.value(atX: point.x - area.minX) else { return }
                                    select(time, false)
                                }
                                .onTapGesture { point in
                                    guard area.contains(point), let time: Double = proxy.value(atX: point.x - area.minX) else { return }
                                    select(time, true)
                                }
                            let groups = MotorMarkerGroup.groups(markers) { proxy.position(forX: $0) }
                            ForEach(groups) { group in
                                marker(group).position(x: area.minX + group.x, y: area.minY + 5)
                            }
                        }
                    }
                }
            }
            .frame(height: separate ? (last ? 126 : 107) : 226)
            .onGeometryChange(for: Bool.self) { $0.size.width < 820 } action: { compactAxis = $0 }
        }
    }
}
