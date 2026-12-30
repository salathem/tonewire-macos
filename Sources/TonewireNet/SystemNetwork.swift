// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import SystemConfiguration
import TonewireCore

/// What macOS says about one network service. An interface can have several, for example one with a fixed
/// address and one with DHCP.
struct NetworkService: Equatable, Sendable {
    var interface: String
    /// Every address has its mask at the same place.
    var addresses: [String]
    var masks: [String]
    /// The router that it names, whether that answers or not.
    var named: String?
    /// Of the router, as soon as it has answered.
    var hardware: String?
    var router: String?
}

extension NetworkSighting {
    /// What macOS knows about an interface at the moment. It only reads, and asks nobody on the network.
    @Sendable static func now(_ interface: String, _ ours: UInt32?) -> NetworkSighting {
        guard let store = SCDynamicStoreCreate(nil, text("Tonewire"), nil, nil)
        else { return NetworkSighting(isLinked: false, address: nil) }
        func value(_ key: CFString) -> CFDictionary? {
            guard let found = SCDynamicStoreCopyValue(store, key),
                  CFGetTypeID(found) == CFDictionaryGetTypeID()
            else { return nil }
            return unsafeDowncast(found, to: CFDictionary.self)
        }
        // Not every interface says so. Then the address has to be enough.
        let link = value(text("State:/Network/Interface/\(interface)/Link")).flatMap { entry($0, "Active") }
        let isLinked = link.map { CFEqual($0, kCFBooleanTrue) } ?? (ours != nil)
        // The cable is in, but it takes a few seconds until there is an address.
        guard let ours else { return NetworkSighting(isLinked: isLinked, address: nil) }
        let keys = SCDynamicStoreCopyKeyList(store, text("State:/Network/Service/[^/]+/IPv4"))
        let services = (0..<(keys.map(CFArrayGetCount) ?? 0)).compactMap { i -> NetworkService? in
            guard let service = value(unsafeBitCast(CFArrayGetValueAtIndex(keys, i), to: CFString.self)),
                  let name = entry(service, "InterfaceName").flatMap(string)
            else { return nil }
            return NetworkService(
                interface: name, addresses: strings(service, "Addresses"),
                masks: strings(service, "SubnetMasks"), named: entry(service, "Router").flatMap(string),
                hardware: entry(service, "ARPResolvedHardwareAddress").flatMap(string),
                router: entry(service, "ARPResolvedIPAddress").flatMap(string))
        }
        return sighting(of: services, at: interface, ours, isLinked: isLinked) {
            NeighbourTable.neighbour($0, on: if_nametoindex(interface))
        }
    }

    /// The services come in no particular order. Only the one with `ours` counts, because from there we send.
    /// `neighbour`: who has this address, if the system has heard from him.
    static func sighting(
        of services: [NetworkService], at interface: String, _ ours: UInt32, isLinked: Bool,
        neighbour: (UInt32) -> NeighbourTable.Neighbour? = { _ in nil }
    ) -> NetworkSighting {
        var new = NetworkSighting(isLinked: isLinked, address: ours)
        for service in services where service.interface == interface {
            guard let place = service.addresses.firstIndex(of: IPv4.text(ours)) else { continue }
            if service.masks.indices.contains(place) { new.mask = IPv4.number(service.masks[place]) ?? 0 }
            let (hardware, router) = (service.hardware ?? "", service.router ?? "")
            if !hardware.isEmpty, !router.isEmpty {
                new.router = .known(hardware: hardware, address: router)
                return new
            }
            // Perhaps another service with the same address knows more.
            if let named = service.named {
                let heard = IPv4.number(named).flatMap(neighbour)
                new.router = heard.map { .heard(hardware: $0.hardware, address: named, age: $0.age) }
                    ?? .expected
            }
        }
        return new
    }

    private static func text(_ text: String) -> CFString {
        CFStringCreateWithCString(nil, text, CFStringBuiltInEncodings.UTF8.rawValue)
    }

    private static func entry(_ dictionary: CFDictionary, _ key: String) -> CFTypeRef? {
        let name = text(key)
        return withExtendedLifetime(name) {
            CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(name).toOpaque())
                .map { unsafeBitCast($0, to: CFTypeRef.self) }
        }
    }

    private static func strings(_ dictionary: CFDictionary, _ key: String) -> [String] {
        guard let list = entry(dictionary, key), CFGetTypeID(list) == CFArrayGetTypeID() else { return [] }
        let all = unsafeDowncast(list, to: CFArray.self)
        return (0..<CFArrayGetCount(all)).map {
            string(unsafeBitCast(CFArrayGetValueAtIndex(all, $0), to: CFTypeRef.self)) ?? ""
        }
    }

    private static func string(_ value: CFTypeRef) -> String? {
        guard CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        let value = unsafeDowncast(value, to: CFString.self)
        var bytes = [CChar](repeating: 0, count: 256)
        guard CFStringGetCString(value, &bytes, bytes.count, CFStringBuiltInEncodings.UTF8.rawValue)
        else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
