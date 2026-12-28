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
        (title, text) = switch report.light {
        case .green: say(.greenTitle, .greenText)
        case .yellow: say(.yellowTitle, .yellowText)
        case .orange(let reason):
            switch reason {
            case .notSetUp: say(.notSetUpTitle, .notSetUpText)
            case .preparing: say(.preparingTitle, .preparingText)
            case .checkingAddress: say(.checkingAddressTitle, .checkingAddressText)
            case .cardNotInstalled: say(.cardNotInstalledTitle, .cardNotInstalledText)
            case .cardNotLoaded: say(.cardNotLoadedTitle, .cardNotLoadedText)
            case .microphoneQuestion: say(.microphoneQuestionTitle, .microphoneQuestionText)
            case .microphoneDenied: say(.microphoneDeniedTitle, .microphoneDeniedText)
            case .cardFails: say(.cardFailsTitle, .cardFailsText)
            case .audioSystemHangs: say(.audioSystemHangsTitle, .audioSystemHangsText)
            case .addressTaken(let other):
                (Words.addressTakenTitle.text, Words.addressTakenText.with(IPv4.text(other)))
            case .addressNotAllowed: say(.addressNotAllowedTitle, .addressNotAllowedText)
            case .network(let problem):
                switch problem {
                case .noInterface: (Words.noInterfaceTitle.text, Words.noInterfaceText.with(interface))
                case .noAddress: (Words.noCableTitle.text, Words.noCableText.with(interface))
                case .wiFi: say(.wiFiTitle, .wiFiText)
                case .notPermitted: say(.networkNotPermittedTitle, .networkNotPermittedText)
                case .portTaken: say(.portTakenTitle, .portTakenText)
                case .unusableTarget: say(.addressNotAllowedTitle, .addressNotAllowedText)
                case .system: say(.networkFailsTitle, .networkFailsText)
                }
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
}

extension Light {
    /// Everything goes out.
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
