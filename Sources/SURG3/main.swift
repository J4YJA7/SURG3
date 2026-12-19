import SwiftUI
import IOKit
import IOKit.ps
import Foundation
import Charts
import AppKit

// MARK: - Theme

enum Theme {
    static let bg = Color(red: 0.047, green: 0.063, blue: 0.071)           // #0C1012
    static let panel = Color.white.opacity(0.025)
    static let border = Color.white.opacity(0.08)
    static let borderStrong = Color.white.opacity(0.14)
    static let text = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.58)
    static let tertiary = Color.white.opacity(0.38)
    static let accent = Color(red: 0.369, green: 0.949, blue: 0.839)       // #5EF2D6
    static let accentSoft = Color(red: 0.369, green: 0.949, blue: 0.839).opacity(0.16)
    static let danger = Color(red: 1.0, green: 0.45, blue: 0.45)

    static let radiusSmall: CGFloat = 8
    static let radiusMedium: CGFloat = 12
    static let radiusLarge: CGFloat = 16
}

// MARK: - Model

struct BatteryReading {
    var isCharging: Bool = false
    var externalConnected: Bool = false
    var fullyCharged: Bool = false
    var currentCapacity: Int = 0
    var maxCapacity: Int = 100
    var rawCurrentCapacity: Int? = nil
    var rawMaxCapacity: Int? = nil
    var designCapacity: Int? = nil
    var nominalChargeCapacity: Int? = nil
    var voltageMV: Int = 0
    var instantAmperageMA: Int = 0
    var avgTimeToEmptyMin: Int? = nil
    var avgTimeToFullMin: Int? = nil
    var temperatureDeciC: Int? = nil
    var cycleCount: Int? = nil
    var adapterWatts: Int? = nil
    var adapterVoltage: Int? = nil
    var adapterAmperage: Int? = nil
    var adapterName: String? = nil
    var adapterSource: String? = nil
    var timestamp: Date = Date()
    var powerSource: String = "Battery"

    var watts: Double {
        Double(voltageMV) * Double(instantAmperageMA) / 1_000_000.0
    }

    var chargingActive: Bool {
        if fullyCharged { return false }
        if isCharging { return true }
        return externalConnected && instantAmperageMA > 0
    }

    var statusLabel: String {
        if fullyCharged { return "Fully charged" }
        if chargingActive { return "Charging" }
        if externalConnected { return "Plugged in, not charging" }
        return "On battery"
    }

    var batteryHealthPercent: Int? {
        guard let rawMax = rawMaxCapacity, let design = designCapacity, design > 0 else { return nil }
        return Int((Double(rawMax) / Double(design)) * 100.0)
    }

    var timeToEightyMin: Int? {
        guard chargingActive, let rawCur = rawCurrentCapacity, let rawMax = rawMaxCapacity, rawMax > 0 else { return nil }
        let target = Int(Double(rawMax) * 0.80)
        if rawCur >= target { return 0 }
        let deltaMah = target - rawCur
        let amps = Double(instantAmperageMA) / 1000.0
        guard amps > 0.05 else { return nil }
        let hours = Double(deltaMah) / (amps * 1000.0)
        return max(1, Int(hours * 60.0))
    }

    var protocolLabel: String {
        if let name = adapterName, !name.isEmpty { return name }
        if let src = adapterSource, !src.isEmpty { return src }
        if externalConnected {
            if let w = adapterWatts, w > 0 { return "USB-C Power Adapter (\(w)W)" }
            return "External Power"
        }
        return "Battery Power"
    }
}

