<p align="center">
  <img src="assets/monitorOS-logo.png" alt="monitorOS" width="180">
</p>

<p align="center">
  <strong>Turn a 2017 27-inch Retina 5K iMac into a 5K external display for your Mac.</strong>
</p>

<p align="center">
  <a href="https://github.com/eriskhan/monitorOS/actions/workflows/ci.yml">
    <img src="https://github.com/eriskhan/monitorOS/actions/workflows/ci.yml/badge.svg" alt="CI">
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-007AFF" alt="MIT License">
  </a>
  <img src="https://img.shields.io/badge/hardware-iMac18%2C3-000000?logo=apple" alt="iMac18,3">
  <img src="https://img.shields.io/badge/display-5K%20%40%2060Hz-007AFF" alt="5K at 60 Hz">
</p>

<p align="center">
  <a href="#why">Why</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="#created-by">Created by</a> ·
  <a href="#thanks">Thanks</a> ·
  <a href="#license">License</a>
</p>

---

**monitorOS** turns a **2017 27-inch Retina 5K iMac (iMac18,3)** into a
cable-connected external display for a modern Mac.

It keeps the original iMac logic board, Radeon Pro GPU, 5120×2880 panel and
speakers in use. The source Mac gets a Retina virtual display, while the iMac
runs as a dedicated display appliance and renders the incoming desktop through
its own GPU.

No display-controller conversion board or internal hardware modification is
required.

monitorOS provides:

- **5120×2880 at 60 Hz** native stitched scanout on the iMac panel;
- a **Retina 5K virtual display** on macOS;
- automatic **Display P3** color profile initialization;
- low-latency video transport over **ThunderboltIP**;
- dirty-region transport for low-change desktop content;
- automatic discovery and reconnect through **Bonjour**;
- native-style **macOS brightness controls**, including fine adjustment;
- an **iMac Speakers** macOS audio output with volume and mute controls;
- a dedicated appliance boot mode while preserving regular Omarchy for
  recovery and development.

## Why

The 27-inch Retina 5K iMac still has an exceptional display.

Getting pixels into it is the difficult part.

Retina 5K iMacs do not support Apple's old Target Display Mode, and the common
way to reuse the panel is to remove much of the original hardware and install a
third-party display controller.

monitorOS takes a software-first approach.

macOS creates a virtual Retina display and captures it. The image is sent over
Thunderbolt to the iMac, where the Radeon Pro GPU converts and presents it
directly to the original 5K panel.

The same Thunderbolt connection carries brightness controls and audio.

The result is an iMac that behaves much more like a purpose-built external
display while keeping its original hardware intact.

## How it works

monitorOS runs on both sides of the Thunderbolt connection.

```text
Mac                                                   iMac18,3
───                                                   ────────

monitorOS                                             monitorosd
│                                                     │
├─ CGVirtualDisplay                                   ├─ Bonjour discovery
│    5120×2880 Retina                                 ├─ connection lifecycle
│                                                     └─ brightness / audio control
├─ ScreenCaptureKit
│
├─ Metal
│    full-range BT.709 4:2:2
│    dirty-region / delta transport
│
│                        ThunderboltIP
│
├───────── video :5202 ─────────────────────────────► imac5k-stream
│                                                     │
│                                                     ├─ Radeon Pro GPU
│                                                     │    GLES YUV → RGB
│                                                     │
│                                                     └─ DRM/KMS
│                                                          5120×2880 @ 60 Hz
│                                                                │
│                                                                ▼
│                                                           iMac panel
│
├──────── control :5203 ─────────────────────────────► brightness
│                                                     volume / mute
│
└─ iMac Speakers
     CoreAudio
         │
         └───── audio :5204 ─────────────────────────► PipeWire
                                                               │
                                                               ▼
                                                         iMac speakers
```

### Video

The source Mac creates a **5120×2880 Retina virtual display** using
`CGVirtualDisplay`.

ScreenCaptureKit captures the display, including the cursor. Frames are
converted into packed full-range BT.709 **4:2:2** data and transported over
ThunderboltIP.

