// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// One stream on its way: it listens, sends, fades out and is done. If it begins again, it is a new one.
///
/// Nothing in here puts a packet on the network. Only `SendSocket` can do that.
final class OutgoingStream: Sendable {
    enum Step: Int, AtomicRepresentable {
        /// Is somebody else at this address?
        case listening
        case sending
        /// It fades out.
        case ending
        case done
        /// Somebody else is there. From time to time it listens again.
        case taken
        /// Nothing may ever go there.
        case notAllowed
    }

    let stream: OwnStream
    let source: any BlockSource
    let step: Atomic<Step>
    /// Who else is there, if it is `taken`.
    let takenBy = Atomic<UInt32>(0)
    /// Since when that is known. It stays while it listens again, until something else is known.
    let takenSince = Atomic(OutgoingStream.never)
    static let never = Int64.max
    /// The last error, with the number of the system. 0: it works.
    let error = Atomic<Int32>(0)
    /// The same for its announcements.
    let announcementError = Atomic<Int32>(0)
    /// The last one that went out. The real-time thread never touches it.
    let announcement = Mutex<OwnAnnouncement?>(nil)
    /// How late a packet went out at most.
    let lateness = Atomic<Int64>(0)
    // Since it began, see `SendingGaps`.
    private let stalls = Atomic(0)
    private let longestStall = Atomic<Int64>(0)
    private let leftOut = Atomic(0)
    private let refused = Atomic(0)
    /// So many packets are on their way.
    let packets = Atomic(0)

    // Only the real-time thread uses these.
    private nonisolated(unsafe) let packet: UnsafeMutableRawBufferPointer
    private nonisolated(unsafe) let samples: UnsafeMutablePointer<Float>
    private nonisolated(unsafe) var sequenceNumber = UInt16.random(in: 0 ... .max)
    /// 0: silent, 1: as loud as the source.
    private nonisolated(unsafe) var fade: Float = 0

    private static let header = 12
    /// 5 ms.
    private static let fadeStep: Float = 1 / 240
    private static let beginnings = Atomic(UInt32.random(in: 0...255))

    init(_ stream: OwnStream, from source: any BlockSource) {
        self.stream = stream
        self.source = source
        step = Atomic(stream.target == nil ? .notAllowed : .listening)
        let count = SendClock.frames * stream.channels
        packet = .allocate(byteCount: Self.header + count * (stream.format == .l16 ? 2 : 3), alignment: 16)
        packet.initializeMemory(as: UInt8.self, repeating: 0)
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
        packet[0] = 0x80
        packet[1] = OwnAnnouncement.payloadType
        // Another one for every beginning: the numbers of the packets start anew, and a listener should
        // notice that (SPEC section 5).
        let number = Self.beginnings.wrappingAdd(1, ordering: .relaxed).newValue & 0xFF
        put(OwnAnnouncement.ssrcBase(for: stream.id) | number, at: 8)
    }

    deinit {
        packet.deallocate()
        samples.deallocate()
    }

    /// Whoever is sending fades out first. All others are done at once.
    func end() {
        if step.compareExchange(expected: .sending, desired: .ending, ordering: .relaxed).exchanged { return }
        if step.load(ordering: .relaxed) != .ending { step.store(.done, ordering: .relaxed) }
    }

    /// Only from `listening`: in the meantime somebody may have ended it.
    func finishListening(_ next: Step, takenBy source: UInt32 = 0) {
        if next == .taken {
            takenBy.store(source, ordering: .relaxed)
            takenSince.store(HostClock.now, ordering: .relaxed)
        }
        let works = step.compareExchange(expected: .listening, desired: next, ordering: .releasing).exchanged
        if works, next != .taken { takenSince.store(Self.never, ordering: .relaxed) }
    }

    /// Only if it is `taken`: perhaps the other one has gone.
    func listenAgain() {
        _ = step.compareExchange(expected: .taken, desired: .listening, ordering: .releasing)
    }

    /// The real-time thread should send it, as soon as there is a socket.
    var isActive: Bool {
        let step = step.load(ordering: .relaxed)
        return step == .sending || step == .ending
    }

    var isOver: Bool {
        let step = step.load(ordering: .relaxed)
        return step == .ending || step == .done
    }

    /// From any thread.
    var gaps: SendingGaps {
        SendingGaps(
            stalls: stalls.load(ordering: .relaxed), longestStall: longestStall.load(ordering: .relaxed),
            leftOut: leftOut.load(ordering: .relaxed), refused: refused.load(ordering: .relaxed))
    }

    // MARK: - The real-time thread

    var isSilent: Bool { fade == 0 }

    /// This computer was too busy for so long.
    func noteStall(_ duration: Int64, isNew: Bool, leftOut packets: Int) {
        if isNew { stalls.add(1, ordering: .relaxed) }
        longestStall.max(duration, ordering: .relaxed)
        leftOut.add(packets, ordering: .relaxed)
    }

    /// Nothing goes out for a while. After that it begins from silence.
    func rest() { fade = 0 }

    /// Takes one block of the source and brings it on its way. `due`: when its last frame is over.
    /// `isOpen`: it may be heard. Otherwise it fades out.
    func deliver(timestamp: UInt32, due: Int64, isOpen: Bool, over socket: SendSocket) {
        let (frames, channels) = (SendClock.frames, stream.channels)
        samples.update(repeating: 0, count: frames * channels)
        let time = due - FrameTime.duration(ofFrames: Int64(frames))
        let hasSound = source.fill(OutgoingBlock(time: time, channels: channels, samples: samples))
        // Whatever it has left behind does not go out.
        if !hasSound { fade = 0 }
        let isL16 = stream.format == .l16
        var place = Self.header
        for frame in 0..<frames {
            fade = isOpen && hasSound ? min(1, fade + Self.fadeStep) : max(0, fade - Self.fadeStep)
            let level = fade * fade * (3 - 2 * fade)
            for channel in 0..<channels {
                let sample = samples[channel * frames + frame]
                let sound = sample.isFinite ? min(max(sample, -1), 1) * level : 0
                // The highest byte first. The largest number is one less than the smallest.
                if isL16 {
                    let number = Int32(min(sound * 32_768, 32_767).rounded())
                    packet[place] = UInt8(truncatingIfNeeded: number >> 8)
                    packet[place + 1] = UInt8(truncatingIfNeeded: number)
                    place += 2
                } else {
                    let number = Int32(min(sound * 8_388_608, 8_388_607).rounded())
                    packet[place] = UInt8(truncatingIfNeeded: number >> 16)
                    packet[place + 1] = UInt8(truncatingIfNeeded: number >> 8)
                    packet[place + 2] = UInt8(truncatingIfNeeded: number)
                    place += 3
                }
            }
        }
        packet[2] = UInt8(truncatingIfNeeded: sequenceNumber >> 8)
        packet[3] = UInt8(truncatingIfNeeded: sequenceNumber)
        sequenceNumber &+= 1
        put(timestamp, at: 4)
        noteResult(socket.transmit(UnsafeRawBufferPointer(packet)))
    }

    /// If the system had no room for it, the packet is gone, but it has used its number. So whoever listens
    /// notices that it is missing.
    func noteResult(_ number: Int32) {
        if number == 0 { packets.add(1, ordering: .relaxed) }
        if number == ENOBUFS || number == EAGAIN { refused.add(1, ordering: .relaxed) }
        error.store(number, ordering: .relaxed)
    }

    private func put(_ number: UInt32, at place: Int) {
        packet.storeBytes(of: number.bigEndian, toByteOffset: place, as: UInt32.self)
    }
}
