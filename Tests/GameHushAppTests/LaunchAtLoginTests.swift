import Foundation
import ServiceManagement
import Testing

@testable import GameHush

@Suite struct LaunchAtLoginTests {
    @Test func mapsEveryStatus() {
        #expect(LaunchAtLoginState(.enabled) == .on)
        #expect(LaunchAtLoginState(.requiresApproval) == .needsApproval)
        #expect(LaunchAtLoginState(.notRegistered) == .off)
        #expect(LaunchAtLoginState(.notFound) == .off)
    }

    @Test func awaitingApprovalCountsAsOn() {
        #expect(LaunchAtLoginState.needsApproval.isOn)
        #expect(LaunchAtLoginState.on.isOn)
        #expect(!LaunchAtLoginState.off.isOn)
        #expect(!LaunchAtLoginState.unavailable.isOn)
    }

    @Test func onlyAnAppBundleCanRegister() {
        let app = URL(filePath: "/Applications/GameHush.app", directoryHint: .isDirectory)
        let swiftRun = URL(filePath: "/src/GameHush/.build/debug", directoryHint: .isDirectory)
        #expect(LaunchAtLogin.canRegister(bundleURL: app, bundleIdentifier: "io.github.meliherduran.GameHush"))
        #expect(!LaunchAtLogin.canRegister(bundleURL: swiftRun, bundleIdentifier: nil))
        #expect(!LaunchAtLogin.canRegister(bundleURL: app, bundleIdentifier: nil))
    }
}