final class BatteryReader {
    static func read() -> BatteryReading? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        let result = IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0)
        guard result == KERN_SUCCESS, let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        var r = BatteryReading()
        r.timestamp = Date()
        r.isCharging = props["IsCharging"] as? Bool ?? false
        r.externalConnected = props["ExternalConnected"] as? Bool ?? false
        r.fullyCharged = props["FullyCharged"] as? Bool ?? false
        r.currentCapacity = intValue(props["CurrentCapacity"]) ?? 0
        r.maxCapacity = intValue(props["MaxCapacity"]) ?? 100
        r.voltageMV = intValue(props["Voltage"]) ?? intValue(props["AppleRawBatteryVoltage"]) ?? 0
        r.instantAmperageMA = signedIntValue(props["InstantAmperage"]) ?? signedIntValue(props["Amperage"]) ?? 0
        r.cycleCount = intValue(props["CycleCount"])

        // Temperature can appear under different keys/units across models.
        if let t = intValue(props["Temperature"]) {
            r.temperatureDeciC = normalizeTemperature(raw: t)
        } else if let t = intValue(props["VirtualTemperature"]) {
            r.temperatureDeciC = normalizeTemperature(raw: t)
        }

        if let bd = props["BatteryData"] as? [String: Any] {
            r.rawCurrentCapacity = intValue(bd["AppleRawCurrentCapacity"]) ?? intValue(bd["RemainingCapacity"])
            r.rawMaxCapacity = intValue(bd["AppleRawMaxCapacity"]) ?? intValue(bd["NominalChargeCapacity"]) ?? intValue(bd["FullChargeCapacity"])
            r.nominalChargeCapacity = intValue(bd["NominalChargeCapacity"])
            r.designCapacity = intValue(bd["DesignCapacity"])
            if let tte = intValue(bd["AvgTimeToEmpty"]), tte > 0, tte < 65535 { r.avgTimeToEmptyMin = tte }
        }

        if let ttf = intValue(props["AvgTimeToFull"]), ttf > 0, ttf < 65535 {
            r.avgTimeToFullMin = ttf
        }
        if r.avgTimeToEmptyMin == nil {
            if let tte = intValue(props["AvgTimeToEmpty"]), tte > 0, tte < 65535 {
                r.avgTimeToEmptyMin = tte
            }
        }

        // Adapter details: prefer AppleSmartBattery, then IOKit power-source adapter details.
        if let adapter = props["AdapterDetails"] as? [String: Any] {
            applyAdapter(from: adapter, to: &r)
        } else if let adapters = props["AppleRawAdapterDetails"] as? [[String: Any]], let first = adapters.first {
            applyAdapter(from: first, to: &r)
        }
        if r.adapterWatts == nil || r.adapterName == nil {
            if let ext = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
                if r.adapterWatts == nil { r.adapterWatts = intValue(ext[kIOPSPowerAdapterWattsKey as String]) }
                if r.adapterVoltage == nil { r.adapterVoltage = intValue(ext["AdapterVoltage"]) ?? intValue(ext[kIOPSVoltageKey as String]) }
                if r.adapterAmperage == nil { r.adapterAmperage = intValue(ext["Current"]) ?? intValue(ext[kIOPSCurrentKey as String]) }
                if r.adapterName == nil {
                    if let name = ext["Name"] as? String, !name.isEmpty { r.adapterName = name }
                }
                if r.adapterSource == nil, let src = ext["AdapterSource"] as? String, !src.isEmpty { r.adapterSource = src }
            }
        }

        // Fallback: estimate adapter wattage from negotiated voltage/current when reported.
        if r.adapterWatts == nil, let v = r.adapterVoltage, let a = r.adapterAmperage, v > 0, a > 0 {
            let watts = (Double(v) * Double(a)) / 1000.0
            if watts > 0 && watts < 500 { r.adapterWatts = Int(round(watts)) }
        }

        r.powerSource = r.externalConnected ? "AC Power" : "Battery"
        return r
    }

    private static func applyAdapter(from adapter: [String: Any], to r: inout BatteryReading) {
        r.adapterWatts = intValue(adapter["Watts"]) ?? r.adapterWatts
        r.adapterVoltage = intValue(adapter["AdapterVoltage"]) ?? intValue(adapter["Voltage"]) ?? r.adapterVoltage
        r.adapterAmperage = intValue(adapter["Current"]) ?? intValue(adapter["Amperage"]) ?? r.adapterAmperage
        if let name = adapter["Name"] as? String, !name.isEmpty { r.adapterName = name }
        if let desc = adapter["Description"] as? String, !desc.isEmpty, r.adapterName == nil { r.adapterName = desc }
    }

    private static func normalizeTemperature(raw: Int) -> Int {
        // Common formats: deci-Celsius (305 => 30.5C) or centi-Celsius (3050 => 30.5C).
        if raw > 1000 { return Int(round(Double(raw) / 10.0)) }
        return raw
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? Int { return n }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    private static func signedIntValue(_ any: Any?) -> Int? {
        if let n = any as? Int { return n }
        if let n = any as? NSNumber { return Int(n.int64Value) }
        return nil
    }
}

struct HistoryPoint: Identifiable {
    let id = UUID()
    let time: Date
    let watts: Double        // magnitude for chart
    let signedWatts: Double  // + charging into battery, - discharging
    let onBattery: Bool
}

struct TelemetrySnapshot {
    let watts: Double
    let volts: Double
    let amps: Double
}

struct ChargeSession: Identifiable {
    let id = UUID()
    let start: Date
    var end: Date
    var startPercent: Int
    var endPercent: Int
    var samples: Int = 0
    var peakWatts: Double = 0
    var totalWattSeconds: Double = 0
    var adapterWatts: Int? = nil
    var adapterName: String? = nil

    var durationSec: Double { max(0, end.timeIntervalSince(start)) }
    var avgWatts: Double { durationSec > 0 ? totalWattSeconds / durationSec : 0 }
    var energyWh: Double { totalWattSeconds / 3600.0 }
    var isActive: Bool { end == start || samples == 0 ? false : false } // computed externally
}

enum AppTab: String, CaseIterable, Identifiable {
    case live = "Live"
    case sessions = "Sessions"
    case hardware = "Hardware"
    var id: String { rawValue }
}

final class BatteryModel: ObservableObject {
    @Published var reading: BatteryReading? = nil
    @Published var history: [HistoryPoint] = []
    @Published var sessions: [ChargeSession] = []
    @Published var lastUpdated: Date? = nil
    @Published var error: String? = nil
    @Published var selectedTab: AppTab = .live
    @Published var selectedRangeMinutes: Int = 15

    // Smoothed display values for stable, readable telemetry.
    @Published var displayWatts: Double = 0
    @Published var displayVolts: Double = 0
    @Published var displayAmps: Double = 0

    private var timer: Timer?
    private var sampleBuffer: [TelemetrySnapshot] = []
    private let sampleWindow = 5
    private let maxHistory = 3600 // 60 minutes at 1s
    private var activeSessionIndex: Int? = nil
    private var lastSampleTime: Date? = nil

    func start() {
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        // .common keeps updates flowing during UI interaction; 1s improves responsiveness/accuracy.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard let r = BatteryReader.read() else {
            self.error = "Could not read battery data from IOKit."
            return
        }

        let now = r.timestamp
        let dt = max(0, min(5.0, now.timeIntervalSince(lastSampleTime ?? now)))
        lastSampleTime = now

        self.reading = r
        self.lastUpdated = now
        self.error = nil

        let snapshot = TelemetrySnapshot(
            watts: r.watts,
            volts: Double(r.voltageMV) / 1000.0,
            amps: Double(r.instantAmperageMA) / 1000.0
        )
        sampleBuffer.append(snapshot)
        if sampleBuffer.count > sampleWindow { sampleBuffer.removeFirst(sampleBuffer.count - sampleWindow) }

        // Median filter reduces IOKit jitter while keeping readings accurate.
        displayWatts = median(sampleBuffer.map { $0.watts })
        displayVolts = median(sampleBuffer.map { $0.volts })
        displayAmps  = median(sampleBuffer.map { $0.amps })

        let point = HistoryPoint(
            time: now,
            watts: max(0, abs(displayWatts)),
            signedWatts: displayWatts,
            onBattery: !r.externalConnected
        )
        history.append(point)
        if history.count > maxHistory { history.removeFirst(history.count - maxHistory) }

