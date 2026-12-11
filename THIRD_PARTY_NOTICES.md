# Third-party notices

Except where otherwise noted, source code authored for iDisplay is licensed
under the repository's MIT License.

The components below retain their upstream copyright notices and license terms.

## Apple NullAudio AudioServerPlugIn sample

Location:

```text
apps/audio-driver-macos/
```

`IDisplayAudio.c` is an adapted copy of Apple's NullAudio AudioServerPlugIn
sample.

Upstream copyright:

```text
Copyright © 2020 Apple Inc.
```

License: MIT.

The complete upstream license notice is preserved in:

```text
apps/audio-driver-macos/LICENSE.apple-null-audio.txt
```

iDisplay-specific changes to this component are distributed under the same
MIT terms.

## TargetBridge receiver

Location:

```text
apps/receiver-macos/
```

The iDisplay Receiver is a vendored copy of the TargetBridge pure-C receiver
(`TBReceiverC/`) and its language files, from:

```text
https://github.com/swellweb/targetBridge
```

at revision:

```text
7008853f5f177025d4296fe0334314f60cc1df38
```

Upstream copyright:

```text
Copyright (c) 2026 Marco Caciotti
```

License: MIT. The complete upstream license notice is preserved in:

```text
apps/receiver-macos/LICENSE.targetbridge.txt
```

iDisplay retains the MIT-licensed TargetBridge packet framing and receiver
implementation. It uses its own Bonjour service and TCP port, a dedicated
app identifier, menu-bar controls and iDisplay translations. TEARDOWN
packets may carry a reason for the idle screen (`src/stop_reason.h`). The
app bundle is assembled by `apps/receiver-macos/Makefile`.

The receiver built into `iDisplay.app` (`Packaging/build-embedded`) decodes
with the system's VideoToolbox and contains no FFmpeg. It links SDL 2.32.10
statically, built by `Packaging/build-sdl` from the pinned upstream commit
with one change: `SDL_DYNAMIC_API` is turned off in `src/dynapi/SDL_dynapi.h`
so the linker can drop the parts of SDL the receiver never calls. SDL2 is
under the zlib license; its text ships in the app at
`Contents/Resources/Licenses/SDL2-LICENSE.txt`, next to TargetBridge's.

The standalone iDisplay Receiver for older Macs links FFmpeg (libavcodec,
libavutil, libswscale) and SDL2. They are not vendored. `make -C apps/receiver-macos app` copies the Homebrew builds
of those libraries, and everything they link, into the app bundle. Homebrew's
FFmpeg is configured with `--enable-gpl` and pulls in x264 and x265, so a
bundle built that way is a GPL-covered binary distribution. Anyone who
redistributes it must meet the GPL and LGPL terms of the bundled libraries, or
build FFmpeg without GPL components first.

The Intel Catalina build uses FFmpeg n7.1.2 with GPL components disabled
and SDL 2.32.10. The corresponding unmodified source archives are distributed
with the binary in [GitHub Releases](https://github.com/MattiaIppoliti/iDisplay/releases).
The bundle includes the library license texts. Their revisions and build flags are in
`apps/receiver-macos/Packaging/build-catalina`.

## Qualified iMac hardware-support checkout used by the installer

`install-imac` downloads a pinned checkout of:

```text
https://github.com/ahmadtv/omarchy-imac18-3
```

at revision:

```text
43e7ccd851d5c53d2d66bd4ee163bb8da6a6c047
```

That checkout supplies the native-5K and audio kernel support required by the
iMac18,3 target. It is an external build/install dependency; its files and any
third-party components it retrieves or patches retain their own upstream
licenses. The iDisplay MIT License does not relicense them.

### CS8409 audio driver

The qualified audio path in that checkout uses:

```text
https://github.com/jackdanyell/imac18-3-cs8409-linux-audio
```

at revision:

```text
be90113
```

and applies an iMac18,3-specific patch on top. That driver is based on
`davidjo/snd_hda_macbookpro`. Relevant Linux driver source files identify
themselves with the SPDX expression:

```text
GPL-2.0-or-later
```

The driver source is not vendored into iDisplay. It is downloaded and built by
the external hardware-support tooling, and remains under its upstream GPL
terms.

## Newsreader and DM Sans fonts

Location:

```text
assets/fonts/
```

The iDisplay window sets its page titles in Newsreader and their descriptions
in DM Sans. Both are unmodified variable fonts from
[google/fonts](https://github.com/google/fonts), bundled in the app under
`Contents/Resources/Fonts`.

Upstream copyright:

```text
Copyright 2020 The Newsreader Project Authors (http://github.com/productiontype/Newsreader)
Copyright 2014 The DM Sans Project Authors (https://github.com/googlefonts/dm-fonts)
```

License: SIL Open Font License 1.1.

The complete license texts are preserved in:

```text
assets/fonts/LICENSE.Newsreader.txt
assets/fonts/LICENSE.DMSans.txt
```

## Rust dependencies

The iDisplay Rust workspace currently has two direct third-party crate
dependencies:

- `libc` — MIT OR Apache-2.0.
- `mdns-sd` 0.21.4 — MIT OR Apache-2.0.

The direct `mdns-sd` dependency is pinned to 0.21.4 in the workspace
manifest. Cargo resolves its transitive dependency graph when the workspace is
built; those dependencies retain their respective upstream licenses.

## System-provided native libraries

The iMac userspace video/audio worker dynamically links libraries supplied by
the target operating system, including libdrm, GBM/EGL/GLES, ALSA and
libsamplerate. These libraries are not vendored by this repository and retain
the licenses of the packages supplied by the target distribution.

A binary or appliance distributor is responsible for satisfying the license
and notice requirements of the exact system packages it redistributes.
