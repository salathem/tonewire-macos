# Tonewire for macOS

A sound card for your network cable. Every program on the Mac can use sound that a mixing console or another computer sends over the network, and send its own.

![The window with eight channels: on the left what goes out, on the right what comes in](docs/8-channels-light.png)

**[Download the installer](https://github.com/salathem/tonewire-macos/releases/latest)** · [tonewire.org](https://tonewire.org) · [The rules behind it](https://github.com/salathem/tonewire) · [Tonewire for Windows](https://github.com/salathem/tonewire-windows)

- **A sound card with 2, 4, 8, 16, 32 or 64 inputs and outputs,** 48 kHz, for every program.
- **Sends** its outputs as AES67 streams of up to 8 channels (L24, packets of 1 ms) and announces them.
- **Receives** up to eight streams, and finds announced ones by itself.
- **Runs by itself.** Set it up once. It starts with the Mac, connects again after a pulled cable, and follows a sender that moves or changes its channels.
- **In a network it does not know, it asks before it sends.**
- **Headphones for every channel:** hold the button and hear only this one, on another device.
- **Says what is wrong**, and what to do about it. English and German, as macOS itself.

## Is it ready?

**It is an early version.** It has run on three Macs, together with one PC with Tonewire for Windows and one mixing console. Please try it yourself before you rely on it at an event.

| Measured | Result |
|---|---|
| Mac to PC and PC to Mac at the same time, 8 channels each way, more than two hours | No packet lost. Once the PC began its stream anew, with 6 seconds of silence |
| Mac to a mixing console, 2 channels for an hour, with about 40 other streams in the network | No packet lost on the network, and the console had sound all the time |
| Three Macs to the same console at once, 34 channels, 40 minutes | No dropout. All streams within 0.4 ms of the clock of the console |
| Two Macs already on, the console switched on last | Sound out 14 and 32 seconds after the cable or the address came, by itself. Nobody had to click |
| Cable out and in again, three times | Sound back 4 to 6 seconds after plugging in. Nearly all of that is macOS getting its address |
| The card and all streams at the speed of another sound card | Within one millionth |

Everything that was measured, also what went wrong: [IMPLEMENTATIONS](https://github.com/salathem/tonewire/blob/main/IMPLEMENTATIONS.md).

**About 0.4.0:** the measurements with a console were made with 0.3.2 and 0.3.3. What has changed since then, above all the way of the sound from the card to the app, has run for 12 hours on one Mac without a dropout, with a PC as the receiver, but not yet with a console. On the PC 119 packets were missing in the minute in which a VPN was started on the Mac. We do not know yet whether that was the reason.

**Not tested:** Dante and RAVENNA devices, more than 16 channels from one Mac over a real network, and giving the clock in a real network. With 64 channels the last packet of a millisecond may leave up to 1.6 ms late when macOS runs Tonewire on the efficient cores. Nothing was lost in our tests, but it should be less than 1 ms. Nobody has certified it, and it does not claim to conform to AES67.

## Install

You need macOS 26 or later, on a Mac with an Apple chip or an Intel processor, and a network cable. It never sends over Wi-Fi.

1. Download `Tonewire-….pkg` from the [latest release](https://github.com/salathem/tonewire-macos/releases/latest).
2. Close programs that are recording or playing: the audio system of the Mac starts again once. If a program stays silent afterwards, quit it and open it again.
3. Open the file. It is signed, and Apple has checked it. It asks for your password because the sound card is there for the whole Mac.
4. Open Tonewire in the Applications folder, choose the number of channels and the network port with the cable.
5. macOS asks for the local network. Allow it. It does not ask for the microphone, and shows no orange dot for Tonewire.
6. On the right, choose **Add a stream …**. Announced streams appear by themselves, sometimes only after a minute.
7. Choose **Tonewire** as the output or input in your programs.

**What the installer changes:** it puts `Tonewire.app` into Applications and `Tonewire.driver` into `/Library/Audio/Plug-Ins/HAL`. The driver runs in a process of its own, not in the kernel. There is no account, no update service, and nothing is sent to us.

**To remove it:** quit Tonewire (right click on its icon in the menu bar), open `Remove-Tonewire-sound-card.pkg` from the same release, and drag the app to the Trash. Your settings stay in `~/Library/Application Support/Tonewire` until you delete that folder.

**Check the file:** the release shows its SHA-256. In Terminal, `shasum -a 256 Tonewire-….pkg` must give the same.

## Good to know

**Latency.** You choose it in milliseconds: 3 to 100 for sending, 3 to 500 for receiving, also for every stream alone. Both add up. If the window counts *late* packets, take more. Against *lost* packets, a higher latency does not help: check the cable and the switch. At 3 ms a Mac has almost nothing in reserve.

**Sending in somebody else's network.** Ask first. Tonewire listens before it sends, never uses an address that is taken, and never sends over Wi-Fi. But your streams still use the bandwidth of others.

**No microphone.** The sound card hands what programs play directly to the app, and to nobody else: it checks that the app is the one that was signed by the same people. If that does not work, Tonewire takes the sound at an input of its own card instead. macOS calls that a microphone, asks for it, and shows its orange dot. **About Tonewire** says which way it is, and the log says why. A Tonewire that you have built yourself always needs the microphone.

**Clocks.** The card and all streams follow the clock of the network if there is one, otherwise a sound card that you choose, otherwise the Mac. If nobody else gives a clock, Tonewire can do it. That is off until you turn it on, and it counts only for the network where you did.

**Other programs that need the ports 319 and 320,** for example those of Dante: Tonewire opens them where it sends or gives the clock, and shares them. A program that wants them for itself alone cannot start as long as that is so. Then choose **Not here** in this network.

**Listening to one channel.** A limiter keeps the headphones below full level. It does not protect your ears if the volume of the device is high.

**Something does not work?** The window says why; click on the title of a field for the whole sentence. Then open an [issue](https://github.com/salathem/tonewire-macos/issues), without private addresses and names.

## Build it yourself

You need macOS 26 and Xcode 26 or later. Nothing else has to be installed or downloaded.

```
App/build.sh out        # puts Tonewire.app there
Driver/build.sh out     # puts Tonewire.driver there. Installing it needs a password, see Driver/package
App/test.sh             # the app and the driver together, in a stand-in for the audio system of macOS
Driver/test.sh          # the driver alone
swift test              # everything else
```

[CONTRIBUTING](CONTRIBUTING.md) explains the tests.

| Folder | What it is |
|---|---|
| `App` | The app: one small window with a meter for every channel in both directions, and an icon in the menu bar |
| `Driver` | The sound card, an AudioServerPlugIn in C, 1 to 64 channels at 48 kHz |
| `Driver/Share` | The memory that the sound card shares with the app, for both of them |
| `Sources/TonewireEngine` | Brings the sound of the card into the network and the streams of others to the card, and tries again for ever if something is missing |
| `Sources/TonewireCore`, `TonewireNet`, `TonewireAudio` | The library below. It works without the app and the driver |

## Trademarks and license

Dante is a trademark of Audinate. Mac and macOS are trademarks of Apple. This project is not made, endorsed or certified by any of them or by the AES.

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).

## The library

This Swift package reads and writes what Tonewire sends over the network, and turns the packets of several streams back into sound. The rules are in the Tonewire specification, draft 0.2. "Section" in the code means a section of that text.

- `TonewireCore` only calculates: no sockets, no sound card, no window, no Apple frameworks.
- `TonewireNet` finds streams on the network, receives them and sends your own. It does not play anything by itself.
- `TonewireAudio` stands between the network and a sound card, in both directions, and follows the clock of the card. It opens no card: your program does that.

## TonewireCore

**Finding and sending**

| File in `Sources/TonewireCore` | What it does |
|---|---|
| `Announcement` | Reads what other devices announce (SAP and SDP), including known mistakes |
| `AnnouncementList` | Keeps the list of announced streams, and marks those not seen recently |
| `SendTarget` | Decides where audio may be sent, and how far |
| `OwnAnnouncement` | Writes the announcement of our own stream |
| `OwnClock` | Says which clock our stream follows, and no other |
| `SampleFormat` | L24, L16, or something else with its name |

**Receiving**

| File in `Sources/TonewireCore` | What it does |
|---|---|
| `ExpectedStream` | What a listener expects, from an announcement or entered by hand |
| `Receiver` | Puts up to eight streams on one timeline and gives blocks of 1 ms |
| `ReceivedStream` | Orders the packets of one stream, keeps the sound, fades where something is missing |
| `RTPPacket` | Checks the header of an audio packet and finds the audio in it |
| `SequenceLog` | Counts missing, late and repeated packets |
| `StreamProbe` | Finds out how many channels a talker really sends, and how fast |
| `FormatCheck` | Decides what may be heard, with the two below |
| `FormatProbe` | Notices L16 that looks like L24, before anybody hears it |
| `L16Probe` | Notices L24 that looks like L16, before anybody hears it |
| `StreamStatus` | What a listener can say about a stream |
| `ClockEstimator` | Reads the clock of a talker off its packets |
| `KnownNetwork`, `NetworkRules` | How a network is recognised again, and when to ask |
| `SendClock` | Decides when our own packets go out |
| `FrameTime`, `IPv4` | Small helpers for time and addresses |

**Following a network clock**

| File in `Sources/TonewireCore` | What it does |
|---|---|
| `PTPMessage` | Checks and reads the messages of a network clock (PTPv2) |
| `PTPListener` | Finds the clock that the network follows if there are several, and reads it |
| `SyncEstimator` | Calculates from a few messages per second which frame has its turn, and how fast the clock runs |

Real-time threads run the receiving part and `SendClock`. So these take no locks, wait for nothing and allocate no memory while they run; tests count the allocations. That needs optimized code, so the package is always optimized, also in debug builds.

## TonewireNet

| File in `Sources/TonewireNet` | What it does |
|---|---|
| `StreamFinder` | Listens to announcements and reports the list whenever it changes |
| `StreamReceiver` | Receives up to eight streams on one network interface, and says how each of them is doing |
| `BlockSink` | What takes the sound, one millisecond after the other. `NetworkToCard` is one, or you write your own |
| `StreamSender` | Sends up to eight streams on one network interface, announces them, and says how each of them is doing |
| `BlockSource` | What gives the sound for a stream, one millisecond after the other. `CardToNetwork` has them, or you write your own |
| `NetworkClock` | Follows the clock that a network shares, for a `StreamSender`. It only listens |
| `NetworkClockLeader` | Is the clock of a network that has none. Only if the user turns it on, and only in that network |
| `NetworkWatch` | Knows in which network this computer is, and lets something out only where somebody has allowed it |
| `SendPermit` | The lock in front of everything that goes out. Every packet asks it, and it closes by itself after three seconds |
| `SystemNetwork` | What macOS knows about the network: cable, address, router |
| `NetworkProblem` | What stands in the way on this computer, as a value with the number of the system |
| `NetworkPlace` | An interface and our address there |
| `ClockBoard` | How a real-time thread reads the network clock without waiting |
| `HostClock` | The clock of this computer, the same one that Core Audio uses |
| `Reception` | The two threads behind `StreamReceiver` |
| `GroupSocket` | A socket that hears one group, shares its port and takes nothing away from other programs |
| `Transmission`, `OutgoingStream` | The two threads behind `StreamSender`, and one stream on its way |
| `SendSocket` | The only file from which sound and announcements go out into the network. A clock goes out only from `NetworkClockLeader` |
| `SendPlace` | The interface as a sender sees it, with its hardware address, and whether it is Wi-Fi |
| `DelayMeter`, `Threads` | The delay that is shown, and threads with real-time priority |

**Receiving**

- It joins groups only on the interface you name, and only for streams you ask for.
- It checks where every packet was sent to, not only the port.
- An announcement that ends or is withdrawn never stops a stream that is playing.
- If the cable, the adapter or a talker was gone, it plays again by itself, usually within 3 seconds.
- The real-time thread never waits for a lock and allocates no memory, also while streams come and go. Your `BlockSink` runs on it, so it must do the same. When the blocks stop, it must fade out by itself.

**Sending**

```swift
// The groups another device here sends to, for example a mixing console. `nil`: there is no such device.
let console = IPv4.number("239.100.0.0")!...IPv4.number("239.100.255.255")!
let stream = OwnStream(
    id: 4711, name: "Monitor mix", group: "239.69.10.1", reserved: console, format: .l24, channels: 2)
let watch = NetworkWatch(interface: "en7", networks: stored, wantsToSend: true)
watch.start { /* show `watch.status`, and store `watch.networks` */ }
let sender = StreamSender(interface: "en7", permit: watch.permit, clock: watch.clock)
if let stream { sender.begin(stream, from: source) }
```

- **Without a `NetworkWatch` nothing goes out at all.** In a network that it does not know yet, its status is `.asking`, and everything stays silent until you give an answer with `answer(sends:)`. Only if somebody has set `asksFirst` to `false` for this computer, it sends everywhere except where the answer was no. It starts and stops the clock too, so the ports 319 and 320 are only taken where somebody needs them.
- **Tell the user which class it is** (section 1). `SendingStatus.pace` says it. With a `NetworkClock`, every stream is class S as long as there is one: the timestamps are those of the network clock (`mediaclk:direct=0`), and the announcement names it after two seconds. Without one, it is class F and follows the clock of this computer. AES67 devices may reject that, or drift against it.
- It changes from one to the other by itself. If the timestamps have to jump, it fades out before and in after. If the clock stops, it goes on at the last speed, and the announcement names the clock for ten more seconds, because it is often back at once.
- **A `StreamSender` and a `NetworkClock` never send a clock, or ask one anything.** Only a `NetworkClockLeader` does, and you have to make one. It is off until `giveClock(true)` of the `NetworkWatch`, listens for at least twelve seconds first, is silent as long as there is any other clock, and never leads over Wi-Fi (section 7).
- After the computer was stuck for up to 100 ms, it sends everything that is missing, the oldest first and not all at once. After a longer time it leaves that out. The status says how often, how long, and how many packets.
- **`reserved` has no default, so you must think about it.** Two talkers on one group destroy each other's sound. Listening first finds a device that is switched on, but not one that is switched on later. So nothing ever goes to the reserved groups, and that is checked again before every single packet.
- It listens for twelve seconds before the first packet. If somebody else sends or announces there, it does not begin, and says who it is. Every thirty seconds it listens again, and as soon as nobody is there any more, it begins. If it cannot listen, it does not begin either.
- If the cable was out for less than a minute and our own address is still the same, it goes on at once. Otherwise it first makes sure which network this is, by the hardware address of the router. With another address it listens first.
- **Never over Wi-Fi** (section 3). It asks the system what kind of interface it is, also while it sends.
- Packets stay in the local network (`timeToLive` 1) and are marked with DSCP 34. Both can be changed for networks that need something else (section 3).
- It announces every stream about every ten seconds, and less often if there are many on the network. At the end it withdraws them three times.
- Roll the `id` of a stream once and store it. Then others find the stream again after a restart.
- It begins and ends with a fade of 5 ms. What is not a number becomes silence, and what is too loud stays at the limit.
- The status shows how late a packet went out at most. That must stay below 17 ms, and should stay below 1 ms (section 6).
- The same rule for your `BlockSource` as for a `BlockSink`: it runs on a real-time thread, so it must not wait or allocate memory.

## TonewireAudio

| File in `Sources/TonewireAudio` | What it does |
|---|---|
| `NetworkToCard` | Takes the sound of a `StreamReceiver` and gives it to a card, in blocks of any size |
| `CardToNetwork` | Takes the sound of a card and gives every stream of a `StreamSender` its source |
| `CuePlayer` | Plays one channel, sent or received, on another device as long as somebody wants to hear it |
| `AudioDeviceClock` | Reads how fast another sound card runs, without playing or recording anything |
| `BufferStatus` | The delay and the dropouts, and the names of the 64 channels between network and card |
| `ClockBridge` | The core of both: a ring, a filter, and a fade for every output |
| `ReadingPosition` | Decides where to read: measures the delay it needs, and follows the other clock |
| `SoundRing` | The memory between the two threads, and what happens to a channel that brings nonsense |
| `Converter` | Calculates the sound between two frames, for other rates and other clocks |
| `Parts` | A fade, the connections between channels, and a gate that lets only one thread in |

```swift
import CoreAudio
import TonewireAudio
import TonewireNet

// From the network to a card with 96 kHz and two channels.
let fromNetwork = NetworkToCard(rate: 96_000, channels: 2)!
fromNetwork.connect(NetworkChannel(slot: 0, channel: 0), to: 0)
fromNetwork.connect(NetworkChannel(slot: 0, channel: 1), to: 1)
let receiver = StreamReceiver(interface: "en7", streams: streams, sink: fromNetwork)
receiver.start()

// From the same card to the network.
let toNetwork = CardToNetwork(rate: 96_000, channels: 2)!
toNetwork.connect(0, to: NetworkChannel(slot: 0, channel: 0)!)
sender.begin(stream, from: toNetwork.source(for: 0)!)

// Finds one channel in the buffers of Core Audio. Some cards give all channels in one buffer, others each of them
// in its own.
func samples(
    of channel: Int, in buffers: UnsafeMutableAudioBufferListPointer
) -> (samples: UnsafeMutablePointer<Float>, stride: Int)? {
    var first = 0
    for buffer in buffers {
        let count = Int(buffer.mNumberChannels)
        if channel < first + count {
            return buffer.mData.map { ($0.assumingMemoryBound(to: Float.self) + channel - first, count) }
        }
        first += count
    }
    return nil
}

// On the thread of the card. `input` and `output` are its buffers, and the times are the `mHostTime` it names for them.
toNetwork.take(frames: frames, at: HostClock.time(ofTicks: inputTime)) { channel in
    samples(of: channel, in: input).map { (UnsafePointer($0.samples), $0.stride) }
}
fromNetwork.render(frames: frames, at: HostClock.time(ofTicks: outputTime)) { channel in
    samples(of: channel, in: output)
}
```

**What it does**

- The rate of the card may be 44.1 to 192 kHz. If its clock is not as fast as the one of the network, the sound is read up to 300 millionths faster or slower. Nobody hears that.
- It finds the shortest safe delay by itself. For that it measures for a quarter of a second before it begins. `minimumDelay` can ask for more, from 3 to 100 ms, also while it plays. `status` always shows the delay that counts now, from the recording of a frame to the moment it is played, by the times that both sides name (section 6). For `NetworkToCard` the delay of the `StreamReceiver` is already in it.
- It never clicks, with one exception under [known gaps](#known-gaps). If sound is missing, if the delay changes or if a channel is connected to another one, it fades out within 5 ms, and then begins again from silence. A new connection only affects its own channel, and a stream that is missing only its own channels.
- What is not a number becomes silence before anything is calculated with it, only in its own channel. What is louder than full level stays as it is.
- The levels are measured where the sound comes in. So they are there even if no card is running, or if nothing is being sent.

**Rules for the thread of the card**

- `take` and `render` take no lock, wait for nothing and allocate no memory. The same must be true for the closure you give them.
- Name the time of the first frame on the `HostClock`: when it was recorded, or when it will be heard. If the card knows none, give 0. Without good times the delay cannot be right.
- Up to 4096 frames at once. Larger blocks are silent.
- `render` always fills all the room you give it, so nothing old can be left in there. `channels` must be the number of channels that the card really has. Nobody fills the others.
- Only one thread at a time may call `take`, and only one `render`. Whoever comes second gets silence.
- If the card leaves out blocks, everything begins again from silence after a quarter of a second.
- If the card gets another rate, make a new `NetworkToCard` or `CardToNetwork`, and with it a new receiver, or new sources for the sender. The old one may still be called for a while, but somebody must hold on to it until then.
- All sources of one `CardToNetwork` must go to the same `StreamSender`. Then all streams stay together to the frame.

**Before you play into headphones: nothing in here limits the sound** (section 9). See below.

## In doubt, silence

A stream in the wrong format is noise at full level. So the format must be named, by an announcement or by hand, and the packets must confirm it for at least 100 packets and one second:

- Their length and the step between their timestamps must match.
- L24 with 2, 4, 6 or 8 channels and L16 with 3, 6, 9 or 12 have packets of the same length. There the sound itself must show what it is.
- If a talker sends another payload type than it announced, it is heard only if the description offers one single format and the packets come from the address that the announcement names. The status then says so.

## Known gaps

- **There is no limiter and no protection for ears, except in `CuePlayer`.** Section 9 requires one in everything that plays into headphones, and `NetworkToCard` is not such a product: it gives what it gets, also above full level. Whoever plays its sound into headphones must limit it after that.
- **Nobody has tried `TonewireAudio` with a real sound card, only with our own virtual one.** The tests use threads that behave like one. How exact the times of a real card are, and what it does when it is unplugged or changes its rate, is still open.
- If a card that records loses a single block of less than 1 ms, for example 64 frames at 96 kHz, nobody notices, and there may be a click. A lower limit could mistake an inexact time of the card for a gap. Only real cards can show how exact they are.
- A card that asks for its sound more than half a second before it plays it stays silent. If the clocks are more than 300 millionths apart, there is a short pause every few seconds, without a click.
- `TonewireNet` does not read the clock of a talker yet, although `ClockEstimator` could. `NetworkToCard` follows the streams while it plays them, but nothing that we send follows one. That must never happen by surprise, and how to recognise a safe one is still open (section 7).
- It sends no RTCP sender reports, although section 6 recommends them for class F.
- **Nobody has tried `NetworkClockLeader` in a real network, or our card behind another clock in a real macOS.** Both have run for hours in artificial time, and over the loopback interface.
- **Nobody has tried `NetworkClock` with a real clock.** Because it asks nothing, it does not know how long the messages are on their way, so its time is late by that much. In a wired network that should be well below 0.1 ms. For messages that are up to 0.3 ms late, and all delays equally likely, ten seconds are not always enough to know the speed to 5 millionths. After a minute it is always better than 1.
- macOS lets a program open the ports 319 and 320 only for all addresses together. What goes to the group reaches everybody, but a packet for this computer alone goes to whoever opened the port first. If that was a `NetworkClock`, another program on the same computer that uses these ports for messages to itself does not get them. A program that does not share the ports cannot start as long as a `NetworkClock` runs.
- It sends 48 kHz in packets of 1 ms, nothing else. L16 is only rounded, without dither.
- While it sends, it does not check again whether somebody else has begun at the same address.
- If the cable goes from one network into another within a minute, and this computer has exactly the same address in both, sound goes out there until the other router is recognised: about 0.1 to 2 seconds in tests, 5 if there is no router.
- A network without a router is recognised by our own address alone. Two of them with the same address look the same. The app says so when it asks.
- Nobody has tried how macOS behaves in a real network without a router.
- It refuses Wi-Fi only if the system says for certain that it is Wi-Fi. Adapters call themselves many things, and a bridge does not say what is behind it: an access point at the end of a cable, or Wi-Fi that shares a bridge with a cable, stays unnoticed. If an interface becomes Wi-Fi without any other sign, that takes up to five seconds.
- The version in an announcement counts the seconds since 1900. As long as the program runs, it never falls back. If the clock of the computer is turned back between two runs, only the app can prevent that: store the version from `SendingStatus.announcement` and give it back as `lastVersion`.
- The tests of `TonewireNet` run over the loopback interface. With real cables and switches it has run on three Macs, with Tonewire for Windows and one mixing console on the other side.
- L16 with three or six channels may stay silent if it begins with loud white noise, a square wave or a loud sine above 4 kHz: that can look the same as L24. The first of every three channels can be heard before the others, because it is the same in both formats.
- After complete silence, very quiet L24 can be missing for up to one second, once per stream: until then nobody can tell it from L16.
- If a talker changes frames, channels and format while it plays, and keeps everything else, the first packets cannot be recognised: one if it should be L16, up to four if it should be L24. They are heard for 1 to 4 ms.

## Test

Needs macOS 26 and Swift 6.2 or newer.

```
swift test
```

The tests of `TonewireNet` take about seven minutes. They stay in this computer, make no sound and use random ports, so they can run while other audio programs do. Only one of them opens the real ports of a network clock for a moment, on the loopback interface, and sends nothing. If the interface were not the loopback, they would end before any socket for sending is open. `swift test --filter TonewireCoreTests` leaves them out.

The tests of `TonewireAudio` take about half a minute, nearly all of them in artificial time. They open no sound card. `TONEWIRE_HOURS=8 swift test --filter manyHours` lets two clocks drift apart for eight hours, in a few minutes.

The random tests always use the same numbers. `TONEWIRE_ROUNDS=3000 swift test --filter falsePackets` tries more of them. If a round fails, `TONEWIRE_ROUND=17 swift test --filter replay` plays it again and prints the few packets that matter.

## Working on it

See [CONTRIBUTING.md](CONTRIBUTING.md). The rules and what real devices do are in the [Tonewire project](https://github.com/salathem/tonewire).