For normal desktop workloads, monitorOS tracks changed regions so that small
updates such as cursor movement do not require transmitting an entire 5K frame.

On the iMac, the Radeon Pro GPU performs the YUV → RGB conversion and the
result is presented directly to the original panel through DRM/KMS.

### Brightness

The Mac's brightness keys control the physical iMac backlight.

The normal macOS brightness experience is preserved:

- F1 / F2 use **16 brightness levels**;
- Shift + Option + F1 / F2 expose **64 fine-grained levels**.

### Audio

monitorOS installs an **iMac Speakers** CoreAudio output device on macOS.

Selecting it sends audio over Thunderbolt to the iMac, where it is played
through the original internal speakers.

macOS volume and mute controls are relayed to the iMac as well.

## Getting started

> [!IMPORTANT]
> monitorOS currently targets **iMac18,3** — the 2017 27-inch Retina 5K iMac.
>
> The **2019 27-inch Retina 5K iMac (`iMac19,1`)** is supported experimentally
> with a Radeon Pro 570X, 575X or 580X. It uses the same 5K panel family, the
> same CS8409 audio codec ID (`0x106b1000`) and, on those GPUs, the same
> Polaris display engine as the iMac18,3. It has not been validated on real
> hardware yet. The build-to-order **Radeon Pro Vega 48** is a different display
> engine (DCE 12) that the qualified 5K kernel stack does not cover; the
> installer stops there unless you explicitly accept an unvalidated GPU.

### What you need

#### iMac

- 2017 27-inch Retina 5K iMac (`iMac18,3`), or experimentally a 2019
  27-inch Retina 5K iMac (`iMac19,1`) with a Radeon Pro 570X/575X/580X;
- Omarchy with `linux-omarchy`;
- Limine bootloader;
- network access during installation;
- a **40 Gbps Thunderbolt 3 cable**.

For completely unattended cold boot, install Omarchy without LUKS disk
encryption. monitorOS does not remove or modify existing disk encryption.

#### Mac

- **macOS 13 Ventura or newer**;
- a Mac with Thunderbolt connectivity to the iMac;
- a **40 Gbps Thunderbolt 3 cable** between the Mac and iMac;
- an administrator account or administrator password during installation;
- **Screen Recording** permission for monitorOS.

> [!IMPORTANT]
> The cable requirement is critical. Use a **Thunderbolt 3 cable rated for
> 40 Gbps**. A regular USB-C cable or a lower-bandwidth cable is not suitable
> for monitorOS's 5K video transport.

The administrator authorization is required because the installer places the
monitorOS application components and the **iMac Speakers** CoreAudio driver in
system locations.

When installing from a GitHub Release, **Xcode, Swift and the Command Line
Tools are not required**.

monitorOS is currently tested with a **Radeon Pro 580X iMac and an M3 Pro Mac**.

Other Radeon Pro configurations of iMac18,3 are expected to work as well,
including Radeon Pro 570-class systems, but have not yet been validated to the
same extent.

### 1. Install monitorOS on the iMac

On the iMac, open a terminal and run:

```sh
curl -fsSL https://raw.githubusercontent.com/eriskhan/monitorOS/main/scripts/install | bash
```

The installer:

- verifies the supported iMac18,3 or iMac19,1 environment (on an iMac19,1
  it also checks the GPU and the CS8409 codec subsystem ID);
- installs the required runtime dependencies;
- verifies or installs the qualified native 5K display support;
- verifies or installs the required iMac audio support;
- installs the monitorOS runtime and services;
- configures the Thunderbolt firewall rules;
- installs a persistent **monitorOS Appliance** Limine entry;
- preserves regular Omarchy as the graphical recovery and development
  environment.

Once installation is complete, reboot into **monitorOS Appliance**.

### 2. Install monitorOS on the Mac

Download the latest release:

