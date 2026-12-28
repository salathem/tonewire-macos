// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireAudio

/// A buffer that is made once, when somebody first needs it, and then stays. Any thread may ask for it, also
/// a real-time one: `load` takes no lock and allocates nothing.
///
/// `AtomicLazyReference` of the standard library does the same, and just as well. But it lies in the system,
/// where the thread sanitizer cannot see that it keeps the order. So it reports a data race where there is
/// none. **It is only for this one type on purpose:** as a generic type it allocated memory in `load`.
struct LazyBuffer: ~Copyable, Sendable {
    /// The address, with a claim on the object. 0: there is none yet.
    private let place = Atomic<UInt>(0)

    deinit { Self.reference(place.load(ordering: .acquiring))?.release() }

    func load() -> NetworkToCard? {
        Self.reference(place.load(ordering: .acquiring))?.takeUnretainedValue()
    }

    /// The result is the one that everybody gets from now on. If somebody else was faster, that is his.
    func storeIfNil(_ new: NetworkToCard) -> NetworkToCard {
        let mine = Unmanaged.passRetained(new)
        let (isMine, first) = place.compareExchange(
            expected: 0, desired: UInt(bitPattern: mine.toOpaque()), ordering: .acquiringAndReleasing)
        guard !isMine, let theirs = Self.reference(first) else { return new }
        mine.release()
        return theirs.takeUnretainedValue()
    }

    private static func reference(_ address: UInt) -> Unmanaged<NetworkToCard>? {
        guard let pointer = UnsafeRawPointer(bitPattern: address) else { return nil }
        return Unmanaged.fromOpaque(pointer)
    }
}
