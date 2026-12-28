// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Foundation
import Testing
@testable import TonewireAudio
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// Blocks as Core Audio gives them, but nobody ever asks Core Audio.
private final class Blocks {
    let list: UnsafeMutableAudioBufferListPointer
    var time = AudioTimeStamp()
    private let sizes: [Int]
    private let frames: Int

    /// `sizes`: how many channels are in every buffer. The first one of the whole list has the value 0.01,
    /// the next one 0.02, and so on.
    init(_ sizes: [Int], frames: Int = 256) {
        (self.sizes, self.frames) = (sizes, frames)
        list = AudioBufferList.allocate(maximumBuffers: max(1, sizes.count))
        list.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(sizes.count)
        var first = 0
        for (i, size) in sizes.enumerated() {
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: max(1, size * frames))
            for frame in 0..<frames {
                for channel in 0..<size { samples[frame * size + channel] = Float(first + channel + 1) / 100 }
            }
            list[i] = AudioBuffer(
                mNumberChannels: UInt32(size), mDataByteSize: UInt32(size * frames * 4), mData: samples)
            first += size
        }
        time.mFlags = .hostTimeValid
    }

    deinit {
        for buffer in list { buffer.mData?.deallocate() }
        list.unsafeMutablePointer.deallocate()
    }

    func give(to sound: CardSound, _ count: Int = 1) {
        for _ in 0..<count {
            time.mHostTime = mach_absolute_time()
            sound.take(UnsafePointer(list.unsafePointer), &time)
        }
    }
}

@Suite struct CardSoundTests {
    private func new(_ channels: Int) -> (CardToNetwork, CardSound, BlockCounter) {
        let toNetwork = CardToNetwork(rate: 48_000, channels: channels)!
        for channel in 0..<channels { toNetwork.connect(channel, to: NetworkChannel(card: channel)!) }
        let blocks = BlockCounter()
        return (toNetwork, CardSound(into: toNetwork, counting: blocks), blocks)
    }

    @Test("Every channel ends up in its place, whether the card gives one buffer or many", arguments: [
        [8], [1, 1, 1, 1, 1, 1, 1, 1], [2, 6], [3, 0, 5], [64], [1], [32, 32],
    ])
    func places(_ sizes: [Int]) {
        let channels = sizes.reduce(0, +)
        let (toNetwork, sound, blocks) = new(channels)
        Blocks(sizes).give(to: sound)
        #expect(blocks.value == 1)
        for channel in 0..<64 {
            let peak = toNetwork.takePeak(of: NetworkChannel(card: channel)!)
            #expect(peak == (channel < channels ? Float(channel + 1) / 100 : 0), "\(channel)")
        }
    }

    @Test("Other channels than expected: the block is left out, and does not count", arguments: [
        [7], [9], [], [0], [4, 5], [2, 2, 2],
    ])
    func wrongChannels(_ sizes: [Int]) {
        let (toNetwork, sound, blocks) = new(8)
        Blocks(sizes).give(to: sound)
        let empty = Blocks([8], frames: 0)
        empty.give(to: sound)
        #expect(blocks.value == 0 && toNetwork.takePeak(of: NetworkChannel(card: 0)!) == 0)
    }

    /// 0.01 at the first input, 0.02 at the next one, and so on, all from the network. `alone`: these streams
    /// have a buffer of their own.
    private func playing(_ channels: Int, alone: Set<Int> = []) -> (StreamInputs, NetworkSound, BlockCounter)
    {
        let fromNetwork = StreamInputs(channels: channels)
        let lanes = (0..<8).map { slot -> StreamInputs.Lane? in
            let count = min(8, channels - slot * 8)
            guard count > 0 else { return nil }
            return StreamInputs.Lane(first: slot * 8, channels: count, delay: alone.contains(slot) ? 20 : nil)
        }
        #expect(fromNetwork.arrange(lanes, at: 0))
        let blocks = BlockCounter()
        return (fromNetwork, NetworkSound(from: fromNetwork, counting: blocks), blocks)
    }

