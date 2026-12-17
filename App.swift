import SwiftUI
import UIKit

@main
struct Computer2App: App {
    @StateObject private var model = ServerModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .onAppear { model.start() }
        }
    }
}

@MainActor
final class ServerModel: ObservableObject {
    @Published var status = "Starting…"
    @Published var listening = false
    @Published var logLines: [String] = []
    @Published var activeConnections = 0
    @Published var thermal = "-"
    @Published var battery = "-"
    @Published var lowPower = false
    @Published var addresses: [String] = []

    let port: UInt16 = 5055
    private var server: ProbeServer?
    private var started = false

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func start() {
        guard !started else { return }
        started = true

        // Keep the screen on and let us read the battery.
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshTelemetry()

        let s = ProbeServer(
            port: port,
            log: { [weak self] message in
                Task { @MainActor in self?.append(message) }
            },
            connectionCount: { [weak self] n in
                Task { @MainActor in self?.activeConnections = n }
            }
        )
        do {
            try s.start()
            server = s
            listening = true
            status = "Listening on port \(port)"
        } catch {
            status = "Could not start: \(error)"
        }

        Task { [self] in
            while true {
                refreshTelemetry()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func append(_ message: String) {
        let line = "\(ServerModel.clock.string(from: Date()))  \(message)"
        logLines.append(line)
        if logLines.count > 80 { logLines.removeFirst(logLines.count - 80) }
    }

    private func refreshTelemetry() {
        let d = UIDevice.current
        let pi = ProcessInfo.processInfo
        let pct = d.batteryLevel < 0 ? -1 : Int((d.batteryLevel * 100).rounded())
        let state: String
        switch d.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "on battery"
        default: state = "unknown"
        }
        thermal = thermalName(pi.thermalState)
        battery = pct >= 0 ? "\(pct)%  \(state)" : state
        lowPower = pi.isLowPowerModeEnabled
        addresses = localIPv4Addresses().map { "\($0.name)   \($0.ip)" }

        TelemetryStore.shared.set([
            "battery_pct": pct,
            "battery_state": state,
            "ios": d.systemVersion,
        ])
    }
}

struct ContentView: View {
    @EnvironmentObject var model: ServerModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("computer² · phase 0")
                    .font(.headline)

                HStack(spacing: 8) {
                    Circle()
                        .fill(model.listening ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                    Text(model.status)
                }

                VStack(alignment: .leading, spacing: 4) {
                    row("PC connections", "\(model.activeConnections)")
                    row("Thermal state", model.thermal)
                    row("Battery", model.battery)
                    row("Low Power Mode", model.lowPower ? "ON (turn it off)" : "off")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Wi-Fi address (for the Wi-Fi test)")
                        .font(.caption)
                        .foregroundColor(.gray)
                    if model.addresses.isEmpty {
                        Text("none found")
                    } else {
                        ForEach(model.addresses, id: \.self) { a in
                            Text(a).font(.system(size: 13, design: .monospaced))
                        }
                    }
                }

                Text("Keep this app open with the screen on while testing.")
                    .font(.caption)
                    .foregroundColor(.orange)

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logLines.reversed().enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.gray)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
            .foregroundColor(.white)
        }
        .onChange(of: scenePhase) { _, newPhase in
            model.append("app state: \(newPhase)")
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundColor(.gray)
            Spacer()
            Text(value)
        }
        .font(.system(size: 14, design: .monospaced))
    }
}
