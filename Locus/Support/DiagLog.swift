import AVFoundation
import Foundation
import Network
import UIKit

/// On-device diagnostics so a spoof drop can be traced to its real cause instead of guessed.
///
/// Writes timestamped lines to Documents/locus-diagnostics.log (visible in Files → On My iPhone → Locus,
/// and exportable from Settings → Diagnostics). Nothing leaves the device unless the user shares it.
///
/// What it records:
/// - app lifecycle (launch, background/foreground, terminate, memory warnings)
/// - a heartbeat every 15 s while the process is running — a gap in heartbeats means iOS suspended Locus;
///   a new "LAUNCH" line mid-drive means iOS killed and relaunched it
/// - network path changes (Wi‑Fi / cellular / none) and whether LocalDevVPN's tunnel route is up
/// - Low Power Mode, thermal state, battery, screen lock (protected data), audio interruptions
/// - every spoof event: teleport, resend failures with the exact error, reconnect attempts, drops, restores
final class DiagLog {
    static let shared = DiagLog()

    private let queue = DispatchQueue(label: "com.chrismack.locus.diaglog")
    private let pathMonitor = NWPathMonitor()
    private var heartbeat: Timer?
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private let maxBytes = 2_000_000

    let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("locus-diagnostics.log")
    }()

    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private init() {}

    func log(_ event: String) {
        let line = "\(stamp.string(from: Date())) \(event)\n"
        queue.async { [fileURL, maxBytes] in
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                if let size = try? handle.offsetInFile, size > UInt64(maxBytes) {
                    try? handle.close()
                    Self.trim(fileURL, keep: maxBytes / 2)
                }
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    func clear() {
        queue.async { [fileURL] in try? FileManager.default.removeItem(at: fileURL) }
    }

    private static func trim(_ url: URL, keep: Int) {
        guard let data = try? Data(contentsOf: url), data.count > keep else { return }
        try? data.suffix(keep).write(to: url, options: .atomic)
    }

    @MainActor
    func start() {
        guard !started else { return }
        started = true
        UIDevice.current.isBatteryMonitoringEnabled = true

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        log("LAUNCH version=\(version) ios=\(UIDevice.current.systemVersion) state=\(Self.appState()) \(Self.deviceSnapshot())")

        let nc = NotificationCenter.default
        let watch: [(Notification.Name, String)] = [
            (UIApplication.didEnterBackgroundNotification, "APP background"),
            (UIApplication.willEnterForegroundNotification, "APP foreground"),
            (UIApplication.didBecomeActiveNotification, "APP active"),
            (UIApplication.willResignActiveNotification, "APP resign-active"),
            (UIApplication.willTerminateNotification, "APP terminate"),
            (UIApplication.didReceiveMemoryWarningNotification, "APP memory-warning"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "SCREEN locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "SCREEN unlocked"),
            (Notification.Name.NSProcessInfoPowerStateDidChange, "POWER low-power-mode-changed"),
            (ProcessInfo.thermalStateDidChangeNotification, "POWER thermal-changed"),
            (AVAudioSession.mediaServicesWereResetNotification, "AUDIO media-services-reset"),
        ]
        for (name, label) in watch {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.log("\(label) \(Self.deviceSnapshot())")
            })
        }
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 99
            let kind = AVAudioSession.InterruptionType(rawValue: raw) == .began ? "began" : "ended"
            self?.log("AUDIO interruption-\(kind)")
        })

        pathMonitor.pathUpdateHandler = { [weak self] path in
            var kinds: [String] = []
            if path.usesInterfaceType(.wifi) { kinds.append("wifi") }
            if path.usesInterfaceType(.cellular) { kinds.append("cellular") }
            if path.usesInterfaceType(.other) { kinds.append("other") }
            let status: String
            switch path.status {
            case .satisfied: status = "online"
            case .unsatisfied: status = "OFFLINE"
            case .requiresConnection: status = "requires-connection"
            @unknown default: status = "unknown"
            }
            let ifaces = path.availableInterfaces.map(\.name).joined(separator: ",")
            self?.log("NET \(status) via=\(kinds.joined(separator: "+")) expensive=\(path.isExpensive) ifaces=[\(ifaces)]")
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.chrismack.locus.netpath"))

        heartbeat = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.log("BEAT state=\(Self.appState()) vpn=\(LocalDevVPN.isConnected ? "up" : "DOWN") session=\(LocationEngine.isSessionActive ? "open" : "closed") \(Self.deviceSnapshot())")
            }
        }
    }

    @MainActor
    static func appState() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    static func deviceSnapshot() -> String {
        let pi = ProcessInfo.processInfo
        let thermal: String
        switch pi.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "SERIOUS"
        case .critical: thermal = "CRITICAL"
        @unknown default: thermal = "unknown"
        }
        let level = UIDevice.current.batteryLevel
        let battery = level < 0 ? "?" : "\(Int(level * 100))%"
        let charging: String
        switch UIDevice.current.batteryState {
        case .charging: charging = "charging"
        case .full: charging = "full"
        case .unplugged: charging = "unplugged"
        default: charging = "?"
        }
        return "lowPower=\(pi.isLowPowerModeEnabled) thermal=\(thermal) battery=\(battery) \(charging)"
    }
}
