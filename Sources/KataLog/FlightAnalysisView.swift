import Charts
import AppKit
import SwiftUI
import KataLogCore
import UniformTypeIdentifiers

/// Recorded series and their context share the log sheet's bento composition.
struct FlightAnalysisView: View {
    let log: FlightLog
    @ObservedObject var study: FlightStudyStore
    var advancedMode = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var recipe = "battery"
    @State private var instance = 0
    @State private var fieldKey = ""
    @State private var windowFrom = ""
    @State private var windowTo = ""
    @State private var cursorInput = ""
    @State private var inputError: String?
    @State private var restorationWarning: String?
    @State private var exportError: String?
    @State private var exportNotice: String?
    @State private var showTable = false
    @State private var motors = MotorSelection(channels: [], saved: nil)
    @State private var channels: [RPMChannel] = []
    @State private var pinned = false
    @State private var activeEvent: MotorEvent?
    @State private var targetTime: Double?
    private var comparing: Bool { recipe == "rpm" }
    private var motorChannels: [RPMChannel] { channels.filter { $0.instance == instance } }

    private var style: FlightUIStyle { FlightUIStyle(colorScheme) }
    private var palette: Palette { Palette(dark: colorScheme == .dark) }
    private var fields: [TelemetryField] { log.telemetryCatalogue ?? [] }
    private var extractableFields: [TelemetryField] { fields.filter(\.extractable) }
    private var series: [TelemetrySeries] { study.response?.series ?? [] }
    private var domain: ClosedRange<Double> {
        comparing ? MotorTimeline.domain(request: study.displayedRequest, duration: log.durationSeconds)
                  : FlightStudyPresentation.timeDomain(series)
    }
    private var position: ObservedPosition? {
        study.selectedTime.flatMap { TimelineSelection.position(at: $0, track: log.track) }
    }
    private var instances: [Int] {
        if comparing { return Array(Set(channels.map(\.instance))).sorted() }
        return Array(Set(FlightStudyPresentation.recipeFields(recipe, catalogue: fields).map(\.instance))).sorted()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: comparing ? 12 : 18) {
                heading
                controls
                status
                if comparing {
                    MotorComparisonView(channels: motorChannels, motors: motors,
                                        needsSource: channels.isEmpty && fields.contains(where: RPMChannel.unverified),
                                        study: study,
                                        domain: domain, pinned: $pinned, activeEvent: $activeEvent,
                                        change: changeMotors)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 18) {
                        studyPanels.frame(minWidth: 530, maxWidth: .infinity)
                        context.frame(width: 320).fixedSize(horizontal: false, vertical: true)
                    }.frame(minWidth: 880)
                    VStack(alignment: .leading, spacing: 18) { studyPanels; context }
                }
                table
            }.padding(.horizontal, 24).padding(.vertical, comparing ? 14 : 24)
        }
        .foregroundStyle(style.primary).background(style.background)
        .buttonStyle(WorkspaceActionButtonStyle(palette: palette, compact: true)).tint(palette.primary)
        .task(id: log.id) {
            study.prepare(logID: log.id)
            channels = RPMChannel.channels(in: fields)
            restoreSelection()
            load(restoring: true)
        }
        .onDisappear { study.cancel() }
        .onChange(of: advancedMode) { _, enabled in
            if !enabled && recipe == "custom" { changeRecipe("battery") }
        }
        .onChange(of: study.selectedTime, initial: true) { _, value in
            cursorInput = value.map { String(format: comparing ? "%.6f" : "%.3f", $0) } ?? ""
        }
        .onChange(of: study.isLoading) { _, loading in
            if !loading { settleMotorCursor() }
        }
        .accessibilityIdentifier("flight.analysis")
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(comparing ? "Régime des moteurs" : "Courbes et chronologie")
                    .font(.system(size: 20, weight: .semibold)).tracking(-0.4)
                Spacer()
                if comparing && study.isLoading {
                    ProgressView().controlSize(.small)
                    Text("Lecture…").font(.callout)
                    Button("Annuler") { study.cancel(showNotice: true) }.accessibilityIdentifier("analysis.loading")
                } else {
                    Text(comparing ? "4 courbes maximum · 2 048 points de tracé au total" : "4 courbes maximum · 2 048 points au total")
                        .font(.system(size: 11)).foregroundStyle(style.secondary)
                }
                Menu {
                    Button("Relevé HTML · courbes et contexte") { chooseExport(html: true) }
                    Button("Relevé JSON · points et provenance") { chooseExport(html: false) }
                } label: { Label(study.isExporting ? "Export…" : "Exporter le relevé", systemImage: "square.and.arrow.up") }
                    .disabled(study.isLoading || study.isExporting || study.response == nil)
                    .accessibilityIdentifier("analysis.export")
            }
            if !comparing {
                Text("\(log.displayName) · \(log.fileName)")
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                Text("Temps relatif du log. Les valeurs affichées sont des observations, sans diagnostic automatique.")
                    .font(.system(size: 12)).foregroundStyle(style.secondary)
            }
        }
    }

    private var controls: some View {
        FlightPanel(padding: comparing ? 14 : 20) {
            VStack(alignment: .leading, spacing: 12) {
                if comparing {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .bottom, spacing: 14) { recipeControl; sourceControl; Spacer(); windowControls }
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .bottom, spacing: 14) { recipeControl; sourceControl }
                            windowControls
                        }
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 16) { recipeControl; sourceControl }
                        VStack(alignment: .leading, spacing: 14) { recipeControl; sourceControl }
                    }
                    Divider()
                    windowControls
                    Text("Laisser les bornes vides utilise toute la durée disponible. Les originaux restent inchangés.")
                        .font(.system(size: 11)).foregroundStyle(style.secondary)
                }
            }.textFieldStyle(.roundedBorder)
        }
    }

    private var windowControls: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Fenêtre · s").font(.system(size: 12, weight: .medium))
            TextField("Début", text: $windowFrom).monospacedDigit().frame(width: 106)
                .onSubmit { load() }
                .accessibilityLabel("Début de la fenêtre, secondes relatives")
            Text("→").foregroundStyle(style.secondary)
            TextField("Fin", text: $windowTo).monospacedDigit().frame(width: 106)
                .onSubmit { load() }
                .accessibilityLabel("Fin de la fenêtre, secondes relatives")
            Button("Appliquer") { load() }
                .accessibilityIdentifier("analysis.window.apply")
            Button("Tout le log") { windowFrom = ""; windowTo = ""; load() }
                .controlSize(.small)
            if comparing {
                Menu {
                    ForEach([10, 30, 60, 300], id: \.self) { span in
                        Button("\(span) s autour du curseur") { zoom(span: Double(span)) }
                    }
                } label: { Label("Zoom", systemImage: "plus.magnifyingglass") }
                .fixedSize().accessibilityIdentifier("analysis.rpm.zoom")
            }
        }.fixedSize(horizontal: true, vertical: false)
    }

    private var recipeControl: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Mesures").font(.system(size: 11)).foregroundStyle(style.secondary)
            Picker("Mesures", selection: Binding(get: { recipe }, set: changeRecipe)) {
                Text("Batterie").tag("battery")
                Text("Moteurs · tr/min").tag("rpm")
                Text("GNSS").tag("gnss")
                Text("Estimateur EKF").tag("ekf")
                if advancedMode { Text("Champ du catalogue").tag("custom") }
            }.labelsHidden().frame(width: 210)
                .accessibilityIdentifier("analysis.recipe")
        }
    }

    @ViewBuilder private var sourceControl: some View {
        if recipe == "custom" {
            VStack(alignment: .leading, spacing: 7) {
                Text("Topic · instance · champ").font(.system(size: 11)).foregroundStyle(style.secondary)
                if extractableFields.isEmpty {
                    Text("Aucun champ numérique extractible dans le catalogue.")
                        .font(.system(size: 12)).foregroundStyle(style.secondary)
                } else {
                    Picker("Champ du catalogue", selection: Binding(get: { fieldKey }, set: { fieldKey = $0; load() })) {
                        ForEach(extractableFields) { field in
                            Text(catalogueLabel(field)).tag(field.key)
                        }
                    }.labelsHidden().frame(minWidth: 260, maxWidth: .infinity)
                        .accessibilityIdentifier("analysis.field")
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Text("Instance enregistrée").font(.system(size: 11)).foregroundStyle(style.secondary)
                if instances.isEmpty {
                    Text(fields.isEmpty ? "Catalogue indisponible · la lecture précisera les champs absents." : "Aucune instance compatible enregistrée.")
                        .font(.system(size: 12)).foregroundStyle(style.secondary)
                } else {
                    Picker("Instance enregistrée", selection: Binding(get: { instance }, set: changeInstance)) {
                        ForEach(instances, id: \.self) { Text("Instance \($0)").tag($0) }
                    }.labelsHidden().frame(width: comparing ? 118 : 160)
                        .accessibilityIdentifier("analysis.instance")
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if study.isExporting {
            HStack { ProgressView().controlSize(.small); Text("Export du relevé…"); Spacer(); Button("Annuler") { study.cancelExport() } }
                .font(.system(size: 12)).accessibilityIdentifier("analysis.exporting")
        }
        if let exportError {
            Label(exportError, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(style.amber).textSelection(.enabled)
        } else if let exportNotice {
            Label(exportNotice, systemImage: "doc.badge.checkmark").font(.system(size: 12)).foregroundStyle(style.secondary)
        }
        if let warning = restorationWarning ?? study.preferenceWarning {
            Label(warning, systemImage: "info.circle").font(.system(size: 12)).foregroundStyle(style.amber)
                .textSelection(.enabled).accessibilityIdentifier("analysis.preference-warning")
        }
        if study.isLoading && !comparing {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Lecture des mesures de la fenêtre…")
                Spacer()
                Button("Annuler") { study.cancel(showNotice: true) }.controlSize(.small)
            }.font(.system(size: 12)).padding(14)
                .background(style.raised, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("analysis.loading")
        }
        if let error = inputError ?? study.errorMessage {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                Text(error).textSelection(.enabled)
                Spacer()
                Button("Réessayer") { load() }.disabled(study.isLoading)
            }.font(.system(size: 12)).foregroundStyle(style.amber).padding(14)
                .background(style.raised, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("analysis.error")
        }
        if let response = study.response, !response.missingFields.isEmpty {
            DisclosureGroup("\(response.missingFields.count) \(response.missingFields.count == 1 ? "champ absent ou incompatible" : "champs absents ou incompatibles")") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(response.missingFields.enumerated()), id: \.offset) { _, field in
                        Text(field).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    }
                }.padding(.top, 7)
            }.font(.system(size: 12)).foregroundStyle(style.amber)
                .accessibilityIdentifier("analysis.missing-fields")
        }
    }

    @ViewBuilder private var studyPanels: some View {
        if comparing {
            VStack(spacing: 12) {
                cursor.fixedSize(horizontal: false, vertical: true)
                if !series.isEmpty { MotorTechnicalDetails(series: series) }
            }
        } else { curves }
    }

    private var curves: some View {
        VStack(alignment: .leading, spacing: 16) {
            if series.isEmpty {
                FlightPanel {
                    FlightEmptyState(symbol: "chart.xyaxis.line", title: study.isLoading ? "Lecture en cours" : "Aucune courbe affichable",
                                     detail: "Les champs absents, valeurs invalides et sources indisponibles sont signalés explicitement. Choisissez une autre mesure ou fenêtre.")
                }
            } else {
                cursor
                ForEach(Array(series.enumerated()), id: \.element.key) { index, curve in
                    curvePanel(curve, index: index)
                }
            }
        }
    }

    private var cursor: some View {
        FlightPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Instant partagé").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(study.selectedTime.map { "t = \(displayTime($0))" } ?? "Choisir un instant")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(style.secondary)
                }
                Slider(value: Binding(get: { min(max(study.selectedTime ?? domain.lowerBound, domain.lowerBound), domain.upperBound) },
                                      set: { selectTime($0) }), in: domain)
                    .accessibilityLabel("Instant relatif partagé par les courbes et la carte")
                    .accessibilityValue(study.selectedTime.map(displayTime) ?? "Aucun instant sélectionné")
                    .accessibilityIdentifier("analysis.cursor")
                HStack {
                    TextField("Secondes relatives", text: $cursorInput).textFieldStyle(.roundedBorder).frame(width: 155)
                        .accessibilityLabel("Sélectionner un instant en secondes relatives").onSubmit { selectInputTime() }
                    Button("Aller") { selectInputTime() }.controlSize(.small)
                    Button("Effacer") { selectTime(nil) }.controlSize(.small).disabled(study.selectedTime == nil)
                    Spacer()
                }
            }
        }
    }

    private func curvePanel(_ curve: TelemetrySeries, index: Int) -> some View {
        let color = index == 0 ? style.green : index == 1 ? style.amber : style.primary
        return FlightPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(FlightStudyPresentation.displayLabel(curve)).font(.system(size: 14, weight: .semibold))
                        if advancedMode {
                        Text("\(curve.source) · instance \(curve.instance ?? instance) · \(unit(curve.unit))")
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(style.secondary).textSelection(.enabled)
                        } else { Text(unit(curve.unit)).font(.system(size: 11)).foregroundStyle(style.secondary) }
                    }
                    Spacer()
                    Text(curve.interpolation == "step" ? "États discrets" : "Mesures")
                        .font(.system(size: 10)).foregroundStyle(style.secondary)
                }
                if curve.points.isEmpty {
                    Text("Aucun échantillon valide dans cette fenêtre.").font(.system(size: 12)).foregroundStyle(style.secondary)
                } else {
                    Chart {
                        ForEach(curve.points) { point in
                            LineMark(x: .value("Temps relatif, s", point.timeSeconds), y: .value(unit(curve.unit), point.value),
                                     series: .value("Segment", point.segment))
                                .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.7))
                                .interpolationMethod(curve.interpolation == "step" ? .stepStart : .linear)
                            PointMark(x: .value("Temps relatif, s", point.timeSeconds), y: .value(unit(curve.unit), point.value))
                                .foregroundStyle(color).symbolSize(5)
                        }
                        if let time = study.selectedTime, domain.contains(time) {
                            RuleMark(x: .value("Instant sélectionné", time))
                                .foregroundStyle(style.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        }
                    }
                    .chartXScale(domain: domain).chartYScale(domain: FlightStudyPresentation.valueDomain(curve))
                    .chartXSelection(value: Binding(get: { study.selectedTime }, set: selectTime))
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 5)) {
                            AxisGridLine().foregroundStyle(style.border); AxisTick(); AxisValueLabel(anchor: .topLeading)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                            AxisGridLine().foregroundStyle(style.border); AxisTick(); AxisValueLabel(anchor: .trailing)
                        }
                    }
                    .chartLegend(.hidden).frame(height: 190)
                    .accessibilityLabel("\(FlightStudyPresentation.displayLabel(curve)), \(unit(curve.unit)), \(curve.points.count) échantillons affichés en segments distincts")
                    .accessibilityHint("Le tableau des échantillons et le curseur permettent aussi une consultation au clavier.")
                }
                HStack(alignment: .top) {
                    Text("\(curve.points.count) affichés · \(curve.validSampleCount ?? curve.originalSampleCount) valides · \(curve.segmentCount ?? Set(curve.points.map(\.segment)).count) segments")
                    Spacer()
                    Text("\(curve.rejectedSampleCount ?? 0) rejetés")
                }.font(.system(size: 10)).foregroundStyle(style.secondary)
                Text("Échelle verticale adaptée aux valeurs affichées · aucun seuil de panne appliqué.")
                    .font(.system(size: 10)).foregroundStyle(style.secondary)
                Text(FlightStudyPresentation.coverage(curve)).font(.system(size: 11))
                    .foregroundStyle(curve.completeWindow == false ? style.amber : style.secondary)
                if let time = study.selectedTime {
                    if let sample = FlightStudyPresentation.sample(at: time, in: curve) {
                        Text("Échantillon affiché : \(FlightStudyPresentation.formatted(sample, in: curve)) \(unit(curve.unit)) · t = \(FlightUIFormat.seconds(sample.timeSeconds)) · écart \(FlightUIFormat.seconds(abs(sample.timeSeconds - time)))")
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    } else {
                        Text("Aucun échantillon affiché proche de cet instant dans le même segment. Aucune valeur n’est interpolée.")
                            .font(.system(size: 11)).foregroundStyle(style.secondary)
                    }
                }
                if advancedMode, let conversion = curve.sourceConversion {
                    Text(conversion).font(.system(size: 10)).foregroundStyle(style.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private var context: some View {
        FlightPanel {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Text("Contexte au même instant").font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                if let time = study.selectedTime {
                    Text("t = \(displayTime(time))").font(.system(size: 12, design: .monospaced))
                    if log.track?.points.isEmpty == false {
                        FlightTrackMap(logs: [log], cursorPosition: position?.point,
                                       onSelectTime: { selectTime($0) })
                            .frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 10))
                        Text(position.map { "Échantillon GPS réel · écart \(FlightUIFormat.seconds($0.timeDifference)) · \($0.source)" }
                             ?? "Aucune position réelle à moins de 2 s, dans le même segment. Aucun repère n’est interpolé.")
                            .font(.system(size: 10)).foregroundStyle(style.secondary)
                    } else {
                        Label("Aucune trajectoire GPS disponible.", systemImage: "map")
                            .font(.system(size: 12)).foregroundStyle(style.secondary)
                    }
                    nearbyRecords(time)
                } else {
                    FlightEmptyState(symbol: "cursorarrow.rays", title: "Choisir un instant",
                                     detail: "Cliquez sur une courbe, utilisez le curseur ou saisissez un temps relatif pour lire le contexte enregistré.")
                }
                Divider()
                Text("Les courbes, messages et positions partagent le temps relatif du log. Une proximité temporelle n’établit pas une cause.")
                    .font(.system(size: 11)).foregroundStyle(style.secondary)
            }
        }
    }

    private func nearbyRecords(_ time: Double) -> some View {
        let messages = log.messages.filter { $0.timestampSeconds.isFinite && abs($0.timestampSeconds - time) <= 2 }
        let events = advancedMode ? (log.events ?? []).filter { $0.timeSeconds.map { $0.isFinite && abs($0 - time) <= 2 } ?? false } : []
        let untimed = advancedMode ? (log.events ?? []).filter { $0.timeSeconds == nil }.count : 0
        return VStack(alignment: .leading, spacing: 10) {
            Text(advancedMode ? "\(messages.count) messages · \(events.count) événements · ±2 s" : "\(messages.count) messages · ±2 s")
                .font(.system(size: 11, weight: .medium))
            if messages.isEmpty && events.isEmpty {
                Text(advancedMode ? "Aucun message ou événement horodaté dans cet intervalle." : "Aucun message dans cet intervalle.").font(.system(size: 11)).foregroundStyle(style.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(messages) { message in
                            Button { selectMessage(message) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                        Text("\(message.level) · t = \(displayTime(message.timestampSeconds))")
                                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(style.alertColor(message.level))
                                    if let motor = message.motor { MotorLabel(motor: motor, compact: true) }
                                    Text(message.text).font(.system(size: 11)).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                                .accessibilityLabel("Message \(message.level), \(FlightUIFormat.seconds(message.timestampSeconds)), \(message.identifiedText)")
                        }
                        ForEach(events) { event in
                            DisclosureGroup("Événement \(event.eventID.description) · \(event.timeSeconds.map(FlightUIFormat.seconds) ?? "temps absent")") {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(event.message ?? "Texte indisponible · événement brut conservé.")
                                    Text("Niveau \(event.level) · \(event.translationStatus ?? "traduction non renseignée")")
                                    Text("Arguments : \(event.argumentsHex)").font(.system(size: 10, design: .monospaced))
                                    Button("Sélectionner cet instant") { selectEvent(event) }
                                        .controlSize(.small)
                                        .disabled(FlightStudyPresentation.eventTime(event) == nil)
                                        .accessibilityLabel("Sélectionner l’événement \(event.eventID.description) à \(event.timeSeconds.map(FlightUIFormat.seconds) ?? "un temps inconnu")")
                                }.font(.system(size: 11)).textSelection(.enabled).padding(.top, 5)
                            }.font(.system(size: 11))
                        }
                    }
                }.frame(maxHeight: 250)
            }
            if untimed > 0 {
                Text("\(untimed) événements sans temps valide restent disponibles dans les données brutes et ne sont pas alignés ici.")
                    .font(.system(size: 10)).foregroundStyle(style.amber)
            }
        }
    }

    private var table: some View {
        FlightPanel {
            DisclosureGroup("Échantillons affichés · \(series.reduce(0) { $0 + $1.points.count }) valeurs", isExpanded: $showTable) {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        HStack { Text("Mesure").frame(width: 210, alignment: .leading); Text("Temps · s").frame(width: 118); Text("Valeur").frame(width: 115); Text("Unité").frame(width: 90); Text("Segment").frame(width: 65) }
                            .font(.system(size: 11, weight: .semibold)).padding(.vertical, 10)
                        ForEach(series) { curve in
                            ForEach(curve.points) { point in
                                Button { selectTime(point.timeSeconds) } label: {
                                    HStack {
                                        Text(FlightStudyPresentation.displayLabel(curve)).frame(width: 210, alignment: .leading)
                                        Text(curve.motor == nil ? FlightUIFormat.seconds(point.timeSeconds) : RPMFormat.seconds(point.timeSeconds)).frame(width: 118)
                                        Text(FlightStudyPresentation.formatted(point, in: curve)).frame(width: 115)
                                        Text(unit(curve.unit)).frame(width: 90)
                                        Text("\(point.segment)").frame(width: 65)
                                    }.font(.system(size: 11)).monospacedDigit().padding(.vertical, 8)
                                        .background(study.selectedTime == point.timeSeconds ? style.raised : .clear)
                                }.buttonStyle(.plain)
                                    .accessibilityLabel("\(FlightStudyPresentation.displayLabel(curve)), temps \(FlightUIFormat.seconds(point.timeSeconds)), valeur \(FlightStudyPresentation.formatted(point, in: curve)) \(unit(curve.unit)), segment \(point.segment). Sélectionner cet instant.")
                            }
                        }
                    }.textSelection(.enabled)
                }.frame(maxHeight: 340)
                Text("Ce tableau reprend tous les points dessinés. La réduction des séries et les données omises sont indiquées au-dessus de chaque courbe.")
                    .font(.system(size: 11)).foregroundStyle(style.secondary).padding(.top, 10)
            }.font(.system(size: 13, weight: .medium))
                .accessibilityIdentifier("analysis.samples-table")
        }
    }

    private func displayTime(_ time: Double) -> String {
        comparing || !study.timeline.traces.isEmpty ? RPMFormat.seconds(time) : FlightUIFormat.seconds(time)
    }
    private func unit(_ value: String) -> String { value.isEmpty || value == "unknown" ? "unité inconnue" : value }
    private func selectEvent(_ event: PX4Event) {
        guard let time = FlightStudyPresentation.eventTime(event) else { return }
        selectTime(time)
    }
    private func catalogueLabel(_ field: TelemetryField) -> String {
        let source = "\(field.topic)[\(field.instance)].\(field.field)"
        if let channel = channels.first(where: { $0.id == field.key }) {
            return "Régime · \(channel.label) · \(source) [tr/min]"
        }
        if RPMChannel.unverified(field) { return "Régime · voie non vérifiée · \(source) [tr/min]" }
        return "\(source) [\(unit(field.unit))]"
    }

    private func changeRecipe(_ name: String) {
        recipe = name
        activeEvent = nil; targetTime = nil
        if comparing {
            motors = MotorSelection(channels: channels, saved: study.lastMotors(logID: log.id))
            instance = motors.instance
        } else { instance = instances.first ?? 0 }
        load()
    }

    private func changeInstance(_ value: Int) {
        instance = value
        if comparing {
            motors = MotorSelection(channels: motorChannels, saved: nil)
            activeEvent = nil; targetTime = nil
        }
        load()
    }

    private func changeMotors(_ indices: Set<Int>) {
        guard !indices.isEmpty, indices.count <= 4, indices != motors.indices else { return }
        motors.indices = indices
        if let activeEvent, !indices.contains(activeEvent.index) { self.activeEvent = nil }
        // Unsubmitted text edits must not change the observed passage.
        if let current = study.displayedRequest { setWindow(current.timeFrom, current.timeTo) }
        load()
    }

    private func setWindow(_ lower: Double?, _ upper: Double?) {
        func bound(_ value: Double) -> String {
            if let integer = Int(exactly: value) { return String(integer) }
            return String(value)
        }
        windowFrom = lower.map(bound) ?? ""
        windowTo = upper.map(bound) ?? ""
    }

    private func zoom(span: Double) {
        let range = MotorTimeline.zoom(around: study.selectedTime, domain: domain, duration: log.durationSeconds, span: span)
        setZoomWindow(range)
        load()
    }

    private func setZoomWindow(_ range: ClosedRange<Double>) {
        // Relative ULog timestamps are integer microseconds. Avoid presenting
        // the binary floating point tail after adding/subtracting the span.
        setWindow((range.lowerBound * 1e6).rounded() / 1e6, (range.upperBound * 1e6).rounded() / 1e6)
    }

    private func restoreSelection() {
        recipe = "battery"; windowFrom = ""; windowTo = ""; restorationWarning = nil
        fieldKey = extractableFields.first?.key ?? ""
        instance = instances.first ?? 0
        pinned = study.selectedTime != nil; activeEvent = nil; targetTime = nil
        let request = study.lastRequest(logID: log.id)
        let target = study.motorTarget
        study.motorTarget = nil
        if let target, target.logID == log.id, channels.contains(where: { $0.id == target.channel.id }) {
            recipe = "rpm"
            motors = MotorSelection(channels: channels, saved: nil, target: target.channel)
            instance = motors.instance
            setWindow(request?.timeFrom, request?.timeTo)
            if let time = target.time, time.isFinite {
                targetTime = time; study.selectedTime = time; pinned = true
                let previous = MotorTimeline.domain(request: request, duration: log.durationSeconds)
                if !previous.contains(time) || previous.upperBound - previous.lowerBound > 120 {
                    let range = MotorTimeline.zoom(around: time, domain: previous, duration: log.durationSeconds, span: 60)
                    setZoomWindow(range)
                }
            }
            return
        }
        guard let request else { return }
        switch request.recipe {
        case .motorRPM(let indices):
            recipe = "rpm"
            motors = MotorSelection(channels: channels, saved: request)
            instance = motors.instance
            if study.selectedTime == nil, let focus = request.focusSeconds {
                study.selectedTime = focus
                targetTime = focus
                // Restore the reading without silently locking a new session.
                pinned = false
            }
            if instance != request.instance || motors.indices != Set(indices) {
                restorationWarning = "Certaines voies mémorisées sont absentes. Vérifiez la sélection disponible."
            }
        case .named(let savedRecipe):
            let available = FlightStudyPresentation.recipeFields(savedRecipe, catalogue: fields)
            guard available.contains(where: { $0.instance == request.instance }) ||
                    (available.isEmpty && request.instance == 0 && savedRecipe == "battery") else {
                restorationWarning = "La mesure ou l’instance mémorisée n’est pas disponible dans ce catalogue. La sélection par défaut est affichée."; return
            }
            recipe = savedRecipe; instance = request.instance
        case nil:
            guard advancedMode else { return }
            guard let field = extractableFields.first(where: { $0.topic == request.topic && $0.field == request.field && $0.instance == request.instance }) else {
                restorationWarning = "Le champ mémorisé n’est plus extractible dans ce catalogue. La sélection par défaut est affichée."; return
            }
            recipe = "custom"; fieldKey = field.key; instance = field.instance
        case .unsupported: return
        }
        setWindow(request.timeFrom, request.timeTo)
    }

    private func load(restoring: Bool = false) {
        do {
            let window = try FlightStudyPresentation.window(from: windowFrom, to: windowTo)
            var request = TelemetryRequest(recipe: recipe, instance: instance)
            if comparing {
                guard !motors.indices.isEmpty else { study.reset(); return }
                request = TelemetryRequest(motorIndices: Array(motors.indices), instance: instance)
                if let time = study.selectedTime, time >= (window.0 ?? 0), time <= (window.1 ?? log.durationSeconds) {
                    request.focusSeconds = time
                } else { activeEvent = nil; pinned = false }
            } else if recipe == "custom" {
                guard let field = extractableFields.first(where: { $0.key == fieldKey }) else {
                    study.reset(); inputError = "Aucun champ extractible sélectionné dans le catalogue."; return
                }
                request.recipe = nil; request.topic = field.topic; request.field = field.field; request.instance = field.instance
            }
            request.timeFrom = window.0; request.timeTo = window.1
            if !restoring { restorationWarning = nil }
            inputError = nil
            // Opening the tab must not overwrite an incompatible or hidden advanced preference.
            study.load(logID: log.id, request: request, persist: !restoring || (comparing && restorationWarning == nil))
            if !study.isLoading { settleMotorCursor() }
        } catch {
            study.reset()
            inputError = error.localizedDescription
        }
    }

    private func settleMotorCursor() {
        guard comparing, study.response?.logID == log.id else { return }
        let timeline = study.timeline
        if let targetTime {
            let event = timeline.events.first { $0.timeSeconds == targetTime || $0.messageSeconds == targetTime }
            activeEvent = event
            study.selectedTime = event.map { $0.sampleSeconds ?? $0.timeSeconds } ?? timeline.snapped(targetTime)
            self.targetTime = nil
        } else if study.selectedTime == nil {
            study.selectedTime = timeline.times.first
        } else if let activeEvent {
            self.activeEvent = timeline.events.first {
                $0.index == activeEvent.index && $0.kind == activeEvent.kind && $0.timeSeconds == activeEvent.timeSeconds
            }
        }
    }

    private func selectTime(_ time: Double?) {
        activeEvent = nil; pinned = time != nil
        study.selectedTime = study.timeline.traces.isEmpty ? time : time.map(study.timeline.snapped)
    }

    private func selectMessage(_ message: LogMessage) {
        let time = message.timestampSeconds
        guard comparing, let motor = message.motor, let event = study.timeline.events.first(where: {
            $0.index == motor.index && $0.node == motor.node &&
            ($0.messageSeconds == time || $0.timeSeconds == time)
        }) else { selectTime(time); return }
        activeEvent = event
        pinned = true
        study.selectedTime = event.sampleSeconds ?? event.timeSeconds
    }

    private func selectInputTime() {
        guard let value = FlightStudyPresentation.number(cursorInput), domain.contains(value) else {
            inputError = "Saisissez un temps fini entre \(FlightUIFormat.seconds(domain.lowerBound)) et \(FlightUIFormat.seconds(domain.upperBound))."; return
        }
        inputError = nil; selectTime(value)
    }
    private func chooseExport(html: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [html ? .html : .json]
        panel.nameFieldStringValue = FlightExportMetadata(log).filename(html: html, telemetry: true)
        panel.message = "Ce relevé conserve les points affichés et leur provenance. Les séries peuvent être réduites ; les échantillons originaux restent dans le fichier ULog."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        exportError = nil; exportNotice = nil
        Task {
            do {
                try await study.export(log: log, to: destination, html: html)
                exportNotice = "Relevé exporté : \(destination.lastPathComponent) · fichier ULog original inchangé."
            } catch is CancellationError { exportNotice = "Export annulé ; le fichier précédent est conservé." }
            catch { exportError = "Export impossible : \(error.localizedDescription)" }
        }
    }
}