        updateSession(with: r, at: now, dt: dt)
    }

    private func updateSession(with r: BatteryReading, at time: Date, dt: TimeInterval) {
        let isActiveCharging = r.chargingActive
        if isActiveCharging {
            if let idx = activeSessionIndex, sessions.indices.contains(idx) {
                sessions[idx].end = time
                sessions[idx].endPercent = r.currentCapacity
                sessions[idx].samples += 1
                sessions[idx].peakWatts = max(sessions[idx].peakWatts, max(0, displayWatts))
                sessions[idx].totalWattSeconds += max(0, displayWatts) * dt
                sessions[idx].adapterWatts = r.adapterWatts ?? sessions[idx].adapterWatts
                sessions[idx].adapterName = r.adapterName ?? sessions[idx].adapterName
            } else {
                var s = ChargeSession(
                    start: time,
                    end: time,
                    startPercent: r.currentCapacity,
                    endPercent: r.currentCapacity,
                    samples: 1,
                    peakWatts: max(0, displayWatts),
                    totalWattSeconds: 0,
                    adapterWatts: r.adapterWatts,
                    adapterName: r.adapterName
                )
                s.totalWattSeconds = max(0, displayWatts) * dt
                sessions.insert(s, at: 0)
                activeSessionIndex = 0
                // keep list bounded
                if sessions.count > 20 { sessions = Array(sessions.prefix(20)) }
            }
        } else {
            if let idx = activeSessionIndex, sessions.indices.contains(idx) {
                sessions[idx].end = time
                sessions[idx].endPercent = r.currentCapacity
            }
            activeSessionIndex = nil
        }
    }

    var activeSession: ChargeSession? {
        guard let idx = activeSessionIndex, sessions.indices.contains(idx) else { return nil }
        return sessions[idx]
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    func visibleHistory(minutes: Int) -> [HistoryPoint] {
        let cutoff = Date().addingTimeInterval(TimeInterval(-minutes * 60))
        let filtered = history.filter { $0.time >= cutoff }
        return filtered.isEmpty ? Array(history.suffix(30)) : filtered
    }

    deinit { timer?.invalidate() }
}

// MARK: - Main View

final class PlugTransitionState: ObservableObject {
    @Published var lastExternalConnected: Bool? = nil
    @Published var transition: ContentView.PlugTransition = .none
    @Published var eventID: Int = 0

    // Drives the wattage-number morph.
    @Published var numberOpacity: Double = 1
    @Published var labelOpacity: Double = 1
    @Published var iconOpacity: Double = 0
    @Published var iconScale: CGFloat = 0.55
    @Published var ringScale: CGFloat = 0.6
    @Published var ringOpacity: Double = 0

    func handle(_ newValue: Bool?) {
        guard let newValue else { return }
        if let last = lastExternalConnected, last != newValue {
            let nextID = eventID + 1
            eventID = nextID
            transition = newValue ? .pluggedIn : .pluggedOut

            numberOpacity = 1
            labelOpacity = 1
            iconOpacity = 0
            iconScale = 0.55
            ringScale = 0.6
            ringOpacity = 0

            // Pop in: number + label clear out, icon springs up, ring blooms.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.eventID == nextID else { return }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.68)) {
                    self.iconOpacity = 1
                    self.iconScale = 1.18
                    self.numberOpacity = 0
                    self.labelOpacity = 0
                    self.ringScale = 1.05
                    self.ringOpacity = 0.65
                }
            }

