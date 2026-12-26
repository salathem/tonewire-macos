# Tonewire for macOS

**First part of the core. There is no app here yet, and nothing you can install.**

This Swift package reads and writes what Tonewire sends over the network. It only calculates: no sockets, no sound card, no window, no Apple frameworks. The rules are in the Tonewire specification, draft 0.1. "Section" in the code means a section of that text.

| File in `Sources/TonewireCore` | What it does |
|---|---|
| `RTPPacket` | Checks the header of an audio packet and finds the audio in it |
| `SequenceLog` | Counts missing, late and repeated packets |
| `Announcement` | Reads what other devices announce (SAP and SDP), including known mistakes |
| `AnnouncementList` | Keeps the list of announced streams |
| `SendTarget` | Decides where audio may be sent |
| `OwnAnnouncement` | Writes the announcement of our own stream |
| `FrameTime`, `IPv4` | Small helpers for time and addresses |

## Known gaps

The code comes from a private app by the same author. It behaves as it does there, and that does not match the draft everywhere yet:

- A stream leaves the list 60 seconds after its last announcement. The draft asks for at least one hour.
- A free-running talker writes `ts-refclk:private`. The draft asks for `localmac` or `local`.
- Our own announcement always says L24, two channels and a TTL of 1. The draft asks for a TTL that can be changed.
- `Announcement` does not say when a description offers several formats. It returns the first one it finds.
- `Announcement` only tells L24 from everything else. Do not take "everything else" for L16.
- The clock name in an announcement is not limited in length.

The first two have a test that is marked as a known issue.

## Test

Needs macOS 26 and Swift 6.2 or newer.

```
swift test
```

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
