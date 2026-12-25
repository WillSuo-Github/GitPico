import Foundation
import Sentry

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

    private static var currentIsDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

@MainActor enum CrashReporting {
    private(set) static var started = false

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
            options.beforeBreadcrumb = { breadcrumb in
                for key in ["url", "path", "file", "filename", "command"] {
                    breadcrumb.setData(value: nil, key: key)
                }
                return breadcrumb
            }
        }
        started = true
    }
}
