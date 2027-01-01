// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Foundation
import Testing
@testable import TonewireNet
import TonewireTestSupport
@testable import TonewireApp
@testable import TonewireEngine

private let app = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../App")
    .standardizedFileURL

/// What is in the files that `App/build.sh` puts into the app.
@MainActor @Suite struct TextTests {
    private static let languages = ["en", "de"]
    private func texts(_ language: String, _ file: String = "Localizable") throws -> [String: String] {
        let url = app.appending(path: "Resources/\(language).lproj/\(file).strings")
        let list = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try #require(list as? [String: String])
    }

    @Test("Every language has every text, and no other")
    func complete() throws {
        let folders = try FileManager.default.contentsOfDirectory(
            atPath: app.appending(path: "Resources").path())
        #expect(Set(folders.filter { !$0.hasPrefix(".") }) == Set(Self.languages.map { "\($0).lproj" }))
        let needed = Set(Words.allCases.map(\.rawValue))
        for language in Self.languages {
            let all = try texts(language)
            #expect(Set(all.keys) == needed, "\(language): \(needed.symmetricDifference(all.keys))")
            #expect(all.allSatisfy { !$0.value.isEmpty && $0.value == $0.value.trimming(\.isWhitespace) })
            #expect(try Set(texts(language, "InfoPlist").keys)
                == ["NSMicrophoneUsageDescription", "NSLocalNetworkUsageDescription"])
            // If a key is there twice, only one of them would count.
            let url = app.appending(path: "Resources/\(language).lproj/Localizable.strings")
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter {
                $0.hasPrefix("\"")
            }
            #expect(lines.count == needed.count)
        }
    }

    @Test("Every language fills in the same values")
    func values() throws {
        let (english, german) = (try texts("en"), try texts("de"))
        for (key, text) in english {
            func holes(_ text: String?) -> [String] {
                (text ?? "").matches(of: /%(\d\$)?(ld|@)/).map { String($0.0) }.sorted()
            }
            #expect(holes(text) == holes(german[key]), "\(key)")
            #expect(text.count { $0 == "%" } == holes(text).count, "\(key)")
        }
    }

    @Test("German as in Switzerland: ss, « », and a friendly du")
    func german() throws {
        for file in ["Localizable", "InfoPlist"] {
            for (key, text) in try texts("de", file) {
                #expect(!text.contains(/[\u{DF}„“”"]|\b(Sie|Ihnen|Ihr|Ihre)\b/), "\(key)")
                #expect(text.count { $0 == "«" } == text.count { $0 == "»" }, "\(key)")
            }
        }
        let sharp = "\u{DF}"
        for file in try FileManager.default.subpathsOfDirectory(atPath: app.path()) where file.hasSuffix("s")
        {
            let text = try? String(contentsOf: app.appending(path: file), encoding: .utf8)
            #expect(text?.contains(sharp) != true, "\(file)")
        }
    }

    @Test("Every reason has a title and exactly one sentence that says what to do")
    func reasons() throws {
        let reasons: [Reason] = [
            .notSetUp, .preparing, .checkingAddress, .cardNotInstalled, .cardNotLoaded, .microphoneQuestion,
            .microphoneDenied, .cardFails(-1), .audioSystemHangs, .addressTaken(by: 1), .addressNotAllowed,
            .network(.noInterface), .network(.noAddress), .network(.wiFi), .network(.portTaken),
            .network(.notPermitted(1)), .network(.system(1)), .cardOutdated, .checkingStreams, .nothingChosen,
            .recognisingNetwork, .unknownNetwork, .noNetworkAddress, .reconnecting, .gaveUp,
        ]
        var titles: Set<String> = []
        for light in [Light.green, .yellow, .off] + reasons.map(Light.orange) {
            let explanation = Explanation(Report(light: light, setup: .test()))
            titles.insert(explanation.title)
            // Without a bundle a text is its own key.
            for key in [explanation.title, explanation.text] {
                #expect(Words(rawValue: key) != nil, "\(light) \(key)")
            }
            // A question may say a little more.
            guard case .orange(let reason) = light, !reason.isWaiting, reason != .unknownNetwork
            else { continue }
            for language in Self.languages {
                let text = try #require(try texts(language)[explanation.text])
                #expect(text.hasSuffix(".") && text.count(where: { $0 == "." }) == 1, "\(language): \(text)")
            }
        }
        #expect(titles.count == reasons.count + 3)
    }

    @Test("The three signs in the menu bar are different also without colors")
    func signs() {
        let signs = [Light.green, .yellow, .orange(.preparing), .orange(.cardNotLoaded)].map(\.menuSymbol)
        // A clock of its own is no reason for another sign.
        #expect(Set(signs).count == 3 && signs[0] == signs[1])
        for sign in signs { #expect(NSImage(systemSymbolName: sign, accessibilityDescription: nil) != nil) }
        for health in [FieldContent.Bar.Health.fine, .waiting, .problem] {
            #expect(
                NSImage(systemSymbolName: health.symbol, accessibilityDescription: nil) != nil, "\(health)")
        }
    }

    @Test("What macOS reads to start the app at login")
    func launchAgent() throws {
        func list(_ file: String) throws -> [String: Any] {
            let data = try Data(contentsOf: app.appending(path: file))
            return try #require(
                try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        let agent = try list("org.tonewire.mac.agent.plist")
        #expect(agent["Label"] as? String == "org.tonewire.mac.agent" && agent["RunAtLoad"] as? Bool == true)
        // Not `true`: then macOS would start it again although somebody has quit it.
        #expect(agent["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(agent["BundleProgram"] as? String == "Contents/MacOS/Tonewire")
        #expect(agent["ProgramArguments"] as? [String] == ["Tonewire", Launch.byLaunchd])
        let info = try list("Info.plist")
        #expect(info["CFBundleExecutable"] as? String == "Tonewire" && info["LSUIElement"] as? Bool == true)
        #expect(info["CFBundleIdentifier"] as? String == agent["AssociatedBundleIdentifiers"] as? String)
        #expect(try list("Tonewire.entitlements").keys.sorted() == ["com.apple.security.device.audio-input"])
    }
}

