import Foundation
import UIKit

/// Stops the karaoke worker when the phone overheats or reports memory pressure.
///
/// The Core ML model is heavy enough that continuing to separate on a hot or constrained phone
/// can make the app stutter or get killed. This guard only pauses karaoke that is actually on; the
/// user's opt-in switch is untouched, so karaoke comes back when the thermal state recovers, and
/// a memory warning leaves it paused until the user turns it back on.
enum KaraokeResourceGuard {

    private static let logTag = "[KaraokeResource]"
    private static var started = false
    private static var suspendedByThermal = false
    private static var suspendedByMemory = false
    private static var observers: [NSObjectProtocol] = []

    static func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            evaluateThermalState()
        })
        observers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            handleMemoryWarning()
        })
        evaluateThermalState()
    }

    private static var ignoring: Bool {
        UserDefaults.experimentsOptions.karaokeIgnoreResourceWarnings
    }

    private static func evaluateThermalState() {
        guard UserDefaults.experimentsOptions.karaokeVocalRemoval else { return }
        let state = ProcessInfo.processInfo.thermalState
        // The user turned karaoke back on themselves: it is no longer ours to resume.
        if KaraokeEngine.isEnabled {
            suspendedByThermal = false
            suspendedByMemory = false
            return
        }
        if ignoring {
            if suspendedByThermal || suspendedByMemory {
                suspendedByThermal = false
                suspendedByMemory = false
                KaraokeEngine.setEnabled(true)
                writeDebugLog("[\(logTag)] resumed — resource warnings ignored")
            }
            return
        }
        if state == .serious || state == .critical {
            guard !suspendedByMemory else { return }
            suspendedByThermal = true
            KaraokeEngine.setEnabled(false)
            writeDebugLog("[\(logTag)] paused — thermal state \(state.rawValue)")
            return
        }
        if suspendedByThermal, !suspendedByMemory {
            suspendedByThermal = false
            KaraokeEngine.setEnabled(true)
            writeDebugLog("[\(logTag)] resumed — thermal state recovered")
        }
    }

    private static func handleMemoryWarning() {
        guard UserDefaults.experimentsOptions.karaokeVocalRemoval, !ignoring else { return }
        guard KaraokeEngine.isEnabled else { return }
        suspendedByMemory = true
        KaraokeEngine.setEnabled(false)
        writeDebugLog("[\(logTag)] paused — memory warning")
    }
}
