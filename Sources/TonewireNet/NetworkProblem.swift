// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// What stands in the way between this computer and the network. What a talker does wrong is a
/// `StreamState`.
///
/// Only values, no sentences: how to say it to the user is up to the app.
public enum NetworkProblem: Error, Hashable, Sendable {
    /// There is no such interface at the moment.
    case noInterface
    /// Nothing arrives, and the interface has no address: probably there is no cable in it.
    case noAddress
    /// This is not a multicast address, or the port is zero.
    case unusableTarget
    /// Another program has the port and does not share it.
    case portTaken
    /// The system does not let this program into the network. With the number of the system (`errno`).
    case notPermitted(Int32)
    /// Anything else, with the number of the system (`errno`).
    case system(Int32)

    init(number: Int32) {
        self = switch number {
        case EADDRINUSE: .portTaken
        case EACCES, EPERM: .notPermitted(number)
        default: .system(number)
        }
    }
}