@MainActor final class PretendedLogin: LoginItem {
    var state = LoginState.off
    var answer = LoginState.on
    var fails = false
    private(set) var calls: [String] = []

    func turnOn() throws {
        calls.append("on")
        if fails { throw CancellationError() }
        state = answer
    }
    func turnOff() throws {
        calls.append("off")
        if fails { throw CancellationError() }
        state = .off
    }
    func renew() { calls.append("renew") }
    func openSettings() { calls.append("settings") }
    func startAgain() { calls.append("again") }
}

@MainActor final class PretendedMemory: AppMemory {
    var hasAskedAboutLogin = false
    var registeredVersion: String?
    var hasEverPlayed = false
    var cueDevice, cueDeviceName: String?
    var cueVolume: Double?
    var clockDevice, clockDeviceName: String?
    var asksFirst = true
    var usesMicrophone = false
}

/// Everything that somebody can click, without a window.
@MainActor @Suite struct AppModelTests {
    /// An app that runs, and ends with the test.
    @MainActor private final class Stage {
        let folder = TestFolder()
        let (card, network) = (PretendedCard(), PretendedNetwork())
        let (login, memory) = (PretendedLogin(), PretendedMemory())
        let engine: Engine
        let model: AppModel
        /// Not the one of the user.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("org.tonewire.test.\(UUID().uuidString)"))

        init(
            _ setup: Setup? = nil,
            interfaces: [WiredInterface] = [WiredInterface(id: "en7", title: "LAN", isConnected: true)]
        ) {
            network.change { $0.listensFor = 0 }
            network.change { $0.clock = PretendedNetwork.clock }
            if let setup {
                try? folder.store.save(setup)
                card.change { $0.driver = CardState.Driver(name: setup.name, channels: setup.channels) }
            }
            engine = Engine(store: folder.store, card: card, network: network)
            memory.hasAskedAboutLogin = setup != nil
            model = AppModel(
                engine, login: login, memory: memory, findInterfaces: { interfaces }, pasteboard: pasteboard,
                show: { _ in })
            engine.start()
        }

