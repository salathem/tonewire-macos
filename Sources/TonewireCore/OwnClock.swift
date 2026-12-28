// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Which clock sets the pace of a stream of our own.
///
/// A talker must not name a clock it does not follow (SPEC section 4). So there is no default, and
/// no case takes free text: whoever names a network clock has to write `following`.
public enum OwnClock: Hashable, Sendable {
    /// Class F: we set the pace ourselves. The hardware address of the network port tells our clock
    /// from others. Always give it if it is known. `nil`: it is not, or the user does not want to
    /// publish it.
    case free(port: MACAddress?)
    /// Class S: our timestamps are those of this network clock.
    case following(PTPClock)

    /// The two lines of the description that belong together.
    var lines: [String] {
        switch self {
        case .free(let port):
            ["a=ts-refclk:" + (port.map { "localmac=\($0.text)" } ?? "local"), "a=mediaclk:sender"]
        case .following(let clock):
            ["a=ts-refclk:\(clock.name)", "a=mediaclk:direct=0"]
        }
    }
}

/// The hardware address of a network port, for example `00-00-5E-00-53-01`.
public struct MACAddress: Hashable, Sendable {
    public let text: String

    /// `nil`: these are not six bytes, or they name no single port. The loopback interface has only
    /// zeros, and an odd first byte stands for a whole group.
    public init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == 6, let first = bytes.first, first & 1 == 0, bytes.contains(where: { $0 != 0 })
        else { return nil }
        text = hardwareText(bytes)
    }
}

/// For example `00-00-5E`.
private func hardwareText(_ bytes: some Collection<UInt8>) -> String {
    bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16, uppercase: true) }.joined(separator: "-")
}

/// A network clock with its domain, for example `ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0`.
public struct PTPClock: Hashable, Sendable {
    /// Exactly as it was announced, so that everybody who follows this clock writes the same.
    public let name: String

    /// The one that a `PTPListener` follows. `nil`: there are only 128 domains.
    package init?(identity: UInt64, domain: UInt8) {
        guard domain < 128 else { return nil }
        let bytes = stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: identity >> UInt64($0)) }
        name = "ptp=IEEE1588-2008:\(hardwareText(bytes)):\(domain)"
    }

    /// From what the talker we follow says about itself (`Announcement.Stream.clock`).
    ///
    /// `nil`: this is not the full name of a clock. Then we cannot say which one it is.
    public init?(announced: String) {
        let parts = announced.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "ptp=IEEE1588-2008" else { return nil }
        let grandmaster = parts[1].split(separator: "-", omittingEmptySubsequences: false)
        // Swift alone would also accept `+1`.
        guard grandmaster.count == 8,
              grandmaster.allSatisfy({ $0.utf8.count == 2 && $0.allSatisfy(\.isHexDigit) }),
              parts[2].utf8.allSatisfy({ (48...57).contains($0) }),
              let domain = UInt8(parts[2]), domain < 128
        else { return nil }
        name = announced
    }
}