**[Download monitorOS →](https://github.com/eriskhan/monitorOS/releases/latest)**

Open **monitorOS.pkg** and follow the standard macOS Installer steps.

macOS Installer will ask for administrator authorization while installing the
application and the **iMac Speakers** CoreAudio driver.

After installation, open **monitorOS** once from Applications. On first launch,
monitorOS asks whether to keep local analytics markers (nothing is uploaded
automatically), registers itself to start at login, and asks for **Screen
Recording** permission. Allow Screen Recording so monitorOS can capture the
virtual display.

### 3. Connect

Power on the iMac and connect it to the Mac with the **40 Gbps Thunderbolt 3
cable**.

monitorOS automatically discovers the iMac over Bonjour, establishes the
connection and brings up the virtual display.

From there:

- arrange the iMac in **System Settings → Displays**;
- use the normal Mac brightness keys to control the iMac panel;
- select **iMac Speakers** when you want sound through the iMac;
- unplug and reconnect the Thunderbolt cable whenever needed.

Connection and reconnection are automatic during normal operation.

## Any Mac as a display: monitorOS Receiver

The Linux appliance is the uncompressed, lowest-latency path, and it only runs
on the 27-inch Retina 5K iMacs. For every other Mac, including iMacs and
MacBooks from 2012 on, monitorOS ships a second receiver: **monitorOS
Receiver**, a macOS app that shows the stream full screen on the receiving
Mac's own display.

It is the receiver from [TargetBridge](https://github.com/swellweb/targetBridge),
vendored in [`apps/receiver-macos`](apps/receiver-macos). It keeps the
TargetBridge wire protocol and Bonjour service type (`_targetbridge._tcp`), so
it also accepts TargetBridge senders.

| | iMac 5K Linux appliance | monitorOS Receiver |
| --- | --- | --- |
| Receiving Mac | iMac18,3, iMac19,1 (experimental) | Intel Mac on macOS 10.15 or newer with the Catalina build, or Apple silicon with a native build |
| Software on the receiver | Omarchy, booted into monitorOS Appliance | an app on its normal macOS |
| Video | uncompressed 4:2:2, 5120×2880 | HEVC or H.264, at the receiver's native resolution (H.264 caps at 4096 pixels wide) |
| Links | Thunderbolt | Thunderbolt, USB, Ethernet, Wi-Fi (opt-in) |
| Brightness keys | yes | no |
| Speakers and volume keys | yes | yes |

The Mac sending the display picks the receiver on its own: the 5K appliance
when one is connected, otherwise the monitorOS Receiver on the fastest link
(Thunderbolt, then USB, then Ethernet, then Wi-Fi when allowed).

For a native build with Homebrew’s FFmpeg and SDL2, check the minimum macOS
version printed by the build before launching on the receiving Mac:

```sh
brew install ffmpeg sdl2 pkgconf dylibbundler
make -C apps/receiver-macos app
open "apps/receiver-macos/dist/monitorOS Receiver.app"
```

For an Intel iMac, including on Catalina, build on macOS with Xcode or
Command Line Tools, `pkgconf` and `dylibbundler` installed:

```sh
bash apps/receiver-macos/Packaging/build-catalina
```

The Intel bundle is written to `apps/receiver-macos/dist/intel`. The Catalina
build compiles pinned FFmpeg and SDL2 sources with a 10.15
deployment target. Each build derives the minimum supported macOS from the
executable and every bundled library and checks their architecture. The
Homebrew build can require a newer macOS than the Catalina build.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) before redistributing
either build.

## Menu bar

monitorOS adds a display icon to the menu bar. It shows the live link,
resolution, frame rate, bitrate, round-trip time and codec, and lets you:

- start and stop streaming;
- choose **Extended Display** or **Mirror Main Display**;
- place the extended display right, left, above or below the main display, or
  keep the arrangement from System Settings;
- choose the codec for Mac receivers (Automatic, HEVC, H.264);
- allow Wi-Fi connections, which are off by default;
- keep the Mac awake while streaming;
- export a diagnostics zip (logs, settings, status, system summary) to the
  Desktop;
- **Repair Connection**, which restarts the streaming helper and rediscovers
  every receiver;
- **Use This Mac's Screen as Main**, shown when macOS has made the monitorOS
  display the main one.

Keep awake holds a display-sleep assertion while a session streams. Closing a
MacBook's lid is a different case: macOS keeps a Mac awake lid-closed only on
power and with an external display attached. Whether macOS treats the
monitorOS virtual display as that external display has not been tested yet.
To check it, stream to a receiver, connect power, close the lid and see
whether the receiver keeps showing the desktop.

On a monitorOS Receiver the pointer is drawn by the receiver itself from
position updates sent 120 times a second, so it does not wait for video
frames. When a session ends, the receiver says why: the Mac went to sleep,
streaming was stopped, monitorOS was quit, the Mac could not share its screen,
or the connection was lost. The Linux appliance briefly shows the reason
before powering down the panel. It renders a hardware pointer when KMS accepts
a cursor plane and otherwise captures the host pointer in the video.

In mirror mode the Mac's own screen becomes a mirror of the receiver-shaped
virtual display, so the desktop takes the receiver's exact shape: 16:9 on a 5K
iMac, 16:10 on a MacBook. The receiver gets the full picture with no bands; the
Mac's own screen shows it letterboxed while mirroring.

On a monitorOS Receiver, quality is automatic. When the link drops frames the
helper steps down to 75% and then 50% of the receiver's resolution, then to 30
fps, and climbs back after 15 calm seconds. Wi-Fi sessions start at 75%.

## Created by

monitorOS is created and maintained by
**[Eriskhan Geshaev](https://geshaev.eu)**.

## Thanks

monitorOS builds on a lot of excellent open-source work.

Special thanks to:

| Project | What monitorOS uses it for |
| --- | --- |
| [Omarchy](https://github.com/basecamp/omarchy) | Linux environment running on the iMac |
| [omarchy-imac18-3](https://github.com/ahmadtv/omarchy-imac18-3) | Qualified iMac18,3 native 5K and hardware support |
| [imac18-3-cs8409-linux-audio](https://github.com/jackdanyell/imac18-3-cs8409-linux-audio) | CS8409 audio support for iMac18,3 |
| [snd_hda_macbookpro](https://github.com/davidjo/snd_hda_macbookpro) | Foundation of the CS8409 Linux audio work |
| [Limine](https://github.com/limine-bootloader/limine) | Appliance and recovery boot environment |
| [Linux](https://kernel.org/) | Kernel and hardware platform |
| [Mesa](https://www.mesa3d.org/), libdrm, GBM, EGL and OpenGL ES | Radeon rendering and display presentation |
| [PipeWire](https://pipewire.org/), [ALSA](https://www.alsa-project.org/) and [libsamplerate](https://github.com/libsndfile/libsamplerate) | iMac audio pipeline |
| [mdns-sd](https://crates.io/crates/mdns-sd) | Bonjour / mDNS discovery |
| [libc](https://crates.io/crates/libc) | Low-level Rust system interfaces |
| Apple's NullAudio AudioServerPlugIn sample | Foundation of the monitorOS CoreAudio output device |
| [TargetBridge](https://github.com/swellweb/targetBridge) | The monitorOS Receiver app for Macs other than the 5K iMacs |
| [FFmpeg](https://ffmpeg.org/) and [SDL2](https://www.libsdl.org/) | Video decoding and presentation in the monitorOS Receiver |

monitorOS also relies on macOS technologies including **CGVirtualDisplay,
ScreenCaptureKit, Metal, VideoToolbox, ColorSync and CoreAudio**.

For exact provenance, pinned upstream revisions and license boundaries, see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

Except where otherwise noted, monitorOS source code is licensed under the
[MIT License](LICENSE).

Copyright © 2026 **Eriskhan Geshaev**.

Third-party and adapted components retain their original copyright and license
terms. Hardware-support and kernel components downloaded by the iMac installer
remain licensed under their respective upstream terms.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for complete third-party
licensing information.

Built with  ❤️ in Portugal  🇵🇹 