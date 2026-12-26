# Tonewire for macOS

**The first four parts. There is no app here yet, and nothing you can install.**

This Swift package reads and writes what Tonewire sends over the network, and turns the packets of several streams back into sound. The rules are in the Tonewire specification, draft 0.1. "Section" in the code means a section of that text.

- `TonewireCore` only calculates: no sockets, no sound card, no window, no Apple frameworks.
- `TonewireNet` finds streams on the network and receives them. It sends nothing, and it does not play anything yet.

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
| `SendClock` | Decides when our own packets go out |
| `FrameTime`, `IPv4` | Small helpers for time and addresses |

Real-time threads run the receiving part, and will run `SendClock`. So these take no locks, wait for nothing and allocate no memory while they run; tests count the allocations. That needs optimized code, so the package is always optimized, also in debug builds.

## TonewireNet

| File in `Sources/TonewireNet` | What it does |
|---|---|
| `StreamFinder` | Listens to announcements and reports the list whenever it changes |
| `StreamReceiver` | Receives up to eight streams on one network interface, and says how each of them is doing |
| `BlockSink` | What takes the sound, one millisecond after the other. You write this part |
| `NetworkProblem` | What stands in the way on this computer, as a value with the number of the system |
| `NetworkPlace` | An interface and our address there |
| `HostClock` | The clock of this computer, the same one that Core Audio uses |
| `Reception` | The two threads behind `StreamReceiver` |
| `GroupSocket` | A socket that hears one group, shares its port and takes nothing away from other programs |
| `DelayMeter`, `Threads` | The delay that is shown, and threads with real-time priority |

- It joins groups only on the interface you name, and only for streams you ask for.
- It checks where every packet was sent to, not only the port.
- An announcement that ends or is withdrawn never stops a stream that is playing.
- If the cable, the adapter or a talker was gone, it plays again by itself, usually within 3 seconds.
- The real-time thread never waits for a lock and allocates no memory, also while streams come and go. Your `BlockSink` runs on it, so it must do the same. When the blocks stop, it must fade out by itself.

## In doubt, silence

A stream in the wrong format is noise at full level. So the format must be named, by an announcement or by hand, and the packets must confirm it for at least 100 packets and one second:

- Their length and the step between their timestamps must match.
- L24 with 2, 4, 6 or 8 channels and L16 with 3, 6, 9 or 12 have packets of the same length. There the sound itself must show what it is.
- If a talker sends another payload type than it announced, it is heard only if the description offers one single format and the packets come from the address that the announcement names. The status then says so.

## Known gaps

- There is no buffer towards a sound card yet, and nothing that follows its clock (sections 6 and 7). `StreamReceiver` shows the delay up to the `BlockSink`, without the way through the network.
- `TonewireNet` does not read the clock of a talker yet, although `ClockEstimator` could. Nothing may follow a stream by surprise, and how to recognise a safe one is still open (section 7).
- It does not send yet.
- The tests of `TonewireNet` run over the loopback interface. Nobody has tried it with a real cable, switch or adapter, or with a talker that is not one of our tests.
- L16 with three or six channels may stay silent if it begins with loud white noise, a square wave or a loud sine above 4 kHz: that can look the same as L24. The first of every three channels can be heard before the others, because it is the same in both formats.
- After complete silence, very quiet L24 can be missing for up to one second, once per stream: until then nobody can tell it from L16.
- If a talker changes frames, channels and format while it plays, and keeps everything else, the first packets cannot be recognised: one if it should be L16, up to four if it should be L24. They are heard for 1 to 4 ms.

## Test

Needs macOS 26 and Swift 6.2 or newer.

```
swift test
```

The tests of `TonewireNet` take about three minutes. They stay in this computer, make no sound and use random ports, so they can run while other audio programs do. `swift test --filter TonewireCoreTests` leaves them out.

The random tests always use the same numbers. `TONEWIRE_ROUNDS=3000 swift test --filter falsePackets` tries more of them. If a round fails, `TONEWIRE_ROUND=17 swift test --filter replay` plays it again and prints the few packets that matter.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
