// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SystemConfiguration

/// How to recognise a network again, for permissions that must only count in one of them.
///
/// It is the router that counts, by its hardware address, together with the range of addresses. macOS itself
/// tells networks apart in the same way. A range alone says nothing: half of all homes have the same one. So
/// a network without a router cannot be recognised, and in doubt it is always another one.
struct NetworkMark: Equatable, Sendable {
    /// `nil`: there is a network, but nobody can say which one.
    let id: String?
    /// There is a cable in it, and somebody at the other end.
    let isLinked: Bool

    /// What macOS knows at the moment. It only reads, and asks nobody on the network.
    @Sendable static func now(_ interface: String) -> NetworkMark {
        guard let store = SCDynamicStoreCreate(nil, text("Tonewire"), nil, nil)
        else { return NetworkMark(id: nil, isLinked: true) }
        func value(_ key: String) -> CFDictionary? {
            guard let found = SCDynamicStoreCopyValue(store, text(key)),
                  CFGetTypeID(found) == CFDictionaryGetTypeID()
            else { return nil }
            return unsafeDowncast(found, to: CFDictionary.self)
        }
        // Not every interface says so. Then the address has to be enough.
        let link = value("State:/Network/Interface/\(interface)/Link").flatMap { entry($0, "Active") }
        let isLinked = link.map { CFEqual($0, kCFBooleanTrue) } ?? true

        let services = SCDynamicStoreCopyKeyList(store, text("State:/Network/Service/[^/]+/IPv4"))
        guard let services else { return NetworkMark(id: nil, isLinked: isLinked) }
        for i in 0..<CFArrayGetCount(services) {
            let key = unsafeBitCast(CFArrayGetValueAtIndex(services, i), to: CFString.self)
            guard let found = SCDynamicStoreCopyValue(store, key),
                  CFGetTypeID(found) == CFDictionaryGetTypeID()
            else { continue }
            let service = unsafeDowncast(found, to: CFDictionary.self)
            guard let name = entry(service, "InterfaceName"), CFEqual(name, text(interface)) else { continue }
            return NetworkMark(id: id(of: service), isLinked: isLinked)
        }
        return NetworkMark(id: nil, isLinked: isLinked)
    }

    private static func id(of service: CFDictionary) -> String? {
        guard let router = entry(service, "ARPResolvedHardwareAddress").flatMap(string),
              let address = entry(service, "ARPResolvedIPAddress").flatMap(string),
              !router.isEmpty, !address.isEmpty
        else { return nil }
        let masks = entry(service, "SubnetMasks").flatMap { list -> String? in
            guard CFGetTypeID(list) == CFArrayGetTypeID() else { return nil }
            let list = unsafeDowncast(list, to: CFArray.self)
            guard CFArrayGetCount(list) > 0 else { return nil }
            return string(unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFTypeRef.self))
        }
        return id(router: router, address: address, mask: masks ?? "")
    }

    /// Nobody can read the addresses in it. It only has to be the same every time.
    static func id(router: String, address: String, mask: String) -> String {
        let all = [router.lowercased(), address, mask].joined(separator: " ")
        let number = all.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        let digits = String(number, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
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

    private static func string(_ value: CFTypeRef) -> String? {
        guard CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        let value = unsafeDowncast(value, to: CFString.self)
        var bytes = [CChar](repeating: 0, count: 256)
        guard CFStringGetCString(value, &bytes, bytes.count, CFStringBuiltInEncodings.UTF8.rawValue)
        else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