            // Settle: icon eases to rest while the ring keeps expanding/fading.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
                guard let self, self.eventID == nextID else { return }
                withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                    self.iconScale = 1.0
                }
                withAnimation(.easeOut(duration: 0.45)) {
                    self.ringScale = 1.32
                    self.ringOpacity = 0.24
                }
            }

            // Fade the icon/ring away first — number and label stay hidden.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) { [weak self] in
                guard let self, self.eventID == nextID else { return }
                withAnimation(.easeInOut(duration: 0.28)) {
                    self.iconOpacity = 0
                    self.iconScale = 0.88
                    self.ringOpacity = 0
                }
            }

            // Only once the morph is fully gone, bring the readout back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
                guard let self, self.eventID == nextID else { return }
                self.transition = .none
                self.iconScale = 0.55
                self.ringScale = 0.6
                withAnimation(.easeInOut(duration: 0.18)) {
                    self.numberOpacity = 1
                    self.labelOpacity = 1
                }
            }
        }
        lastExternalConnected = newValue
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: BatteryModel
    @StateObject private var plugState = PlugTransitionState()
    @Namespace private var segmentedNamespace

    enum PlugTransition: Equatable {
        case none
        case pluggedIn
        case pluggedOut
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            if let r = model.reading {
                VStack(spacing: 0) {
                    topBar(r)
                    Divider().overlay(Theme.border)
                    mainContent(r)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.bg))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: Color.black.opacity(0.35), radius: 24, y: 12)
            } else {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.accent)
                    Text(model.error ?? "Reading battery telemetry…")
                        .font(.system(size: 13, weight: .medium, design: .default))
                        .foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.bg))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .frame(minWidth: 940, minHeight: 600)
        .animation(.spring(response: 0.6, dampingFraction: 0.86), value: plugState.transition)
        .onChange(of: model.reading?.externalConnected) { newValue in
            plugState.handle(newValue)
        }
    }

    private func topBar(_ r: BatteryReading) -> some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                BoltMark(color: glyphColor(r))
                    .frame(width: 14, height: 18)
                    .shadow(color: glyphColor(r).opacity(r.externalConnected ? 0.35 : 0.12), radius: r.externalConnected ? 6 : 2)
                    .animation(.easeInOut(duration: 0.3), value: r.externalConnected)
                Text("SURG3")
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(Theme.text)
            }

            Spacer()

            segmentedTabs

            Spacer()

            statusPill(r)
        }
        .padding(.leading, 76)
        .padding(.trailing, 22)
        .padding(.vertical, 14)
        .background(Theme.bg)
    }

    private var segmentedTabs: some View {
        HStack(spacing: 2) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        model.selectedTab = tab
                    }
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.selectedTab == tab ? Theme.accent : Theme.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            ZStack {
                                if model.selectedTab == tab {
                                    Capsule()
                                        .fill(Theme.accent.opacity(0.14))
                                        .overlay(Capsule().stroke(Theme.accent.opacity(0.35), lineWidth: 1))
                                        .matchedGeometryEffect(id: "tab-selection", in: segmentedNamespace)
                                }
                            }
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
        .frame(width: 260)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.selectedTab)
    }

    @ViewBuilder
    private func mainContent(_ r: BatteryReading) -> some View {
        ZStack(alignment: .topLeading) {
            Group {
                switch model.selectedTab {
                case .live:
                    HStack(alignment: .top, spacing: 0) {
                        leftColumn(r)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Rectangle().fill(Theme.border).frame(width: 1)
                        rightColumn(r)
                            .frame(width: 360)
                            .frame(maxHeight: .infinity, alignment: .topLeading)
                    }
                case .sessions:
                    sessionsView(r)
                case .hardware:
                    hardwareView(r)
                }
            }
            .id(model.selectedTab)
            .transition(.opacity.combined(with: .scale(scale: 0.99)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeInOut(duration: 0.22), value: model.selectedTab)
    }

    private func statusPill(_ r: BatteryReading) -> some View {
        HStack(spacing: 10) {
            PowerStateIcon(connected: r.externalConnected)
            Text(statusPillText(r))
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(r.externalConnected ? Theme.text : Theme.secondary)
                .tracking(0.2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(Theme.border, lineWidth: 1)
        )
        .shadow(color: (r.externalConnected ? Theme.accent : .clear).opacity(0.10), radius: 10, y: 2)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: r.externalConnected)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: r.chargingActive)
    }

    private func statusPillText(_ r: BatteryReading) -> String {
        if r.externalConnected {
            let proto = r.adapterWatts != nil ? "USB-C PD" : "AC POWER"
            return "LIVE · \(proto)"
        }
        return "LIVE · BATTERY"
    }

    private func glyphColor(_ r: BatteryReading) -> Color {
        if r.externalConnected { return Theme.accent }
        return Color(red: 1.0, green: 0.72, blue: 0.32)
    }

    private func wattageMorphColor(_ mode: ContentView.PlugTransition) -> Color {
        switch mode {
        case .pluggedIn: return Theme.accent
        case .pluggedOut: return Color(red: 1.0, green: 0.72, blue: 0.32)
        case .none: return .clear
        }
    }

    // MARK: Left

    private func leftColumn(_ r: BatteryReading) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("LIVE TELEMETRY")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.tertiary)
                    .tracking(1.2)
                Text(r.statusLabel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 28)
            .padding(.top, 26)

            Spacer(minLength: 6)

            heroGauge(r)
                .padding(.horizontal, 24)

            Spacer(minLength: 10)

            metricGrid(r)
                .padding(.horizontal, 28)
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func heroGauge(_ r: BatteryReading) -> some View {
        VStack(spacing: 0) {
            ZStack {
                PowerStateAura(mode: powerMode(r))
                    .scaleEffect(1.18)
                    .frame(width: 400, height: 262)

                ArcGauge(progress: gaugeProgress(r), color: gaugeColor(r))
                    .frame(width: 380, height: 262)

                VStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(formattedWatts(abs(model.displayWatts)))
                            .font(.system(size: 74, weight: .semibold, design: .default))
                            .monospacedDigit()
                            .foregroundStyle(Theme.text)
                            .contentTransition(.numericText())
                        Text("W")
                            .font(.system(size: 22, weight: .medium, design: .default))
                            .foregroundStyle(Theme.secondary)
                            .offset(y: -4)
                    }
                    .opacity(plugState.numberOpacity)
                    .overlay(
                        ZStack {
                            if plugState.transition != .none {
                                let tint = wattageMorphColor(plugState.transition)

                                Circle()
                                    .stroke(tint.opacity(0.42), lineWidth: 1.6)
                                    .frame(width: 112, height: 112)
                                    .scaleEffect(plugState.ringScale)
                                    .opacity(plugState.ringOpacity)

                                Circle()
                                    .stroke(tint.opacity(0.18), lineWidth: 1)
                                    .frame(width: 136, height: 136)
                                    .scaleEffect(plugState.ringScale * 1.08)
                                    .opacity(plugState.ringOpacity * 0.55)

                                Image(systemName: plugState.transition == .pluggedIn ? "bolt.fill" : "battery.100")
                                    .font(.system(size: 54, weight: .semibold))
                                    .foregroundStyle(tint)
                                    .scaleEffect(plugState.iconScale)
                                    .opacity(plugState.iconOpacity)
                                    .shadow(color: tint.opacity(0.85), radius: 14)
                            }
                        }
                        .frame(width: 190, height: 108)
                        .allowsHitTesting(false)
                        .id(plugState.eventID)
                    )
                    if let label = heroLabel(r) {
                        Text(label)
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(2.4)
                            .foregroundStyle(Theme.tertiary)
                            .opacity(plugState.labelOpacity)
                    } else {
                        Color.clear.frame(height: 12)
                    }
                }
                .offset(y: -2)
            }
            .frame(maxWidth: .infinity)
            .animation(.spring(response: 0.55, dampingFraction: 0.88), value: r.externalConnected)
            .animation(.spring(response: 0.55, dampingFraction: 0.88), value: r.chargingActive)

            HStack {
                Label(directionLabel(r), systemImage: directionIcon(r))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.secondary)
                Spacer()
                Text(String(format: "%@%.2f W signed", model.displayWatts >= 0 ? "+" : "", model.displayWatts))
                    .font(.system(size: 12, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
    }

    private func powerMode(_ r: BatteryReading) -> PowerStateAura.PowerMode {
        if r.chargingActive { return .charging }
        if r.externalConnected { return .pluggedIdle }
        return .onBattery
    }

    private func gaugeProgress(_ r: BatteryReading) -> Double {
        let reference = max(Double(r.adapterWatts ?? 96), 30.0)
        return min(abs(model.displayWatts) / reference, 1.0)
    }

    private func gaugeColor(_ r: BatteryReading) -> Color {
        if r.chargingActive { return Theme.accent }
        if r.externalConnected { return Color.white.opacity(0.55) }
        return Color(red: 1.0, green: 0.72, blue: 0.32)
    }

    private func heroLabel(_ r: BatteryReading) -> String? {
        if r.chargingActive { return "CHARGE RATE" }
        if r.externalConnected { return "ADAPTER POWER" }
        return "BATTERY DRAW"
    }

    private func metricGrid(_ r: BatteryReading) -> some View {
        HStack(spacing: 0) {
            metricCell(
                title: "VOLTAGE",
                value: String(format: "%.2f", model.displayVolts),
                unit: "V"
            )
            metricDivider
            metricCell(
                title: "CURRENT",
                value: String(format: "%.2f", abs(model.displayAmps)),
                unit: "A"
            )
            metricDivider
            metricCell(
                title: "TEMP",
                value: temperatureString(r),
                unit: "°C"
            )
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
    }

    private func metricCell(title: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(1.2)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 28, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
                Text(unit)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
    }

    private var metricDivider: some View {
        Rectangle().fill(Theme.border).frame(width: 1, height: 54)
    }

    // MARK: Right

    private func rightColumn(_ r: BatteryReading) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            chartPanel(r)
            Divider().overlay(Theme.border)
            specPanel(r)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func chartPanel(_ r: BatteryReading) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.externalConnected ? "POWER PROFILE" : "BATTERY USAGE")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .tracking(1.2)
                    Text("Last \(model.selectedRangeMinutes) minutes")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                rangePicker
            }

            let points = model.visibleHistory(minutes: model.selectedRangeMinutes)
            if points.count < 2 {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.panel)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.border, lineWidth: 1)
                    )
                    .frame(height: 170)
                    .overlay(
                        Text("Collecting samples…")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                    )
            } else {
                WattChart(points: points)
                    .frame(height: 170)
            }

            HStack {
                let values = points.map { $0.watts }
                statLabel("AVG", String(format: "%.1f W", average(values)))
                Spacer()
                statLabel("PEAK", String(format: "%.1f W", values.max() ?? 0))
                Spacer()
                statLabel("NOW", String(format: "%.1f W", abs(model.displayWatts)))
            }
        }
        .padding(22)
    }

    private var rangePicker: some View {
        HStack(spacing: 2) {
            rangeButton(15)
            rangeButton(60)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.border, lineWidth: 1))
    }

    private func rangeButton(_ minutes: Int) -> some View {
        Button(action: { model.selectedRangeMinutes = minutes }) {
            Text("\(minutes)m")
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(model.selectedRangeMinutes == minutes ? Theme.text : Theme.tertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(model.selectedRangeMinutes == minutes ? Color.white.opacity(0.08) : .clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func statLabel(_ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(0.8)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.secondary)
        }
    }

    private func specPanel(_ r: BatteryReading) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("BATTERY & POWER")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(1.2)

            VStack(spacing: 0) {
                specRow("Power source", r.externalConnected ? "AC power" : "Battery")
                specDivider
                specRow("Battery usage", String(format: "%.1f W", abs(model.displayWatts)), valueColor: r.externalConnected ? Theme.text : Theme.accent)
                specDivider
                specRow("Battery level", "\(r.currentCapacity)%")
                specDivider
                specRow("Time remaining", r.avgTimeToEmptyMin.map { formatMinutes($0) } ?? (r.externalConnected ? "On AC power" : "Calculating…"))
                specDivider
                specRow("Est. to 80%", etaString(r))
                specDivider
                specRow("Adapter rating", r.adapterWatts.map { "\($0) W" } ?? (r.externalConnected ? "Not reported" : "—"))
                specDivider
                specRow("Battery health", healthString(r))
                specDivider
                specRow("Charge state", r.chargingActive ? "Active" : "Inactive", valueColor: r.chargingActive ? Theme.accent : Theme.secondary)
            }
        }
        .padding(22)
    }

    private func specRow(_ label: String, _ value: String, valueColor: Color = Theme.text) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Theme.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 10)
    }

    private var specDivider: some View {
        Rectangle().fill(Theme.border).frame(height: 1)
    }

    // MARK: Helpers

    private func formattedWatts(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private func directionLabel(_ r: BatteryReading) -> String {
        if r.watts > 0.2 { return "Power flowing in" }
        if r.watts < -0.2 { return "Power flowing out" }
        if r.externalConnected { return "Connected, idle" }
        return "On battery"
    }

    private func directionIcon(_ r: BatteryReading) -> String {
        if r.watts > 0.2 { return "arrow.down.right" }
        if r.watts < -0.2 { return "arrow.up.right" }
        return "minus"
    }

    private func temperatureString(_ r: BatteryReading) -> String {
        guard let t = r.temperatureDeciC else { return "—" }
        return String(format: "%.1f", Double(t) / 10.0)
    }

    private func healthString(_ r: BatteryReading) -> String {
        if let h = r.batteryHealthPercent, let cycles = r.cycleCount {
            return "\(h)% (\(cycles) cycles)"
        }
        if let h = r.batteryHealthPercent { return "\(h)%" }
        if let cycles = r.cycleCount { return "\(cycles) cycles" }
        return "—"
    }

    private func etaString(_ r: BatteryReading) -> String {
        if let mins = r.timeToEightyMin {
            if mins == 0 { return "At or above 80%" }
            return formatMinutes(mins)
        }
        if r.fullyCharged { return "Fully charged" }
        if r.chargingActive { return "Calculating…" }
        if !r.externalConnected { return "On battery" }
        return "Not charging"
    }

    private func formatMinutes(_ mins: Int) -> String {
        let h = mins / 60
        let m = mins % 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    private func average(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    // MARK: Sessions

    private func sessionsView(_ r: BatteryReading) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CHARGING SESSIONS")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .tracking(1.2)
                    Text("Measured from live telemetry (1s sampling)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                Button(action: exportSessionsCSV) {
                    Text("Export CSV")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(model.sessions.isEmpty)
                .opacity(model.sessions.isEmpty ? 0.5 : 1)
            }
            .padding(24)

            Divider().overlay(Theme.border)

            if let active = model.activeSession {
                activeSessionBanner(active, reading: r)
                Divider().overlay(Theme.border)
            }

            if model.sessions.isEmpty {
                VStack(spacing: 10) {
                    Text("No charging sessions recorded yet")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                    Text("Connect power and charging will be logged automatically.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(40)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(model.sessions.enumerated()), id: \.element.id) { idx, s in
                            sessionRow(s, isActive: model.activeSession?.id == s.id)
                            if idx < model.sessions.count - 1 {
                                Divider().overlay(Theme.border).padding(.leading, 24)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func activeSessionBanner(_ s: ChargeSession, reading r: BatteryReading) -> some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                    Text("ACTIVE SESSION")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .tracking(1.1)
                }
                Text(sessionDurationString(s))
                    .font(.system(size: 24, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
            }
            Spacer()
            sessionStat("AVG", String(format: "%.1f W", s.avgWatts))
            sessionStat("PEAK", String(format: "%.1f W", s.peakWatts))
            sessionStat("ENERGY", String(format: "%.2f Wh", s.energyWh))
            sessionStat("GAIN", "\(s.startPercent)% → \(s.endPercent)%")
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.border, lineWidth: 1))
    }

    private func sessionRow(_ s: ChargeSession, isActive: Bool) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(s.start.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text)
                    if isActive {
                        Text("ACTIVE")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.accentSoft))
                    }
                }
                Text(sessionDetailLine(s))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.tertiary)
            }
            Spacer()
            sessionStat("DURATION", sessionDurationString(s))
            sessionStat("AVG", String(format: "%.1f W", s.avgWatts))
            sessionStat("PEAK", String(format: "%.1f W", s.peakWatts))
            sessionStat("ENERGY", String(format: "%.2f Wh", s.energyWh))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func sessionStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(0.8)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.secondary)
        }
        .frame(minWidth: 72, alignment: .trailing)
    }

    private func sessionDetailLine(_ s: ChargeSession) -> String {
        var parts: [String] = []
        parts.append("\(s.startPercent)% → \(s.endPercent)%")
        if let name = s.adapterName, !name.isEmpty { parts.append(name) }
        else if let w = s.adapterWatts { parts.append("\(w)W adapter") }
        parts.append("\(s.samples) samples")
        return parts.joined(separator: " · ")
    }

    private func sessionDurationString(_ s: ChargeSession) -> String {
        let total = Int(s.durationSec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, sec) }
        return String(format: "%ds", sec)
    }

    private func exportSessionsCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "surg3-sessions.csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var csv = "start,end,duration_seconds,avg_watts,peak_watts,energy_wh,start_percent,end_percent,adapter_watts,adapter_name,samples\n"
        let df = ISO8601DateFormatter()
        for s in model.sessions {
            let name = (s.adapterName ?? "").replacingOccurrences(of: "\"", with: "\"\"")
            let line = [
                df.string(from: s.start),
                df.string(from: s.end),
                String(format: "%.0f", s.durationSec),
                String(format: "%.3f", s.avgWatts),
                String(format: "%.3f", s.peakWatts),
                String(format: "%.4f", s.energyWh),
                "\(s.startPercent)",
                "\(s.endPercent)",
                s.adapterWatts.map { "\($0)" } ?? "",
                "\"\(name)\"",
                "\(s.samples)"
            ].joined(separator: ",")
            csv += line + "\n"
        }
        try? csv.data(using: .utf8)?.write(to: url)
    }

    // MARK: Hardware

    private func hardwareView(_ r: BatteryReading) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("HARDWARE")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .tracking(1.2)
                    Text("Live readings from IOKit power sources")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }

                HStack(alignment: .top, spacing: 20) {
                    hardwareCard(title: "ADAPTER / INPUT") {
                        specRow("Status", r.externalConnected ? "Connected" : "Not connected", valueColor: r.externalConnected ? Theme.accent : Theme.secondary)
                        specDivider
                        specRow("Adapter", r.adapterName ?? (r.externalConnected ? "Reported by system" : "—"))
                        specDivider
                        specRow("Adapter rating", r.adapterWatts.map { "\($0) W" } ?? "Not reported")
                        specDivider
                        specRow("Negotiated voltage", r.adapterVoltage.map { String(format: "%.2f V", Double($0) / 1000.0) } ?? "—")
                        specDivider
                        specRow("Negotiated current", r.adapterAmperage.map { String(format: "%.2f A", Double($0) / 1000.0) } ?? "—")
                        specDivider
                        specRow("Source", r.adapterSource ?? r.powerSource)
                    }

                    hardwareCard(title: "BATTERY") {
                        specRow("Charge", "\(r.currentCapacity)%")
                        specDivider
                        specRow("State", r.statusLabel)
                        specDivider
                        specRow("Battery usage / charge", String(format: "%@%.2f W", model.displayWatts >= 0 ? "+" : "", model.displayWatts), valueColor: r.chargingActive ? Theme.accent : Theme.text)
                        specDivider
                        specRow("Voltage", String(format: "%.3f V", model.displayVolts))
                        specDivider
                        specRow("Current", String(format: "%@%.3f A", model.displayAmps >= 0 ? "+" : "", model.displayAmps))
                        specDivider
                        specRow("Max capacity", r.rawMaxCapacity.map { "\($0) mAh" } ?? "—")
                        specDivider
                        specRow("Design capacity", r.designCapacity.map { "\($0) mAh" } ?? "—")
                        specDivider
                        specRow("Health", healthString(r))
                        specDivider
                        specRow("Cycle count", r.cycleCount.map { "\($0)" } ?? "—")
                        specDivider
                        specRow("Temperature", temperatureString(r) == "—" ? "—" : "\(temperatureString(r)) °C")
                        specDivider
                        specRow("Time remaining", r.avgTimeToEmptyMin.map { formatMinutes($0) } ?? "—")
                        specDivider
                        specRow("Time to full", r.avgTimeToFullMin.map { formatMinutes($0) } ?? "—")
                    }
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func hardwareCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(1.2)
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.border, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

// MARK: - Chart

struct WattChart: View {
    let points: [HistoryPoint]

    var body: some View {
        Chart {
            ForEach(points) { p in
                AreaMark(
                    x: .value("Time", p.time),
                    y: .value("Watts", p.watts)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.accent.opacity(0.28), Theme.accent.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("Time", p.time),
                    y: .value("Watts", p.watts)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(Theme.accent)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Theme.border)
                AxisValueLabel(format: .dateTime.hour().minute())
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(Theme.tertiary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Theme.border)
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text("\(Int(v))W")
                            .font(.system(size: 9, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
        .chartPlotStyle { plot in
            plot
                .background(Color.clear)
        }
    }
}

// MARK: - Arc Gauge

// Animatable gauge arc with a fixed, familiar 240-degree span.
struct GaugeArcShape: Shape {
    var progress: Double
    var sweep: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(progress, sweep) }
        set { progress = newValue.first; sweep = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let p = min(max(progress, 0), 1)
        let s = min(max(sweep, 120), 300)
        let start = 150.0
        let end = start + s * p
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 - 6
        var path = Path()
        if end > start {
            path.addArc(center: center, radius: radius,
                        startAngle: .degrees(start), endAngle: .degrees(end), clockwise: false)
        }
        return path
    }
}

struct GaugeEndCapShape: Shape {
    var progress: Double
    var sweep: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(progress, sweep) }
        set { progress = newValue.first; sweep = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let p = min(max(progress, 0), 1)
        let s = min(max(sweep, 120), 300)
        let start = 150.0
        let end = start + s * p
        let capStart = max(start, end - 2.5)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 - 6
        var path = Path()
        if end > capStart {
            path.addArc(center: center, radius: radius,
                        startAngle: .degrees(capStart), endAngle: .degrees(end), clockwise: false)
        }
        return path
    }
}

struct ArcGauge: View {
    let progress: Double // 0...1
    var color: Color = Theme.accent

    var body: some View {
        ZStack {
            GaugeArcShape(progress: 1, sweep: 240)
                .stroke(Theme.border, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            GaugeArcShape(progress: progress, sweep: 240)
                .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            GaugeEndCapShape(progress: progress, sweep: 240)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .shadow(color: color.opacity(0.7), radius: 6)
        }
        .animation(.spring(response: 0.55, dampingFraction: 0.9), value: progress)
    }
}

struct ArcShape: Shape {
    let startAngle: Angle
    let endAngle: Angle

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY + 10)
        let radius = min(rect.width, rect.height) / 2 - 6
        var p = Path()
        p.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        return p
    }
}

struct BoltMark: View {
    var color: Color = Theme.accent

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w * 0.58, y: 0))
                p.addLine(to: CGPoint(x: w * 0.18, y: h * 0.56))
                p.addLine(to: CGPoint(x: w * 0.48, y: h * 0.56))
                p.addLine(to: CGPoint(x: w * 0.36, y: h))
                p.addLine(to: CGPoint(x: w * 0.86, y: h * 0.38))
                p.addLine(to: CGPoint(x: w * 0.54, y: h * 0.38))
                p.closeSubpath()
            }
            .fill(color)
        }
    }
}

