# <img src="docs/images/inputflow.png" width="42" alt=""> InputFlow

**A macOS input source switcher that can recover from a frozen `CursorUIViewService` without rebooting your Mac.**

## Automatic recovery from typing lag

When this macOS service hangs, typing and cursor movement can stall.
[Input Source Pro Beta 1175](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/UI/Components/CursorLagFixView.swift)
offered a workaround that disabled the redesigned text cursor system-wide and required a restart.

I built **Automatic Recovery** to reset only the stalled service. You keep the native text cursor and input source indicator. No administrator prompt or reboot is needed.

<p align="center">
  <img src="docs/images/input-lag-recovery.gif" width="640" alt="Input Lag Recovery detects a possible stall, waits for macOS to replace the service and confirms recovery"><br>
  <em>InputFlow’s settings panel during a simulated service hang.</em>
</p>

The [monitor](Input%20Source%20Pro/Utilities/CursorServiceMonitor.swift) requires three consecutive unresponsive readings from the same process over at least four seconds.
Before terminating it, InputFlow [rechecks its identity and responsiveness](Input%20Source%20Pro/Utilities/CursorServiceSystem.swift).
It [reports recovery](Input%20Source%20Pro/Utilities/CursorServiceRecoveryPolicy.swift) only when a new instance responds. Resets are capped at three per ten minutes.

**Troubleshooting → Input Lag Recovery** defaults to **Off**. **Monitor Only** detects stalls without intervening. [Private API limits and safeguards](docs/building.md#cursor-service-recovery)

## What else changed?

| Scenario | Input Source Pro Beta 1175 | InputFlow |
| --- | --- | --- |
| Dismiss Spotlight | [Relied on focus notifications](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/Models/ApplicationVM.swift) that can arrive late. | [Checks the window fade twice](Input%20Source%20Pro/Models/PanelExitObserver.swift) to restore the previous keyboard earlier. Reopening Spotlight or switching manually cancels the return. |
| Change tabs while editing the address bar | [Ignored URL changes](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/Utilities/AppKind.swift) while the address bar kept focus. | [Updates the menu for the new tab](Tests/AppKindComparisonTests.swift) without switching keyboards mid-word. |
| Save a website rule from the menu | [Stored the full URL](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/Utilities/AppKit/BrowserRuleMenuItem.swift) as an example. | [Stores only the origin](Input%20Source%20Pro/Persistence/RuleStore.swift) for new domain rules, excluding paths, searches and fragments. |
| Import settings by URL | [Could proceed silently](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/System/AppDelegate.swift) after a backup failure. | [Requires confirmation and a verified backup](Input%20Source%20Pro/Models/SettingsImportCoordinator.swift). Concurrent edits cancel the import. |
| Undo the cursor workaround | [Explicitly enabled the redesigned cursor](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/UI/Components/CursorLagFixView.swift). | [Restores the original setting](Input%20Source%20Pro/Models/CursorLagFixService.swift), including an absent override. |
| Run a development copy | [Synced a saved login preference](https://github.com/runjuu/InputSourcePro/blob/11e86641146b557c9725c88812fe6aa8bea2bb31/Input%20Source%20Pro/Models/PreferencesVM.swift) with a helper. | [Only the installed app](Input%20Source%20Pro/Models/LoginItemModel.swift) can access the login item, so testing a build cannot redirect it. |

[Browser rules](docs/images/browser-rules.png) · [Rule editor demo](docs/images/rule-editor.gif) · [General settings](docs/images/general.png) · [Architecture and tests](docs/architecture.md)

## Build and test

Apple Silicon · macOS 27+ · Xcode 27+ · Apple Development signing identity

```sh
bash Tests/BuildPersonalTests.sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

**647 tests passed** on macOS 27.3 with Xcode 27.3 for build 24, including [106 for cursor service recovery](docs/architecture.md#cursor-recovery-tests) and [30 for panel exit](Tests/PanelExitTests.swift). The recovery tests use simulated processes.

[Build guide and permissions](docs/building.md) · [Changes from upstream](docs/architecture.md#comparing-with-beta-1175)

## License

Based on [Input Source Pro](https://github.com/runjuu/InputSourcePro/tree/11e86641146b557c9725c88812fe6aa8bea2bb31) by Runju Huang and contributors.
Modified by [YuanchenWen](https://github.com/Frankw618) from October 20 through December 19, 2026.
Released under [GPL-3.0](LICENSE).
