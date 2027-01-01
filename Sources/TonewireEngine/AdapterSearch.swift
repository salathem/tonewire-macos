// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import TonewireCore

/// The network adapter that somebody has chosen is not there.
public struct MissingAdapter: Equatable, Sendable {
    /// As a person knows it.
    public var title: String
    /// What could be chosen instead. Those with a cable come first.
    public var others: [WiredInterface]
    /// The only one with a cable. Nobody takes it without being asked.
    public var suggestion: WiredInterface?
    /// Another one has its name now. Nothing may go out there.
    var isReplaced = false

    public init(title: String, others: [WiredInterface], suggestion: WiredInterface?) {
        (self.title, self.others, self.suggestion) = (title, others, suggestion)
    }
}

/// Finds the adapter that somebody has chosen, whatever the system calls it today. An adapter for USB often has
/// another name after it was plugged in elsewhere, and a new one never has the name of the old one.
///
/// **It never takes another adapter by itself.** Only a person knows which network is meant.
struct AdapterSearch {
    enum Finding: Equatable {
        case fine
        /// It is there, and now it is known who it is. Setups from before version 0.4.0 only know its name.
        case learned(hardware: String)
        /// The same one, with another name.
        case moved(WiredInterface)
        case missing(MissingAdapter)
    }

    static func find(_ setup: Setup, in all: [WiredInterface]) -> Finding {
        let here = all.first { $0.id == setup.interface }
        if let wanted = setup.interfaceHardware {
            // Nobody can say anything against one that does not say who it is.
            if let here, here.hardware == wanted || here.hardware == nil { return .fine }
            if let moved = all.first(where: { $0.hardware == wanted }) { return .moved(moved) }
        } else if let here { return here.hardware.map(Finding.learned) ?? .fine }
        let connected = all.filter(\.isConnected)
        var missing = MissingAdapter(
            title: setup.interfaceTitle.isEmpty ? setup.interface : setup.interfaceTitle, others: all,
            suggestion: connected.count == 1 ? connected[0] : nil)
        missing.isReplaced = here != nil
        return .missing(missing)
    }

    /// How often it looks as long as something is wrong. The system needs some milliseconds to answer.
    private static let pause = 2 * FrameTime.second
    private var last: (interface: String, hardware: String?, number: UInt32, time: Int64, isFine: Bool)?

    /// Whether it is time to look. `number`: what the system calls the interface with this name at the moment,
    /// 0 if there is none. Every adapter that is plugged in gets another one.
    func isDue(_ setup: Setup, number: UInt32, at now: Int64) -> Bool {
        guard let last, last.interface == setup.interface, last.hardware == setup.interfaceHardware,
              last.number == number
        else { return true }
        return !last.isFine && now - last.time >= Self.pause
    }

    mutating func looked(_ setup: Setup, number: UInt32, at now: Int64, isFine: Bool) {
        last = (setup.interface, setup.interfaceHardware, number, now, isFine)
    }

    /// Where it looks. Only tests have another one.
    struct Place: Sendable {
        var all: @Sendable () -> [WiredInterface] = WiredInterface.all
        var number: @Sendable (_ interface: String) -> UInt32 = { if_nametoindex($0) }
    }
}