        func until(_ isTrue: () -> Bool) async -> Bool {
            for _ in 0..<1000 {
                card.giveNothing()
                model.look(after: 0.01)
                if isTrue() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
    }

    @Test("The first time: one page, one question, and then the light")
    func firstTime() async throws {
        let stage = Stage()
        let model = stage.model
        defer { stage.engine.stop() }
        #expect(model.page == .setup(isFirst: true) && !model.isSetUp)
        #expect(model.draft.name == "Tonewire" && model.draft.channels == 2 && model.draft.setup == nil)
        await model.searchInterfaces()
        // There is only one, so it is chosen, and nothing else has to be entered.
        #expect(model.draft.interface == "en7")
        model.draft.name = "  Hall   left "
        model.draft.channels = 4
        model.finish()
        #expect(model.page == .loginQuestion && stage.engine.setup?.name == "Hall left" && model.isSetUp)
        #expect(stage.engine.setup?.interfaceTitle == "LAN" && stage.engine.setup?.hasUsualAddress == true)
        #expect(stage.login.calls.isEmpty)
        model.answerLogin(true)
        #expect(model.page == .status && stage.login.calls == ["on"] && stage.memory.hasAskedAboutLogin)
        #expect(model.notice == nil)
        #expect(await stage.until { model.report.light == .green })
        #expect(stage.card.now.driver.name == "Hall left" && stage.card.now.driver.channels == 4)
        #expect(await stage.until { model.board.levels[.sending]?.count == 4 })
        // The next time nobody asks again.
        let next = AppModel(
            stage.engine, login: stage.login, memory: stage.memory, findInterfaces: { [] })
        #expect(next.page == .status)
    }

    @Test("Nobody has to start it at login. macOS may also want to be asked, or refuse")
    func login() {
        for (answer, fails, notice) in [
            (LoginState.on, false, AppModel.Notice?.none), (.needsApproval, false, .loginNeedsApproval),
            (.off, true, .loginFailed),
        ] {
            let stage = Stage()
            defer { stage.engine.stop() }
            (stage.login.answer, stage.login.fails) = (answer, fails)
            stage.model.answerLogin(true)
            #expect(stage.model.notice == notice && stage.model.page == .status)
        }
        let stage = Stage()
        defer { stage.engine.stop() }
        stage.model.answerLogin(false)
        #expect(stage.login.calls.isEmpty && stage.memory.hasAskedAboutLogin && stage.model.page == .status)
    }

    @Test("Changing: the page opens at once with what there is. Whoever cancels changes nothing")
    func changes() async throws {
        let stage = Stage(.test())
        let model = stage.model
        defer { stage.engine.stop() }
        #expect(model.page == .status)
        #expect(await stage.until { model.report.light == .green })
        stage.login.state = .on
        // It opens at once. Nothing has happened yet, so there is nothing to warn about.
        model.beginChange()
        #expect(model.page == .setup(isFirst: false) && model.notice == nil && model.startsAtLogin)
        #expect(model.draft.setup == .test())
        #expect(model.nameWarning == nil)
        model.draft.name = "Other"
        // The user learns it before, and also who is using the card.
        #expect(model.nameWarning == "nameChanges")
        stage.card.change { $0.programs = [Program(process: -5)] }
        #expect(await stage.until { model.nameWarning == "nameInUse" })
        model.draft.name = " Stage "
        #expect(model.nameWarning == nil)
        model.cancelChange()
        #expect(model.page == .status && stage.engine.setup == .test())

        // Done without any change: the sound does not even pause.
        model.beginChange()
        await model.searchInterfaces()
        model.finish()
        #expect(await stage.until { stage.engine.setup?.interfaceTitle == "LAN" })
        #expect(await stage.until { model.report.light == .green })
        let before = stage.network.now.outlets
        model.beginChange()
        model.finish()
        for _ in 0..<60 { _ = await stage.until { true }; try await Task.sleep(for: .milliseconds(10)) }
        #expect(
            stage.network.now.outlets == before && stage.login.calls.isEmpty && model.report.light == .green)

        // Somebody plays, and this would interrupt him. So it asks, and only now.
        #expect(await stage.until { !model.report.programs.isEmpty })
        model.beginChange()
        model.draft.channels = 8
        model.startsAtLogin = false
        model.finish()
        #expect(model.notice == .interrupts(.seconds(15)) && model.page == .setup(isFirst: false))
        #expect(stage.engine.setup?.channels == 2 && stage.login.calls.isEmpty)
        // Cancelled: the page is still there, with everything that was entered.
        model.notice = nil
        #expect(model.draft.channels == 8 && !model.startsAtLogin && model.page == .setup(isFirst: false))
        model.finish()
        model.apply()
        #expect(model.page == .status && stage.engine.setup?.channels == 8 && stage.engine.setup?.id == 7_000)
        #expect(model.notice == nil)
        #expect(stage.card.now.names == 0)
        #expect(await stage.until { stage.login.calls == ["off"] && model.report.light == .green })

        // Nobody plays any more. Then nobody has to be asked.
        stage.card.change { $0.programs = [] }
        #expect(await stage.until { model.report.programs.isEmpty && !model.report.isSounding })
        model.beginChange()
        model.draft.channels = 4
        model.finish()
        #expect(model.notice == nil && model.page == .status && stage.engine.setup?.channels == 4)
    }

