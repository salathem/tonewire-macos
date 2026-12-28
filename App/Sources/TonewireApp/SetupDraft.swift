// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireEngine

/// What the user has entered so far. Only when all of it is right it becomes a `Setup`.
struct SetupDraft: Equatable {
    private let id: UInt64
    private let port: UInt16
    var name: String
    var channels: Int
    var address: String
    /// `nil`: the user still has to choose.
    var interface: WiredInterface.ID?
    private(set) var interfaces: [WiredInterface] = []
    /// What was chosen before. It stays in the list even if it is unplugged right now.
    private let before: WiredInterface?

    /// A new one, or the one there is, to change it.
    init(_ setup: Setup? = nil) {
        id = setup?.id ?? .random(in: 1 ... .max)
        port = setup?.port ?? Setup.usualPort
        name = setup?.name ?? "Tonewire"
        channels = setup?.channels ?? 2
        address = IPv4.text(setup?.firstGroup ?? Setup.randomGroup())
        interface = setup?.interface
        before = setup.map {
            WiredInterface(
                id: $0.interface, title: $0.interfaceTitle.isEmpty ? $0.interface : $0.interfaceTitle,
                isConnected: false)
        }
        interfaces = [before].compactMap(\.self)
    }

    /// If there is only one that can be meant, it is chosen.
    mutating func take(_ all: [WiredInterface]) {
        interfaces = all
        if let before, !all.contains(where: { $0.id == before.id }) { interfaces.append(before) }
        if interface == nil { interface = WiredInterface.obvious(in: all)?.id }
    }

    mutating func takeNewAddress() { address = IPv4.text(Setup.randomGroup()) }

    /// Without what only looks like a space.
    var cleanName: String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Also if something in it is still wrong. `nil`: the address is none at all, or no interface is chosen.
    private var raw: Setup? {
        guard let group = IPv4.number(address.filter { !$0.isWhitespace }) else { return nil }
        let chosen = interfaces.first { $0.id == interface }
        return Setup(
            id: id, name: cleanName, channels: channels,
            interface: interface ?? "", interfaceTitle: chosen?.title ?? "", firstGroup: group, port: port)
    }

    /// `nil`: something is still missing or wrong.
    var setup: Setup? { raw.flatMap { $0.problem == nil ? $0 : nil } }
    var hasWrongAddress: Bool { raw.map { $0.problem == .address } ?? true }
    var hasUnusualAddress: Bool { !hasWrongAddress && raw?.hasUsualAddress == false }

    /// Those the app offers, and the one there is, if somebody has written it into the file.
    var sizes: [Int] {
        Setup.offeredSizes.contains(channels) ? Setup.offeredSizes : Setup.offeredSizes + [channels]
    }
}
