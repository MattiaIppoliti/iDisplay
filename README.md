<p align="center">
  <img src="assets/iDisplay.svg" width="128" height="128" alt="iDisplay">
</p>

<h1 align="center">iDisplay</h1>

<p align="center">
  <strong>Turn a 2017 27-inch Retina 5K iMac into a 5K external display for your Mac.</strong>
</p>

<p align="center">
  <a href="https://github.com/MattiaIppoliti/iDisplay/actions/workflows/ci.yml">
    <img src="https://github.com/MattiaIppoliti/iDisplay/actions/workflows/ci.yml/badge.svg" alt="CI">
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

**iDisplay** turns a **2017 27-inch Retina 5K iMac (iMac18,3)** into a
cable-connected external display for a modern Mac.

It keeps the original iMac logic board, Radeon Pro GPU, 5120×2880 panel and
speakers in use. The source Mac gets a Retina virtual display, while the iMac
runs as a dedicated display appliance and renders the incoming desktop through
its own GPU.

No display-controller conversion board or internal hardware modification is
required.

iDisplay provides:

- **5120×2880 at 60 Hz** native stitched scanout on the iMac panel;
- a **Retina 5K virtual display** on macOS;
- automatic **Display P3** color profile initialization;
- low-latency video transport over **ThunderboltIP**;
- dirty-region transport for low-change desktop content;
- automatic discovery and reconnect through **Bonjour**;
- native-style **macOS brightness controls**, including fine adjustment;
- an **iDisplay Audio** macOS device with volume and mute controls, which
  plays through the iMac and, with iDisplay Receiver over Thunderbolt, records
  from its microphone;
- a dedicated appliance boot mode while preserving regular Omarchy for
  recovery and development.

## Why

The 27-inch Retina 5K iMac still has an exceptional display.

Getting pixels into it is the difficult part.

Retina 5K iMacs do not support Apple's old Target Display Mode, and the common
way to reuse the panel is to remove much of the original hardware and install a
third-party display controller.

iDisplay takes a software-first approach.

macOS creates a virtual Retina display and captures it. The image is sent over
Thunderbolt to the iMac, where the Radeon Pro GPU converts and presents it
directly to the original 5K panel.

The same Thunderbolt connection carries brightness controls and audio.

The result is an iMac that behaves much more like a purpose-built external
display while keeping its original hardware intact.

## How it works

iDisplay runs on both sides of the Thunderbolt connection.