    @Test("What is wrong cannot be finished")
    func wrongDraft() {
        var draft = SetupDraft()
        draft.take([])
        #expect(draft.interface == nil && draft.setup == nil)
        let (one, two) = (
            WiredInterface(id: "en5", title: "A", isConnected: false),
            WiredInterface(id: "en6", title: "B", isConnected: false)
        )
        draft.take([one, two])
        // Which one of them is meant only the user knows.
        #expect(draft.interface == nil)
        draft.take([one])
        #expect(draft.interface == "en5" && draft.setup != nil)
        for (address, isWrong, isUnusual) in [
            ("239.69.1.1", false, false), (" 239.69.1.1 ", false, false), ("239.1.1.1", false, true),
            ("", true, false),
            ("239.69.1.0", true, false), ("192.0.2.1", true, false), ("239.255.1.1", true, false),
            ("x", true, false),
        ] {
            draft.address = address
            #expect(draft.hasWrongAddress == isWrong && draft.hasUnusualAddress == isUnusual, "\(address)")
            #expect((draft.setup == nil) == isWrong, "\(address)")
        }
        draft.takeNewAddress()
        #expect(draft.setup != nil)
        draft.name = "  "
        #expect(draft.setup == nil)
        // The one that was chosen stays in the list, also when it is unplugged.
        var change = SetupDraft(.test())
        change.take([one])
        #expect(
            change.interface == "en7" && change.interfaces.map(\.id) == ["en5", "en7"]
                && change.setup == .test())
    }

    @Test("It cannot be stored: the user learns it, and the page stays")
    func notSaved() throws {
        let stage = Stage()
        defer { stage.engine.stop() }
        try Data().write(to: stage.folder.url)
        defer { try? FileManager.default.removeItem(at: stage.folder.url) }
        stage.model.draft.interface = "en7"
        stage.model.finish()
        #expect(stage.model.notice == .notSaved && stage.model.page == .setup(isFirst: true))
        #expect(stage.engine.setup == nil)
    }

    @Test func whoIsPlaying() async {
        let stage = Stage(.test())
        let model = stage.model
        defer { stage.engine.stop() }
        #expect(model.activity == "playsNothing")
        // It is there, but silent. Without a bundle the texts are their own keys, and have no room for a
        // name.
        stage.card.change { $0.programs = [Program(process: -5, bundle: "org.example.nobody")] }
        #expect(
            await stage.until { model.activity == "playsNothingReady" && model.programs == "someProgram" })
        let loud = [Float](repeating: 0.5, count: 2 * 480)
        #expect(await stage.until {
            loud.withUnsafeBufferPointer { stage.card.give($0, frames: 480, stride: 2) }
            return model.activity == "playsOne"
        })
        #expect(abs((model.board.levels[.sending]?.first ?? 0) - 0.9) < 0.05)
        #expect(
            await stage.until {
                model.board.levels[.sending]?.allSatisfy { $0 == 0 } == true
                    && model.activity == "playsNothingReady"
            })
    }

    @Test func bars() {
        #expect(
            AppModel.bar(0) == 0 && AppModel.bar(1) == 1 && AppModel.bar(4) == 1 && AppModel.bar(0.0001) == 0)
        #expect(abs(AppModel.bar(0.0316228) - 0.5) < 1e-4)
    }

    @Test("After an update macOS has to be told once")
    func update() async {
        let stage = Stage(.test())
        defer { stage.engine.stop() }
        await stage.model.renewLogin()
        #expect(stage.login.calls.isEmpty)
        stage.login.state = .on
        stage.memory.registeredVersion = "old"
        await stage.model.renewLogin()
        await stage.model.renewLogin()
        #expect(stage.login.calls == ["renew"] && stage.memory.registeredVersion == AppModel.version)
    }

    @Test func copiesTheDescription() async {
        let stage = Stage(.test())
        defer { stage.engine.stop() }
        #expect(await stage.until { !stage.model.report.descriptions.isEmpty })
        defer { stage.pasteboard.releaseGlobally() }
        stage.model.copy(stage.model.report.descriptions[0])
        let text = stage.pasteboard.string(forType: .string) ?? ""
        #expect(text.hasPrefix("v=0\r\n") && text.contains("239.69.10.1") && stage.model.copied == "Stage")
    }

    @Test("Only ports for a cable, and only the one that can be meant")
    func interfaces() {
        for one in WiredInterface.all() {
            #expect(!one.id.isEmpty && !one.title.isEmpty && !SendPlace.isWiFi(one.id), "\(one.id)")
        }
        let (on, off) = (
            WiredInterface(id: "en1", title: "A", isConnected: true),
            WiredInterface(id: "en2", title: "B", isConnected: false)
        )
        let other = WiredInterface(id: "en3", title: "C", isConnected: true)
        #expect(WiredInterface.obvious(in: []) == nil && WiredInterface.obvious(in: [on, off]) == on)
        #expect(WiredInterface.obvious(in: [off]) == off && WiredInterface.obvious(in: [on, other]) == nil)
    }
}
