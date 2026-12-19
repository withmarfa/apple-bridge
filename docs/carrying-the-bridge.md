# Carry the Apple bridge in a Mac app

This guide shows how to carry the Apple bridge in your own Mac app, so your app can turn the bridge on, show its status and permissions, and approve plugins. The bridge has no app of its own: an app carries it, and the person turns it on from there.

## How a carried bridge runs

macOS credits a privacy permission, such as Full Disk Access or access to Reminders, to the outermost app around a program, whatever started it. A helper inside your app would share your app's permissions, and its permission requests would name your app. So your app carries the bridge as a signed helper app, and the package runs a copy of it from outside your app:

- Turning the bridge on installs a copy of the helper at `~/Library/Application Support/WithMarfa/Apple Bridge/Marfa Apple Bridge.app`, writes the launchd job `~/Library/LaunchAgents/so.marfa.apple-bridge.plist`, which runs the copy's executable, and starts it.
- The copy holds its own permissions, keeps running when your app quits, starts at login, and starts again after a crash.
- When the helper your app carries differs from the copy, turning the bridge on or restarting it replaces the copy: the package stops the bridge, copies the helper beside the old copy, checks the new copy's signature, swaps it in with one rename, and starts the bridge again. A copy whose signature doesn't check out is never run, and the running copy stays as it was.
- Turning the bridge off stops it and removes the launchd job. The copy stays until the person removes the bridge.
- macOS keeps the copy's permissions when a new build replaces it, as long as each build is signed with the same team's identity, because a permission is checked against the app's designated requirement, which names the certificate and not one build. A build signed ad hoc has no such requirement, so macOS asks for every permission again after each one.

Your app and the bridge talk through files in the bridge's home: the bridge writes its status there, and `BridgeRequests` leaves requests there for it. Only one bridge runs for each person on a Mac, whichever app carries it.

## Before you begin

- Xcode 27 and macOS 27. The bridge runs on macOS 27 only.
- An Apple Development or Developer ID signing identity. Use the same team for every build.

## Add the package

1. In Xcode, add the package `https://github.com/withmarfa/apple-bridge`, pinned to an exact version.
1. Link the library `AppleBridgeControl` to your app's target. It holds what your app needs in its own process, and no Apple data framework or server.

Don't link the library `AppleBridge` to your app. It's the bridge itself, and only the helper links it.

## Add the helper app

1. Add a macOS app target for the helper. Leave App Sandbox off.
1. Replace its sources with one file, `main.swift`:

   ```swift
   import AppleBridge

   AppleBridgeProgram.main()
   ```

1. Link the library `AppleBridge` to the helper. Xcode copies the package's resource bundle, `apple-bridge_AppleBridge.bundle`, into the helper's `Contents/Resources`; the bridge offers the Notes shortcut from it.
1. Set the helper's `Info.plist` keys:

   | Key | Value |
   | --- | --- |
   | `CFBundleExecutable` | `apple-bridge`. The package finds the helper by this name. |
   | `CFBundleIdentifier` | Your own, such as your app's identifier followed by `.apple-bridge`. |
   | `CFBundleName` and `CFBundleDisplayName` | `Marfa Apple Bridge`. System Settings lists the bridge by this name. |
   | `CFBundlePackageType` | `APPL` |
   | `CFBundleShortVersionString` and `CFBundleVersion` | Your app's version and build. |
   | `LSMinimumSystemVersion` | `27.0` |
   | `LSUIElement` | `YES`, so the bridge shows no Dock icon. |
   | `NSRemindersFullAccessUsageDescription` | "Marfa Apple Bridge changes your reminders for the Marfa plugins you approve." |
   | `NSAppleEventsUsageDescription` | "Marfa Apple Bridge moves, deletes, and restores notes, and reads and changes playlists and songs in Music, for the Marfa plugins you approve." |
   | `NSAppleMusicUsageDescription` | "Marfa Apple Bridge reads your music library for the Marfa plugins you approve." |

1. Turn on the hardened runtime for the helper, with these entitlements:

   | Entitlement | Why |
   | --- | --- |
   | `com.apple.security.automation.apple-events` | Notes moves, deletes and restores, and every Music read and write, use Apple events. |
   | `com.apple.security.personal-information.calendars` | Reminders writes use EventKit. |

## Embed and sign the helper