struct PowerStateIcon: View {
    let connected: Bool

    private var tint: Color {
        connected ? Theme.accent : Color(red: 1.0, green: 0.72, blue: 0.32)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 26, height: 26)
                .overlay(
                    Circle().stroke(tint.opacity(0.28), lineWidth: 1)
                )

            ZStack {
                Image(systemName: "battery.100")
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(connected ? 0 : 1)
                    .scaleEffect(connected ? 0.86 : 1)

                Image(systemName: "bolt.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .opacity(connected ? 1 : 0)
                    .scaleEffect(connected ? 1 : 0.86)
            }
            .foregroundStyle(tint)
            .frame(width: 16, height: 18)
            .shadow(color: tint.opacity(0.45), radius: 4)
        }
        .frame(width: 26, height: 26)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: connected)
        .accessibilityLabel(connected ? "On charger" : "On battery")
    }
}

struct LivePulseDot: View {
    let color: Color
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.6)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = t.truncatingRemainder(dividingBy: 1.8) / 1.8
            ZStack {
                Circle()
                    .fill(color.opacity(active ? 0.22 : 0.0))
                    .frame(width: 16, height: 16)
                    .scaleEffect(0.45 + (phase * 0.75))
                    .opacity(active ? (1.0 - phase) * 0.9 : 0)
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .shadow(color: color.opacity(0.75), radius: active ? 4 : 1.5)
            }
            .frame(width: 16, height: 16)
        }
    }
}

