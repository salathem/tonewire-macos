# Changelog

## 0.4.0

**This version brings a new sound card (version 3). So the audio system of the Mac starts again once while it is installed, and all sound stops for a moment.** Close programs that are recording or playing. If one stays silent afterwards, quit it and open it again.

- **Tonewire no longer needs the microphone.** macOS does not ask for it any more, and the orange dot is gone. The sound card now hands what programs play directly to the app, and only to the one that was signed by the same people. If that does not work, Tonewire takes the sound as before and asks for the microphone. "About Tonewire" says which way it is. You may turn off the microphone for Tonewire in System Settings.
- Programs that record what Tonewire receives still use the inputs of the card, and macOS still asks for those programs.
- **A network adapter is recognised by its hardware.** If it is plugged in elsewhere and macOS gives it another name, Tonewire finds it. If it is missing, the window says so, and another one can be chosen right there. It never changes to another adapter by itself.
- With "Ask first in new networks" turned off, it could send for a few seconds in a network where somebody had said "Not here", until it was certain which one it is. Now it waits for that, if its address would fit into such a network. Everywhere else it still sends at once.
- After another number of channels was chosen while no cable was in, the window could go on showing the old number, cut off at both sides. This is fixed.
- **"Restart Tonewire" is faster** where macOS does not say who the router is. Tonewire now goes on in the network where it was a moment ago, and no longer waits for the router to answer once more. That could take 45 seconds.
- Known: with 64 channels the last packet of a millisecond may leave up to 1.6 ms late when macOS runs Tonewire on the efficient cores. This is not new, we have only measured it now.

## 0.3.3

- **It no longer matters what is switched on first.** If macOS never says who the router of the network is, Tonewire now finds it in the table of neighbours that macOS keeps. Until now it took a network that it knew for a new one, and waited for an answer that nobody gave.
- **If something hangs, that part begins anew by itself,** and if this does not help, the whole engine. Whatever works is never disturbed, and where somebody has to decide it does nothing.
- "Ask first in new networks" in the menu of the icon can be turned off, for Macs that never move. Then sound goes out at once in every network, unless you have said no there.
- "Restart Tonewire" in the same menu.
- "About Tonewire" shows the version, the build and the version of the sound card, and leads to a log of what has happened.
- The window says so if another program blocks the clock of the network.
- Announcements come more evenly, every 9 to 11 seconds.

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