1. In your app's target, add the helper as a dependency.
1. Add a Copy Files build phase with the destination **Wrapper** and the subpath `Contents/Helpers`, add the helper app to it, and select **Code Sign On Copy**.
1. Sign your app and the helper with the same identity, with the hardened runtime. For distribution, sign with Developer ID and notarize your app, which covers the helper inside it.

The package checks the helper's signature strictly, nested code included, before it installs a copy. A helper changed after it was signed is refused.

## Turn the bridge on

`BridgeProgram.carried()` finds the helper in your app's `Contents/Helpers`, and `BridgeService` runs it:

```swift
import AppleBridgeControl

let service = BridgeService()
guard let helper = BridgeProgram.carried() else { return }

switch await service.state(carrying: helper) {
case .off:
    break
case .on:
    // Updates the copy when this app carries a newer helper.
    try await service.turnOn(helper)
case .turnedOffInLoginItems:
    BridgeService.openLoginItemsSettings()
case .carriedByAnother:
    // Another app's bridge runs. Ask the person before you take over.
    break
}
```

- `turnOn(_:replacingAnother:)` installs or updates the copy, writes the job, starts the bridge, and returns its status once it reports. It refuses while another app's bridge runs, unless `replacingAnother` is `true`.
- Call `turnOn(_:)` each time your app starts while the bridge is on, so an update of your app updates the bridge. It changes nothing when the copy is current.
- `restart(_:)` updates the copy the same way and starts the bridge again.
- `turnOff()` stops the bridge and keeps it from starting at login. `uninstall()` also removes the copy. Approvals and settings stay in the home.
- `setPort(_:)` saves the port and restarts a running bridge, so it listens there.

Don't turn the service on from a debug build. There is one bridge service for each person, so a debug build's helper would replace the copy the person uses, and if it's signed by another identity, macOS asks for every permission again. In a debug build, use a test home, `BridgeHome(folder:)`, and run the bridge with `apple-bridge serve`.

When the bridge is on, the package links `~/.local/bin/apple-bridge` to the copy, unless something else is already there, so the person can use the bridge's command line.

## Show the bridge's status

`BridgeStatus.read(home:)` returns what the running bridge last wrote: its program, port, server state, permissions and approved plugins. The bridge rewrites it every 10 seconds.

- `isCurrent()` is `false` when the bridge stopped, even though its last status is still there.
- `keepsStopping()` is `true` when the bridge started 5 times or more in 2 minutes.
- `permissions` are the bridge's own. Never check a permission in your own process: your app's permissions aren't the bridge's.

## Ask for a permission

The bridge asks macOS itself, so the request names the bridge and the grant goes to it:

```swift
let reply = try await BridgeRequests(home: service.home).ask(.permission(.remindersFullAccess))
if let message = reply.message {
    // Show the bridge's message.
}
```

For Full Disk Access, the bridge opens System Settings at Full Disk Access and shows its copy in Finder, so the person can turn it on or drag the copy into the list. A bridge run by launchd starts again on its own once it sees a new Full Disk Access or Reminders grant, since a running process can't use one. For the Notes shortcut, the bridge opens the shortcut in Shortcuts.

The reply carries the bridge's status, checked in a new process, so it shows a grant the person has just made. Ask `.refresh` when the person comes back from System Settings, and `.selfTest(_:)` to run a self-test. `ask(_:waitingUpTo:)` throws `BridgeRequestError.notRunning` at once when no bridge is running.

## Approve a plugin

Approving makes a new key for the plugin. Store the key in Marfa, as the plugin's secret setting `apple_bridge_key`, inside the closure:

```swift
try await Approvals(home: service.home).approve(.appleReminders) { key in
    // Store `key` in Marfa.
}
```

The new key is in force only once the closure returns. If it throws, the plugin's old key keeps working. When the bridge's port isn't 47219, store it in the plugin's setting `apple_bridge_port` too. `revoke(_:)` deletes a plugin's key.

## Run the bridge for development

`apple-bridge serve` runs the bridge in the terminal until you press Control-C. It has the permissions of the terminal app it runs in. Set `APPLE_BRIDGE_HOME` to keep its files apart from the bridge you use:

```sh
export APPLE_BRIDGE_HOME="$TMPDIR/apple-bridge-development"
swift run apple-bridge serve
```

In another terminal, set the same `APPLE_BRIDGE_HOME` and run `swift run apple-bridge status` to see what it reports.
