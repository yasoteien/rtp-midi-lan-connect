# RTP-MIDI LAN接続 (RTP-MIDI LAN Connect)

A small macOS app that makes MIDI devices on your network available as MIDI outputs of your Mac. It is made for a Pomera DM250 running [pomera-rtpmidi](https://github.com/yasoteien/pomera-rtpmidi). The user interface is in Japanese.

- macOS 14 or later (Apple silicon and Intel; not tested on Intel)
- Two destinations, A and B, appear as separate MIDI outputs in your music app.
- Everything is played with a fixed delay of 0.1 seconds, so that uneven Wi-Fi delays do not disturb the tempo.
- Notes that a player schedules ahead are sent up to 0.23 seconds early, so Wi-Fi gaps of up to about 0.33 seconds do not delay them. Stopping can take up to about 0.35 seconds.
- In Retro MIDI Player, songs (RMP files) that contain audio such as vocals play with the MIDI part about 0.1 seconds behind the audio. For these songs, connect the MIDI sound module directly to the Mac.

The app is not notarized by Apple. The first time you open it, macOS blocks it. Open System Settings > Privacy & Security, scroll down and click "Open Anyway". When asked, allow it to find devices on your local network.

## If notes are sometimes late

AirDrop and similar features use AWDL, a direct link between Apple devices. It shares the Wi-Fi radio and briefly interrupts normal Wi-Fi. If you need the steadiest playback, you can turn AWDL off while you play:

```bash
sudo ifconfig awdl0 down
```

AirDrop, Universal Control, wireless Sidecar and similar features do not work while it is off. Turn it back on afterwards:

```bash
sudo ifconfig awdl0 up
```

macOS may turn it back on by itself when a feature needs it.

See the [terms of use](TERMS.md) (in Japanese). In short: this is a personal project, provided as is, without support. License: [MIT](LICENSE).
