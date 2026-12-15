# r3cord

Records audio straight from Rekordbox (including SoundCloud and other streaming tracks) to 24-bit WAV.
Shows L/R levels, a clip indicator and a live frequency spectrum. Has a mini mode that can stay on top of Rekordbox.

## Requirements

- macOS 14.4 (Sonoma) or newer
- To build yourself: Apple developer tools (free; the build script offers to install them)
- No BlackHole or other virtual audio device needed

## Install

If you had the older "DJ Set Recorder" app, you can delete it from Applications.

### Option A: download the ready app (easiest)

1. Open the repository's **Releases** → **Latest build** and download `r3cord.zip`.
2. Unzip it and drag **r3cord** into Applications.
3. The app is not signed by Apple, so macOS blocks it the first time. Try to open it once,
   then go to System Settings → Privacy & Security, scroll down and click **Open Anyway**.
   (Or in Terminal: `xattr -dr com.apple.quarantine "/Applications/r3cord.app"`.)

On first launch from Downloads the app offers to move itself to Applications,
so you can then open it with ⌘ Space → r3cord.

A new build is published automatically after every change.

### Option B: build it yourself

```
git clone https://github.com/dango-sb/R3kord.git && cd R3kord && bash build.sh
```

To update later: `cd R3kord && git pull && bash build.sh`.

### Permission

On first launch macOS asks for permission to record audio from other apps. Click Allow.
   If you denied it: System Settings → Privacy & Security → Screen & System Audio Recording → enable r3cord.


## Use

1. Open Rekordbox, then r3cord. It finds Rekordbox by itself.
2. Play a track and watch the meters.
3. Click the round button (or ⌘R) to record. Click again to stop.

Recordings are saved to Music → DJ Sets (change it in settings).

## Levels

- Keep peaks around −6 to −3 dB. Above −3 the meter turns pale.
- CLIP lights up red on clipping. Lower Master in Rekordbox or the gain slider, then click CLIP to reset.
- Too quiet: raise gain in settings (up to +12 dB).

## Frequency spectrum

Live bars from 20 Hz to 20 kHz, split into SUB / BASS / MIDS / HIGHS.

## Mini mode and keep on top

- Double-click the timer to shrink the window to a mini bar: record button, time and level meters.
- Double-click the mini bar to bring the full window back.
- The pin icon keeps the window on top of all other apps, including Rekordbox in full screen.
- Drag the window by any empty area.

## With a DJ controller (DDJ-FLX4, DDJ-400, etc.)

Controllers usually have 4 channels: 1–2 = Master, 3–4 = headphones.
In settings choose output = your controller and channels = Ch 1–2, so your headphone cue does not end up in the recording.
The app normally picks this automatically.

## Troubleshooting

- "waiting for rekordbox…": open Rekordbox; the app connects by itself.
- Meters stay at zero while music plays: open settings and press reconnect. Make sure the output matches the one in Rekordbox (Preferences → Audio).
- Headphone cue is audible in the recording: choose Ch 1–2 instead of the mixdown.

One hour of recording is about 1 GB. WAV files are limited to 4 GB, about 4 hours.
