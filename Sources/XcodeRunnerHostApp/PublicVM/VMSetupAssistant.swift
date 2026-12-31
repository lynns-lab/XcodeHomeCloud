#if arch(arm64)
import CoreGraphics
import Foundation
import RFB
import Virtualization
import XcodeRunnerHostProtocol

@available(macOS 27, *)
struct VMSetupAssistant {
    static func requireConsent(_ accepted: Bool) throws {
        guard accepted else {
            throw HostSettingsError("To set up macOS 26, authorize macOS license acceptance in Set Up Actions VMs or pass --accept-guest-macos-license.")
        }
    }

    @MainActor static func run(_ machine: VZVirtualMachine, password: String) async throws {
        guard password.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw HostSettingsError("Use printable ASCII characters for the macOS 26 guest password. Setup Assistant types it on a US keyboard.")
        }
        try await VMSetupConsole.withConsole(for: machine) { console in
            let assistant = VMSetupAssistant(console: console)
            try await assistant.setUp(password: password)
        }
    }

    private let console: VMSetupConsole

    private func wait(
        _ step: String, timeout: Duration = .seconds(60), until matches: ((VMSetupScreen) throws -> Bool)? = nil
    ) async throws -> VMSetupScreen {
        let deadline = ContinuousClock.now + timeout
        repeat {
            try await Task.sleep(for: .milliseconds(1100))
            guard let screen = try await console.screen() else { continue }
            if try matches?(screen) ?? screen.has(step) { return screen }
        } while .now < deadline
        throw HostSettingsError("Timed out waiting for “\(step)” in the macOS setup console.")
    }

    private func click(_ text: String, on screen: VMSetupScreen, in region: CGRect? = nil) async throws {
        try await console.click(screen.require(text, in: region))
    }

    // Vision can include the checkbox or disclosure arrow in an option’s label.
    private func choose(_ text: String, on screen: VMSetupScreen) async throws {
        try await console.click(screen.require(text, exact: false))
    }

    private func setUp(password: String) async throws {
        try await selectLanguageAndRegion()
        try await createAccount(password: password)
        try await acceptTerms()
        try await preferences()
        try await enableRemoteLogin(password: password)
    }

    private func selectLanguageAndRegion() async throws {
        // The animated welcome rotates through languages. Space opens the language chooser.
        let deadline = ContinuousClock.now + .seconds(120)
        while true {
            try await Task.sleep(for: .seconds(3))
            if let screen = try await console.screen() {
                if screen.has("English") {
                    try await click("English", on: screen)
                    try await console.press(RFBKeyMap.returnKey)
                    break
                }
                if screen.has("Select Your Country or Region") { break }
                try await console.press(VMSetupConsole.space)
            }
            guard .now < deadline else { throw HostSettingsError("The guest did not reach the language chooser.") }
        }
        let country = "Select Your Country or Region"
        let list = try await wait(country, timeout: .seconds(90))
        let heading = try list.require(country)
        try await Task.sleep(for: .milliseconds(1500))
        try await console.click(x: Int(heading.midX), y: Int(heading.midY) + 40)
        try await console.type("united states")
        let region = try await wait("United States")
        try await click("United States", on: region)
        try await click("Continue", on: region)
        let migration = try await wait("Set up as new")
        try await click("Set up as new", on: migration)
        try await click("Continue", on: migration)

        var screen = try await wait("Language or account settings") {
            $0.has("Written and Spoken Languages") || $0.has("Accessibility") || $0.has("Data & Privacy") || $0.has("Create a Mac Account")
        }
        if screen.has("Written and Spoken Languages") {
            try await click("Continue", on: screen)
            screen = try await wait("Accessibility or privacy settings") {
                $0.has("Accessibility") || $0.has("Data & Privacy") || $0.has("Create a Mac Account")
            }
        }
        if screen.has("Accessibility") {
            try await console.press(VMSetupConsole.shift, RFBKeyMap.tab)
            try await console.press(VMSetupConsole.space)
            screen = try await wait("Privacy or account settings") { $0.has("Data & Privacy") || $0.has("Create a Mac Account") }
        }
        if screen.has("Data & Privacy") { try await click("Continue", on: screen) }
    }

    private func createAccount(password: String) async throws {
        let account = "Create a Mac Account"
        let screen = try await wait(account)
        try await click("Full Name", on: screen)
        try await console.type("CI Builder")
        try await console.press(RFBKeyMap.tab)
        try await Task.sleep(for: .milliseconds(450))
        try await console.press(VMSetupConsole.delete)
        try await console.type("builder")
        try await console.press(RFBKeyMap.tab)
        let name = try screen.require("Account Name")
        let form = try await wait("builder account", timeout: .seconds(15)) {
            $0.has(account) && $0.has("builder", in: name.insetBy(dx: -300, dy: -10)) && $0.has("Verify Password")
        }
        try await click("Password", on: form)
        try await console.type(password)
        try await console.press(RFBKeyMap.tab)
        try await console.type(password)
        // Skip the optional hint and turn off password reset with an Apple Account.
        try await console.press(RFBKeyMap.tab)
        try await console.press(RFBKeyMap.tab)
        try await console.press(VMSetupConsole.space)
        try await click("Continue", on: form)

        let signIn = try await wait("Apple Account or license", timeout: .seconds(150)) {
            $0.contains("Other Sign-In Options") || $0.has("Terms and Conditions")
        }
        if signIn.contains("Other Sign-In Options") {
            try await choose("Other Sign-In Options", on: signIn)
            let later = "Sign in Later in Settings"
            try await choose(later, on: wait(later) { $0.contains(later) })
            let skip = try await wait("Skip Apple Account") { $0.has("Skip") && $0.contains("Are you sure you want to skip") }
            try await click("Skip", on: skip)
        }
    }

    private func acceptTerms() async throws {
        let terms = try await wait("Terms and Conditions")
        guard terms.contains("SOFTWARE LICENSE AGREEMENT FOR macOS Tahoe 26") else {
            throw HostSettingsError("The guest did not show the expected macOS 26 software license.")
        }
        try await click("Agree", on: terms, in: CGRect(x: 1040, y: 715, width: 150, height: 71))
        let confirmation = try await wait("macOS Software License") { $0.confirmsMacOSLicense }
        try await click("Agree", on: confirmation, in: VMSetupScreen.sheet)
    }

    private func preferences() async throws {
        try await click("Adult", on: wait("Age Range"))
        try await click("Continue", on: wait("Enable Location Services"))
        let location = try await wait("Location Services confirmation") { $0.has("Don't Use") && $0.contains("use Location Services") }
        try await click("Don't Use", on: location)
        _ = try await wait("Select Your Time Zone")
        for _ in 0..<3 { try await console.press(RFBKeyMap.tab) }
        try await console.type("UTC")
        try await console.press(RFBKeyMap.returnKey)
        try await click("Continue", on: wait("UTC"))

        let sharing = "Share Mac Analytics with Apple"
        var analytics = try await wait("Analytics") { $0.has("Analytics") && $0.contains(sharing) }
        if try analytics.checked(sharing) {
            try await choose(sharing, on: analytics)
            analytics = try await wait("Mac Analytics to turn off") {
                try $0.has("Analytics") && $0.contains(sharing) && !$0.checked(sharing)
            }
        }
        try await click("Continue", on: analytics)
        try await click("Set Up Later", on: wait("Screen Time"))
        try await chooseAppearance()
        try await choose("Only Download Automatically", on: wait("Update Mac Automatically"))
        try await click("Get Started", on: wait("Get Started", timeout: .seconds(100)))
    }

    // The Siri and FileVault panes are optional and can appear in either order.
    private func chooseAppearance() async throws {
        var siri = true
        var fileVault = true
        while true {
            let screen = try await wait("FileVault, Siri or appearance") { screen in
                screen.has("Choose Your Look") || (fileVault && screen.contains("Ready for FileVault")) ||
                (siri && (screen.has("Siri") || screen.has("Enable Siri")))
            }
            if screen.has("Choose Your Look") {
                try await click("Continue", on: screen)
                return
            }
            if screen.contains("Ready for FileVault") {
                try await click("Not Now", on: screen)
                let confirmation = try await wait("FileVault confirmation") {
                    $0.contains("without FileVault") && $0.has("Continue", in: VMSetupScreen.sheet)
                }
                try await click("Continue", on: confirmation, in: VMSetupScreen.sheet)
                fileVault = false
            } else {
                if screen.has("Not Now") {
                    try await click("Not Now", on: screen)
                } else {
                    try await console.press(RFBKeyMap.tab)
                    try await console.press(VMSetupConsole.space)
                    try await console.press(VMSetupConsole.shift, RFBKeyMap.tab)
                    try await console.press(VMSetupConsole.space)
                }
                siri = false
            }
        }
    }

    private func enableRemoteLogin(password: String) async throws {
        let menu = VMSetupScreen.menu
        _ = try await wait("Finder", timeout: .seconds(90)) { $0.has("Finder", in: menu) }
        try await console.command("g", shift: true)
        try await Task.sleep(for: .milliseconds(1250))
        try await console.type("/System/Applications/Utilities/Terminal.app")
        _ = try await wait("Terminal.app") { $0.contains("Utilities/Terminal.app") }
        try await console.press(RFBKeyMap.returnKey)
        try await Task.sleep(for: .milliseconds(1500))
        try await console.command("o")
        _ = try await wait("Terminal prompt") { $0.hasTerminalPrompt }
        try await console.type("open 'x-apple.systempreferences:com.apple.Sharing-Settings.extension?Services_RemoteLogin'")
        try await console.press(RFBKeyMap.returnKey)
        let off = try await wait("Remote Login: Off", timeout: .seconds(90)) { $0.has("Remote Login: Off") && $0.contains("Administrators") }
        let toggle = try off.require("Remote Login: Off")
        let done = try off.require("Done")
        try await console.click(x: Int(done.midX), y: Int(toggle.midY))
        let prompt = try await wait("Remote Login authorization") {
            $0.contains("Remote Login is trying to modify") && $0.has("CI Builder") && $0.has("Password") && $0.has("Modify Settings")
        }
        try await click("Password", on: prompt)
        try await console.type(password)
        try await console.press(RFBKeyMap.returnKey)
        try await click("Done", on: wait("Remote Login: On"))
        try await Task.sleep(for: .milliseconds(800))
        try await console.command("q")
        _ = try await wait("Terminal") { $0.contains("Terminal", in: menu) }
        try await console.command("q")
        _ = try await wait("Finder") { $0.has("Finder", in: menu) }
        try await console.command("w")
    }
}
#endif
