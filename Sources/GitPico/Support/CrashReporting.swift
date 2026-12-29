import AppKit
import Foundation
import Sentry
import Synchronization

struct CrashReportingConfiguration: Equatable, Sendable {
    let dsn: String
    let releaseName: String
    let dist: String?
    let environment: String

    static func resolve(
        infoDictionary: [String: Any],
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = Self.currentIsDebugBuild
    ) -> Self? {
        guard !shouldSuppress(arguments: arguments, environment: environment) else { return nil }
        let rawDSN = (environment["GITPICO_SENTRY_DSN"] ?? (infoDictionary["GitPicoSentryDSN"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dsn = validatedDSN(rawDSN) else { return nil }
        let bundleID = (infoDictionary["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "com.willsuo.GitPico"
        let version = (infoDictionary["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.1"
        let build = (infoDictionary["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let releaseName = build.map { "\(bundleID)@\(version)+\($0)" } ?? "\(bundleID)@\(version)"
        return Self(
            dsn: dsn,
            releaseName: releaseName,
            dist: build,
            environment: isDebugBuild ? "debug" : "production"
        )
    }

    static func shouldSuppress(arguments: [String], environment: [String: String]) -> Bool {
        if arguments.contains("--background-testing")
            || arguments.contains("--gitpico-credential-helper")
            || arguments.contains("--verify") {
            return true
        }
        if environment["GITPICO_DISABLE_SENTRY"] == "1"
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["GITPICO_NATIVE_XCODE_TESTS"] == "1" {
            return true
        }
        return false
    }

    static func validatedDSN(_ raw: String) -> String? {
        guard !raw.isEmpty,
              let components = URLComponents(string: raw),
              components.scheme == "https",
              let host = components.host, !host.isEmpty,
              let user = components.user, !user.isEmpty,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.count > 1 else {
            return nil
        }
        return raw
    }

    static func isAppHangEvent(_ event: Event) -> Bool {
        event.exceptions?.contains { $0.mechanism?.type == "AppHang" } == true
    }

    private static var currentIsDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

/// Gates Sentry's macOS App Hang watchdog so inactive/background App Nap, system sleep/wake,
/// and display reconfiguration stalls do not report false-positive App Hang events.
final class AppHangTrackingGate: Sendable {
    static let defaultSettlingCooldown: TimeInterval = 5.0

    private struct State: Sendable {
        var isApplicationActive: Bool
        var isSystemAsleep = false
        var areScreensAsleep = false
        var cooldownUntil: Date?
        var isTrackingEnabled: Bool
        var cooldownGeneration: UInt64 = 0

        func shouldTrack(at now: Date) -> Bool {
            guard isApplicationActive, !isSystemAsleep, !areScreensAsleep else { return false }
            if let cooldownUntil, now < cooldownUntil { return false }
            return true
        }
    }

    private let state: Mutex<State>
    private let cooldownDuration: TimeInterval
    private let now: @Sendable () -> Date
    private let onPause: @Sendable () -> Void
    private let onResume: @Sendable () -> Void
    private let cooldownTask = Mutex<Task<Void, Never>?>(nil)

    init(
        isApplicationActive: Bool,
        initialTrackingEnabled: Bool = true,
        cooldownDuration: TimeInterval = defaultSettlingCooldown,
        now: @escaping @Sendable () -> Date = Date.init,
        onPause: @escaping @Sendable () -> Void,
        onResume: @escaping @Sendable () -> Void
    ) {
        self.state = Mutex(State(isApplicationActive: isApplicationActive, isTrackingEnabled: initialTrackingEnabled))
        self.cooldownDuration = max(0, cooldownDuration)
        self.now = now
        self.onPause = onPause
        self.onResume = onResume
    }

    deinit {
        cooldownTask.withLock { $0?.cancel(); $0 = nil }
    }

    var isTrackingEnabled: Bool {
        state.withLock { $0.isTrackingEnabled }
    }

    func shouldReportAppHangEvent(at date: Date? = nil) -> Bool {
        let timestamp = date ?? now()
        return state.withLock { $0.shouldTrack(at: timestamp) }
    }

    func filterEvent(_ event: Event) -> Event? {
        guard CrashReportingConfiguration.isAppHangEvent(event) else { return event }
        return shouldReportAppHangEvent() ? event : nil
    }

    func syncInitialState() {
        applyTransition()
    }

    func setApplicationActive(_ active: Bool) {
        state.withLock { $0.isApplicationActive = active }
        applyTransition()
    }

    func setSystemAsleep(_ asleep: Bool) {
        let current = now()
        state.withLock { state in
            state.isSystemAsleep = asleep
            if !asleep {
                extendCooldown(&state, from: current)
            }
        }
        applyTransition(at: current)
    }

    func setScreensAsleep(_ asleep: Bool) {
        let current = now()
        state.withLock { state in
            state.areScreensAsleep = asleep
            if !asleep {
                extendCooldown(&state, from: current)
            }
        }
        applyTransition(at: current)
    }

    func recordDisplayReconfiguration() {
        let current = now()
        state.withLock { state in
            extendCooldown(&state, from: current)
        }
        applyTransition(at: current)
    }

    func reevaluate(at date: Date? = nil) {
        applyTransition(at: date ?? now())
    }

    private func extendCooldown(_ state: inout State, from current: Date) {
        guard cooldownDuration > 0 else { return }
        let deadline = current.addingTimeInterval(cooldownDuration)
        if let existing = state.cooldownUntil {
            state.cooldownUntil = max(existing, deadline)
        } else {
            state.cooldownUntil = deadline
        }
        state.cooldownGeneration &+= 1
    }

    private func applyTransition(at timestamp: Date? = nil) {
        let current = timestamp ?? now()
        enum Action { case none, pause, resume }
        var action: Action = .none
        var scheduledDelay: TimeInterval?
        var scheduledGeneration: UInt64 = 0

        state.withLock { state in
            if let deadline = state.cooldownUntil, current >= deadline {
                state.cooldownUntil = nil
            }
            let desired = state.shouldTrack(at: current)
            if desired != state.isTrackingEnabled {
                state.isTrackingEnabled = desired
                action = desired ? .resume : .pause
            }
            if !desired, state.isApplicationActive, !state.isSystemAsleep, !state.areScreensAsleep,
               let deadline = state.cooldownUntil {
                scheduledDelay = max(0.05, deadline.timeIntervalSince(current))
                scheduledGeneration = state.cooldownGeneration
            }
        }

        switch action {
        case .none: break
        case .pause: onPause()
        case .resume: onResume()
        }

        if let scheduledDelay {
            scheduleCooldownReevaluation(after: scheduledDelay, generation: scheduledGeneration)
        } else {
            cooldownTask.withLock { $0?.cancel(); $0 = nil }
        }
    }

    private func scheduleCooldownReevaluation(after delay: TimeInterval, generation: UInt64) {
        cooldownTask.withLock { existing in
            existing?.cancel()
            existing = Task { [weak self] in
                let nanoseconds = UInt64((delay * 1_000_000_000).rounded(.up))
                do { try await Task.sleep(nanoseconds: nanoseconds) } catch { return }
                guard let self else { return }
                let stillCurrent = self.state.withLock { $0.cooldownGeneration == generation }
                guard stillCurrent else { return }
                self.reevaluate()
            }
        }
    }
}

@MainActor final class AppHangLifecycleObserver {
    let gate: AppHangTrackingGate
    private let defaultCenter: NotificationCenter
    private let workspaceCenter: NotificationCenter
    private var defaultObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    init(
        gate: AppHangTrackingGate,
        defaultCenter: NotificationCenter = .default,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.gate = gate
        self.defaultCenter = defaultCenter
        self.workspaceCenter = workspaceCenter
        defaultObservers = [
            defaultCenter.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [gate] _ in
                gate.setApplicationActive(true)
            },
            defaultCenter.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [gate] _ in
                gate.setApplicationActive(false)
            },
            defaultCenter.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [gate] _ in
                gate.setApplicationActive(false)
            },
            defaultCenter.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [gate] _ in
                gate.recordDisplayReconfiguration()
            }
        ]
        workspaceObservers = [
            workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [gate] _ in
                gate.setSystemAsleep(true)
            },
            workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [gate] _ in
                gate.setSystemAsleep(false)
            },
            workspaceCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [gate] _ in
                gate.setScreensAsleep(true)
            },
            workspaceCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [gate] _ in
                gate.setScreensAsleep(false)
            }
        ]
    }

    isolated deinit {
        for observer in defaultObservers { defaultCenter.removeObserver(observer) }
        for observer in workspaceObservers { workspaceCenter.removeObserver(observer) }
    }
}

@MainActor enum CrashReporting {
    private(set) static var started = false
    private static var appHangObserver: AppHangLifecycleObserver?

    static func startIfConfigured(
        bundle: Bundle = .main,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard !started, !NativeStartupVerification.enabled else { return }
        guard let config = CrashReportingConfiguration.resolve(
            infoDictionary: bundle.infoDictionary ?? [:],
            arguments: arguments,
            environment: environment
        ) else { return }

        let gate = AppHangTrackingGate(
            isApplicationActive: NSApp?.isActive ?? false,
            initialTrackingEnabled: true,
            onPause: { SentrySDK.pauseAppHangTracking() },
            onResume: { SentrySDK.resumeAppHangTracking() }
        )

        SentrySDK.start { options in
            options.dsn = config.dsn
            options.releaseName = config.releaseName
            options.dist = config.dist
            options.environment = config.environment
            options.sendDefaultPii = false
            options.enableCrashHandler = true
            options.enableAutoSessionTracking = true
            options.enableAppHangTracking = true
            // Keep repository paths, file contents and remote URLs private.
            options.enableNetworkBreadcrumbs = false
            options.enableNetworkTracking = false
            options.enableFileIOTracing = false
            options.beforeSend = { event in
                gate.filterEvent(event)
            }
            options.beforeBreadcrumb = { breadcrumb in
                for key in ["url", "path", "file", "filename", "command"] {
                    breadcrumb.setData(value: nil, key: key)
                }
                return breadcrumb
            }
        }
        gate.syncInitialState()
        appHangObserver = AppHangLifecycleObserver(gate: gate)
        started = true
    }
}
