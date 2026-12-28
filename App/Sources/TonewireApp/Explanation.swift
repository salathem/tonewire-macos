// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine
import TonewireNet

/// What a light means, in words: a title, and one single sentence that says what to do.
struct Explanation: Equatable {
    enum Help: Equatable { case microphone, localNetwork }

    var title: String
    var text: String
    /// For whoever has to search for the reason. It means nothing to all others.
    var detail: String?
    /// Which page of the system settings helps.
    var help: Help?

    init(_ report: Report) {
        let interface =
            report.setup.map { $0.interfaceTitle.isEmpty ? $0.interface : $0.interfaceTitle } ?? ""
        func say(_ title: Words, _ text: Words) -> (String, String) { (title.text, text.text) }
        (title, text) =
            switch report.light {
            case .green: report.setup?.sends == false
                ? say(.greenListeningTitle, .greenListeningText) : say(.greenTitle, .greenText)
            case .yellow: say(.yellowTitle, .yellowText)
            case .orange(let reason):
                switch reason {
                case .notSetUp: say(.notSetUpTitle, .notSetUpText)
                case .preparing: say(.preparingTitle, .preparingText)
                case .checkingAddress: say(.checkingAddressTitle, .checkingAddressText)
                case .checkingStreams: say(.checkingStreamsTitle, .checkingStreamsText)
                case .cardNotInstalled: say(.cardNotInstalledTitle, .cardNotInstalledText)
                case .cardNotLoaded: say(.cardNotLoadedTitle, .cardNotLoadedText)
                case .cardOutdated: say(.cardOutdatedTitle, .cardOutdatedText)
                case .microphoneQuestion: say(.microphoneQuestionTitle, .microphoneQuestionText)
                case .microphoneDenied: say(.microphoneDeniedTitle, .microphoneDeniedText)
                case .cardFails: say(.cardFailsTitle, .cardFailsText)
                case .audioSystemHangs: say(.audioSystemHangsTitle, .audioSystemHangsText)
                case .addressTaken(let other):
                    (Words.addressTakenTitle.text, Words.addressTakenText.with(IPv4.text(other)))
                case .addressNotAllowed: say(.addressNotAllowedTitle, .addressNotAllowedText)
                case .network(let problem): Self.explain(problem, interface)
                case .nothingChosen: say(.nothingChosenTitle, .nothingChosenText)
                case .incoming(let name, _):
                    (Words.incomingTitle.with(name), Self.sentence(reason, in: report) ?? "")
                }
            }
        switch report.light {
        case .orange(.cardFails(let number)) where number != 0: detail = "Core Audio \(number)"
        case .orange(.network(.system(let number))): detail = "errno \(number)"
        case .orange(.microphoneDenied): help = .microphone
        case .orange(.network(.notPermitted)): help = .localNetwork
        default: break
        }
    }

    static func explain(_ problem: NetworkProblem, _ interface: String) -> (title: String, text: String) {
        func say(_ title: Words, _ text: Words) -> (String, String) { (title.text, text.text) }
        return switch problem {
        case .noInterface: (Words.noInterfaceTitle.text, Words.noInterfaceText.with(interface))
        case .noAddress: (Words.noCableTitle.text, Words.noCableText.with(interface))
        case .wiFi: say(.wiFiTitle, .wiFiText)
        case .notPermitted: say(.networkNotPermittedTitle, .networkNotPermittedText)
        case .portTaken: say(.portTakenTitle, .portTakenText)
        case .unusableTarget: say(.addressNotAllowedTitle, .addressNotAllowedText)
        case .system: say(.networkFailsTitle, .networkFailsText)
        }
    }

    private static func sentence(_ reason: Reason, in report: Report) -> String? {
        guard case .incoming(let name, let state) = reason else { return nil }
        return report.incoming.first { $0.stream.name == name && $0.state == state }
            .flatMap { sentence($0, report.setup) }
    }

    /// What is wrong with a stream that comes in. `nil`: nothing.
    static func sentence(_ report: IncomingReport, _ setup: Setup?) -> String? {
        switch report.state {
        case .playing: report.isUnannounced ? Words.incomingUnannounced.text : nil
        case .silent: Words.incomingSilent.text
        case .checking: Words.incomingChecking.text
        case .missing: Words.incomingMissing.text
        case .unreadable: Words.incomingUnreadable.text
        case .otherChannels(let count): Words.incomingOtherChannels.with(count, report.stream.channels)
        case .otherRate(let rate): Words.incomingOtherRate.with(kiloHertz(rate))
        case .network(let problem): explain(problem, "").title + "."
        case .card: Words.incomingCard.text
        case .tooFewInputs(let room): Words.incomingTooFewInputs.with(room, report.stream.channels)
        case .refused(let refusal, let channels):
            Words.incomingRefused.with(Words.channelCount(channels), reason(.refused(refusal)))
        case .own: Words.incomingOwn.text
        }
    }

    /// Why a stream cannot be chosen, short enough for a list.
    static func reason(_ failure: Engine.AddFailure) -> String {
        guard case .refused(let refusal) = failure else { return Words.notSavedTitle.text }
        return switch refusal {
        case .address: Words.refusedAddress.text
        case .own: Words.refusedOwn.text
        case .alreadyThere: Words.refusedAlreadyThere.text
        case .rate(let rate): Words.refusedRate.with(kiloHertz(rate))
        case .format(let name): Words.refusedFormat.with(name)
        case .channels(let count): Words.refusedChannels.with(count, Incoming.channelLimit)
        case .noInputs(let free): free == 0 ? Words.refusedNoInput.text : Words.refusedFewInputs.with(free)
        case .tooMany: Words.refusedTooMany.with(Incoming.limit)
        }
    }

    private static func kiloHertz(_ rate: Int) -> String {
        (Double(rate) / 1000).formatted(.number.precision(.fractionLength(0...1)))
    }
}

extension Light {
    /// Everything works.
    var isFine: Bool { self == .green || self == .yellow }

    var color: Color {
        switch self {
        case .green: .green
        case .yellow: .yellow
        case .orange: .orange
        }
    }

    /// In the window. Whoever does not see the colors sees the difference all the same.
    var symbol: String {
        switch self {
        case .green: "checkmark"
        case .yellow: "metronome"
        case .orange(let reason): reason.isWaiting ? "hourglass" : "exclamationmark"
        }
    }

    /// In the menu bar, where everything has the same color: full, empty, or a triangle.
    var menuSymbol: String {
        switch self {
        case .green: "waveform.circle.fill"
        case .yellow: "waveform.circle"
        case .orange: "exclamationmark.triangle"
        }
    }
}

extension IncomingState {
    /// The small light of a stream, again also without colors.
    var symbol: String {
        switch self {
        case .playing: "checkmark.circle.fill"
        case .tooFewInputs: "circle.lefthalf.filled"
        case .silent: "speaker.slash.circle"
        case .checking: "hourglass.circle"
        case _ where isImpossible: "xmark.octagon.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .playing, .tooFewInputs: .green
        case .silent, .checking: .secondary
        case _ where isImpossible: .red
        default: .orange
        }
    }
}