    /// The network gives a block, and the card takes one, until it plays. Both of them have the same clock.
    private func play(
        _ fromNetwork: StreamInputs, _ sound: NetworkSound, _ card: Blocks, alone: Set<Int>,
        _ count: Int = 300
    ) {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 256)
        defer { samples.deallocate() }
        let length = Int64(256) * 1_000_000_000 / 48_000
        // In artificial time, but all of it has just been.
        let beginning = HostClock.now - Int64(count) * length - 100_000_000
        for i in 0..<Int64(count) {
            let time = beginning + i * length
            func write(_ buffer: NetworkToCard, _ indices: Range<Int>) {
                let ring = buffer.bridge.ring
                guard ring.begin(frames: 256, time: time, now: time + length) else { return }
                for index in indices {
                    samples.update(repeating: Float(index + 1) / 100, count: 256)
                    ring.write(index - indices.lowerBound, from: samples, stride: 1)
                }
                ring.end()
            }
            write(fromNetwork.shared(0), 0..<64)
            for slot in alone { write(fromNetwork.alone(slot), slot * 8..<slot * 8 + 8) }
            card.time.mHostTime = HostClock.ticks(at: time + length)
            sound.fill(card.list.unsafeMutablePointer, &card.time)
        }
    }

    @Test(
        "From the network every channel ends up in its place, whether the card has one buffer or many",
        arguments: [
            [8], [1, 1, 1, 1], [2, 6], [3, 0, 5], [64], [1], [32, 32],
        ])
    func placesFromTheNetwork(_ sizes: [Int]) {
        for alone in [[], [0], [1, 6]] as [Set<Int>] {
            let (fromNetwork, sound, blocks) = playing(sizes.reduce(0, +), alone: alone)
            let card = Blocks(sizes)
            play(fromNetwork, sound, card, alone: alone)
            #expect(blocks.value == 300)
            var first = 0
            for (i, size) in sizes.enumerated() {
                let samples = card.list[i].mData!.assumingMemoryBound(to: Float.self)
                for channel in 0..<size {
                    let last = samples[255 * size + channel]
                    #expect(
                        abs(last - Float(first + channel + 1) / 100) < 1e-4, "\(first + channel): \(last)")
                }
                first += size
            }
        }
    }

    @Test("Another card than expected gets silence, and never what was in its buffers before", arguments: [
        [7], [9], [4, 5], [2, 2, 2],
    ])
    func silenceForAnotherCard(_ sizes: [Int]) {
        let (fromNetwork, sound, blocks) = playing(8)
        let card = Blocks(sizes)
        play(fromNetwork, sound, card, alone: [], 3)
        #expect(blocks.value == 0)
        for buffer in card.list {
            let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
            #expect((0..<Int(buffer.mDataByteSize) / 4).allSatisfy { samples[$0] == 0 })
        }
        // Nothing to fill at all.
        for empty in [Blocks([]), Blocks([8], frames: 0)] {
            withExtendedLifetime(empty) { sound.fill(empty.list.unsafeMutablePointer, &card.time) }
        }
        #expect(blocks.value == 0)
    }

    @Test("The thread of the audio system never allocates memory, in the other direction either", arguments: [
        [2], [1, 1], [64],
    ])
    func allocatesNothingFromTheNetwork(_ sizes: [Int]) {
        let (_, sound, blocks) = playing(sizes.reduce(0, +), alone: [0, 3])
        let card = Blocks(sizes)
        let count = AllocationCounter.count {
            for _ in 0..<500 { sound.fill(card.list.unsafeMutablePointer, &card.time) }
        }
        #expect((count == 0 || hasThreadSanitizer) && blocks.value == 500)
    }

    @Test("The thread of the audio system never allocates memory", arguments: [[2], [1, 1], [64]])
    func allocatesNothing(_ sizes: [Int]) {
        let (toNetwork, sound, blocks) = new(sizes.reduce(0, +))
        let card = Blocks(sizes)
        // It also counts the very first one: nobody warms up a real card.
        let count = AllocationCounter.count { card.give(to: sound, 500) }
        #expect((count == 0 || hasThreadSanitizer) && blocks.value == 500)
        _ = toNetwork
    }
}

