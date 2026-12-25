# RTP-MIDI LAN接続 (RTP-MIDI LAN Connect)

A small macOS app that makes MIDI devices on your network available as MIDI outputs of your Mac. It is made for a Pomera DM250 running [pomera-rtpmidi](https://github.com/yasoteien/pomera-rtpmidi). The user interface is in Japanese.

- macOS 14 or later (Apple silicon and Intel; not tested on Intel)
- Two destinations, A and B, appear as separate MIDI outputs in your music app.
- Everything is sent with a fixed delay of 0.1 seconds, so that uneven Wi-Fi delays do not disturb the tempo.

The app is not notarized by Apple. The first time you open it, macOS blocks it. Open System Settings > Privacy & Security, scroll down and click "Open Anyway". When asked, allow it to find devices on your local network.

See the [terms of use](TERMS.md) (in Japanese). In short: this is a personal project, provided as is, without support. License: [MIT](LICENSE).
