# HDMIVolume

A lightweight native macOS menu bar app that adds smooth volume and mute control for HDMI and DisplayPort monitor speakers that lack hardware volume controls — with no virtual audio driver or kernel extension required.

## How It Works

- On outputs without native CoreAudio volume control (such as HDMI monitors), **HDMIVolume** uses macOS's native CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) to smoothly scale system audio in real time (with perceptual volume mapping and click-free per-sample ramping) while excluding itself to prevent feedback loops.
- When you switch to an output that *does* support native macOS volume control (such as built-in speakers or headphones), **HDMIVolume** automatically steps aside and controls the native hardware volume directly.
- Quitting the app immediately restores direct unmuted audio to your HDMI monitor.

## Features

- Lives in the top-right macOS menu bar (`LSUIElement`, no Dock icon).
- **Click** the speaker icon for the volume slider, mute button, expandable **App Volumes** per-app mixer, and 1-click output device switcher.
- **Scroll** directly over the menu bar icon to adjust volume with a floating macOS-style HUD.
- **Right-click** (or Option-click) the menu bar icon to mute/unmute instantly.
- Optional **Keyboard Volume Keys** support (intercepts Volume Up / Down / Mute keys when using HDMI so you don't see the 🚫 icon).
- Optional **Launch at Login** toggle.
- Remembers separate volume levels per output device.

## Build & Install

```bash
./build.sh --install
open /Applications/HDMIVolume.app
```

On first launch while using an HDMI output, macOS will ask for **System Audio Recording** permission so HDMIVolume can tap and attenuate the audio stream.