```text
Mac                                                   iMac18,3
───                                                   ────────

iDisplay                                             idisplayd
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
├───────── video :59202 ─────────────────────────────► imac5k-stream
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
├──────── control :59203 ─────────────────────────────► brightness
│                                                     volume / mute
│
└─ iDisplay Audio
     CoreAudio
         │
         └───── audio :59204 ─────────────────────────► PipeWire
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

For normal desktop workloads, iDisplay tracks changed regions so that small
updates such as cursor movement do not require transmitting an entire 5K frame.

On the iMac, the Radeon Pro GPU performs the YUV → RGB conversion and the
result is presented directly to the original panel through DRM/KMS.

#### Colour depth

**iMac colour** in the Performance page (or the menu bar panel) picks one of
two layouts for the 5K appliance:

| | 8 bit (default) | 10 bit |
| --- | --- | --- |
| Wire format | 4:2:2 YUV, 2 bytes a pixel | RGB 10:10:10, 4 bytes a pixel (`l10r`) |
| Full 5K frame | 29.5 MB | 59 MB |
| Busy screen (video, scrolling) | 60 fps | about 30 fps |
| Colour | two neighbouring pixels share their colour | every pixel keeps its own colour, 1024 levels a channel |
| iMac scanout | XRGB8888 | XRGB2101010, connector `max bpc` raised to 10 |

Changing it reconnects the session within a couple of seconds. Small updates
such as typing or the pointer cost the same in both modes; only large changes
double. ScreenCaptureKit delivers the 10-bit frames, but WindowServer decides
the depth it composites the virtual display in, so content may reach the
capture with fewer than 10 real bits. An iMac running an older appliance
keeps getting 8 bit, and so does a session whose kernel refuses the 10-bit
scanout buffer: the worker then shows the 10-bit frames on an 8-bit one.

#### Latency

The **Latency** tile in the Performance page is screen to screen: from the
moment WindowServer finished drawing a frame on the Mac to the vblank at which
the iMac's panel starts scanning it out. It is the median of the last three
seconds, and the menu bar line shows the same number.

Nothing compares the two computers' clocks. After each page flip the worker
writes a 32-byte record back on the video connection with the frame's number,
how long the frame took from its last byte to the flip, and how long ago the
flip was. The Mac subtracts that from the time the record arrived and from
the frame's own display time. The record's trip back stays in the number,
well under a millisecond on Thunderbolt.

Every ten seconds the helper log splits the number into its three parts. The
line below shows the format; its numbers are placeholders, not a measurement:

```text
latency: screen to screen p50=27.4 ms p95=35.0 ms (capture 9.1 + send 4.6 + iMac 13.2) samples=180
```

- **capture**: WindowServer drew the frame, then the transport picked it up.
  This is ScreenCaptureKit's delivery, plus the wait behind a frame that was
  still being sent.
- **send**: conversion on the GPU, the diff against the last frame, and the
  socket. A full 5K frame is 29.5 MB, so this is the part that grows when the
  whole screen changes.
- **iMac**: upload, render and the wait for the next vblank. At 60 Hz that
  wait alone averages 8 ms and cannot go below zero or above 16.7.

The panel shows one frame per refresh. When two frames reach the iMac inside
the same refresh, the worker applies both and flips only the newer one, and a
frame that is already a refresh old waits a few milliseconds for its
successor when that one would still make the same vblank. Without this the
worker could settle one refresh (16.7 ms) behind for as long as the picture
kept moving. `IDISPLAY_LATE_LATCH=0` in the worker's environment turns it off;
the worker's log counts what it skipped as `latch_skips`.

An iMac running an older appliance sends no such record: the tile stays
empty until the iMac is updated (`scripts/install-imac`). The figure stops at
the vblank, so it leaves out the time the LCD takes to change.

### Brightness

The Mac's brightness keys control the physical iMac backlight.

The normal macOS brightness experience is preserved:

- F1 / F2 use **16 brightness levels**;
- Shift + Option + F1 / F2 expose **64 fine-grained levels**.

The iDisplay app has a **Brightness** slider too, in the menu bar panel and on
the iDisplay page of the main window. It moves the same 64 levels as the fine
keys, and shows up once the receiver reports its backlight.

### Night Shift

**Night Shift** in the same places warms the receiver's picture.

- On the 5K iMac the video worker multiplies every pixel by a warm white
  (about 3400 K) in its shader, after the brightness scaling, so it costs no
  extra pass and works in 8-bit and 10-bit sessions alike. The daemon keeps
  the setting while the appliance runs, across reconnects. An appliance
  older than this feature answers nothing, and the app hides the switch.
- On iDisplay Receiver it switches the receiving Mac's own Night Shift,
  where that Mac has one (CoreBrightness). A change made on the receiving Mac
  shows in the app within a couple of seconds.

The receiver's Night Shift is separate from the sending Mac's: the virtual
display gets no Night Shift from macOS.

### Audio

iDisplay installs an **iDisplay Audio** CoreAudio device on macOS.

Choose it as the output in iDisplay or in **System Settings → Sound** and the
sound goes over Thunderbolt to the iMac's internal speakers. iDisplay keeps no
audio setting of its own: its Output and Input menus change the same defaults
as Sound settings, and choosing the Mac's speakers again brings the sound back.

macOS volume and mute controls are relayed to the iMac as well. The app's
**Volume** slider and mute button set the Mac's default output, as the Sound
menu does, so with iDisplay Audio chosen they reach the receiver's speakers.

## Getting started

> [!IMPORTANT]
> iDisplay currently targets **iMac18,3** — the 2017 27-inch Retina 5K iMac.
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
encryption. iDisplay does not remove or modify existing disk encryption.

#### Mac

- **macOS 13 Ventura or newer**;
- a Mac with Thunderbolt connectivity to the iMac;
- a **40 Gbps Thunderbolt 3 cable** between the Mac and iMac;
- an administrator account or administrator password during installation;
- **Screen Recording** permission for iDisplay.

> [!IMPORTANT]
> The cable requirement is critical. Use a **Thunderbolt 3 cable rated for
> 40 Gbps**. A regular USB-C cable or a lower-bandwidth cable is not suitable
> for iDisplay's 5K video transport.

The administrator authorization is required because the installer places the
iDisplay application components and the **iDisplay Audio** CoreAudio driver in
system locations.

When installing from a GitHub Release, **Xcode, Swift and the Command Line
Tools are not required**.

iDisplay is currently tested with a **Radeon Pro 580X iMac and an M3 Pro Mac**.

Other Radeon Pro configurations of iMac18,3 are expected to work as well,
including Radeon Pro 570-class systems, but have not yet been validated to the
same extent.

### 1. Install iDisplay on the iMac

On the iMac, open a terminal and run:

```sh
curl -fsSL https://raw.githubusercontent.com/MattiaIppoliti/iDisplay/main/scripts/install | bash
```

The installer:

- verifies the supported iMac18,3 or iMac19,1 environment (on an iMac19,1
  it also checks the GPU and the CS8409 codec subsystem ID);
- installs the required runtime dependencies;
- verifies or installs the qualified native 5K display support;
- verifies or installs the required iMac audio support;
- installs the iDisplay runtime and services;
- configures the Thunderbolt firewall rules;
- installs a persistent **iDisplay Appliance** Limine entry;
- preserves regular Omarchy as the graphical recovery and development
  environment.

Once installation is complete, reboot into **iDisplay Appliance**.

### 2. Install iDisplay on the Mac

Download the latest release:

**[Download iDisplay →](https://github.com/MattiaIppoliti/iDisplay/releases/latest)**

Open **iDisplay.pkg** on an Apple silicon Mac, or **iDisplay-Intel.pkg** on an
Intel Mac, and follow the standard macOS Installer steps.

macOS Installer will ask for administrator authorization while installing the
application and the **iDisplay Audio** CoreAudio driver.

After installation, open **iDisplay** once from Applications. On first launch,
iDisplay asks whether to keep local analytics markers (nothing is uploaded
automatically) and registers itself to start at login. If iDisplay needs
**Screen Recording** permission, choose **Allow** and grant access in System
Settings. If macOS asks you to quit and reopen iDisplay, do so to apply the
permission.

#### Updates

iDisplay asks GitHub for the latest release shortly after it starts and then
once a day. It reads the release's `update.json` (written by
`scripts/update-manifest`), an ordinary download outside the GitHub API's
limit of 60 requests an hour per network, and asks the API only for a
release without one. When a newer one exists, a round download button appears in the
top right corner of the iDisplay window, the menu bar panel shows an
**Install** row, the right-click menu shows **Install iDisplay x.y.z…**, and
**Diagnostics** shows the version and an **Install** button. **Check for
Updates…** in the iDisplay menu checks at once.

Installing downloads **iDisplay.pkg** or **iDisplay-Intel.pkg**, whichever
matches the running app, and rejects it if its size or SHA-256 differs from
what the release lists. A Developer ID build also requires the package to be
signed by the same team. macOS then asks for an administrator password, the
installer replaces the app, and iDisplay reopens. A stream in progress stops
for the few seconds this takes.

Turn off **Check for Updates Automatically** in the right-click menu to check
only by hand. Version 0.4.4 and older have no updater: install the latest
release once from the download link above.

### 3. Connect

Power on the iMac and connect it to the Mac with the **40 Gbps Thunderbolt 3
cable**.

Click **Start** in iDisplay. It discovers the iMac over Bonjour and brings up
the extended display. If the receiver cannot be reached, iDisplay shows a
connection error and lets you retry.

From there:

- arrange the iMac in **System Settings → Displays**;
- use the normal Mac brightness keys to control the iMac panel;
- choose **iDisplay Audio** as the output when you want sound through the
  iMac;
- unplug and reconnect the Thunderbolt cable whenever needed.

iDisplay reconnects automatically after a successful connection until you
click **Stop** or quit the app.

## Use an iMac running macOS as a display

Download the native apps from [iDisplay Releases](https://github.com/MattiaIppoliti/iDisplay/releases/latest).
From v0.3.0, iDisplay has its own app identifiers, settings, network services
and audio device. Quit the old apps before replacing them and approve screen
recording again on the sending Mac.
### One app on both Macs

On macOS 13 or newer both Macs run the same **iDisplay** app. It holds the
sender and the receiver in one bundle of about 2.6 MB, and comes in two
builds:

| Mac | Installer |
| --- | --- |
| Apple silicon | **iDisplay.pkg** |
| Intel | **iDisplay-Intel.pkg** |

The two builds talk to each other: an Apple silicon MacBook can send to an
Intel iMac and the other way round.

1. Install the build for each Mac and open **iDisplay** on both.
2. On the Mac that will be the display, choose **Be the display** on the
   iDisplay page (or turn on **Use this Mac as a display** in
   **Connection**; both are the same setting). iDisplay then waits for a
   sender with no window on screen, and asks for no Screen Recording
   permission, which only the sending Mac needs. While it waits or shows a picture, its menu bar icon
   carries the receiver's controls: show or hide the picture, share the
   external keyboard, share the camera, stop being a display.
3. On the other Mac, grant Screen Recording, connect the two by Thunderbolt or
   Ethernet and click **Start**. The first Mac joins as an extended display.
   You can switch to mirroring in iDisplay or in Displays settings.

The Mac where you click Start is the sender: **Send this screen** on the
iDisplay page. A Mac set up as a display shows no Start button there; choosing
Send this screen turns it back into a sender, so the two never stream at
each other. The switch is off until you turn it on: a Mac
that was never asked does not listen on the network.

The receiver inside the app decodes H.264 and HEVC with VideoToolbox and
contains no FFmpeg. SDL2 is linked into it statically; the license texts are
in the app under `Contents/Resources/Licenses`.

Both installers also place the optional **iDisplay Audio** Core Audio driver.
**iDisplay-Apple-Silicon.pkg** is the Apple silicon app alone.

### Macs on macOS 10.15 to 12

A Mac too old for macOS 13 can still be the display, with the separate
**iDisplay Receiver** app.

1. On the iMac that acts as the display, open **iDisplay-Receiver-Intel.pkg**
   and follow the macOS Installer steps. Then open **iDisplay Receiver** from
   Applications. Its menu-bar icon can show or hide the receiver window or
   quit the receiver.
2. Connect the Macs by Thunderbolt or Ethernet and click **Start** in iDisplay
   on the sending Mac.

This Receiver uses dynamically linked FFmpeg libraries under LGPL 2.1 or
later. The corresponding dependency sources are available with the release.

### Sound and microphone

Choose **iDisplay Audio** as the output to play sound on the Mac running
Receiver, and as the input to let apps on the sender hear its microphone.
Pick it in iDisplay's Output and Input menus or in Sound settings; both change
the same macOS defaults. You can also select iDisplay Audio as the microphone
inside a conferencing app. The Receiver asks for microphone access the first
time audio is requested. Older microphone-enabled drivers require iDisplay Audio
to be selected as the macOS default input.

The Receiver shares its microphone only with a sender on the Thunderbolt link,
the same as the keyboard and the camera. Over USB, Ethernet or Wi-Fi the
sender gets speakers but no microphone.

On the sending Mac, select **iDisplay Audio** as the microphone or speakers
in the device settings of Google Meet, Microsoft Teams, Zoom, or any app that
uses the macOS audio devices.

### Using the iMac’s camera

The camera-enabled sender adds **iDisplay Camera** to the macOS camera list.
Connect the two Macs directly by Thunderbolt and start iDisplay. On the sending
Mac, go to **Audio & Input** and click **Enable** next to iDisplay Camera. Approve
the camera extension in macOS and select **iDisplay Camera** in your video app.
The Receiver asks macOS for camera access on the iMac the first time a video app
requests it. **Share Camera** is on by default for direct Thunderbolt sessions
and can be turned off in the Receiver menu. That choice persists across
connections. Capture stops when the video app stops using the camera or when
iDisplay disconnects.

To build the camera-enabled sender, run `scripts/build-camera-macos` with
`CODESIGN_IDENTITY`, `CAMERA_APP_PROFILE`, and `CAMERA_EXTENSION_PROFILE` set.
Use profiles for `com.mattiaippoliti.idisplay.controller` and
`com.mattiaippoliti.idisplay.controller.camera` from the same Apple developer
team, with an App Group named `<TEAM_ID>.iDisplayCamera`. The app profile must
allow System Extension installation. The regular local build ships without the
camera extension.

Volume, mute, brightness and playback keys on the keyboard plugged into the
iMac work too while keyboard sharing is on.

To type on the sender with the keyboard plugged into the iMac, connect the
two Macs directly by Thunderbolt, enable **Share External Keyboard** in the iMac's
Receiver menu and **Use External Keyboard** in the sender's iDisplay menu.
Grant iDisplay Accessibility on the sender, and iDisplay Receiver
Accessibility on the iMac. The keyboard types on the sender while the Receiver
window is in front. System shortcuts such as Command-Space, Command-Tab and
Command-C then act on the sender too; without Accessibility on the iMac,
ordinary keys still work but the iMac keeps its own system shortcuts. Click
another app on the iMac to take the keyboard back.

To build the app from a checkout for the build Mac’s architecture, use
`make -C apps/device-installer-macos verify-app`. On Apple silicon the app is
written to `apps/device-installer-macos/dist/iDisplay.app`, on Intel to
`apps/device-installer-macos/dist/intel/iDisplay.app`.
The default local build is ad hoc signed, so macOS can require a new Screen
Recording grant after each rebuild, even if an older iDisplay entry is enabled.
Use the same signing identity via `CODESIGN_IDENTITY` across local builds to
retain the grant.

The Linux appliance is the uncompressed, lowest-latency path, and it only runs
on the 27-inch Retina 5K iMacs. For every other Mac, including iMacs and
MacBooks from 2012 on, iDisplay has a second receiver that shows the stream
full screen on the receiving Mac's own display. On macOS 13 or newer it is
part of iDisplay.app (**Use this Mac as a display**); older Macs run it as
the separate **iDisplay Receiver** app. The table calls both "iDisplay
Receiver".

The receiver is based on [TargetBridge](https://github.com/swellweb/targetBridge)
and vendored in [`apps/receiver-macos`](apps/receiver-macos). iDisplay discovers
its receiver over the dedicated `_idisplay-rx._tcp` Bonjour service. The Linux
appliance advertises `_idisplay-5k._tcp`. Update both sides to use these services.

| | iMac 5K Linux appliance | iDisplay Receiver |
| --- | --- | --- |
| Receiving Mac | iMac18,3, iMac19,1 (experimental) | any Mac on macOS 13 or newer with iDisplay.app (Apple silicon or Intel build), or an Intel Mac on macOS 10.15 to 12 with the Catalina build |
| Software on the receiver | Omarchy, booted into iDisplay Appliance | an app on its normal macOS |
| Video | uncompressed 4:2:2 8-bit, or RGB 10-bit, 5120×2880 | HEVC or H.264, at the receiver's native resolution (H.264 caps at 4096 pixels wide) |
| Links | Thunderbolt | Thunderbolt, USB, Ethernet, Wi-Fi (opt-in) |
| Brightness keys | yes | no |
| Brightness slider in the app | yes | yes |
| Night Shift switch in the app | yes (a warm tint) | yes, when the receiving Mac has Night Shift |
| Speakers and volume keys | yes | yes |
| Microphone | no | yes, over Thunderbolt |

The Mac sending the display picks the receiver on its own: the 5K appliance
when one is connected, otherwise the iDisplay Receiver on the fastest link
(Thunderbolt, then USB, then Ethernet, then Wi-Fi when allowed).

To build the app, with the sender and the receiver in it:

```sh
brew install pkgconf
make -C apps/device-installer-macos verify-app ARCH=arm64    # dist/iDisplay.app
make -C apps/device-installer-macos verify-app ARCH=x86_64   # dist/intel/iDisplay.app
```

Without `ARCH` the build is for the Mac it runs on, and either Mac can build
both. `verify-app` checks the architecture of every binary and fails if the
bundle is larger than 4 MB. It also runs the helper's and the receiver's
self-checks when the build Mac can execute that architecture, which an Apple
silicon Mac without Rosetta cannot do for the Intel app. The receiver inside
is built by
`apps/receiver-macos/Packaging/build-embedded` with `TB_DECODER=videotoolbox`,
against the SDL2 that `Packaging/build-sdl` compiles from a pinned commit.

The standalone Receiver can also be built against Homebrew’s FFmpeg and SDL2.
Check the minimum macOS version printed by the build before launching on the
receiving Mac:

```sh
brew install ffmpeg sdl2 pkgconf dylibbundler
make -C apps/receiver-macos app
open "apps/receiver-macos/dist/iDisplay Receiver.app"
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