struct PowerStateAura: View {
    let mode: PowerMode

    enum PowerMode {
        case charging
        case pluggedIdle
        case onBattery
    }

    var color: Color {
        switch mode {
        case .charging: return Theme.accent
        case .pluggedIdle: return Color.white.opacity(0.80)
        case .onBattery: return Color(red: 1.0, green: 0.72, blue: 0.32) // warm amber for battery use
        }
    }

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let breath = (sin(t * (mode == .charging ? 1.8 : 1.1)) + 1) / 2 // 0...1
            let spin = t * (mode == .charging ? 26 : 12)
            let pulse = (sin(t * (mode == .charging ? 2.4 : 1.4)) + 1) / 2

            ZStack {
                // outer glow wash (flashy but soft)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [color.opacity(mode == .charging ? 0.17 : 0.12), color.opacity(0.0)],
                            center: .center,
                            startRadius: 30,
                            endRadius: 180
                        )
                    )
                    .frame(width: 360, height: 360)
                    .scaleEffect(0.92 + (breath * 0.12))
                    .opacity(0.50 + (pulse * 0.30))

                // breathing rings
                Circle()
                    .stroke(color.opacity(mode == .charging ? 0.36 : 0.20), lineWidth: 1)
                    .frame(width: 240, height: 240)
                    .scaleEffect(0.94 + (breath * 0.10))
                    .opacity(0.35 + ((1 - breath) * 0.45))

                Circle()
                    .stroke(color.opacity(mode == .charging ? 0.22 : 0.13), lineWidth: 1)
                    .frame(width: 292, height: 292)
                    .scaleEffect(0.98 + ((1 - breath) * 0.05))
                    .opacity(0.20 + (breath * 0.30))

                // plug-in / charging: bright rotating energy arcs
                if mode == .charging {
                    Circle()
                        .trim(from: 0.0, to: 0.22)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [color.opacity(0.0), color.opacity(0.95), color.opacity(0.0)]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                        )
                        .frame(width: 266, height: 266)
                        .rotationEffect(.degrees(spin))
                        .shadow(color: color.opacity(0.50), radius: 8)

                    Circle()
                        .trim(from: 0.52, to: 0.64)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [color.opacity(0.0), color.opacity(0.55), color.opacity(0.0)]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                        )
                        .frame(width: 266, height: 266)
                        .rotationEffect(.degrees(-spin * 0.7))

                }

                // plugged idle: subtle steady ring
                if mode == .pluggedIdle {
                    Circle()
                        .stroke(color.opacity(0.18 + pulse * 0.10), lineWidth: 1.2)
                        .frame(width: 266, height: 266)
                        .scaleEffect(0.99 + breath * 0.01)
                }

                // battery active use: noticeable amber drain animation
                if mode == .onBattery {
                    Circle()
                        .trim(from: 0.0, to: 0.16)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [color.opacity(0.0), color.opacity(0.95), color.opacity(0.0)]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                        )
                        .frame(width: 266, height: 266)
                        .rotationEffect(.degrees(-spin))
                        .shadow(color: color.opacity(0.40), radius: 8)

                    Circle()
                        .trim(from: 0.56, to: 0.64)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [color.opacity(0.0), color.opacity(0.45), color.opacity(0.0)]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                        )
                        .frame(width: 266, height: 266)
                        .rotationEffect(.degrees(spin * 0.6))

                    // outward "drain" ripples
                    ForEach(0..<2, id: \.self) { i in
                        let p = (breath + Double(i) * 0.5).truncatingRemainder(dividingBy: 1.0)
                        Circle()
                            .stroke(color.opacity((1 - p) * 0.26), lineWidth: 1)
                            .frame(width: 220 + (p * 110), height: 220 + (p * 110))
                    }
                }
            }
            .blur(radius: 0.1)
        }
        .animation(.easeInOut(duration: 0.4), value: modeKey)
        .accessibilityHidden(true)
    }

    private var modeKey: String {
        switch mode {
        case .charging: return "c"
        case .pluggedIdle: return "p"
        case .onBattery: return "b"
        }
    }
}

