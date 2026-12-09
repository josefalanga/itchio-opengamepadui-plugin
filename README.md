# OpenGamepadUI itch.io

An [itch.io](https://itch.io) library plugin for
[OpenGamepadUI](https://github.com/ShadowBlip/OpenGamepadUI). It lists the games
you own or collected on itch.io, and installs, updates, uninstalls and launches
them through [butlerd](https://itch.io/docs/butler/launcher-integration.html),
the daemon the official itch.io app uses. The itch.io app doesn't need to be
installed: the plugin downloads `butler` on first run and keeps it up to date.

## Setup

1. Create an API key at <https://itch.io/user/settings/api-keys>.
2. Open the plugin settings in OpenGamepadUI, paste the key and press Save.

Username and password login also works, except for accounts with two-factor
authentication. Use an API key for those.

## Which games can be installed

Only builds for your system are offered: Linux builds on Linux, and so on.
HTML games, soundtracks and other uploads that aren't builds are never offered.

### Windows builds

Windows builds are offered too, after the native ones, and run through
[umu](https://github.com/Open-Wine-Components/umu-launcher) from
[Open Wine Components](https://openwinecomponents.org): Proton inside the Steam
Runtime, without Steam. Nothing has to be set up:

- If umu isn't installed, the plugin downloads umu's release (a Python zipapp,
  checked against its published SHA-256) into
  `~/.local/share/opengamepadui/butler/bin` and keeps it up to date. It needs
  `python3`. A `umu-run` you installed yourself (in
  `~/.local/share/opengamepadui/libexec`, `~/.local/bin` or on `PATH`) is used
  instead, and then nothing is downloaded.
- The first start of a Windows game downloads Proton and the Steam Runtime
  into `~/.local/share/umu`, which takes a few minutes.
- Each game gets its own prefix in
  `~/.local/share/opengamepadui/butler/wrappers/umu/prefixes/<game id>`, kept
  across reinstalls. Proton's logs go to `.../wrappers/umu/logs`.
- Without umu, `wine` is used when it's installed, with one shared prefix in
  `.../wrappers/wine`.

You can tell which way a game runs: the install dropdown marks Windows builds
("· Windows, through umu (Proton)"), and starting one shows a notification
saying it runs through umu. Native games start without one.

Turn off **Offer Windows builds** in the plugin settings to hide Windows-only
games and stop installing umu. Windows games that are already installed still
start.

Updates of Windows builds need a butler that knows umu (butler releases after
15.32.0) or `wine` on `PATH`. Older butler releases don't list them.

## Updates

Installed games are checked for updates every 10 minutes, and again when you
open a game's page. When one is available, an Update button appears next to
Uninstall. Builds pushed with `butler push` are always offered; other new
uploads only when they replace the installed one under the same name.

## Missing libraries and runtimes

If a game fails to start, a dialog explains why. Shared libraries a game needs
(for example `libvlc.so.5`) go in `~/.local/share/opengamepadui/lib`. libvlc
also needs its plugins, in `lib/vlc/plugins`. Runtimes
for LÖVE and Java games (`love`, `java`) go in
`~/.local/share/opengamepadui/libexec`. If a Windows build fails to start, the
dialog says where umu's logs are.

## Requirements

The [OpenGamepadUI requirements](https://github.com/ShadowBlip/OpenGamepadUI#requirements),
plus `unzip`, used to extract the downloaded `butler`, and `python3` and `tar`
for umu (Windows builds).

## Building

Clone [OpenGamepadUI](https://github.com/ShadowBlip/OpenGamepadUI) next to this
repository, then:

```bash
make build    # symlink the plugin into OpenGamepadUI
make install  # build and install it locally
make dist     # build dist/itch.zip
```