### Measure responsiveness on the macOS receiver

With an updated sender and receiver, the helper logs sampled p50 and p95
times for video, pointer updates, and speaker audio. Search for `effect+ack`
in the helper log or the receiver output. The receiver reports keyboard
timings under the same label while keyboard sharing is active. Each sample
runs from enqueue to acknowledgment of presentation, audio consumption, or
posting the key event. It includes the return trip. Physical panel scanout
and speaker output require external measurement.

The **Latency** tile in the Performance page is the video figure with the
time before the queue added: from WindowServer drawing the frame, through
capture and encoding, to the receiver presenting it. It is the median of the
samples of the last three seconds, two a second. The receiver presents
without waiting for its vblank, so up to one refresh (16.7 ms at 60 Hz) can
follow before the frame is on the panel. The Connection page shows the TCP
round-trip time separately.

### Use the macOS receiver for video only

Quit the receiver, then launch it from its containing folder with:

```sh
open "iDisplay Receiver.app" --args --monitor-only
```

Video, the sender's pointer, and discovery remain available. The receiver
skips audio, keyboard forwarding, and remote Night Shift and True
Tone controls; it reports no panel state either, so the app shows no
brightness or Night Shift controls for it. An updated sender also skips its audio relay. To restore
these features, quit the receiver and open it again from Finder.

