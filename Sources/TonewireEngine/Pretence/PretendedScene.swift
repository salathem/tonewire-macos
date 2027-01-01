// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import TonewireCore
import TonewireNet

extension Engine {
    /// It does everything like the real one, but nothing it works with exists.
    public convenience init(
        store: SetupStore, card: PretendedCard, network: PretendedNetwork,
        desk: PretendedDesk = PretendedDesk()
    ) {
        // Nobody there ever takes the sound, so it cannot be seen whether it goes through.
        self.init(
            store,
            Worker.Parts(
                card: card, openOutlet: { network.open($0) { desk.maySend } },
                openInlet: network.listen, openSearch: network.search,
                flows: { _, _ in card.isOpen },
                delay: { _, wanted in wanted }, desk: desk),
            // Its scenes should stay as they are.
            heals: false)
    }
}

/// Everything that a window can show, for `--demo`.
public enum PretendedScene: String, CaseIterable, Sendable {
    case green, yellow, checking
    /// Something should work and does not.
    case reconnecting, gaveUp
    case cardNotInstalled, cardNotLoaded, microphoneQuestion, microphoneDenied, cardFails
    case noInterface, noCable, wiFi, networkNotPermitted, portTaken, networkFails, addressTaken

    /// What others announce in every scene, and how it arrives.
    static func announce(_ network: PretendedNetwork) {
        network.announce("Monitor mix", "239.69.40.1")
        network.announce("Choir", "239.69.40.2", channels: 8)
        network.announce("Click", "239.69.40.3", channels: 1, arrives: .silent)
        network.announce("Old recorder", "239.69.40.4", format: "L16", seenRecently: false, arrives: nil)
        network.announce("Broadcast", "239.69.40.5", rate: 96_000)
        network.announce("Large stage", "239.69.40.6", channels: 16)
        for number in 1...4 { network.announce("Extra \(number)", "239.69.41.\(number)") }
    }

    /// As if somebody had clicked on it.
    public static func choose(_ name: String, in engine: Engine, _ network: PretendedNetwork) {
        guard let setup = engine.setup else { return }
        let found = engine.incoming.choices(in: network.now.found, setup).first {
            $0.entry.stream.name == name
        }
        if let found { try? engine.add(found) }
    }

    public func begin(_ card: PretendedCard, _ network: PretendedNetwork) {
        Self.announce(network)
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
            content.listensFor = [.checking, .reconnecting, .gaveUp].contains(self) ? 3600 * FrameTime.second : FrameTime.second / 2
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
            // Only whoever still needs the microphone is asked for it.
            content.way = [.microphoneQuestion, .microphoneDenied].contains(self)
                ? .microphone(.olderCard) : .shared
            content.failure = self == .cardFails ? -66_748 : nil
            content.programs = [Program(process: 0, bundle: "com.apple.Music")]
        }
    }
}
#endif
