import ArgumentParser
import Foundation

struct Pomodoro: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pomodoro",
        abstract: "run a pomodoro session with block + music",
        subcommands: [Start.self, Pause.self, Resume.self, SkipBreak.self, Stop.self, PomodoroStatus.self]
    )
}

extension Pomodoro {
    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "start a pomodoro in the background"
        )

        // Every override is optional: omitted means "use the Settings value", so
        // the CLI and the menu bar start identical sessions. See `PomodoroPlan`.
        @Argument(help: "What you're working on")
        var goal: String?

        @Option(help: ArgumentHelp("Use today's task N as the goal (see `focus todo`)", valueName: "N"))
        var todo: Int?

        @Option(help: ArgumentHelp("Work minutes (default: your Settings value)", valueName: "MINS"))
        var work: Int?

        @Option(name: .customLong("break"),
                help: ArgumentHelp("Break minutes (default: your Settings value)", valueName: "MINS"))
        var breakMinutes: Int?

        @Option(help: "Music preset or http(s):// stream URL (default: your Settings value, else FOCUS_MUSIC_URI)")
        var music: String?

        @Flag(inversion: .prefixedNo,
              exclusivity: .exclusive,
              help: "Block websites for the duration of the session (default: your Settings value)")
        var block: Bool?

        func validate() throws {
            switch (goal, todo) {
            case (nil, nil): throw ValidationError("give a goal, or --todo N")
            case (.some, .some): throw ValidationError("give a goal or --todo N, not both")
            default: break
            }
            if let work, work <= 0 {
                throw ValidationError("--work must be a positive integer")
            }
            if let breakMinutes, breakMinutes <= 0 {
                throw ValidationError("--break must be a positive integer")
            }
        }

        func run() throws {
            try PomodoroDaemon.launch(
                PomodoroPlan.fromSettings(
                    goal: try resolvedGoal(),
                    workMinutes: work,
                    breakMinutes: breakMinutes,
                    block: block,
                    music: music
                )
            )
        }
    }

    struct Stop: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "stop",
            abstract: "cancel the running pomodoro"
        )

        func run() {
            PomodoroDaemon.stop()
        }
    }

    struct Pause: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "pause",
            abstract: "freeze the running pomodoro; resume it later"
        )

        func run() throws {
            try PomodoroDaemon.pause()
        }
    }

    struct Resume: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resume",
            abstract: "continue a paused pomodoro"
        )

        func run() throws {
            try PomodoroDaemon.resume()
        }
    }

    struct SkipBreak: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "skip-break",
            abstract: "end the current break early and start the next work phase"
        )

        func run() throws {
            try PomodoroDaemon.skipBreak()
        }
    }

    struct PomodoroStatus: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "show current pomodoro state"
        )
        @Flag(name: .customLong("json"), help: "Machine-readable output.")
        var json: Bool = false

        func run() throws {
            let session = PomodoroSession.default
            guard let state = session.current else {
                if json {
                    print("{\"running\": false}")
                } else {
                    print("focus: no pomodoro running")
                }
                return
            }
            // A record whose daemon died (crash, kill -9, reboot) is a
            // leftover, not a session: report it as such instead of a live
            // countdown. The menu bar clears it within two heartbeats.
            if SessionStaleness.isStale(state) {
                if json {
                    print("{\"running\": false, \"stale\": true}")
                } else {
                    print("focus: no pomodoro running (leftover state from a session that ended unexpectedly)")
                }
                return
            }
            // Paused: the clock stopped at `pausedAt`, so read time left there.
            let paused = state.pausedAt != nil
            let (phase, timeLeft) = session.phase(of: state, at: state.pausedAt ?? Date().timeIntervalSince1970)
            if json {
                let payload = StatusPayload(
                    running: true,
                    paused: paused,
                    goal: state.goal,
                    phase: phase.rawValue,
                    time_left: Int(timeLeft.rounded()),
                    work_end: state.workEnd,
                    break_end: state.breakEnd,
                    session: state.sessionNumber
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let data = try encoder.encode(payload)
                print(String(decoding: data, as: UTF8.self))
            } else {
                let mins = Int(timeLeft) / 60
                let secs = Int(timeLeft) % 60
                print(String(format: "focus: %@%@ — %d:%02d left — session %d — %@",
                             phase.rawValue, paused ? " (paused)" : "",
                             mins, secs, state.sessionNumber, state.goal))
            }
        }

        private struct StatusPayload: Encodable {
            let running: Bool
            let paused: Bool
            let goal: String
            let phase: String
            let time_left: Int
            let work_end: TimeInterval
            let break_end: TimeInterval
            let session: Int
        }
    }
}

/// Hidden: the detached pomodoro daemon invocation.
struct PomodoroRun: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "_pomodoro-run",
        shouldDisplay: false
    )

    @Option var goal: String
    @Option(name: .customLong("work-end")) var workEnd: Double
    @Option(name: .customLong("break-end")) var breakEnd: Double
    /// Durations are also passed (not just end timestamps) so the daemon can
    /// roll its own next-cycle deadlines when auto-start is enabled.
    @Option(name: .customLong("work-minutes")) var workMinutes: Int
    @Option(name: .customLong("break-minutes")) var breakMinutes: Int
    @Option var music: String?
    @Flag(inversion: .prefixedNo) var block: Bool = true

    func run() {
        // The launching process already resolved everything; `--music` arrives as
        // a resolved stream URI, which maps back to its preset when it is one.
        let plan = PomodoroPlan(
            goal: goal,
            workMinutes: workMinutes,
            breakMinutes: breakMinutes,
            block: block,
            station: music.flatMap { Station(uri: $0) }
        )
        PomodoroDaemon.runDaemon(plan, workEnd: workEnd, breakEnd: breakEnd)
    }
}

/// The goal to run under: the argument, or the title of the task `--todo`
/// names. `validate` guarantees exactly one of them is set.
extension Pomodoro.Start {
    func resolvedGoal(list: TodoList = .default) throws -> String {
        if let goal { return goal }
        // `load`, not `items`: a damaged file should say so, not "no task N".
        let items = try list.load()
        guard let todo, todo >= 1, todo <= items.count else {
            throw ValidationError("no task \(todo ?? 0); `focus todo` lists them")
        }
        let item = items[todo - 1]
        // Same rule as the menu, which only offers open tasks.
        guard !item.isDone else {
            throw ValidationError("task \(todo) is already done; `focus todo undo \(todo)` reopens it")
        }
        return item.title
    }
}
