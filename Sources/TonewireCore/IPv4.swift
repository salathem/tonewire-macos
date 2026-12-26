// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// IPv4 addresses as plain numbers, so that this module needs no operating system.
public enum IPv4 {
    /// `nil`: these are not four numbers from 0 to 255.
    public static func number(_ address: some StringProtocol) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        // Swift alone would also accept `+1` and `01`.
        let arePlain = parts.allSatisfy { part in
            part.utf8.allSatisfy { (48...57).contains($0) } && (part.count == 1 || part.first != "0")
        }
        guard arePlain else { return nil }
        let numbers = parts.compactMap { UInt8($0) }
        return numbers.count == 4 ? numbers.reduce(0) { $0 << 8 | UInt32($1) } : nil
    }

    public static func text(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String(address >> UInt32($0) & 0xFF) }.joined(separator: ".")
    }

    /// An address that reaches many devices at once: 224.0.0.0 to 239.255.255.255.
    public static func isMulticast(_ address: some StringProtocol) -> Bool {
        number(address).map { $0 >> 28 == 14 } ?? false
    }
}
