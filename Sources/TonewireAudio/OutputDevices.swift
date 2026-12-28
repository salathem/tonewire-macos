// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Synchronization
import TonewireNet

/// What a card is opened for.
enum OutputPurpose: Sendable {
    /// Somebody follows its speed. It only gets silence.
    case pace
    /// Somebody listens with it.
    case listening
}

/// Whatever fills the blocks of a card. **It runs on the real-time thread of the card,** so it takes no lock,
/// waits for nothing and allocates no memory.
protocol OutputBlocks: Sendable {
    /// Everything in there is silent already. What it does not fill stays so.
    func play(_ output: UnsafeMutableAudioBufferListPointer, at stamp: AudioTimeStamp)
}

/// The sound cards that this library may open. Tests pretend them, so that no real one is ever opened there.
protocol OutputDevices: Sendable {
    func all(for purpose: OutputPurpose) -> [AudioDeviceClock.Device]
    /// It runs until `close`. `make` gets its rate, and gives what fills its blocks. `nil`: nobody can do
    /// that.
    func open(
        _ uid: String, for purpose: OutputPurpose, _ make: (_ rate: Double) -> (any OutputBlocks)?
    ) throws(OutputFailure) -> any OpenOutput
}

/// One that runs because of us.
protocol OpenOutput {
    /// Frames per second at the moment. `nil`: the card has gone.
    var rate: Double? { get }
    func close()
}

struct OutputFailure: Error, Equatable {
    /// With the number of the system. `missing`: there is no such card.
    let number: Int32
    static let missing = OutputFailure(number: 0)
    /// Another program has it for itself alone.
    static let inUse = OutputFailure(number: kAudioDevicePermissionsError)
}

/// Brings pairs of a frame and its time from the real-time thread of a card to another one. Takes no lock,
/// waits for nothing and allocates no memory.
final class Beats: OutputBlocks {
    private static let size = 512

    // Data races: the thread of the card only writes behind `written`, and the other one only reads up to
    // there.
    private nonisolated(unsafe) let pairs = UnsafeMutablePointer<(frame: Double, ticks: UInt64)>.allocate(
        capacity: size)
    private let written = Atomic(0)
    private let read = Atomic(0)

    init() { pairs.initialize(repeating: (0, 0), count: Self.size) }
    deinit { pairs.deallocate() }

    func play(_: UnsafeMutableAudioBufferListPointer, at stamp: AudioTimeStamp) {
        guard stamp.mFlags.isSuperset(of: [.sampleTimeValid, .hostTimeValid]) else { return }
        note(frame: stamp.mSampleTime, ticks: stamp.mHostTime)
    }

    /// Only from the thread of the card. If nobody reads, the newest ones get lost.
    func note(frame: Double, ticks: UInt64) {
        let count = written.load(ordering: .relaxed)
        guard count - read.load(ordering: .acquiring) < Self.size else { return }
        pairs[count % Self.size] = (frame, ticks)
        written.store(count + 1, ordering: .releasing)
    }

    /// Only from one other thread. `nil`: there is nothing more.
    func next() -> (frame: Double, time: Int64)? {
        let count = read.load(ordering: .relaxed)
        guard count < written.load(ordering: .acquiring) else { return nil }
        let pair = pairs[count % Self.size]
        read.store(count + 1, ordering: .releasing)
        return (pair.frame, HostClock.time(ofTicks: pair.ticks))
    }
}

/// The real ones. **This is the only file in the library that opens a sound card.**
///
/// It changes nothing about the card: neither its rate nor its block size nor its volume, and other programs
/// may use it at the same time. All inputs are switched off for us before it starts, because macOS would ask
/// for the microphone otherwise. If that does not work, it does not start at all.
struct SystemOutputDevices: OutputDevices {
    /// Only these have a crystal of their own. What a program pretends has no speed worth following.
    private static let steady: Set<UInt32> = [
        kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI,
        kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeThunderbolt,
        kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAVB,
    ]
    /// Good enough to listen with. Virtual cards and those that are put together from others are not in here:
    /// our own one could be behind them, and then what somebody hears would go out into the network.
    private static let audible = steady.union([
        kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
    ])
    /// Our own cards have these at the beginning of their names.
    private static let ourselves = "org.tonewire."

    func all(for purpose: OutputPurpose) -> [AudioDeviceClock.Device] {
        Self.list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { id in
            guard let uid = Self.usableName(of: id, purpose),
                  let name = Self.text(id, kAudioObjectPropertyName)
            else { return nil }
            return AudioDeviceClock.Device(uid: uid, name: name)
        }
    }

    private static func usableName(of id: AudioObjectID, _ purpose: OutputPurpose) -> String? {
        guard let kind: UInt32 = value(id, kAudioDevicePropertyTransportType),
              (purpose == .pace ? steady : audible).contains(kind),
              value(id, kAudioDevicePropertyIsHidden) as UInt32? ?? 0 == 0,
              !list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).isEmpty,
              let uid = text(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(ourselves)
        else { return nil }
        return uid
    }

