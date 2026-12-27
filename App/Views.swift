import SwiftUI
import AppKit
import CrosslaneCore

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: model.iconName)
                        .foregroundStyle(model.status.state == .error ? .red : .accentColor)
                    VStack(alignment: .leading) {
                        Text("CrossLane").font(.headline)
                        Text(model.status.state.rawValue.capitalized)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isBusy { ProgressView().controlSize(.small) }
                }

                Toggle("Balance system connections", isOn: Binding(
                    get: { model.isConnected },
                    set: { newValue in
                        if newValue != model.isConnected { model.toggle() }
                    }
                ))
                .disabled(model.isBusy)

                if let error = model.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                CombinedPanel(model: model)
                ForEach(model.stats.links) { link in
                    LinkCard(link: link, model: model)
                }

                Picker("Scheduler mode", selection: Binding(
                    get: { model.config.mode },
                    set: { model.setMode($0) }
                )) {
                    ForEach(Config.Mode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)

                BoostPanel(model: model)

                DisclosureGroup("Exclusions & session safety") {
                    ExclusionsPanel(model: model)
                }
                DisclosureGroup("Diagnostics") {
                    DiagnosticsPanel(model: model)
                }
                DisclosureGroup("Setup & settings") {
                    SetupPanel(model: model, extensionController: model.extensionController)
                }

                Text("One connection uses one link. Many connections can use both. Existing flows break and retry if their link disappears.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(width: 390)
        }
    }
}

private struct CombinedPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Combined")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("↓ \(Self.format(model.combinedHistory.last ?? 0))  ↑ \(Self.format(model.speeds.reduce(0) { $0 + $1.upBps }))")
                    .font(.title2.monospacedDigit())
            }
            Sparkline(values: model.combinedHistory)
                .frame(height: 44)
            HStack {
                Text("Peak ↓ \(Self.format(model.combinedHistory.max() ?? 0))")
                Spacer()
                Text("Session \(Self.bytes(model.stats.totalBytes))")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    fileprivate static func format(_ bps: Double) -> String {
        if bps >= 1_000_000 { return String(format: "%.2f MB/s", bps / 1_000_000) }
        if bps >= 1_000 { return String(format: "%.1f KB/s", bps / 1_000) }
        return String(format: "%.0f B/s", max(0, bps))
    }

    fileprivate static func bytes(_ value: UInt64) -> String {
        if value >= 1_000_000_000 { return String(format: "%.2f GB", Double(value) / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.2f MB", Double(value) / 1_000_000) }
        return "\(value) B"
    }
}

private struct LinkCard: View {
    let link: LinkSnapshot
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(link.displayName).font(.subheadline)
                Text("\(link.interfaceName.isEmpty ? "Not detected" : link.interfaceName) · \(link.health.rawValue) · \(link.activeFlows) flows")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let speed = model.speed(for: link.id) {
                Text("↓ \(CombinedPanel.format(speed.downBps))")
                    .font(.caption.monospacedDigit())
            }
            Toggle("", isOn: Binding(
                get: { link.userEnabled },
                set: { model.setLinkEnabled(link.role, enabled: $0) }
            ))
            .labelsHidden()
        }
        .padding(9)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var color: Color {
        guard link.isUp else { return .gray }
        switch link.health {
        case .ok: return .green
        case .degraded: return .orange
        case .down: return .red
        }
    }
}

private struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { geometry in
            let maximum = max(1, values.max() ?? 0)
            Path { path in
                guard values.count > 1 else { return }
                for (index, value) in values.enumerated() {
                    let x = geometry.size.width * CGFloat(index) / CGFloat(values.count - 1)
                    let y = geometry.size.height * (1 - CGFloat(value / maximum))
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(Color.accentColor, lineWidth: 1.5)
        }
    }
}

private struct BoostPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(model.isBoosting ? "Measuring…" : "Run Boost Test") {
                    Task { await model.runBoostTest() }
                }
                .disabled(model.isBoosting || !model.isConnected)
                if model.isBoosting { ProgressView().controlSize(.small) }
            }
            Text("Uses about 24 MB total by default (8 MB per phase), with a 100 MB received-data cap. Prefer modes are biases, not isolated links; existing flows are not migrated and network conditions can change between phases. Mobile data charges may apply.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let result = model.boostResult {
                Text(result.summary)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
    }
}

private struct ExclusionsPanel: View {
    @ObservedObject var model: AppModel
    @State private var apps = ""
    @State private var domains = ""
    @State private var sticky = ""
    @State private var strict = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Comma-separated app signing IDs, domain globs, and sticky-host globs. *.example.com matches subdomains.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField("Excluded apps", text: $apps)
            TextField("Excluded domains", text: $domains)
            TextField("Sticky domains", text: $sticky)
            Toggle("Strict session safety (sticky for every host)", isOn: $strict)
            Button("Save exclusions") {
                model.saveLists(apps: apps, domains: domains, sticky: sticky, strict: strict)
            }
        }
        .onAppear {
            apps = model.config.excludedApps.joined(separator: ", ")
            domains = model.config.excludedDomains.joined(separator: ", ")
            sticky = model.config.stickyDomains.joined(separator: ", ")
            strict = model.config.strictSessionSafety
        }
    }
}

private struct DiagnosticsPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.diagnosticsText)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy diagnostics") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.diagnosticsText, forType: .string)
            }
            Text("Events are in memory only and contain no payloads or hostnames.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct SetupPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var extensionController: SystemExtensionController
    @State private var tetherOverride = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("1. Install HoRNDIS (third-party) and enable Android USB tethering. 2. Approve the system extension when macOS asks. 3. Start CrossLane. If automatic USB detection is unavailable, enter the current tether enX name below.")
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
            Button("Install / approve system extension") { model.activateExtension() }
            Text(extensionController.status)
                .font(.caption2)
                .foregroundStyle(extensionController.needsApproval ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Tether interface override (optional)", text: $tetherOverride)
            Button("Save interface preference") {
                var updated = model.config
                updated.tetherInterfaceName = tetherOverride.isEmpty ? nil : tetherOverride
                Task { await model.updateConfig(updated) }
            }
            Toggle("Launch at login", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            Toggle("Link drop/restore notifications", isOn: Binding(
                get: { model.notificationsEnabled },
                set: { model.setNotificationsEnabled($0) }
            ))
            Button("Remove saved proxy configuration") {
                Task { await model.removeConfiguration() }
            }
        }
        .onAppear { tetherOverride = model.config.tetherInterfaceName ?? "" }
    }
}
