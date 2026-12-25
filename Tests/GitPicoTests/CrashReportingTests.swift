import Foundation
import Testing
@testable import GitPico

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
