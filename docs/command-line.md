# Drive the Apple bridge from a program

This page describes the commands of `apple-bridge` that another program runs, such as Marfa's connector host: what each one does, the codes it exits with, and the JSON that `apple-bridge status --json` prints. For every command, as a person uses it, see the [command-line reference](../README.md#command-line-reference).

## Find the program

- In a release, the program is `Contents/MacOS/apple-bridge` in `Marfa Apple Bridge.app`.
- The installed copy is `~/Library/Application Support/WithMarfa/Apple Bridge/Marfa Apple Bridge.app`. Run `install` from the app you downloaded, and every other command from the installed copy.

Before you run a program you downloaded, check who built it and who signed it. A release holds the files to do so, as [Install the bridge](../README.md#install-the-bridge) describes.

## Commands

Of these commands, only `allow` raises a dialog. Messages for the person go to standard error. Standard output holds only what the table names.

| Command | What it does | Standard output |
| --- | --- | --- |
| `install` | Installs or updates the copy from the app the command runs from. It never turns the bridge on. | Nothing |
| `service on` | Installs or updates the copy the same way, turns the bridge on, and waits for it to report. | Nothing |
| `service off` | Stops the bridge and keeps it from starting at login. The copy stays. | Nothing |
| `uninstall` | Turns the bridge off, asks macOS to forget its permissions, and removes the copy and any previous one. Approvals and settings stay. | Nothing |
| `approve <plugin>` | Makes a new key for the plugin, which replaces any it had. | The key and a line break |
| `status --json` | Reports where the bridge stands, whether or not it runs. | The JSON that this page describes |
| `allow <permission>` | Has the running bridge ask macOS for the permission, or open the place to give it. It waits up to 2 minutes. | The permission and its state, such as `reminders: granted` |

`install` and `service on` treat the copy that is already there the same way:

- A copy of a newer build stays, and the command succeeds.
- The previous copy stays beside the new one until the new one has run and reported.
- When the bridge is on, the command stops it, swaps the new copy in, starts it, and waits up to 30 seconds for it to report. If it doesn't, the command puts the previous copy back, starts that, and waits up to 30 seconds again. Before each start, it waits up to 45 seconds for the bridge that was running to stop, because macOS refuses to start a bridge while the old one is stopping. An update that goes wrong can take 2 minutes and 40 seconds, and copying and checking the app add a few seconds, so give the command 4 minutes before you stop it.
- When the bridge is off, or turned off in Login Items, `install` places the copy and leaves the bridge off. If a bridge still runs, `install` stops it first. The new copy has to report once the bridge is turned on, so if it doesn't, `service on` puts the previous one back.
- When there is no copy yet, the command accepts only a program that WithMarfa's team signed, except in a debug build.
- Whatever stops the command, the copy in place is always whole, and running the command again finishes the work. If the new copy was already in place, the command starts it and waits for it to report, and puts the previous one back if it doesn't.

## Exit codes

| Code | Meaning | Commands |
| --- | --- | --- |
| 0 | The command did what it says. For `install` and `service on`, this includes a newer copy that stayed. For `allow`, the bridge asked; the person may still have said no, so read the state. | All |
| 1 | The command failed, and standard error says why. | All |
| 2 | The arguments aren't valid, or the bridge doesn't know the plugin or permission. | All |
| 3 | Refused, and nothing changed: the program's signature doesn't check out, WithMarfa's team didn't sign it, or the bridge or its copy belongs to another app or team. | `install`, `service on`, `service off` |
| 4 | The new copy didn't start, so the previous copy is back. Standard error says whether that one runs. | `install`, `service on` |
| 5 | The person turned the bridge off in System Settings > General > Login Items, and only they can turn it on there. | `service on` |

`status --json` exits with 0 whenever it prints the JSON, including when the bridge is off or a file can't be read. `apple-bridge status`, without `--json`, is for people: its text can change, and it exits with 1 when the bridge isn't running.

## Status

```json
{
  "installed": {
    "version": "0.0.8",
    "build": "0.0.8",
    "path": "/Users/you/Library/Application Support/WithMarfa/Apple Bridge/Marfa Apple Bridge.app"
  },
  "service": "on",
  "running": true,
  "server": { "state": "running", "port": 47219 },
  "port": 47219,
  "permissions": [
    {
      "name": "full-disk-access",
      "state": "granted",
      "allowURL": "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    }
  ],
  "musicSignedIn": true,
  "plugins": [
    {
      "name": "apple-reminders",
      "app": "Reminders",
      "approved": true,
      "approvedAt": "2027-01-01T12:00:00Z",
      "readNeeds": ["full-disk-access"],
      "changeNeeds": ["reminders"]
    }
  ],
  "problems": []
}
```

The example shows one permission and one plugin. The command lists every one this version knows.

A field that is unknown or doesn't apply is left out. Later versions can add fields, permissions, plugins and states, so ignore what you don't know.

| Field | What it holds |
| --- | --- |
| `installed` | The installed copy's version, build and path. Left out when there is no copy. |
| `service` | `on`; `off`; `turnedOffInLoginItems`, when the person turned it off in System Settings; or `anotherProgram`, when the launchd job runs something other than this copy. |
| `running` | Whether the bridge runs and reported in the last 45 seconds. A bridge that is on can take a few seconds to start. |
| `server` | What the running bridge says of its server. Left out when the bridge isn't running. |
| `server.state` | `starting`; `running`, with `port`; `portInUse`, with `port` and with `byBridge`, which is `true` when another Apple bridge holds the port; `failed`, with `reason`; or `unknown`, when a bridge of another version is in a state this version doesn't know. |
| `port` | The port in the bridge's settings. Left out when the settings can't be read. |
| `permissions` | Each permission the bridge can hold: its `name`, as `allow` takes it, and its `state`. |
| `permissions[].state` | `granted`; `addOnly`, when Reminders allows only adding; `denied`; `restricted`, when this Mac's settings or a profile don't allow it; `notAsked`; or `unknown`, when the bridge isn't running, hasn't checked yet or can't tell. |
| `permissions[].allowURL` | Where the person allows it: a page of System Settings, or the Notes shortcut's file, in the app the command runs from. Prefer `allow`, which also has macOS ask in the bridge's name. |
| `musicSignedIn` | Whether Music is signed in to an Apple Account. Music can't be read until it is. Left out until the bridge has checked. |
| `plugins` | Each plugin this version knows, and the name of its app. |
| `plugins[].approved` | Whether the plugin has a key. Left out when the approvals can't be read. |
| `plugins[].approvedAt` | When it was approved. |
| `plugins[].readNeeds` | The permissions the bridge needs to read the app, in the order to ask for them. |
| `plugins[].changeNeeds` | The permissions it needs, beyond those, to make changes in the app. |
| `problems` | A sentence, for the person, about each file the command couldn't read. |

To wait for a permission, run `allow`, then read `status --json` until the state is `granted`. The bridge checks every 10 seconds for 10 minutes after each request, then less and less often, and at least once an hour.