macOS and WindowServer continue to run in this mode. If the receiver is a
supported 27-inch Retina 5K iMac dedicated to display use, the
[iDisplay Appliance boot entry](#1-install-idisplay-on-the-imac) runs the
receiver without a desktop session.

## Menu bar

iDisplay adds a display icon to the menu bar. It shows the live link,
resolution, frame rate, bitrate, screen-to-screen latency and codec, and lets
you:

- start and stop streaming;
- turn mirroring on or off, place the iMac left, right, above or below the
  main display and pick its resolution. These are the macOS display settings
  themselves: a change here shows in System Settings → Displays and the other
  way round, and macOS remembers them for the next session;
- set the receiver's brightness and turn its Night Shift on or off, while a
  receiver that reports them streams;
- set the Mac's volume and mute it, and choose the sound output and input,
  the same defaults as Sound settings;
- choose the codec for Mac receivers (Automatic, HEVC, H.264);
- choose the colour depth for the 5K iMac (8 bit at 60 fps, or 10 bit at
  about 30 fps on a busy screen);
- allow Wi-Fi connections, which are off by default;
- keep the Mac awake while streaming;
- export a diagnostics zip (logs, settings, status, system summary) to the
  Desktop;
- **Repair Connection**, which restarts the streaming helper and rediscovers
  every receiver;
- **Use This Mac's Screen as Main**, shown when macOS has made the iDisplay
  display the main one.

Keep awake holds a display-sleep assertion while a session streams. Closing a
MacBook's lid is a different case: macOS keeps a Mac awake lid-closed only on
power and with an external display attached. Whether macOS treats the
iDisplay virtual display as that external display has not been tested yet.
To check it, stream to a receiver, connect power, close the lid and see
whether the receiver keeps showing the desktop.

On iDisplay Receiver the pointer is drawn by the receiver itself from
position updates sent up to 120 times a second, so it does not wait for video
frames. When a session ends, the receiver says why: the Mac went to sleep,
streaming was stopped, iDisplay was quit, the Mac could not share its screen,
or the connection was lost. The Linux appliance briefly shows the reason
before powering down the panel. It renders a hardware pointer when KMS accepts
a cursor plane and otherwise captures the host pointer in the video.

When iDisplay turns mirroring on, the Mac's own screen mirrors the
receiver-shaped virtual display, so the desktop takes the receiver's exact
shape: 16:9 on a 5K iMac, 16:10 on a MacBook. The receiver gets the full
picture with no bands; the Mac's own screen shows it letterboxed. Extended
keeps the Mac's screen at its own resolution and shape.

On a iDisplay Receiver, quality is automatic. When the link drops frames the
helper steps down to 75% and then 50% of the receiver's resolution, then to 30
fps, and climbs back after 15 calm seconds. Wi-Fi sessions start at 75%.

## Created by

iDisplay is maintained in this repository by **[Mattia Ippoliti](https://github.com/MattiaIppoliti)**.
It is based on [monitorOS](https://github.com/eriskhan/monitorOS), created by
**[Eriskhan Geshaev](https://geshaev.eu)**.

## Thanks

iDisplay builds on a lot of excellent open-source work.

Special thanks to:

| Project | What iDisplay uses it for |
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
| Apple's NullAudio AudioServerPlugIn sample | Foundation of the iDisplay CoreAudio output device |
| [TargetBridge](https://github.com/swellweb/targetBridge) | The iDisplay Receiver app for Macs other than the 5K iMacs |
| [FFmpeg](https://ffmpeg.org/) and [SDL2](https://www.libsdl.org/) | Video decoding and presentation in the iDisplay Receiver |

iDisplay also relies on macOS technologies including **CGVirtualDisplay,
ScreenCaptureKit, Metal, VideoToolbox, ColorSync and CoreAudio**.

For exact provenance, pinned upstream revisions and license boundaries, see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

Except where otherwise noted, iDisplay source code is licensed under the
[MIT License](LICENSE).

Copyright © 2026 **Mattia Ippoliti**.

Third-party and adapted components retain their original copyright and license
terms. Hardware-support and kernel components downloaded by the iMac installer
remain licensed under their respective upstream terms.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for complete third-party
licensing information.
