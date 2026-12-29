# Changelog

## 0.3.2

- **Streams are announced every ten seconds again, also in a network with many others.** With about 40 streams it was only every 20 to 40 seconds. A mixing console that we measured drops a stream when it has not been announced for about 40 seconds, although its sound still arrives. Then it was silent for up to 8 seconds, until the next announcement.

## 0.3.1

First public version.

- **In a network it does not know, it asks before it sends.** Until somebody answers, no sound goes out there. It remembers the answer, and "Known networks" under "More" shows and changes all of them.
- The ports of the network clock (319 and 320) are only open where this Mac sends or gives the clock. Elsewhere they are free for other programs.
- One click on the icon in the menu bar shows the window. The menu is behind the right mouse button.
- After choosing a sound card as the clock, the window says at once that it is being measured.

## Before

Versions 0.1 to 0.3.0 were private. They brought the sound card, sending and receiving with up to 64 channels, the window, listening to single channels, and following or giving a clock.
