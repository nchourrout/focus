import Combine
import SwiftUI
import UserNotifications

struct FocusApp: App {
    @StateObject private var state = AppState()
    @NSApplicationDelegateAdaptor(FocusAppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(state: state)
        } label: {
            StatusLabel(state: state)
        }
        .menuBarExtraStyle(.window)

        // A standalone Window (instead of the Settings scene) — the standard
        // Settings scene's window doesn't reliably show for LSUIElement menu
        // bar apps; openWindow(id:) works.
        Window("Focus Settings", id: "settings") {
            SettingsContent()
        }
        .windowResizability(.contentSize)
    }
}

/// NSApp is only guaranteed wired up once the app has launched, so activation-
/// policy and hotkey-registration side effects live here rather than in init().
final class FocusAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        HotKeys.registerAll()
        UNUserNotificationCenter.current().delegate = self
        LocalNotifications.requestAuthorization()
    }

    /// Show banners even when Focus is the frontmost app (e.g. Settings open).
    /// Without an explicit handler, a foreground app suppresses its own banners.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    /// Cleanly tear down anything that would otherwise outlive the menu bar app:
    /// a running pomodoro daemon (it handles its own block/music cleanup based on
    /// the session's `block` flag), any playback still running on its own, and a
    /// standalone /etc/hosts block left active by a manual toggle. All three
    /// calls are synchronous; macOS gives apps several seconds during
    /// termination.
    ///
    /// If the sudoers drop-in is missing, the unblock can't run — we log to
    /// Unified Logging instead of silently leaving the user blocked without a
    /// trace. The block will lift the next time they grant permission and
    /// toggle.
    func applicationWillTerminate(_ notification: Notification) {
        if PomodoroSession.default.current != nil {
            PomodoroDaemon.stop(quitting: true)
        }
        // Playback lives in a detached, setsid'd subprocess, so it keeps going
        // after we exit unless it is killed by PID. The teardown above already
        // covers music the daemon started; this one covers music started on its
        // own from the menu bar (or the CLI), and is a no-op when the PID file
        // is already gone.
        LocalPlayback.stop()
        if SiteBlock.default.isActive {
            guard SudoersInstaller.isInstalled else {
                Log.terminate.warning("block still active on quit; sudoers drop-in missing, leaving /etc/hosts as-is")
                return
            }
            let result = Shell.run(Shell.Command(Paths.sudoTarget, ["unblock"], sudo: true))
            if result.status != 0 {
                Log.terminate.error("unblock-on-quit failed (status \(result.status, privacy: .public))")
            }
        }
    }
}

/// Menu bar icon + optional countdown label.
///
/// The countdown lives in `CountdownText`, a child view that owns its own
/// 1Hz timer. Driving the tick from inside that subview means:
///   (1) MenuBarExtra picks up the per-second updates (TimelineView ticks
///       don't always propagate to the menu bar label snapshot on macOS 15+);
///   (2) MenuPanel's @ObservedObject doesn't see a change, so the panel
///       doesn't re-render every second while closed;
///   (3) the SF-Symbol `Image` lives in the parent body and isn't recreated
///       per tick — past attempt to do so leaked NSImage refs through
///       NSStatusBar.setImage, climbing to ~40 GB resident memory.
struct StatusLabel: View {
    @ObservedObject var state: AppState

    var body: some View {
        if let pomodoro = state.pomodoro, state.isRunning {
            HStack(spacing: 4) {
                Image(systemName: state.phase == .break ? "cup.and.saucer.fill" : "timer")
                    .accessibilityLabel(state.phase == .break ? "Focus, break" : "Focus, working")
                CountdownText(pomodoro: pomodoro)
            }
        } else if let paused = state.pausedSession {
            HStack(spacing: 4) {
                Image(systemName: "pause.fill")
                    .accessibilityLabel("Focus, paused")
                // The remaining seconds derive from the same phase rule the
                // live countdown uses, read at the pause instant, which
                // doesn't move.
                Text(menuBarLabel(
                    countdown: PomodoroSession.default.phase(of: paused, at: paused.pausedAt ?? 0).timeLeft,
                    goal: paused.goal,
                    showGoal: Defaults.showGoalInMenuBar
                ))
                .monospacedDigit()
            }
        } else {
            Image(systemName: state.blockActive ? "nosign" : "circle.dashed")
                .accessibilityLabel(state.blockActive ? "Focus, sites blocked" : "Focus")
        }
    }
}

private struct CountdownText: View {
    let pomodoro: PomodoroSession.Active
    @ViewState private var now: Date = Date()
    private let tick = Timer.publish(every: 1, tolerance: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        let (_, timeLeft) = PomodoroSession.default.phase(of: pomodoro, at: now.timeIntervalSince1970)
        // The goal stays up through the break, where the dropdown says "Break"
        // instead. The icon beside it already carries the phase, and a goal that
        // came and went every 25 minutes would resize the status item, and every
        // item left of it, twice a session.
        //
        // The goal is composed into this one Text, and the setting is read here
        // rather than in the parent, for the reason listed as (1) above: this
        // ticking child is the update the status item reliably picks up. Held in
        // the parent (@AppStorage or otherwise), flipping the toggle mid-session
        // changed nothing on screen until the next phase boundary republished
        // the label. Re-reading it per tick costs a cached UserDefaults lookup.
        Text(menuBarLabel(
            countdown: timeLeft, goal: pomodoro.goal, showGoal: Defaults.showGoalInMenuBar
        ))
        .monospacedDigit()
        .onReceive(tick) { now = $0 }
    }
}
