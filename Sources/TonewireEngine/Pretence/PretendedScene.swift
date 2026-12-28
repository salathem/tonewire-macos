// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import TonewireCore
import TonewireNet

extension Engine {
    /// It does everything like the real one, but nothing it works with exists.
    public convenience init(store: SetupStore, card: PretendedCard, network: PretendedNetwork) {
        // Nobody there ever takes the sound, so it cannot be seen whether it goes through.
        self.init(store, Worker.Parts(card: card, openOutlet: network.open) { _, _ in card.isOpen })
    }
}

/// Everything that a window can show, for `--demo`.
public enum PretendedScene: String, CaseIterable, Sendable {
    case green, yellow, checking
    case cardNotInstalled, cardNotLoaded, microphoneQuestion, microphoneDenied, cardFails
    case noInterface, noCable, wiFi, networkNotPermitted, portTaken, networkFails, addressTaken

    public func begin(_ card: PretendedCard, _ network: PretendedNetwork) {
        let problem: NetworkProblem? = switch self {
        case .noInterface: .noInterface
        case .noCable: .noAddress
        case .wiFi: .wiFi
        case .networkNotPermitted: .notPermitted(65)
        case .portTaken: .portTaken
        case .networkFails: .system(12)
        default: nil
        }
        network.change { content in
            content.problem = problem
            content.clock = self == .yellow ? nil : PretendedNetwork.clock
            content.taken =
                self == .addressTaken ? [IPv4.number("239.69.10.1")!: IPv4.number("192.0.2.77")!] : [:]
            content.listensFor = self == .checking ? 3600 * FrameTime.second : FrameTime.second / 2
        }
        card.change { content in
            content.isInstalled = self != .cardNotInstalled
            content.isLoaded = ![.cardNotInstalled, .cardNotLoaded].contains(self)
            content.permission = switch self {
            case .microphoneQuestion: .undecided
            case .microphoneDenied: .denied
            default: .granted
            }
            content.answer = nil
            content.failure = self == .cardFails ? -66_748 : nil
            content.programs = [Program(process: 0, bundle: "com.apple.Music")]
        }
    }
}
#endif
