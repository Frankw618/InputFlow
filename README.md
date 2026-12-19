<p align="center">
  <img src="docs/images/inputflow.png" width="96" alt="">
</p>

<h1 align="center">InputFlow</h1>

<p align="center">
  A macOS menu bar app that switches input sources automatically as you move between apps, websites, and the address bar.
</p>

<p align="center">
  <a href="#build-from-source">Build from source</a> ·
  <a href="docs/building.md#permissions-and-app-presentation">Permissions</a> ·
  <a href="docs/architecture.md">Architecture</a>
</p>

Use Pinyin to write a message, press **⌘L** to type a URL in English, then
return to your message in Pinyin. For each app or website, you can set a
default input source or have InputFlow remember the last one you used.

<p align="center">
  <img src="docs/images/browser-rules.png" width="680" alt="Browser Rules showing different input sources for example websites and a U.S. keyboard for the address bar">
</p>

## Highlights

InputFlow builds on the app and website rules in [Input Source Pro](https://github.com/runjuu/InputSourcePro).

- **Spotlight** — Return to your previous keyboard as Spotlight fades out. Reopening Spotlight or switching manually cancels the pending change.
- **Browser tabs** — The menu follows the active tab without interrupting typing in the address bar. New domain rules created from the menu leave out page paths and search queries.
- **Input lag recovery** — If the macOS `CursorUIViewService` process freezes, InputFlow can automatically reset it without disabling the native cursor or restarting your Mac. [Enable it in Troubleshooting](docs/building.md#cursor-service-recovery) or [watch a simulated recovery](docs/images/input-lag-recovery.gif).
- **Settings imports** — InputFlow verifies a backup before replacing your rules. If the backup fails or you edit a rule during import, it keeps your current settings.

## Set up automatic switching

Open [Settings](docs/images/general.png) from the InputFlow menu bar icon.

- **Apps** — In **App Rules**, click **+**, choose an app, and set its **Default Input Source**.
- **Websites** — In **Browser Rules**, enable Safari or Google Chrome and grant Accessibility access. Click **+** to [add a website rule](docs/images/rule-editor.gif).
- **Address bar** — On the same screen, set **Default Keyboard for Address Bar**. This setting applies to both browsers.

## Build from source

Requires Apple Silicon, macOS 27 or later, Xcode 27 or later, and an Apple Development signing identity.

```sh
./scripts/build-personal.sh Release
```

The app is built at `build/Build/Products/Release/InputFlow.app`.
See the [build guide](docs/building.md) for signing, testing, and installation.

## Credits and license

Based on [Input Source Pro Beta 1175](https://github.com/runjuu/InputSourcePro/tree/11e86641146b557c9725c88812fe6aa8bea2bb31) by Runju Huang and contributors.
[Modified](docs/architecture.md#comparing-with-beta-1175) by [YuanchenWen](https://github.com/Frankw618), October 20 – December 19, 2026.
Licensed under [GPL-3.0](LICENSE).