// MARK: - Menu Bar Popover

struct MenuBarPopover: View {
    @EnvironmentObject private var model: BatteryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let r = model.reading {
                header(r)
                Divider().overlay(Theme.border)
                readings(r)
                Divider().overlay(Theme.border)
                sparkline
                Divider().overlay(Theme.border)
                footer
            } else {
                Text(model.error ?? "Reading telemetry…")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .padding(16)
            }
        }
        .frame(width: 300)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg))
    }

    private func header(_ r: BatteryReading) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    BoltMark().frame(width: 9, height: 12)
                    Text("SURG3")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(Theme.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.1f", abs(model.displayWatts)))
                        .font(.system(size: 30, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.text)
                    Text("W")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(r.externalConnected ? Theme.accent : Theme.secondary)
                    .frame(width: 6, height: 6)
                Text(r.chargingActive ? "ACTIVE" : "IDLE")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
                    .tracking(0.6)
            }
            .padding(.top, 4)
        }
        .padding(16)
    }

    private func readings(_ r: BatteryReading) -> some View {
        VStack(spacing: 10) {
            row("Voltage", String(format: "%.2f V", model.displayVolts))
            row("Current", String(format: "%+.2f A", model.displayAmps))
            row("Temperature", tempString(r))
            row("Battery", "\(r.currentCapacity)%")
        }
        .padding(16)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
        }
    }

    private var sparkline: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LAST 15 MIN")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .tracking(1.0)
            let points = model.visibleHistory(minutes: 15)
            if points.count < 2 {
                Rectangle().fill(Color.clear).frame(height: 52)
                    .overlay(Text("Collecting…").font(.system(size: 10)).foregroundStyle(Theme.tertiary))
            } else {
                Sparkline(points: points)
                    .frame(height: 52)
            }
        }
        .padding(16)
    }

    private var footer: some View {
        HStack {
            if let t = model.lastUpdated {
                Text("Updated \(t.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.tertiary)
            }
            Spacer()
            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func tempString(_ r: BatteryReading) -> String {
        guard let t = r.temperatureDeciC else { return "—" }
        return String(format: "%.1f °C", Double(t) / 10.0)
    }
}

struct Sparkline: View {
    let points: [HistoryPoint]

    var body: some View {
        Chart {
            ForEach(points) { p in
                AreaMark(x: .value("T", p.time), y: .value("W", p.watts))
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(
                        LinearGradient(colors: [Theme.accent.opacity(0.22), .clear], startPoint: .top, endPoint: .bottom)
                    )
                LineMark(x: .value("T", p.time), y: .value("W", p.watts))
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 1.2))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
    }
}

// MARK: - App

@main
struct SURG3App: App {
    @StateObject private var model = BatteryModel()

    var body: some Scene {
        WindowGroup("SURG3") {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .onAppear { model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 640)

        MenuBarExtra {
            MenuBarPopover()
                .environmentObject(model)
                .preferredColorScheme(.dark)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                if model.reading != nil {
                    Text(String(format: "%.0fW", abs(model.displayWatts)))
                        .monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