enum FlightStudyPresentation {
    static func formatted(_ point: TelemetryPoint, in curve: TelemetrySeries) -> String {
        curve.motor == nil ? FlightUIFormat.value(point.value) : RPMFormat.value(point.value)
    }
    static func displayLabel(_ series: TelemetrySeries) -> String {
        let labels = ["battery_status.voltage_v": "Tension de la batterie",
                      "battery_status.current_a": "Courant de la batterie",
                      "battery_status.remaining": "Charge restante",
                      "battery_status.discharged_mah": "Capacité consommée",
                      "sensor_gps.fix_type": "Type de position GNSS",
                      "sensor_gps.satellites_used": "Satellites utilisés",
                      "sensor_gps.eph": "Incertitude horizontale",
                      "sensor_gps.epv": "Incertitude verticale",
                      "estimator_status.pos_test_ratio": "Ratio de test de position",
                      "estimator_status.vel_test_ratio": "Ratio de test de vitesse",
                      "estimator_status.hgt_test_ratio": "Ratio de test de hauteur",
                      "estimator_status.mag_test_ratio": "Ratio de test magnétique"]
        return labels["\(series.topic ?? "").\(series.field ?? "")"] ?? series.label
    }

    static func eventTime(_ event: PX4Event) -> Double? {
        guard let time = event.timeSeconds, time.isFinite, time >= 0 else { return nil }
        return time
    }
    /// Matches the extractor's version-one built-in recipes; timestamps and unrelated fields do not create a selectable instance.
    static func recipeFields(_ recipe: String, catalogue: [TelemetryField]) -> [TelemetryField] {
        let specification: (String, Set<String>)
        switch recipe {
        case "battery": specification = ("battery_status", ["voltage_v", "current_a", "remaining", "discharged_mah"])
        case "gnss": specification = ("sensor_gps", ["fix_type", "satellites_used", "eph", "epv"])
        case "ekf": specification = ("estimator_status", ["pos_test_ratio", "vel_test_ratio", "hgt_test_ratio", "mag_test_ratio"])
        default: return []
        }
        return catalogue.filter { $0.extractable && $0.topic == specification.0 && specification.1.contains($0.field) }
    }
    static func number(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value.isFinite else { return nil }; return value
    }
    static func window(from: String, to: String) throws -> (Double?, Double?) {
        let lowerEmpty = from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let upperEmpty = to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let lower = lowerEmpty ? nil : number(from), upper = upperEmpty ? nil : number(to)
        guard (lowerEmpty || lower != nil), (upperEmpty || upper != nil),
              lower == nil || upper == nil || lower! <= upper! else {
            throw AnalysisError.engine("Fenêtre invalide : utilisez des secondes finies et un début inférieur ou égal à la fin.")
        }
        return (lower, upper)
    }
    static func timeDomain(_ series: [TelemetrySeries]) -> ClosedRange<Double> {
        let times = series.flatMap(\.points).map(\.timeSeconds).filter(\.isFinite)
        guard let lower = times.min(), let upper = times.max() else { return 0...1 }
        return lower == upper ? (lower - 0.5)...(upper + 0.5) : lower...upper
    }
    static func valueDomain(_ series: TelemetrySeries) -> ClosedRange<Double> {
        let values = series.points.map(\.value).filter(\.isFinite)
        guard let lower = values.min(), let upper = values.max() else { return 0...1 }
        let padding = max((upper - lower) * 0.06, max(max(abs(lower), abs(upper)), 1) * 0.0001)
        let paddedLower = lower - padding, paddedUpper = upper + padding
        if paddedLower.isFinite && paddedUpper.isFinite && paddedLower < paddedUpper { return paddedLower...paddedUpper }
        if lower < upper { return lower...upper }
        let before = lower.nextDown, after = lower.nextUp
        return (before.isFinite ? before : lower)...(after.isFinite ? after : lower)
    }
    static func coverage(_ series: TelemetrySeries) -> String {
        let omitted = (series.omittedSegmentCount ?? 0) + (series.omittedTransitionCount ?? 0) + (series.omittedExtremaCount ?? 0)
        if omitted > 0 {
            return "Budget de dessin : \(series.omittedSegmentCount ?? 0) segments, \(series.omittedTransitionCount ?? 0) transitions et \(series.omittedExtremaCount ?? 0) extrema omis. Les lacunes restent séparées."
        }
        if series.completeWindow == false {
            return "Couverture partielle : \(series.rejectedSampleCount ?? 0) échantillons rejetés, \(series.longGapCount ?? 0) longues lacunes et \(series.timeReversalCount ?? 0) inversions de temps signalés. Les segments restent séparés."
        }
        guard let valid = series.validSampleCount, series.completeWindow != nil else {
            return "Couverture non renseignée pour cette série. Les points dessinés restent des échantillons enregistrés."
        }
        if series.points.count < valid {
            return "Série réduite pour l’affichage ; extrema et transitions conservés dans le budget disponible. Les lacunes restent séparées."
        }
        return "Tous les échantillons valides de cette fenêtre sont affichés. Les lacunes restent séparées."
    }
    static func sample(at time: Double, in series: TelemetrySeries) -> TelemetryPoint? {
        guard time.isFinite else { return nil }
        if series.motor != nil {
            let matches = series.points.filter { $0.timeSeconds == time }
            return matches.count == 1 ? matches[0] : nil
        }
        return Dictionary(grouping: series.points, by: \.segment).values.compactMap { points -> TelemetryPoint? in
            guard let first = points.first, let last = points.last,
                  time >= first.timeSeconds, time <= last.timeSeconds,
                  let nearest = points.min(by: { abs($0.timeSeconds - time) < abs($1.timeSeconds - time) }),
                  abs(nearest.timeSeconds - time) <= 2 else { return nil }
            return nearest
        }.min { abs($0.timeSeconds - time) < abs($1.timeSeconds - time) }
    }
}
