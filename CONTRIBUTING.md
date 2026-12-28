# Contributing

You need a Mac with macOS 26 or later and Xcode 26 or later. Nothing else has to be installed.

```
swift build --build-tests
swift test
```

The tests never open a sound card. What they send stays inside the computer, on the loopback interface. Some of them measure time: close programs that use much of the processor, or they may fail for no reason.

## Before you change something

- **The rules are not in this project.** They are in the [Tonewire specification](https://github.com/salathem/tonewire). If the code should behave differently, the rule comes first.
- **Something wrong, or a device that behaves differently?** Open an issue. Measurements help most. Remove private addresses and names first.

## What a change needs

- **A test.** Then break the code on purpose and see the test fail. A test that never fails proves nothing.
- **Names and comments in English,** short sentences, the reason instead of the obvious. Lines of at most 110 characters.
- **The two lines about the license** at the top of every file, as in the others.
- **Your sign-off** (`git commit -s`). By that you state, under the [Developer Certificate of Origin](https://developercertificate.org), that you may give the change under the Apache License 2.0.

No code under a copyleft license (GPL, AGPL), and nothing taken from inside closed software.

## Rules that keep sound running

- The real-time thread takes no lock, waits for nothing and allocates no memory. Tests count the allocations.
- Everything from the network is untrusted. Damaged packets must never crash anything.
- Only `SendSocket` sends, and it asks `SendTarget` before every packet.
- Only `NetworkClockLeader` sends a PTP message, and only if somebody has turned that on in this network. Everything else only listens.
- Nothing goes out without a `SendPermit`: somebody has to have allowed it in this network.
- Sound begins and ends with a fade. A wrong format stays silent.