/// What is in the source, because a test can only see what happens.
@Suite struct EngineSourceTests {
    private func code(_ folder: String) throws -> [String: String] {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: folder)
            .standardizedFileURL
        let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path()).filter {
            $0.hasSuffix(".swift")
        }
        return Dictionary(
            uniqueKeysWithValues: try files.map { file in
                let text = try String(contentsOf: folder.appending(path: file), encoding: .utf8).split(
                    separator: "\n"
                )
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            return (URL(filePath: file).deletingPathExtension().lastPathComponent, text)
        })
    }

    @Test("Only one file opens a card, only our own one, and never the list of all others")
    func onlyOurCard() throws {
        let all = try code("../../Sources/TonewireEngine").merging(code("../../App/Sources")) { old, _ in old
        }
        #expect(all.count >= 15)
        let opening =
            /AudioDevice(Create|Start)|AVAudioEngine|AVCaptureSession|AudioQueue|AudioUnit|AudioComponent/
        #expect(all.filter { $0.value.firstMatch(of: opening) != nil }.keys.sorted() == ["TonewireCard"])
        let card = try #require(all["TonewireCard"])
        // It finds a device in only one place, and only by this name.
        #expect(card.matches(of: /TranslateUIDToDevice/).count == 1)
        #expect(card.contains(/kAudioHardwarePropertyTranslateUIDToDevice, back\)/))
        #expect(card.contains(#"static let back = "org.tonewire.back""#))
        for word in ["PropertyDefault", "SetPropertyData", "VolumeScalar", "PropertyMute"] {
            #expect(!card.contains(word), "\(word)")
        }
        // The list of all devices is only something to listen to.
        #expect(card.matches(of: /kAudioHardwarePropertyDevices/).count == 1)
        for (name, text) in all where name != "TonewireCard" {
            #expect(!text.contains("kAudioHardwarePropertyDevices"), "\(name)")
        }
    }

    @Test func pretencesStayOutOfARelease() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..")
            .standardizedFileURL
        for path in ["Sources/TonewireEngine", "App/Sources"] {
            let files = try FileManager.default.subpathsOfDirectory(
                atPath: folder.appending(path: path).path())
            for file in files where file.contains("Preten") && file.hasSuffix(".swift") {
                let text = try String(contentsOf: folder.appending(path: "\(path)/\(file)"), encoding: .utf8)
                let lines = text.split(separator: "\n").filter { !$0.hasPrefix("//") }
                #expect(lines.first == "#if DEMO" && lines.last == "#endif", "\(file)")
            }
        }
    }

    /// The same as for the tests of `TonewireNet`.
    @Test func testsSendOnlyOverTheLoopback() throws {
        let sender = /\b(StreamSender|SendSocket|Transmission|NetworkOutlet|TonewireCard)\(|\bsendto\(/
        // A clock in a real network could stop the sound of a whole hall, and a real sound card could be in
        // use.
        let real = [
            /\bNetworkRoom\((?!watch:)|\bNetworkClockLeader\(|\bSystemDesk\(device:/,
            /\b(?:SystemCue|CuePlayer)\(\)|SystemOutputD/,
        ]
        for (name, text) in try code(".") {
            #expect((text.firstMatch(of: sender) != nil) == ["EngineLoopback"].contains(name), "\(name)")
            #expect(
                name == "CardSoundTests" || real.allSatisfy { text.firstMatch(of: $0) == nil }, "\(name)")
        }
    }
}