    func open(
        _ uid: String, for purpose: OutputPurpose, _ make: (_ rate: Double) -> (any OutputBlocks)?
    ) throws(OutputFailure) -> any OpenOutput {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let found = Self.list(system, kAudioHardwarePropertyDevices).first {
            Self.usableName(of: $0, purpose) == uid
        }
        guard let id = found, let rate: Double = Self.value(id, kAudioDevicePropertyNominalSampleRate)
        else { throw .missing }
        // -1: nobody. We only look, and never take a card for ourselves alone.
        let owner: pid_t = Self.value(id, kAudioDevicePropertyHogMode) ?? -1
        guard owner == -1 || owner == getpid() else { throw .inUse }
        // In any other format, the numbers would be noise.
        guard purpose == .pace || Self.isReadable(id), let blocks = make(rate)
        else { throw OutputFailure(number: kAudioDeviceUnsupportedFormatError) }
        // The first time in a program, Swift needs a little memory for these types. An empty block does no
        // harm.
        var nothing = AudioBufferList()
        withUnsafeMutablePointer(to: &nothing) {
            blocks.play(UnsafeMutableAudioBufferListPointer($0), at: AudioTimeStamp())
        }
        var procedure: AudioDeviceIOProcID?
        // Without a queue the block runs right on the real-time thread. It holds on to `blocks`, so even a
        // last call that comes late does no harm.
        var status = AudioDeviceCreateIOProcIDWithBlock(&procedure, id, nil) { _, _, _, output, time in
            let output = UnsafeMutableAudioBufferListPointer(output)
            for i in 0..<output.count {
                guard let data = output[i].mData else { continue }
                data.initializeMemory(as: UInt8.self, repeating: 0, count: Int(output[i].mDataByteSize))
            }
            blocks.play(output, at: time.pointee)
        }
        guard status == noErr, let procedure else { throw OutputFailure(number: status) }
        status = Self.switchOffInputs(of: id, for: procedure)
        if status == noErr { status = AudioDeviceStart(id, procedure) }
        guard status == noErr else {
            _ = AudioDeviceDestroyIOProcID(id, procedure)
            throw OutputFailure(number: status)
        }
        return Running(id: id, procedure: procedure)
    }

    private static func isReadable(_ id: AudioObjectID) -> Bool {
        list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).allSatisfy { stream in
            guard let format: AudioStreamBasicDescription = value(stream, kAudioStreamPropertyVirtualFormat)
            else { return false }
            return format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
                && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
        }
    }

    private struct Running: OpenOutput {
        let id: AudioObjectID
        let procedure: AudioDeviceIOProcID

        var rate: Double? {
            guard SystemOutputDevices.value(id, kAudioDevicePropertyDeviceIsAlive) as UInt32? == 1
            else { return nil }
            return SystemOutputDevices.value(id, kAudioDevicePropertyNominalSampleRate)
        }

        func close() {
            // Both report an error if the card has already gone. Then there is nothing left to do.
            _ = AudioDeviceStop(id, procedure)
            _ = AudioDeviceDestroyIOProcID(id, procedure)
        }
    }

    /// Without inputs nobody records anything, and macOS does not ask for the microphone.
    private static func switchOffInputs(
        of id: AudioObjectID, for procedure: AudioDeviceIOProcID
    ) -> OSStatus {
        let count = list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count
        guard count > 0 else { return noErr }
        // At the end of `AudioHardwareIOProcStreamUsage` is a list with a number for every stream. 0 means
        // off.
        let head = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = head + count * MemoryLayout<UInt32>.size
        let whole = max(size, MemoryLayout<AudioHardwareIOProcStreamUsage>.size)
        let room = UnsafeMutableRawPointer.allocate(
            byteCount: whole, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { room.deallocate() }
        func prepare(_ value: UInt8) {
            room.initializeMemory(as: UInt8.self, repeating: value, count: whole)
            let usage = room.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            usage.pointee.mIOProc = unsafeBitCast(procedure, to: UnsafeMutableRawPointer.self)
            usage.pointee.mNumberStreams = UInt32(count)
        }
        var address = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        prepare(0)
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(size), room)
        guard status == noErr else { return status }
        // It is not enough that nobody complains.
        prepare(1)
        var found = UInt32(size)
        let read = AudioObjectGetPropertyData(id, &address, 0, nil, &found, room)
        guard read == noErr else { return read }
        let isOff = (0..<count).allSatisfy {
            room.loadUnaligned(fromByteOffset: head + $0 * MemoryLayout<UInt32>.size, as: UInt32.self) == 0
        }
        return isOff ? noErr : kAudioHardwareIllegalOperationError
    }

    // MARK: - Properties

    private static func address(
        _ what: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: what, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T: BitwiseCopyable>(
        _ id: AudioObjectID, _ what: AudioObjectPropertySelector
    ) -> T? {
        var address = address(what)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { room in
            let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, room.baseAddress!)
            return status == noErr && Int(size) == MemoryLayout<T>.size ? room[0] : nil
        }
    }

    private static func list(
        _ id: AudioObjectID, _ what: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = address(what, scope)
        var size: UInt32 = 0
        let one = MemoryLayout<AudioObjectID>.size
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, Int(size) >= one
        else { return [] }
        return Array(unsafeUninitializedCapacity: Int(size) / one) { room, count in
            let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, room.baseAddress!)
            count = status == noErr ? min(Int(size) / one, room.count) : 0
        }
    }

    private static func text(_ id: AudioObjectID, _ what: AudioObjectPropertySelector) -> String? {
        var address = address(what)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var text: Unmanaged<CFString>?
        // Apple says that it belongs to whoever has asked.
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &text) == noErr else { return nil }
        return text.map { $0.takeRetainedValue() as String }
    }
}
