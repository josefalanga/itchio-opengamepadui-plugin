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

## Updates

Installed games are checked for updates every 10 minutes, and again when you
open a game's page. When one is available, an Update button appears next to
Uninstall. Builds pushed with `butler push` are always offered; other new
uploads only when they replace the installed one under the same name.

## Missing libraries and runtimes

If a game fails to start, a dialog explains why. Shared libraries a game needs
(for example `libvlc.so.5`) go in `~/.local/share/opengamepadui/lib`. Runtimes
for LÖVE and Java games (`love`, `java`) go in
`~/.local/share/opengamepadui/libexec`.

## Requirements

The [OpenGamepadUI requirements](https://github.com/ShadowBlip/OpenGamepadUI#requirements),
plus `unzip`, used to extract the downloaded `butler`.

## Building

Clone [OpenGamepadUI](https://github.com/ShadowBlip/OpenGamepadUI) next to this
repository, then:

```bash
make build    # symlink the plugin into OpenGamepadUI
make install  # build and install it locally
make dist     # build dist/itch.zip
```
