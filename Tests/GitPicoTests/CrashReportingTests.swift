import AppKit
import Foundation
import Sentry
import Synchronization
import Testing
@testable import GitPico

private func makeAppHangEvent() -> Event {
    let event = Event(level: .error)
    let exception = Exception(value: "App hanging for at least 2000 ms.", type: "App Hanging")
    exception.mechanism = Mechanism(type: "AppHang")
    event.exceptions = [exception]
    return event
}

private func makeCrashEvent() -> Event {
    let event = Event(level: .fatal)
    let exception = Exception(value: "EXC_BREAKPOINT", type: "EXC_BREAKPOINT")
    exception.mechanism = Mechanism(type: "mach")
    event.exceptions = [exception]
    return event
}

@Test func crashReportingConfigurationResolvesValidInfoPlistAndReleaseMetadata() throws {
    let info: [String: Any] = [
        "CFBundleIdentifier": "com.willsuo.GitPico",
        "CFBundleShortVersionString": "0.0.1",
        "CFBundleVersion": "20261225141233",
        "GitPicoSentryDSN": "https://52d880028e45fc6fb1bcf2b0bb69de98@o4509292622184448.ingest.us.sentry.io/4512660795097088"
    ]
    let prod = try #require(CrashReportingConfiguration.resolve(
        infoDictionary: info,
        arguments: ["/Applications/GitPico.app/Contents/MacOS/GitPico"],
        environment: [:],
        isDebugBuild: false
    ))
    #expect(prod.dsn == "https://52d880028e45fc6fb1bcf2b0bb69de98@o4509292622184448.ingest.us.sentry.io/4512660795097088")
    #expect(prod.releaseName == "com.willsuo.GitPico@0.0.1+20261225141233")
    #expect(prod.dist == "20261225141233")
    #expect(prod.environment == "production")

    let debug = try #require(CrashReportingConfiguration.resolve(
        infoDictionary: info,
        arguments: ["/Applications/GitPico.app/Contents/MacOS/GitPico"],
        environment: [:],
        isDebugBuild: true
    ))
    #expect(debug.environment == "debug")
}

@Test func crashReportingConfigurationSuppressesTestVerificationAndInvalidDSNs() {
    let validInfo: [String: Any] = [
        "GitPicoSentryDSN": "https://52d880028e45fc6fb1bcf2b0bb69de98@o4509292622184448.ingest.us.sentry.io/4512660795097088"
    ]
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico", "--background-testing"], environment: [:], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico", "--verify"], environment: [:], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico", "--gitpico-credential-helper"], environment: [:], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico"], environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico"], environment: ["GITPICO_DISABLE_SENTRY": "1"], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.resolve(infoDictionary: validInfo, arguments: ["GitPico"], environment: ["GITPICO_SENTRY_DSN": ""], isDebugBuild: false) == nil)
    #expect(CrashReportingConfiguration.validatedDSN("http://public@example.sentry.io/1") == nil)
    #expect(CrashReportingConfiguration.validatedDSN("https://example.sentry.io/1") == nil)
    #expect(CrashReportingConfiguration.validatedDSN("https://public:secret@example.sentry.io/1") == nil)
    #expect(CrashReportingConfiguration.validatedDSN("https://public@example.sentry.io/") == nil)
}

@Test func appHangTrackingGatePausesWhenInactiveAsleepOrReconfiguringDisplays() {
    let clock = Mutex(Date(timeIntervalSince1970: 10_000))
    let transitions = Mutex<[String]>([])
    let gate = AppHangTrackingGate(
        isApplicationActive: false,
        initialTrackingEnabled: true,
        cooldownDuration: 5.0,
        now: { clock.withLock { $0 } },
        onPause: { transitions.withLock { $0.append("pause") } },
        onResume: { transitions.withLock { $0.append("resume") } }
    )

    gate.syncInitialState()
    #expect(!gate.isTrackingEnabled)
    #expect(transitions.withLock { $0 } == ["pause"])
    #expect(gate.filterEvent(makeAppHangEvent()) == nil)
    #expect(gate.filterEvent(makeCrashEvent()) != nil)

    gate.setApplicationActive(true)
    #expect(gate.isTrackingEnabled)
    #expect(transitions.withLock { $0 } == ["pause", "resume"])
    #expect(gate.filterEvent(makeAppHangEvent()) != nil)

    gate.setSystemAsleep(true)
    #expect(!gate.isTrackingEnabled)
    #expect(gate.filterEvent(makeAppHangEvent()) == nil)
    #expect(gate.filterEvent(makeCrashEvent()) != nil)

    // Waking starts a settling cooldown; tracking remains paused until the cooldown elapses.
    gate.setSystemAsleep(false)
    #expect(!gate.isTrackingEnabled)
    #expect(gate.filterEvent(makeAppHangEvent()) == nil)

    clock.withLock { $0 = $0.addingTimeInterval(4.9) }
    gate.reevaluate()
    #expect(!gate.isTrackingEnabled)

    clock.withLock { $0 = $0.addingTimeInterval(0.2) }
    gate.reevaluate()
    #expect(gate.isTrackingEnabled)
    #expect(gate.filterEvent(makeAppHangEvent()) != nil)

    // Display reconfiguration pauses during the cooldown and stays paused if app resigns active.
    gate.recordDisplayReconfiguration()
    #expect(!gate.isTrackingEnabled)
    #expect(gate.filterEvent(makeAppHangEvent()) == nil)

    gate.setApplicationActive(false)
    clock.withLock { $0 = $0.addingTimeInterval(6.0) }
    gate.reevaluate()
    #expect(!gate.isTrackingEnabled)

    gate.setApplicationActive(true)
    #expect(gate.isTrackingEnabled)

    // Screen sleep/wake behaves like system sleep/wake.
    gate.setScreensAsleep(true)
    #expect(!gate.isTrackingEnabled)
    gate.setScreensAsleep(false)
    #expect(!gate.isTrackingEnabled)
    clock.withLock { $0 = $0.addingTimeInterval(5.1) }
    gate.reevaluate()
    #expect(gate.isTrackingEnabled)
}

@Test @MainActor func appHangLifecycleObserverRespondsToAppAndWorkspaceNotifications() {
    let clock = Mutex(Date(timeIntervalSince1970: 20_000))
    let gate = AppHangTrackingGate(
        isApplicationActive: false,
        initialTrackingEnabled: true,
        cooldownDuration: 5.0,
        now: { clock.withLock { $0 } },
        onPause: {},
        onResume: {}
    )
    gate.syncInitialState()

    let defaultCenter = NotificationCenter()
    let workspaceCenter = NotificationCenter()
    let observer = AppHangLifecycleObserver(gate: gate, defaultCenter: defaultCenter, workspaceCenter: workspaceCenter)
    defer { _ = observer }

    defaultCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    #expect(gate.isTrackingEnabled)

    defaultCenter.post(name: NSApplication.didHideNotification, object: nil)
    #expect(!gate.isTrackingEnabled)

    defaultCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    #expect(gate.isTrackingEnabled)

    defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    #expect(!gate.isTrackingEnabled)

    clock.withLock { $0 = $0.addingTimeInterval(5.1) }
    gate.reevaluate()
    #expect(gate.isTrackingEnabled)

    workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(!gate.isTrackingEnabled)

    workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(!gate.isTrackingEnabled)

    clock.withLock { $0 = $0.addingTimeInterval(5.1) }
    gate.reevaluate()
    #expect(gate.isTrackingEnabled)

    defaultCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
    #expect(!gate.isTrackingEnabled)
}
