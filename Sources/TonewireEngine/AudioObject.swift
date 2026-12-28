// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Dispatch

/// Anything in the audio system that has properties. If one is missing, or the thing has gone, there is
/// `nil`.
struct AudioObject: Equatable {
    let id: AudioObjectID

    static let system = AudioObject(id: AudioObjectID(kAudioObjectSystemObject))

    private static func address(
        _ what: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: what, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    func value<T: BitwiseCopyable>(
        _ what: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        as type: T.Type = UInt32.self
    ) -> T? {
        var address = Self.address(what, scope)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { room in
            let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, room.baseAddress!)
            return status == noErr && Int(size) == MemoryLayout<T>.size ? room[0] : nil
        }
    }

    func list<T: BitwiseCopyable>(
        _ what: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, of type: T.Type
    ) -> [T] {
        var address = Self.address(what, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<T>.stride
        else { return [] }
        return Array(unsafeUninitializedCapacity: Int(size) / MemoryLayout<T>.stride) { room, count in
            size = UInt32(room.count * MemoryLayout<T>.stride)
            let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, room.baseAddress!)
            count = status == noErr ? Int(size) / MemoryLayout<T>.stride : 0
        }
    }

    /// A text, a list or a dictionary. Apple says that it belongs to whoever has asked.
    func thing(_ what: AudioObjectPropertySelector) -> AnyObject? {
        var address = Self.address(what, kAudioObjectPropertyScopeGlobal)
        var size = UInt32(MemoryLayout<Unmanaged<AnyObject>?>.size)
        var thing: Unmanaged<AnyObject>?
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &thing) == noErr else { return nil }
        return thing?.takeRetainedValue()
    }

    /// Finds something by its name. `nil`: there is none.
    func find(_ what: AudioObjectPropertySelector, _ name: String) -> AudioObject? {
        var address = Self.address(what, kAudioObjectPropertyScopeGlobal)
        var name = name as CFString
        var found = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &name) {
            AudioObjectGetPropertyData(id, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &found)
        }
        return status == noErr && found != kAudioObjectUnknown ? AudioObject(id: found) : nil
    }

    @discardableResult func set<T: BitwiseCopyable>(_ what: AudioObjectPropertySelector, to value: T)
        -> OSStatus
    {
        var address = Self.address(what, kAudioObjectPropertyScopeGlobal)
        var value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }

    @discardableResult func set(_ what: AudioObjectPropertySelector, to thing: CFPropertyList) -> OSStatus {
        var address = Self.address(what, kAudioObjectPropertyScopeGlobal)
        // Core Audio wants the address of a reference to it.
        var reference = Unmanaged.passUnretained(thing)
        return withExtendedLifetime(thing) {
            AudioObjectSetPropertyData(
                id, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: reference)), &reference)
        }
    }

    /// Of every stream of a device on this side, as programs see it.
    func formats(_ scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription] {
        list(kAudioDevicePropertyStreams, scope, of: AudioStreamID.self).compactMap {
            AudioObject(id: $0)
                .value(kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self)
        }
    }

    /// Of all streams of a device on this side.
    func channels(_ scope: AudioObjectPropertyScope) -> Int {
        formats(scope).reduce(0) { $0 + Int($1.mChannelsPerFrame) }
    }

    /// Without this, a program that only records would also keep the outputs of a device running.
    func switchOff(_ scope: AudioObjectPropertyScope, for procedure: AudioDeviceIOProcID) -> OSStatus {
        let count = list(kAudioDevicePropertyStreams, scope, of: AudioStreamID.self).count
        guard count > 0 else { return noErr }
        // At the end of `AudioHardwareIOProcStreamUsage` is a list with a number for every stream. 0 means
        // off.
        let head = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = head + count * MemoryLayout<UInt32>.size
        let whole = max(size, MemoryLayout<AudioHardwareIOProcStreamUsage>.size)
        let room = UnsafeMutableRawPointer.allocate(
            byteCount: whole, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { room.deallocate() }
        room.initializeMemory(as: UInt8.self, repeating: 0, count: whole)
        let usage = room.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(procedure, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        var address = Self.address(kAudioDevicePropertyIOProcStreamUsage, scope)
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(size), room)
    }

    /// Reports every change of a property, until `end`.
    final class Listener {
        private let object: AudioObject
        private var address: AudioObjectPropertyAddress
        private let queue: DispatchQueue
        /// To sign off, Core Audio needs exactly the same block.
        private let block: AudioObjectPropertyListenerBlock

        init?(
            _ object: AudioObject, _ what: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
            on queue: DispatchQueue, _ changed: @escaping @Sendable () -> Void
        ) {
            self.object = object
            self.queue = queue
            address = AudioObject.address(what, scope)
            block = { _, _ in changed() }
            guard AudioObjectAddPropertyListenerBlock(object.id, &address, queue, block) == noErr else {
                return nil
            }
        }

        /// Something that has gone no longer knows its listeners. Then the error is right.
        func end() { _ = AudioObjectRemovePropertyListenerBlock(object.id, &address, queue, block) }
    }
}
