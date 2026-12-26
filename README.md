# Tonewire for macOS

**The first two parts of the core. There is no app here yet, and nothing you can install.**

This Swift package reads and writes what Tonewire sends over the network, and turns the packets of a stream back into sound. It only calculates: no sockets, no sound card, no window, no Apple frameworks. The rules are in the Tonewire specification, draft 0.1. "Section" in the code means a section of that text.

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
| `RTPPacket` | Checks the header of an audio packet and finds the audio in it |
| `SequenceLog` | Counts missing, late and repeated packets |
| `StreamProbe` | Finds out how many channels a talker really sends, and how fast |
| `FormatProbe` | Notices L16 that looks like L24, before anybody hears it |
| `ReceivedStream` | Orders the packets of one stream, keeps the sound, fades where something is missing |
| `StreamStatus` | What a listener can say about a stream |
| `ClockEstimator` | Reads the clock of a talker off its packets |
| `SendClock` | Decides when our own packets go out |
| `FrameTime`, `IPv4` | Small helpers for time and addresses |

Real-time threads will run the receiving part and `SendClock`. So these take no locks, wait for nothing and allocate no memory while they run; tests count the allocations. That needs optimized code, so the package is always optimized, also in debug builds.

## Known gaps

- There is no receiver yet that puts several streams on one timeline. The tests use a simple stand-in for a single stream.
- Only L24 is played. L16 is recognized and stays silent. The draft asks for both.
- If a talker sends another payload type than it announced, the draft asks for at least 100 matching packets. The check takes one second instead, which is fewer than 100 packets if one lasts longer than 10 ms.
- `Announcement` does not say which payload type was announced, and `ReceivedStream` does not know the address a packet came from. The draft needs both for that same case.
- After complete silence, very quiet sound can be missing for up to one second, once per stream: until then nobody can tell it from L16.

## Test

Needs macOS 26 and Swift 6.2 or newer.

```
swift test
```

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
