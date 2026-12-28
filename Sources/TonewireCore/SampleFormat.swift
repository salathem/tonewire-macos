// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// How the samples of a stream are written (SPEC section 2).
public enum SampleFormat: Hashable, Sendable {
    /// 24 bits, three bytes per sample.
    case l24
    /// 16 bits, two bytes per sample.
    case l16
    /// Anything else, under the name its talker gives it. Stay silent on it.
    case other(String)

    /// `nil`: nobody knows.
    public var bytesPerSample: Int? {
        switch self {
        case .l24: 3
        case .l16: 2
        case .other: nil
        }
    }

    /// The name as it stands in a description. Upper and lower case mean the same there.
    public init(name: some StringProtocol) {
        self = switch name.uppercased() {
        case "L24": .l24
        case "L16": .l16
        default: .other(Announcement.cleaned(Substring(name)))
        }
    }

    public var name: String {
        switch self {
        case .l24: "L24"
        case .l16: "L16"
        case .other(let name): name
        }
    }
}
