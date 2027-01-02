# Apple bridge protocol, version 1

This page is the reference for the HTTP protocol the Apple bridge serves to Marfa plugins on a Mac. A client that follows it can talk to any bridge that reports protocol version 1 from `GET /v1/hello`.

## Transport

- The bridge listens on `127.0.0.1` only, never on another interface. The port is 47219 unless the owner sets another with `apple-bridge port <n>`.
- A client finds the port in the bridge's own settings, and takes it from nowhere else: `port`, a whole number from 1024 to 65535, in the JSON object in `~/Library/Application Support/WithMarfa/Apple Bridge/bridge.json`. When there is no such file, the port is 47219. Marfa's connector host reads the file for the connectors it runs, whose sandbox keeps them from it, and tells each one the port.
- The bridge speaks HTTP/1.1 only, with no TLS.
- The bridge never moves to another port on its own. If another program holds the port, the bridge serves nothing, reports the port as in use in `apple-bridge status` and to the app that carries it, and tries the same port again every 30 seconds.

## Limits

| Limit | Value |
| --- | --- |
| Request body | 64 KiB. A larger `Content-Length` gets `413 too_large` before the body is read. |
| Header field | 8 KiB per field, 32 KiB in all, and 64 fields. |
| Timestamp window | 120 seconds either side of the bridge's clock. |
| Nonces kept | 10,000 at a time for each plugin, for verified requests whose timestamps are inside the window. A plugin that fills its own limit is refused without affecting another plugin. |
| Request deadline | 10 seconds for a request to arrive in full, and 10 seconds of idle time between requests on one connection. The bridge closes the connection after either one. |
| Connections | 32 open at a time. Further connections wait until one closes. |
| Library page | 4 MiB of reminders, or one reminder that is larger than that. The accounts and lists come on top of that in every page. For Notes, 4 MiB of notes with their attachments, or one note that is larger than that, with the accounts and folders on top. For Voice Memos, 4 MiB of recordings, or one recording that is larger than that, with the folders on top. For Music, 4 MiB of folders, playlists, albums and songs together, or one item that is larger than that. |
| Library snapshot | One for each plugin, kept for 120 seconds after the bridge read it. |
| File range | 8 MiB of a Notes attachment's file, or of a Music album's artwork, in one answer. |
| Write deadline | 10 seconds for a write to finish, from the moment the bridge has verified the request. For Music, 60 seconds, since reordering a long playlist takes many seconds. A write that isn't finished by then gets `504 outcome_unknown`. |
| Create wait | 10 minutes after a create's save returned. A create sent again inside that time, whose reminder, list, note or playlist doesn't show yet, gets `504 outcome_unknown` and makes nothing. See [Create a reminder](#create-a-reminder), [Create a note](#create-a-note) and [Create a playlist](#create-a-playlist). |

## Checks before routing

The bridge checks every request head before it reads the `Authorization` header or matches a route. A request that fails a check gets the answer in the table, unsigned, with `Connection: close`, and the bridge closes the connection.

| Check | Answer |
| --- | --- |
| The version is HTTP/1.1. | `400 bad_request` |
| The request target starts with `/` and holds none of `%`, `..`, `//`, `#` or `\`. This refuses absolute-form targets, percent-encoding and path traversal. | `400 bad_target` |
| The request has no `Origin` header. | `403 forbidden_origin` |
| The request has exactly one `Host` header, and its value is `127.0.0.1:<port>`, with the port the bridge listens on. `localhost` is refused. | `403 forbidden_origin` |
| The request has no `Transfer-Encoding` header. | `400 bad_request` |
| The request has at most one `Content-Length` header, holding a whole number. | `400 bad_request` |
| `Content-Length` is 65,536 or less. | `413 too_large` |
| A `GET` or `HEAD` request has no body. | `400 bad_request` |

Some requests are refused by the HTTP parser itself before these checks run, such as a request line the parser can't read, a repeated `Content-Length` header, or a header field over the limit. Those get `400` with an empty body and `Connection: close`.

## Routes

| Route | Signed | Who may call it | Answer |
| --- | --- | --- | --- |
| `GET /v1/hello` | No | Anyone | [Hello](#hello) |
| `GET /v1/status` | Yes | Any approved plugin, answered for its own app | [Status](#status) |
| `GET /v1/reminders/lists` | Yes | `apple-reminders` | [Reminders lists](#reminders-lists) |
| `GET /v1/reminders/library` | Yes | `apple-reminders` | [Reminders library](#reminders-library) |
| `GET /v1/reminders/revision` | Yes | `apple-reminders` | [Reminders revision](#reminders-revision) |
| `GET /v1/notes/accounts` | Yes | `apple-notes` | [Notes accounts](#notes-accounts) |
| `GET /v1/notes/library` | Yes | `apple-notes` | [Notes library](#notes-library) |
| `GET /v1/notes/revision` | Yes | `apple-notes` | [Notes revision](#notes-revision) |
| `GET /v1/notes/files/<id>` | Yes | `apple-notes` | [Notes files](#notes-files) |
| `GET /v1/voice-memos/library` | Yes | `apple-voice-memos` | [Voice Memos library](#voice-memos-library) |
| `GET /v1/voice-memos/revision` | Yes | `apple-voice-memos` | [Voice Memos revision](#voice-memos-revision) |
| `POST /v1/reminders/reminders` | Yes | `apple-reminders` | [Create a reminder](#create-a-reminder) |
| `POST /v1/reminders/reminders/<id>/change` | Yes | `apple-reminders` | [Change a reminder](#change-a-reminder) |
| `POST /v1/reminders/reminders/<id>/delete` | Yes | `apple-reminders` | [Delete a reminder](#delete-a-reminder) |
| `POST /v1/reminders/reminders/<id>/restore` | Yes | `apple-reminders` | [Restore a reminder](#restore-a-reminder) |
| `POST /v1/reminders/lists` | Yes | `apple-reminders` | [Create a list](#create-a-list) |
| `POST /v1/reminders/lists/<id>/change` | Yes | `apple-reminders` | [Rename a list](#rename-a-list) |
| `POST /v1/reminders/lists/<id>/delete` | Yes | `apple-reminders` | [Delete a list](#delete-a-list) |
| `POST /v1/notes/notes` | Yes | `apple-notes` | [Create a note](#create-a-note) |
| `POST /v1/notes/notes/<id>/append` | Yes | `apple-notes` | [Add text to a note](#add-text-to-a-note) |
| `POST /v1/notes/notes/<id>/prepend` | Yes | `apple-notes` | [Add text to a note](#add-text-to-a-note) |
| `POST /v1/notes/notes/<id>/checklist` | Yes | `apple-notes` | [Add a checklist item](#add-a-checklist-item) |
| `POST /v1/notes/notes/<id>/pin` | Yes | `apple-notes` | [Pin a note](#pin-a-note) |
| `POST /v1/notes/notes/<id>/tags` | Yes | `apple-notes` | [Tag a note](#tag-a-note) |
| `POST /v1/notes/notes/<id>/move` | Yes | `apple-notes` | [Move a note](#move-a-note) |
| `POST /v1/notes/notes/<id>/delete` | Yes | `apple-notes` | [Delete a note](#delete-a-note) |
| `POST /v1/notes/notes/<id>/restore` | Yes | `apple-notes` | [Restore a note](#restore-a-note) |
| `GET /v1/music/library` | Yes | `apple-music` | [Music library](#music-library) |
| `GET /v1/music/revision` | Yes | `apple-music` | [Music revision](#music-revision) |
| `GET /v1/music/artwork/<id>?offset=<n>&length=<n>` | Yes | `apple-music` | [Music artwork](#music-artwork) |
| `POST /v1/music/playlists` | Yes | `apple-music` | [Create a playlist](#create-a-playlist) |
| `POST /v1/music/playlists/<id>/change` | Yes | `apple-music` | [Change a playlist](#change-a-playlist) |
| `POST /v1/music/playlists/<id>/delete` | Yes | `apple-music` | [Delete a playlist](#delete-a-playlist) |
| `POST /v1/music/playlists/<id>/restore` | Yes | `apple-music` | [Restore a playlist](#restore-a-playlist) |
| `POST /v1/music/songs/<id>/change` | Yes | `apple-music` | [Change a song](#change-a-song) |

The bridge matches a route on the path before any `?`, and then on the method: `/v1/reminders/lists` reads with `GET` and writes with `POST`. The signature covers the whole request target, query included. An `<id>` in a Reminders path is an uppercase UUID, as the bridge serves it; any other spelling matches no route. An `<id>` in a Notes file path is described in [Notes files](#notes-files), and one in a Notes write path in [Notes writes](#notes-writes). An `<id>` in a Music path is a persistent ID, 16 uppercase hexadecimal digits, as the library serves it; any other spelling matches no route.

Each plugin may reach one app only:

| Plugin | App |
| --- | --- |
| `apple-reminders` | Reminders |
| `apple-notes` | Notes |
| `apple-voice-memos` | Voice Memos |
| `apple-music` | Music |

The bridge decides `wrong_app` from the app of the matched route, never from a prefix of the path.

## Keys

The owner approves a plugin with `apple-bridge approve <plugin>`, which prints the plugin's key once. A key is `mab1_` followed by 32 random bytes in base64url without padding: 48 characters in all. The bridge refuses any other spelling of the same bytes.

Approving a plugin again replaces its key. Revoking it with `apple-bridge revoke <plugin>` deletes the key. A running bridge reads the change on the next request, and acts on it within about a second when no request comes.

## What an approval opens

The bridge opens an app's data only while a plugin for that app is approved. This holds for every app and every permission the bridge has, when it starts and for as long as it runs.

- **Without an approval,** the bridge only checks permissions. To see whether macOS lets it read Reminders, Notes and Voice Memos, it opens the app's data folder and reads nothing in it. It asks macOS where its other permissions stand, asks Shortcuts for the names of its shortcuts, and checks whether Music is signed in to an Apple Account. It doesn't open the app.
- **Once a plugin is approved,** with no restart, the bridge reads the Notes library ahead of the plugin's first request. For Music, it watches the library for changes and finishes [a change that was cut short](#what-every-music-write-has-in-common).
- **When an approval is taken back,** the bridge stops reading the app at the next step and drops what it read of the app from memory, whether or not another request comes. A write that has started is finished: the bridge checks the approval once, when the write's turn comes and before its first change, and from then on the write makes all its changes and reads them back. What it read is dropped within about a second after it ends. A write that is still waiting its turn changes nothing. A request still being answered gets `401 not_approved`, except a write that was made or may have been, which gets its own answer. Replacing a key drops nothing, because the plugin stays approved, but a request signed with the old key gets the same answers as when an approval is taken back. A `plugins.json` the bridge can't read counts as no approval for any app.

A self-test and `apple-bridge allow` are the owner's own requests, so they open the app they name with or without an approval. The bridge drops what a self-test read once it ends, unless a plugin for the app is approved.

## Signing a request

Every route except `/v1/hello` needs this header:

```
Authorization: MarfaBridge v1 plugin=<plugin>, ts=<ts>, nonce=<nonce>, sig=<sig>
```

The header has exactly this form: the four fields in this order, each separated by a comma and one space. The bridge refuses any other form rather than interpret it.

| Field | Value |
| --- | --- |
| `plugin` | The plugin's name, such as `apple-reminders`: 1 to 64 lowercase letters, digits and hyphens. |
| `ts` | The time in whole seconds since 1970-01-01T00:00:00Z, as 1 to 12 decimal digits. |
| `nonce` | 16 random bytes as 32 lowercase hexadecimal digits, new for every request. |
| `sig` | The HMAC-SHA256 of the canonical request under the key's 32 bytes, in base64url without padding: 43 characters. |

The canonical request is six lines joined by a line feed (`\n`), with no line feed at the end:

```
v1
<METHOD>
<request target>
<ts>
<nonce>
<body hash>
```

- `<METHOD>` is the method as sent, such as `GET`.
- `<request target>` is the target exactly as it appears in the request line, query included, with no decoding or normalization.
- `<ts>` and `<nonce>` are the values from the header.
- `<body hash>` is the SHA-256 of the body bytes as 64 lowercase hexadecimal digits. An empty body hashes to `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`.

The bridge checks a signed request in this order:

1. The header has the form above, the plugin is one the bridge knows, the plugin is approved, and the signature verifies. If any of these fails, the answer is the same unsigned `401 not_approved`, so a caller can't tell which check failed.
2. `ts` is within 120 seconds of the bridge's clock. If not, the answer is a signed `401 replay`.
3. The plugin hasn't used the nonce before inside the window. If it has, the answer is a signed `401 replay`. The bridge records a nonce only after the signature verifies.
4. The bridge has room to record the nonce. If 10,000 of this plugin's nonces inside the window are already recorded, the answer is a signed `429 rate_limited`. Another plugin's nonces don't count toward the limit.

## Signed answers

Once a request's signature verifies, every answer to it is signed, errors included:

```
MarfaBridge-Signature: v1 <sig>
```

`<sig>` is the HMAC-SHA256, under the same key, of the canonical response: four lines joined by a line feed, with no line feed at the end.

```
v1-response
<nonce>
<status>
<body hash>
```

- `<nonce>` is the nonce from the request.
- `<status>` is the status code in decimal, such as `200`.
- `<body hash>` is the SHA-256 of the response body bytes as 64 lowercase hexadecimal digits.

A client must check this signature before it trusts any signed answer. An answer without a valid signature didn't come from a bridge that holds the key.

The bridge can't sign an answer it gives before it verifies a request: the answers from the checks before routing, `401 not_approved`, and `413 too_large`. A program that takes the port while the bridge is down can forge these, so a client treats any of them as "refused, or not the bridge", and never as data.

## Answers

Every answer has `Content-Type: application/json` and `Cache-Control: no-store`, except a range of a file from [Notes files](#notes-files) and a range of an album's artwork from [Music artwork](#music-artwork), which are `application/octet-stream`. JSON keys are sorted, and every field in the tables below is always present, with `null` when it has no value.

An error answer has this body:

```json
{"error":"<code>","message":"<a sentence for the owner>"}
```

| Status | `error` | Signed | Meaning |
| --- | --- | --- | --- |
| 400 | `bad_target` | No | The request target failed the check before routing. |
| 400 | `bad_request` | No | The request head failed another check before routing. |
| 400 | (empty body) | No | The HTTP parser refused the request. |
| 401 | `not_approved` | No | The `Authorization` header is missing or malformed, the plugin is unknown or not approved, or the signature doesn't verify. Also when the approval was taken back or replaced while the bridge answered the request. See [What an approval opens](#what-an-approval-opens). |
| 401 | `replay` | Yes | The timestamp is outside the window, or the nonce was used before. |
| 403 | `forbidden_origin` | No | The request has an `Origin` header, or its `Host` header is wrong. |
| 403 | `wrong_app` | Yes | The route belongs to an app the plugin may not reach. |
| 404 | `not_found` | Yes | The bridge has no such route, a write names a reminder or a list that Reminders doesn't hold, a write other than a restore names a note that Notes doesn't hold outside Recently Deleted, a file request names an attachment the library doesn't list, a Music write names a playlist or a song that Music doesn't hold, or an artwork request names an album with no artwork. |
| 405 | `method_not_allowed` | Yes, except on `/v1/hello` | The route takes another method. |
| 409 | `conflict` | Yes | A write carried an `etag` that isn't the current one. See [Conflict](#conflict), [Notes conflict](#notes-conflict) and [Music conflict](#music-conflict). |
| 409 | `snapshot_expired` | Yes | A page of the library was asked from a read the bridge no longer holds. See [Pages](#pages) and [Music pages](#music-pages). |
| 413 | `too_large` | No | The request body is over 64 KiB. |
| 422 | `invalid_request` | Yes | A file request has no usable `offset` and `length`, or an `offset` past the end of the file. See [Notes files](#notes-files). |
| 422 | `refused` | Yes | The bridge won't make this write. See [Refusals](#refusals), [Notes refusals](#notes-refusals) and [Music refusals](#music-refusals). |
| 429 | `rate_limited` | Yes | The plugin's nonce cache is full. Try again once its older requests leave the window. |
| 503 | `unavailable` | Yes | The bridge can't read the app now, or can't write to it. See [Unavailable](#unavailable). |
| 504 | `outcome_unknown` | Yes | The bridge can't tell whether a write was applied: it didn't finish inside the write deadline, or it saved and the database didn't show it. See [Outcome unknown](#outcome-unknown), [Notes outcome unknown](#notes-outcome-unknown) and [Music outcome unknown](#music-outcome-unknown). |

### Unavailable

A `503` answer says why the bridge can't read the app or write to it, so a client never takes a failed read for an empty one, or a write the bridge didn't make for one it made:

```json
{"error":"unavailable","message":"<a sentence for the owner>","reason":"<reason>","retry":false}
```

| `reason` | `retry` | Meaning |
| --- | --- | --- |
| `full_disk_access` | `false` | The program running the bridge can't read the app's data. The owner turns on Full Disk Access for it, or allows its access to the app's data in Privacy & Security. A bridge that runs as a service starts again on its own to use it; one run with `apple-bridge serve` must be started again. |
| `store_missing` | `false` | The app has no data on this Mac yet. For Voice Memos, there is no `CloudRecordings.db`. |
| `store_shape` | `false` | A database has a shape this bridge doesn't know, such as after a macOS update, or the bridge can't list the stores folder for a reason other than permission. The message names the macOS version and build. |
| `store_busy` | `true` | A database stayed locked for 2 seconds, a store file vanished while the bridge was reading, as when macOS replaces its stores, or the databases kept changing while the bridge read the library. For Voice Memos, the database kept changing while the bridge read the library, three times in a row; a change to an audio file never causes this. For Notes, the database's state kept changing while the bridge read the library, or the bridge is still computing the SHA-256 of attachment files (see [Notes attachment fields](#notes-attachment-fields)). For Music, Music is still loading its library, iTunesLibrary can't read it, or Music's scripting and iTunesLibrary count more than 5 library songs apart. The same request may succeed soon. |
| `no_account` | `false` | The app has no account on this Mac. |
| `not_supported` | `false` | A write to an app the bridge isn't set up to write to, such as a Notes write when the bridge runs without Notes writes turned on, or any Music route when the bridge runs without Music. |
| `reminders_access` | `false` | A write only. The bridge doesn't have full access to Reminders, which every write needs. Reads carry on without it. The owner allows it in the app that carries the bridge, with `apple-bridge allow reminders`, or in Privacy & Security. |
| `sharing_unknown` | `false` | A write only. The bridge can't check, inside its own process, whether a list the write touches is shared, so it writes nothing. |
| `write_failed` | `true` | A write only. Every save of the write returned an error, or the bridge couldn't read or keep its own records of writes before it saved. The message says which. For Notes, macOS refused to start the shortcut, or a script's checks, before it changed anything, found no note or folder with the identifier the bridge sent. For Music, Music refused to make a playlist, or the bridge can't read or keep `music-journal.json` or `music-deleted.json`, or can't read `music-baseline.json`; a Music read that can't read `music-journal.json` or `music-baseline.json` is `write_failed` too. Nothing was written. A write whose save returned is never `write_failed`: if the bridge can't show its result, the answer is [`504 outcome_unknown`](#outcome-unknown). |
| `write_busy` | `true` | A write only. Another write to the same app held the bridge for the whole write deadline, so this one never started. Nothing was written. |
| `shortcut_missing` | `false` | A Notes write only. Shortcuts doesn't hold the shortcut "Apple Bridge Notes 1". The owner adds it in the app that carries the bridge, or with `apple-bridge allow notes-shortcut`. Nothing was written. |
| `notes_starting` | `true` | A Notes write only. Notes wasn't running, so the bridge opened it in the background. For a write through the shortcut, also when Notes has been running for less than 30 seconds, since Shortcuts may not find notes yet. Nothing was written. The same request succeeds once Notes has run for 30 seconds. |
| `note_settling` | `true` | A Notes write through the shortcut only. The note's creation time in Notes' database is less than 5 seconds from now, before or after, and Shortcuts can't yet find a note that new. Nothing was written. The same request succeeds once that time is 5 seconds past. |
| `notes_automation` | `false` | A move, a delete or a restore only. The bridge may not control Notes with Apple events. The owner allows it in the app that carries the bridge, or with `apple-bridge allow notes`, or turns on Notes under the bridge in Privacy & Security > Automation. Nothing was written. |
| `music_signed_out` | `false` | Music isn't signed in to an Apple Account on this Mac. |
| `music_starting` | `true` | Music wasn't running, or quit while the bridge asked it something, so the bridge opened it in the background; or Music is still opening and macOS can't yet say whether the bridge may control it. Nothing was written. |
| `music_automation` | `false` | The bridge may not control Music with Apple events, which every Music read and write needs. The owner allows it in the app that carries the bridge, or with `apple-bridge allow music`, or turns on Music under the bridge in Privacy & Security > Automation. Nothing was written. |
| `music_busy` | `true` | Music didn't answer a script within its time limit, or answered one the bridge can't read. Nothing was written. |
| `music_writing` | `true` | The bridge is finishing a playlist change it started and didn't finish, such as one a restart cut short, or it tried and Music didn't finish it. See [What every Music write has in common](#what-every-music-write-has-in-common). |
| `music_library_shrank` | `false` | Music holds fewer than half the songs of the largest library the bridge has read, and at least 500 fewer, counting either every song in the library or those held in iCloud Music Library; a write counts every song in the library. This happens when Music is signed out of iCloud Music Library, so the bridge serves nothing that would look like the songs were removed, and writes nothing that would take them out of a playlist. Once the songs are back, the same request succeeds. If they were removed on purpose, the owner runs `apple-bridge accept music`. |

`message` names the program that holds the permissions, such as "Marfa Apple Bridge". A client shows it to the owner as it is.

## Hello

`GET /v1/hello` needs no signature, and answers `200`:

```json
{"bridge":"apple-bridge","protocol":1}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `bridge` | string | Always `apple-bridge`. |
| `protocol` | number | The protocol version, `1` for this page. |

Any program can answer this route, so a client uses it only to tell whether something answers on the port, never to trust it.

## Status

`GET /v1/status` answers `200` for the caller's own app, whether the app is available or not:

```json
{
  "app": "reminders",
  "available": false,
  "capabilities": {"flag": false, "restore": false, "sections": false, "subtasks": false, "tags": false, "write": false},
  "capabilityMessages": {"flag": "…", "restore": "…", "sections": "…", "subtasks": "…", "tags": "…", "write": "…"},
  "droppedChanges": null,
  "message": "…",
  "permissions": {"automation": null, "fullDiskAccess": "denied", "reminders": "notDetermined"},
  "reason": "full_disk_access",
  "shortcut": null,
  "writeLimit": {"folders": null, "lists": null, "playlists": null, "readable": true, "refused": 0}
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `app` | string | `reminders`, `notes`, `voice-memos` or `music`. |
| `available` | boolean | Whether a read of the app would succeed now. For Reminders, the bridge reads the whole library to find out. For Notes and Voice Memos, it reads the revision, which reads the database without decoding a note or a transcript. For Music, it reads the [revision](#music-revision). |
| `reason` | string or null | The [unavailable reason](#unavailable), or `null` when `available` is `true`. |
| `message` | string or null | The unavailable message, or `null` when `available` is `true`. |
| `permissions.fullDiskAccess` | string or null | `granted`, `denied`, or `unknown` when the app's data folder is missing. `denied` whenever `reason` is `full_disk_access`, including when the folder lists but a database in it can't be read. `null` for Music, which the bridge doesn't read from disk. |
| `permissions.reminders` | string or null | The bridge's access to Reminders through EventKit: `fullAccess`, `writeOnly`, `denied`, `restricted` or `notDetermined`. `null` for other apps. The bridge never asks for access when it answers. |
| `permissions.automation` | string or null | For Notes and Music, whether the bridge may control the app with Apple events: `granted`, `denied`, `notDetermined`, or `unknown` while the app isn't running. `null` for other apps, when the bridge doesn't write to Notes, and when it doesn't serve Music. The bridge never asks when it answers. |
| `capabilities` | object | Features that can turn off on their own, each `true` while it works. For Reminders, the six in [Capabilities](#capabilities). For Notes, the two in [Notes capabilities](#notes-capabilities). For Music, the two in [Music capabilities](#music-capabilities). Empty for Voice Memos, for Notes when the bridge doesn't write to it, and for Music when the bridge doesn't serve it. |
| `capabilityMessages` | object | For each capability that is `false`, a sentence for the owner that says why and what turns it on again. Empty when every capability is `true`. |
| `writeLimit` | object or null | For Reminders, the owner's [write limit](#the-owners-write-limit): `lists` holds the `id` of each list the plugin may write, sorted, or `null` when no limit is set or it can't be read; `readable` is `false` when the bridge can't read the limit file, and then it refuses every write; and `refused` counts the writes refused as `outside_limit` since the bridge started. For Notes, the same, with `folders` in place of `lists` (see [The owner's Notes write limit](#the-owners-notes-write-limit)). For Music, the same, with `playlists` (see [The owner's Music write limit](#the-owners-music-write-limit)). The fields the app doesn't use are `null`. `null` for Voice Memos, for Notes when the bridge doesn't write to it, and for Music when the bridge doesn't serve it. |
| `droppedChanges` | array or null | For Music, each playlist change cut short that the bridge dropped rather than finished since it started, at most the 20 newest. See [What every Music write has in common](#what-every-music-write-has-in-common). Each has `request`, the change's `request`; `playlist`, the playlist's `id`; `dropped`, when; and `reason`: `deleted`, Music no longer holds the playlist; `refused`, the playlist became read only or left the owner's write limit, or the folder the change moves it into is gone; `changed_in_music`, the playlist changed in a way the change's own steps don't explain; or `failed`, Music failed to finish it three times. `null` for other apps, and for Music when the bridge doesn't serve it. |
| `shortcut` | object or null | For Notes, the shortcut the bridge writes through: `name`, `installed`, whether Shortcuts holds a shortcut of that name, and `hasRun`, whether a write through it has shown in Notes. `null` for other apps, and when the bridge doesn't write to Notes. |

## Reminders lists

`GET /v1/reminders/lists` answers `200` with every account and list Reminders holds on this Mac, or `503 unavailable`:

```json
{
  "accounts": [
    {"active": true, "id": "0F8E…", "kind": "icloud", "name": "iCloud", "type": 2}
  ],
  "lists": [
    {
      "account": "0F8E…",
      "ckIdentifier": "…",
      "color": "#1BADF8",
      "externalIdentifier": null,
      "group": null,
      "id": "6A2C…",
      "kind": "list",
      "name": "…",
      "readOnly": false,
      "shared": false,
      "smartType": null
    }
  ]
}
```

The bridge reads every `Data-*.sqlite` file in Reminders' stores folder, read only, and answers only when it has read all of them. If a store that holds an account or a list can't be read, the whole answer is `503 unavailable`, never a partial list. The bridge passes over a store only when its file holds no tables at all, or when every table other than Core Data's own (`Z_PRIMARYKEY`, `Z_METADATA` and `Z_MODELCACHE`) is empty. A single row anywhere else, even one marked for deletion or in a table the bridge doesn't know, means the bridge doesn't pass the store over, so a store of the wrong shape that holds one is `store_shape`. A store file that disappears between the bridge listing the folder and inspecting it, as when macOS replaces its stores, is `store_busy`, so the same request may succeed soon. A stores folder or entry the bridge can't list or inspect is `store_shape`, unless the folder is missing, which is `store_missing`, or permission is refused, which is `full_disk_access`. The order of accounts and lists carries no meaning.

### Account fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The account's identifier, an uppercase UUID. |
| `kind` | string | `icloud` for an iCloud account, `other` for any other type. |
| `type` | number or null | Reminders' own account type number. iCloud is `2`. |
| `name` | string or null | The account's name, when Reminders stores one. |
| `active` | boolean | `false` for an account that is inactive or marked for deletion. Its lists are still returned. |

### List fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The list's identifier, an uppercase UUID, unique across every store. |
| `ckIdentifier` | string or null | The list's CloudKit record name. `null` outside iCloud accounts. |
| `externalIdentifier` | string or null | The list's identifier on an outside server, when it has one. |
| `name` | string or null | The list's name. Built-in smart lists have none. |
| `kind` | string | `list` for an ordinary list, `group` for a group of lists, `smart` for a smart list. |
| `account` | string or null | The `id` of the list's account, or `null` when the account row is gone. |
| `group` | string or null | The `id` of the group that holds the list. |
| `smartType` | string or null | For a smart list, Reminders' type, such as `com.apple.reminders.smartlist.flagged` or `com.apple.reminders.smartlist.custom`. `null` otherwise. |
| `shared` | boolean | `true` when any sign of sharing is present: a sharing status, an owner, a person the list is shared with, or CloudKit share data. Also `true` for any sharing status this bridge doesn't know. A client that writes must refuse a list with `shared` set. |
| `readOnly` | boolean or null | Whether Reminders marks the list read-only, or `null` when the store has no such column. |
| `color` | string or null | The list's color as `#RRGGBB`, or `null` when it has none or the bridge can't read it. |

## Reminders library

`GET /v1/reminders/library` answers `200` with every account, every list and every live reminder Reminders holds on this Mac, or `503 unavailable`:

```json
{
  "accounts": [
    {"active": true, "id": "0F8E…", "kind": "icloud", "name": "iCloud", "type": 2}
  ],
  "defaultList": "6A2C…",
  "lists": [
    {
      "account": "0F8E…",
      "ckIdentifier": "…",
      "color": "#1BADF8",
      "etag": "…",
      "externalIdentifier": null,
      "group": null,
      "id": "6A2C…",
      "kind": "list",
      "name": "…",
      "readOnly": false,
      "sections": [{"id": "E5A7…", "name": "…"}],
      "shared": false,
      "smartType": null
    }
  ],
  "next": null,
  "reminders": [
    {
      "account": "0F8E…",
      "alarms": [
        {
          "copy": false,
          "date": {"date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"},
          "interval": null,
          "location": null,
          "type": "date",
          "vehicleEvent": null
        }
      ],
      "attachments": [],
      "changedAt": "2026-12-05T16:20:31.250Z",
      "completed": false,
      "completionDate": null,
      "creationDate": "2026-12-05T16:20:29.000Z",
      "due": {"date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"},
      "earlyReminders": [],
      "etag": "…",
      "flagged": false,
      "id": "9C1D…",
      "list": "6A2C…",
      "notes": null,
      "parent": null,
      "position": 0,
      "priority": 0,
      "repeat": null,
      "section": "E5A7…",
      "start": null,
      "tags": ["errand"],
      "title": "…",
      "unreadable": [],
      "urgent": false,
      "url": null,
      "urlSource": null
    }
  ],
  "revision": "…",
  "timeZone": "Europe/London"
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `accounts` | array | As in [Reminders lists](#reminders-lists). |
| `lists` | array | Each list, group and smart list. See [Library list fields](#library-list-fields). |
| `defaultList` | string or null | The `id` of the list Reminders puts a new reminder in. The bridge reads it through EventKit, so it is `null` unless the bridge has full access to Reminders, and `null` when EventKit names a list that isn't in `lists`. The bridge never asks for access when it answers. |
| `timeZone` | string | The Mac's IANA time zone when the bridge read the library. A floating date is a wall-clock time in this zone. |
| `revision` | string | See [Reminders revision](#reminders-revision). |
| `reminders` | array | One page of the reminders, sorted by `id`. See [Reminder fields](#reminder-fields). |
| `next` | string or null | The `page` value that asks for the following page, or `null` on the last one. See [Pages](#pages). |

Every instant in the library is ISO 8601 in UTC with milliseconds, such as `2026-12-05T16:20:31.250Z`. The bridge rounds down to the millisecond.

### One read

The bridge reads each `Data-*.sqlite` file in one read transaction, so everything it serves from one store is that store at one instant. The rules of [Reminders lists](#reminders-lists) hold: the bridge answers only when it has read every store, and it passes over a store only when the store holds nothing to read.

Two stores can't be read at one instant. After it has read them all, the bridge looks at each store again, and if a store has a new transaction, or was replaced, it reads them all again. After three tries the answer is `503 unavailable` with the reason `store_busy`.

**The library is never shorter than the store.** A reminder the bridge can't decode makes the whole answer `503 unavailable` with the reason `store_shape`, and so does a list's record of its sections that the bridge can't decode. Only the parts in [Parts the bridge can't decode](#parts-the-bridge-cant-decode) are served as unreadable instead.

The bridge names the columns it reads from each store's own copy of its data model, checks them against the store's tables and rows, and answers `store_shape` when they disagree. So when an older or a newer macOS names or places these columns differently, the bridge finds them or refuses the store; it doesn't read one entity's column as another's.

### What isn't served

- A reminder, a list, a section, a tag, an alarm, an attachment or a repeat rule that Reminders has marked for deletion. A deleted reminder stays in Reminders' Recently Deleted list for a time; the library doesn't hold it.
- A tag, an alarm, an attachment or a repeat rule whose reminder is gone or marked for deletion.
- A reminder whose list is gone or marked for deletion.
- A section membership that names a reminder that isn't a live reminder of that list, or a section that isn't a live section of that list.
- Who a reminder in a shared list is assigned to.
- An attachment's bytes, and where its file is.

### Pages

The bridge reads the whole library once, keeps the answer in memory as a snapshot, and serves it in pages. A request with no `page` reads the library again and answers the first page. When `next` isn't `null`, the following page is:

```
GET /v1/reminders/library?page=<next>
```

- Every page of one snapshot holds the same `accounts`, `lists`, `defaultList`, `timeZone` and `revision`, and its own slice of `reminders`. Together the pages hold every reminder once.
- The bridge keeps one snapshot for each plugin, for 120 seconds after it read it. A new request with no `page` replaces it.
- A `page` value that doesn't name a page of the snapshot the bridge holds for the plugin gets a signed `409 snapshot_expired`. The client starts again with no `page`.
- A page holds at most 4 MiB of reminders. A reminder larger than that gets a page of its own. An empty library is one page with no reminders.

### Library list fields

A list in the library has every field of a list in [Reminders lists](#reminders-lists), and two more:

| Field | Type | Meaning |
| --- | --- | --- |
| `sections` | array | The list's sections in order, each with `id`, an uppercase UUID, and `name`, a string or `null`. Empty for a list with no sections, a group and a smart list. The order is the one the list records for its sections, and where it records none, the order Reminders keeps the sections in. |
| `etag` | string | See [`etag`](#etag). |

### Reminder fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The reminder's one identifier, an uppercase UUID, unique across every store. On macOS 27.0.1 it is also the reminder's `calendarItemIdentifier` in EventKit. |
| `list` | string | The `id` of the reminder's list. |
| `account` | string or null | The `id` of the reminder's account. |
| `title` | string or null | Plain text. |
| `notes` | string or null | Plain text. Reminders keeps cleared notes as an empty string. |
| `completed` | boolean | |
| `completionDate` | string or null | The instant the reminder was completed. |
| `due` | object or null | The due date. See [Dates](#dates). |
| `start` | object or null | The start date, in the same form as `due`. Reminders sets one on some reminders with a due date. |
| `priority` | number | Reminders' own number: 0 for none, 1 the highest and 9 the lowest. Reminders shows 1 to 4 as high, 5 as medium and 6 to 9 as low. |
| `flagged` | boolean | |
| `url` | string or null | The reminder's URL. |
| `urlSource` | string or null | Where `url` comes from: `attachment` for a URL attachment, which is how Reminders keeps a rich link, or `field` for the reminder's own URL field. When a reminder has both, `url` is the first URL attachment's. `null` when `url` is `null`. |
| `tags` | array of strings | Each tag's name as the reminder holds it, without `#`, each name once, sorted. |
| `parent` | string or null | The `id` of the reminder this one is a subtask of. `null` when that reminder is gone or marked for deletion. |
| `section` | string or null | The `id` of the reminder's section in its list. When a list records a reminder twice, the newer record decides. |
| `position` | number | The reminder's place among the reminders of its list, from 0, in the list's manual order. Subtasks and completed reminders are counted. |
| `repeat` | object or null | How the reminder repeats. See [Repeat rules](#repeat-rules). |
| `alarms` | array | The reminder's alarms in order. See [Alarms](#alarms). |
| `urgent` | boolean or null | Whether the reminder is marked urgent. `null` when the store has no such column. |
| `earlyReminders` | array | Each Early Reminder as `{"count": -1, "unit": 1}`: `count` units before the due date when negative, and `unit` is Reminders' own number for the unit. |
| `attachments` | array | The details of each attachment in order. See [Attachments](#attachments). |
| `creationDate` | string or null | The instant the reminder was created. |
| `changedAt` | string or null | See [`changedAt`](#changedat). |
| `unreadable` | array of strings | The parts the bridge couldn't decode in full: any of `alarms`, `attachments`, `earlyReminders` and `repeat`, sorted. Empty for most reminders. |
| `etag` | string | See [`etag`](#etag). |

### Dates

`due` and `start` are `null` or an object with three fields, all present:

```json
{"date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"}
```

| Form | `date` | `time` | `timeZone` | Meaning |
| --- | --- | --- | --- | --- |
| All-day | `YYYY-MM-DD` | `null` | `null` | A calendar day, the same day in every time zone. |
| Floating | `YYYY-MM-DD` | `HH:MM` | `null` | A wall-clock time in whatever zone the device is in. On this Mac that is `timeZone` of the answer. |
| Timed in a zone | `YYYY-MM-DD` | `HH:MM` | An IANA name | An instant, given as the date and time a clock in that zone shows. |

`time` is on a 24-hour clock, and the bridge drops the seconds. The date and the time never depend on the Mac's own time zone or on daylight saving time: an all-day date and a floating time are served exactly as Reminders holds them, and a time in a zone is read in that zone. A reminder with a time zone macOS doesn't know makes the whole answer `503 unavailable` with the reason `store_shape`.

### Repeat rules

`repeat` is `null` for a reminder that doesn't repeat, and otherwise:

```json
{
  "decoded": true,
  "rules": [
    {
      "daysOfTheMonth": null,
      "daysOfTheWeek": [{"day": 2, "week": 0}],
      "daysOfTheYear": null,
      "endDate": null,
      "firstDayOfTheWeek": 0,
      "frequency": 1,
      "interval": 1,
      "monthsOfTheYear": null,
      "occurrenceCount": 0,
      "setPositions": null,
      "weeksOfTheYear": null
    }
  ]
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `decoded` | boolean | `true` when the bridge decoded every part of every rule. When it is `false`, a part the bridge couldn't decode is `null`, so the rule as served may be incomplete, and a client mustn't state it as exact. |
| `rules` | array | The reminder's rules in order. A reminder almost always has one. |
| `frequency` | number or null | Reminders' own number for the frequency. `0` is daily. |
| `interval` | number or null | Every how many days, weeks, months or years. |
| `firstDayOfTheWeek` | number or null | Reminders' own number, `0` when the rule sets none. |
| `occurrenceCount` | number or null | How many times the reminder repeats, `0` when a count doesn't end the rule. |
| `endDate` | string or null | The instant the rule ends. |
| `daysOfTheWeek` | array or null | Each as `{"day": 2, "week": 0}`: `day` is Reminders' own number for the weekday, and `week` says which such day of the month or year, `0` for every one. |
| `daysOfTheMonth`, `daysOfTheYear`, `weeksOfTheYear`, `monthsOfTheYear`, `setPositions` | array of numbers or null | As Reminders holds them. |

The numbers are Reminders' own. On macOS 27.0.1 a rule that repeats every day has `frequency` `0`, `interval` `1` and `daysOfTheWeek` `[]`; this version of the bridge was checked against no other rule.

### Alarms

| Field | Type | Meaning |
| --- | --- | --- |
| `type` | string | `date`, `interval`, `location`, `vehicle`, or `unreadable` for an alarm the bridge couldn't decode. |
| `date` | object or null | For `date`: when the alarm fires, in the form of [Dates](#dates). An alarm at the due time of a timed reminder is usually one of these. Reminders can store a day, an hour or a minute past its range, such as hour 33 for an alarm snoozed to the next morning; the bridge rolls it into the next unit, as Foundation's calendar does, so `date` is always a real date and time. |
| `interval` | number or null | For `interval`: seconds from the due date. `0` is at the due time. |
| `location` | object or null | For `location`: `title`, `address`, `latitude`, `longitude`, `radius` in meters, and `proximity`, Reminders' own number for arriving or leaving. Each is `null` when Reminders holds no value. |
| `vehicleEvent` | number or null | For `vehicle`: Reminders' own number for the event. |
| `copy` | boolean | `true` when the alarm records another alarm it was made from. Reminders adds such alarms itself, so a reminder with one alarm the owner set can hold more. |

### Attachments

| Field | Type | Meaning |
| --- | --- | --- |
| `kind` | string | `image`, `audio`, `file`, `url`, or `unreadable` for an attachment the bridge couldn't decode. |
| `name` | string or null | The file's name. `null` for `url`. |
| `size` | number or null | The file's size in bytes. `null` for `url`. |
| `type` | string or null | A uniform type identifier, such as `public.png`. |
| `url` | string or null | For `url`: the URL. |

### Parts the bridge can't decode

The bridge serves these parts as unreadable on their reminder, names them in the reminder's `unreadable`, and still answers:

| Part | Served as |
| --- | --- |
| An alarm, or its trigger | An alarm with `type` `unreadable`. |
| An attachment's details | An attachment with `kind` `unreadable`. A URL attachment keeps its `url`. |
| The Early Reminders | An empty `earlyReminders`. |
| A part of a repeat rule | `null` for that part, and `decoded` `false`. |

None of these is part of an `etag`. A URL attachment's URL is, so one the bridge can't read makes the whole answer `503 unavailable`.

### `etag`

A reminder's `etag` is a hash of exactly the fields a write could set:

`title`, `notes`, `completed`, `completionDate`, `due`, `priority`, `url`, `urlSource`, `list`, `parent`, `section`, `tags` and `flagged`.

A list's `etag` is a hash of its `name`.

- Two reads of an unchanged store give the same `etag`. The order of rows in the store and the order of tags never change it.
- Nothing else changes it: not `start`, `position`, `alarms`, `attachments`, `urgent`, `earlyReminders`, `repeat`, `changedAt`, or anything Reminders writes for its own bookkeeping, such as when it last showed a notification.
- An `etag` is an opaque string. A client compares it and sends it back; it never computes one.

### `changedAt`

`changedAt` is when a reminder last changed, for a client that orders a change in Reminders against a change of its own. It is the later of:

- the time of the last edit, as Reminders records it where the edit was made; and
- the time of the newest transaction in the store's history that changed the reminder's row, leaving out Reminders' own bookkeeping.

So when a change made on another device reaches this Mac later, `changedAt` is the time it reached this Mac, not the time it was made. The upload that follows a change made on this Mac counts as well, so `changedAt` can be a few seconds after the edit.

- **It never falls.** A later read of the same store never serves an earlier `changedAt` for a reminder than the bridge served before, while the bridge runs.
- The transactions left out are those Reminders writes when it shows a notification, updates the date it displays, runs its alarm engine, or updates its tag labels. A transaction by any program the bridge doesn't know counts.
- Where a store's history is empty, or no longer reaches back to the store's first transaction, `changedAt` is the time of the last edit.
- A change that adds or removes a tag, a URL attachment or a section doesn't always change the reminder's own row, so `changedAt` may not move for it. The `etag` and the `revision` do.
- `null` only when Reminders holds no time at all for the reminder.

## Reminders revision

`GET /v1/reminders/revision` answers `200`, or `503 unavailable`:

```json
{"revision": "…"}
```

The `revision` is a hash of everything a plugin carries, so a plugin can ask cheaply whether to read the library again. It is the same value the library serves in `revision`. It changes when any of these changes:

- which accounts, lists and reminders exist;
- any field of an account or a list, with a list's `sections`;
- a reminder's `etag`, its `account`, or its repeat rule, including a part of the rule the bridge can't decode;
- the Mac's time zone, since it decides the instant a floating date means.

It doesn't change for a reminder's `start`, `position`, `alarms`, `attachments`, `urgent`, `earlyReminders` or `changedAt`, or for `defaultList`. So what Reminders writes when it shows a notification or snoozes an alarm doesn't move it.

The bridge keeps each store's part of the revision against the store's identity and its newest history transaction. A request when no store has a new transaction costs one small query for each store, and no read of the library. A store with no history is read in full on every request. A `revision` is an opaque string, and a new version of the bridge may give a different one for the same library.

## Reminders writes

The seven write routes change Reminders. Each takes `POST` with a JSON object as its body, and answers `200` with JSON, or one of the errors in [Write errors](#write-errors). The bridge makes the basic changes through EventKit, Apple's public interface. It writes tags, the flag, subtasks and sections, and restores a deleted reminder, through ReminderKit, a private framework of macOS, and only while the matching [capability](#capabilities) is on.

A `reminder` in an answer is a reminder exactly as `GET /v1/reminders/library` serves it, with its `etag`, and a `list` is a list as that route serves it, with its sections and its `etag`. The files under [docs/fixtures/reminders-writes](fixtures/reminders-writes) each hold one request and its answer: `about` says what the case is, `request` has the `method`, the `target` and the `body`, and `answer` has the `status` and the `body`. The bridge's tests make each answer from the request and check it against the file, so a client can test against the same files.

### What every write has in common

- **`request`** is the caller's own identifier for the write: 1 to 64 letters, digits and hyphens, such as a UUID. Every body has one. A client sends the same `request` when it sends the same write again, and a new one for a new write.
- **`etag`** is the `etag` of the reminder or the list as the caller last read it. A change and a delete carry it. If it isn't the current one, the bridge writes nothing and answers [`409 conflict`](#conflict).
- **The bridge writes one thing at a time.** A write waits for the write before it.
- **A shared list is never written.** The bridge refuses a write that touches one, in any form.
- **A write is reported as applied only after the bridge reads it back** from Reminders' database. An answer holds the reminder or the list as the database holds it after the write, never as the request asked for it.
- **A body the route can't read** is `422` with the code `invalid_request`, before any other check. That includes a body that isn't a JSON object, a field of the wrong type, a field the route doesn't take, and a `request` of the wrong form.

### The order of the checks

Every write passes the same checks in the same order. The first check that fails decides the answer, and the bridge writes nothing.

1. **Access.** The bridge has full access to Reminders. If not: `503 unavailable` with the reason `reminders_access`.
1. **Lists, in the database.** Every list the write touches exists, is an ordinary list, isn't shared, isn't read only, and is inside the owner's write limit when one is set. The lists a write touches are:
   - the reminder's current list, read from the database and never taken from the request;
   - the list a create names, or Reminders' default list when it names none;
   - the list a change moves the reminder to;
   - the list of the reminder a `parent` names;
   - the list a restore names, and the list the deleted reminder was in, when Reminders still records it and that list still exists;
   - the list itself, for a rename or a delete.
1. **The reminder or the list.** For a change or a delete, it exists and its `etag` is the one sent. If it doesn't exist: `404 not_found`. If the `etag` differs: `409 conflict`. A delete also fails with `409 conflict` when the reminder has a subtask the request doesn't name.
1. **The request.** The values are ones Reminders can hold. See [Refusals](#refusals).
1. **Lists, in the process.** The bridge fetches the objects it is about to change, and checks on those objects that the reminder is still in the list the database named, and that none of the lists is shared. It asks ReminderKit, and EventKit's own record of sharing, and refuses when either says shared, with `422 shared_list`. If neither can say on this version of macOS: `503 unavailable` with the reason `sharing_unknown`. If the reminder has moved to another list since the database was read: `409 conflict`. If it is gone: `404 not_found`. The save through ReminderKit makes these checks again. When it refuses after the basic fields were saved, each of its parts is listed in `notApplied` with the code of the refusal (`shared_list`, `conflict`, `not_found` or `sharing_unknown`), and the rest of the answer stands. When it refuses a second save, made because the first returned and its parts didn't show, those parts are `outcome_unknown`, since the first save may still show.
1. **The save.** One save through EventKit carries every basic field. Then one save through ReminderKit carries every tag, the flag, the parent and the section, all or nothing.
1. **The read-back.** The bridge reads the reminder or the list from the database, and answers from what it reads. It reads only what the write touches: the reminder, its parent, its list and its subtasks, never the whole library, so a write takes the same time however many reminders Reminders holds.

### The read-back

For a create and a change, the bridge compares each part of the request with the database before and after the save. It compares each value in the form the library serves it.

| What the database shows | The part is |
| --- | --- |
| The reminder is gone, or deleted | Not applied. The whole answer is `404 not_found`. |
| The field already held the value asked for, before the save | Applied. The bridge saves nothing for that part. |
| The field holds a new value, whether or not it is spelled as the request spelled it | Applied. The answer shows the value as Reminders holds it. |
| The field holds the value it held before the save, and that isn't the value asked for, and the save that carried it returned | Unknown: it may still be applied. The part is listed in `notApplied` with the code `outcome_unknown`. |
| The field holds the value it held before the save, and every save that carried it returned an error | Not applied. The part is listed in `notApplied` with the code `not_changed`. |

The bridge waits about a second for a part to show before it decides. If the database can't be read after a save returned, the whole answer is [`504 outcome_unknown`](#outcome-unknown).

A completed occurrence of a repeating reminder is applied when the reminder is still open and its due date is later than the occurrence's.

`notApplied` is an array, empty when every part was applied:

```json
[{"code": "not_changed", "message": "<a sentence for the owner>", "part": "tags"}]
```

| Field | Type | Meaning |
| --- | --- | --- |
| `part` | string | `title`, `notes`, `due`, `priority`, `url`, `completed`, `occurrence`, `list`, `tags`, `flagged`, `parent` or `section`. |
| `code` | string | `outcome_unknown` or `not_changed`, as the table above says; `url_in_attachment`, for a `url` the bridge doesn't write (see [URLs](#urls)); `capability_off`, on a create, for a part whose capability is off; or, for a check that the save through ReminderKit failed inside the process after the basic fields were saved, the [refusal](#refusals) code, `conflict`, `not_found` or `sharing_unknown`. |
| `message` | string | A sentence for the owner. |

A client sends a part that wasn't applied again, and nothing else. A whole write sent again is safe: the parts that landed the first time already hold the value asked for.

### The due date

`due`, and `occurrence`, are `null` or an object in the shape of [Dates](#dates):

```json
{"date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"}
```

The date is a real day of the Gregorian calendar, with a year from 1 to 9999. The time is `HH:MM` on a 24-hour clock. Anything else, a time zone with no time, or a time zone macOS doesn't know is `422` with the code `invalid_date`.

- **A due date served is never written back.** The library serves a due date to the minute, and Reminders can hold seconds. So when `due` equals the due date the library serves, the part is applied without a save, and the stored time keeps its seconds. A due date the bridge writes has a second of 0.
- **The start date follows.** When a change sets `due` on a reminder that has a start date, a start date that is the old due date's moment moves to the new due date, or goes with it when `due` is `null`, and any other start date stays as it is. A new reminder with a due date gets a start date equal to it, as EventKit makes one.
- **The alert at the due time.** Reminders keeps a due time's alert as an alarm, not as part of the due date. When the bridge writes a due date with a time, it gives the reminder an alert at that time, in the form Reminders itself holds: a dated alarm for a floating time, and an alarm 0 seconds from the due date for a time in a zone. A reminder that already has a dated alarm at its due time, or an alarm 0 seconds from it, has its alert and gets no second one. The bridge counts as its own alert the alarm 0 seconds from a timed due date, and the dated alarm at a floating due time. When the due date changes, that alert follows it: it stays when the new due date takes the same form, it is replaced by the other form when the due date moves between a floating time and a time in a zone, and it is removed when the due date is cleared or becomes all-day. Every other alarm stays as it is. An all-day due date gets no alert.

### Create a reminder

`POST /v1/reminders/reminders`

```json
{
  "request": "0b7e7e3a-5a0f-4f0c-9d3e-2f6f6f1f8a01",
  "list": "6A2C…",
  "title": "…",
  "notes": "…",
  "due": {"date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"},
  "priority": 1,
  "url": "https://example.com/",
  "completed": false,
  "tags": ["errand"],
  "flagged": true,
  "parent": null,
  "section": "This week"
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `title` | string | Required. It may be empty. |
| `list` | string or null | The `id` of the list. Absent or `null`: Reminders' default list for new reminders, as `defaultList` in the library names it. |
| `notes` | string or null | Plain text. |
| `due` | object or null | See [The due date](#the-due-date). |
| `priority` | number | A whole number from 0 to 9: 0 for none, 1 the highest and 9 the lowest. Reminders shows 1 to 4 as high, 5 as medium and 6 to 9 as low. |
| `url` | string or null | A URL with a scheme, such as `https`. |
| `completed` | boolean | `true` to make the reminder already completed. |
| `tags` | array of strings | Each a tag's name, without `#`. See [Tags](#tags). |
| `flagged` | boolean | |
| `parent` | string or null | The `id` of the reminder this one is a subtask of. It is in the same list. |
| `section` | string or null | The section's name, not its `id`. See [Sections](#sections). |

Every field but `request` and `title` may be absent.

The answer:

```json
{"id": "9C1D…", "list": {}, "made": "new", "notApplied": [], "reminder": {}}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The reminder's `id`. |
| `made` | string | `new`: this request made the reminder. `already`: an earlier request with the same `request` made it, and it still exists. `deleted`: an earlier request with the same `request` made it, and it has since been deleted. |
| `reminder` | object or null | The reminder as the database holds it. `null` when `made` is `deleted`. |
| `list` | object or null | The reminder's list as the database holds it, with its sections. `null` when `made` is `deleted`. |
| `notApplied` | array | See [The read-back](#the-read-back). |

**A create is made once for one `request`.** EventKit gives a new reminder its `id` before the first save. Before it saves, the bridge records the `request` and the `id` in a journal in its own folder. When the save returns, the bridge records in the journal that it returned, and when. When the same `request` arrives again, the bridge looks for that `id`:

- The reminder exists: the bridge makes nothing. It saves any tag, flag, parent or section of the request that the reminder doesn't have, and answers `made: "already"`. It never writes the basic fields a second time, so an edit made since is kept.
- The reminder is deleted, or a delete record in Reminders' history names it: the bridge makes nothing and answers `made: "deleted"`.
- Reminders holds no trace of it, and the first save returned less than 10 minutes ago: the reminder may still show, so the bridge makes nothing and answers [`504 outcome_unknown`](#outcome-unknown) with the `id`. Reminders shows a saved reminder within moments of its save, so one that still doesn't show after that never landed.
- Reminders holds no trace of it, and the first save returned an error, didn't return, or returned 10 minutes ago or more: the first save never landed, so the bridge creates the reminder.

After the save, the bridge reads the new reminder's `id` again. EventKit keeps the one it gave before the save in an iCloud account; accounts of other kinds are untested. If the `id` changed, the bridge records the new one in the journal against the same `request`, and answers [`504 outcome_unknown`](#outcome-unknown) with the `id` Reminders holds. The same `request` sent again then finds that reminder and makes no second one.

The journal holds the 1,000 newest creates and lists. For each, it holds the `request`, the `id`, when the bridge recorded it and when its save returned, and no title, note, tag or URL. A `request` older than that makes a new reminder. A `request` whose first try is still running gets `504 outcome_unknown`.

With a capability off, a create still makes the reminder, and lists the part in `notApplied` with the code `capability_off`.

### Change a reminder

`POST /v1/reminders/reminders/<id>/change`

```json
{
  "request": "…",
  "etag": "…",
  "set": {"title": "…", "due": null, "list": "6A2C…", "section": "Later"},
  "tags": {"add": ["errand"], "remove": ["someday"]},
  "occurrence": null
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `etag` | string | Required. |
| `set` | object | Any of `title`, `notes`, `due`, `priority`, `url`, `completed`, `flagged`, `parent`, `section` and `list`, as a create takes them. A field that is absent stays as it is. `null` clears `notes`, `due`, `url`, `parent` and `section`. |
| `tags` | object | `add` and `remove`, each an array of tag names. A tag in both is `422 invalid_request`. |
| `occurrence` | object or null | For a repeating reminder, the due date of the occurrence to complete. See [Repeating reminders](#repeating-reminders). |

The answer:

```json
{"list": {}, "notApplied": [], "reminder": {}}
```

`reminder`, `list` and `notApplied` are as for a create. A change that asks for nothing new answers `200` and saves nothing.

With a capability off, a change that needs it is `422` with the code `capability_off`, and the bridge writes none of the change.

### Repeating reminders

When a repeating reminder is completed, Reminders keeps the reminder open under the same `id`, moves its due date to the next occurrence, and adds a completed copy under a new `id`. Every further completion uses up one more occurrence. So a completion names the occurrence it means:

- `occurrence` is the due date of the occurrence to complete, as the caller read it. The bridge completes the reminder only while the reminder it fetches still repeats, is open and still has that due date. If not: `422` with the code `not_repeating_occurrence`, and nothing is written. The occurrence was completed somewhere else, or the due date was changed.
- `set.completed: true` on a reminder that repeats when the bridge fetches it is `422` with the code `repeating_needs_occurrence`. The repeat rule isn't part of the `etag`, so it may have been added since the caller's read.
- A body with `occurrence` and either `set.completed` or `set.due` is `422 invalid_request`.

The answer's `reminder` is the series: open, with its next due date. The completed copy comes in the next read of the library. The bridge never writes a repeat rule, and never completes the whole series.

### Subtasks

`parent` makes a reminder a subtask, and `null` moves it back to the top level of its list. Reminders holds one level of subtasks, in one list, so the bridge refuses with `422`:

| The write | Code |
| --- | --- |
| The `parent` is itself a subtask, has the reminder's own `id`, or the reminder has subtasks of its own | `nested_subtask` |
| The `parent` is in another list than the reminder is in, or is moving to | `parent_in_another_list` |
| The `parent` isn't a reminder Reminders holds | `parent_not_found` |
| `list` moves a reminder that is a subtask | `subtask_moves_with_parent` |
| `list` moves a reminder that has subtasks | `parent_moves_with_subtasks` |

Reminders itself refuses to move a reminder with subtasks to another list, so the bridge refuses it first.

### Sections

A reminder's `section` is set by the section's name, not by the `id` the library serves. The name is looked for in the reminder's list, or in the list a change moves it to:

1. A section whose name is exactly the one sent is used.
1. If there is none, a section whose name differs only in letter case is used.
1. If more than one section matches at either step: `422` with the code `section_ambiguous`.
1. If none matches, the bridge creates the section after the list's other sections, which keep their order.

`null` takes the reminder out of its section. An empty name is `422 invalid_request`. A subtask has no section of its own, so `section` on a reminder the change leaves a subtask is `422` with the code `section_on_subtask`: on a subtask the change doesn't take out of its parent, or together with a `parent` that isn't `null`. `parent: null` and a `section` in one change take a subtask out of its parent and put it in the section.

### Tags

A tag's name is 1 to 100 characters. Reminders removes spaces and `#` from a name, so the bridge refuses a name that holds white space or `#` with `422` and the code `invalid_tag`, and never writes a different tag from the one asked for. Reminders treats names that differ only in letter case as one tag, so the bridge does too:

- Adding a tag the reminder holds in any spelling is applied without a save.
- Removing a tag removes every spelling of it the reminder holds.

The library serves each spelling a reminder holds.

### URLs

`url` is the reminder's own URL field. When a reminder's URL comes from a rich link, the library serves it with `urlSource: "attachment"`, and the bridge doesn't write it: a change with `url` applies its other parts and lists `url` in `notApplied` with the code `url_in_attachment`. A `url` equal to the one served is applied without a save.

### Delete a reminder

`POST /v1/reminders/reminders/<id>/delete`

```json
{"request": "…", "etag": "…", "subtasks": ["4D0A…"]}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `etag` | string | Required. |
| `subtasks` | array of strings | Required. The `id` of each subtask the caller expects the delete to take. Deleting a reminder deletes its subtasks. |

The reminder and its subtasks move to Recently Deleted in Reminders. The answer:

```json
{"deleted": true}
```

A reminder that is already deleted answers the same. A reminder Reminders holds no trace of is `404 not_found`. If the reminder has a subtask that `subtasks` doesn't name, the bridge deletes nothing and answers `409 conflict`.

### Restore a reminder

`POST /v1/reminders/reminders/<id>/restore`

```json
{"request": "…", "list": "6A2C…"}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `list` | string | Required. The `id` of the list to restore the reminder into. It may be another list than the one the reminder was in. |

The bridge restores a reminder that is in Recently Deleted, under the same `id`, with its tags, flag, section, alarms and repeat rule. A reminder deleted with its parent comes back with the parent, as its subtask. A subtask deleted by itself comes back at the top level of the list. The answer:

```json
{"list": {}, "notApplied": [], "reminder": {}, "restored": "now"}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `restored` | string | `now`: this request restored it. `already`: the reminder wasn't deleted, and the bridge wrote nothing. Then it may be in another list than the one named. |
| `reminder`, `list` | object | As for a create. |
| `notApplied` | array | Always empty. |

A reminder that Reminders has removed for good, or never held, is `404 not_found`. With the `restore` capability off, a restore of a deleted reminder is `422` with the code `capability_off`. A restore that saved and doesn't show in the read-back, even after a second save, is [`504 outcome_unknown`](#outcome-unknown). One whose saves both returned an error is `503 unavailable` with the reason `write_failed`.

### Create a list

`POST /v1/reminders/lists`

```json
{"request": "…", "name": "…", "account": null}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `name` | string | Required. One line, and not empty. |
| `account` | string or null | The `id` of the account to make the list in. Absent or `null`: the account of Reminders' default list. An account Reminders doesn't hold, or an inactive one, is `422` with the code `account_not_found`. |

The answer:

```json
{"id": "6A2C…", "list": {}, "made": "new"}
```

`made` is as for a reminder: a list is made once for one `request`, in the same way. A list sent again whose save returned less than 10 minutes ago and that doesn't show yet gets [`504 outcome_unknown`](#outcome-unknown) with its `id`, and the bridge makes nothing. Its `id` is checked after the save in the same way. When the owner has set a write limit, a list the plugin creates joins it, under the `id` Reminders holds.

### Rename a list

`POST /v1/reminders/lists/<id>/change`

```json
{"request": "…", "etag": "…", "name": "…"}
```

The answer is `{"list": {}}`, the list as the database holds it. If the name is still the old one after the save returned: [`504 outcome_unknown`](#outcome-unknown).

### Delete a list

`POST /v1/reminders/lists/<id>/delete`

```json
{"request": "…", "etag": "…"}
```

The bridge deletes a list only when it holds no reminder at all, completed ones and subtasks included, because Reminders deletes a list's reminders with it. It checks in the database and again on the list it fetched. Otherwise: `422` with the code `list_not_empty`. The answer is `{"deleted": true}`, and a list that is already deleted answers the same.

### Capabilities

`/v1/status` reports six capabilities for Reminders:

| Capability | What needs it |
| --- | --- |
| `write` | Every write. It is `false` when the bridge doesn't have full access to Reminders, can't check inside its process whether a list is shared, or can't read the owner's [write limit](#the-owners-write-limit). |
| `tags` | `tags` in a create or a change. |
| `flag` | `flagged`. |
| `subtasks` | `parent`. |
| `sections` | `section`. |
| `restore` | Restoring a deleted reminder. |

The last five use ReminderKit, which Apple can change in any macOS release. Each is on while the bridge has full access to Reminders and both of these hold:

1. **The probe passes.** The bridge asks whether this macOS has every ReminderKit method the capability calls. A macOS update turns nothing off by itself.
1. **It hasn't turned itself off.** When a part written through ReminderKit doesn't show in the read-back, the bridge saves it once more. If it still doesn't show, and Reminders' history records no change to that reminder, or to its list for a section, by any other program since the first save, the bridge turns the capability off. It stays off, in memory only, until the bridge starts again, or until the owner runs `apple-bridge test reminders` and the test of that capability passes. A refusal ReminderKit makes about one reminder or list, such as the reminder having moved, never turns a capability off.

The basic writes carry on while one of the last five is off. `capabilityMessages` holds a sentence for the owner for each capability that is off, and the refusal of a write that needs it carries the same sentence.

### The self-test

`apple-bridge test reminders` asks the running bridge to test every write on this Mac. The bridge makes two lists of its own, named "Apple Bridge self-test", runs each write in them through the same checks a plugin's write passes, reads each back, and deletes the lists and their reminders after. Its own write limit holds only those two lists, so none of its writes can reach another list. Its dates are years ahead, so nothing alerts. The deleted reminders stay in Reminders' Recently Deleted list until Reminders removes them. It tests every capability the probe passes, whether it is on or off, and turns none off: a capability whose checks all pass turns on again, and one whose checks fail stays as it was. No write waits on the self-test.

### The owner's write limit

The owner can limit the lists a plugin may write, with `apple-bridge limit apple-reminders --lists <id>…`, and lift the limit with `--clear`. While a limit is set, a write that touches any list outside it is `422` with the code `outside_limit`, and a list the plugin creates joins the limit. With no limit, the plugin may write every list that isn't shared. A limit file the bridge can't read refuses every write: `/v1/status` then reports `write` as `false` with a sentence that says so, and `writeLimit.readable` as `false`. The limit never changes what a plugin can read.

### Write errors

#### Conflict

```json
{"error": "conflict", "list": {}, "message": "<a sentence for the owner>", "reminder": {}}
```

`reminder` and `list` are as the database holds them now, with their current `etag`s: for a reminder, both; for a list, `list`, with `reminder` `null`. The bridge wrote nothing. A client reads `etag` from the answer, decides again, and sends a new write.

#### Refusals

```json
{"code": "<code>", "error": "refused", "message": "<a sentence for the owner>"}
```

The bridge wrote nothing.

| `code` | Meaning |
| --- | --- |
| `invalid_request` | The body isn't one this route can read. |
| `shared_list` | A list the write touches is shared. |
| `read_only_list` | A list the write touches is read only. |
| `outside_limit` | A list the write touches is outside the owner's write limit. |
| `list_not_found` | The list a create, a move or a restore names isn't one Reminders holds, or Reminders has no default list. |
| `not_a_list` | The `id` names a group or a smart list. |
| `account_not_found` | The account a list create names isn't one Reminders holds, or is inactive. |
| `invalid_date` | See [The due date](#the-due-date). |
| `invalid_priority` | `priority` isn't a whole number from 0 to 9. |
| `invalid_url` | `url` isn't a URL with a scheme. |
| `invalid_tag` | See [Tags](#tags). |
| `nested_subtask`, `parent_in_another_list`, `parent_not_found`, `subtask_moves_with_parent`, `parent_moves_with_subtasks` | See [Subtasks](#subtasks). |
| `section_ambiguous`, `section_on_subtask` | See [Sections](#sections). |
| `list_not_empty` | See [Delete a list](#delete-a-list). |
| `capability_off` | The write needs a [capability](#capabilities) that is off. `message` is that capability's sentence. |
| `repeating_needs_occurrence`, `not_repeating_occurrence` | See [Repeating reminders](#repeating-reminders). |

#### Outcome unknown

```json
{"error": "outcome_unknown", "message": "<a sentence for the owner>"}
```

The bridge can't tell whether the write was applied. It answers this:

- when the write didn't finish inside the write deadline;
- when a save returned and the database didn't show its result within the bridge's wait: a create, a delete, a restore, a list's create, rename or delete whose result doesn't show, and a new reminder or list whose `id` changed in its save;
- when the database can't be read after a save returned;
- when the write's first try, with the same `request`, is still running;
- when a create's first try, with the same `request`, saved less than 10 minutes ago and its reminder or list doesn't show yet.

A change answers `200` with each part that didn't show listed in `notApplied` with the code `outcome_unknown`, unless the database can't be read after its save. After a create's save, the answer also has `id`, the `id` Reminders holds for the new reminder or list.

The write may still be applied. The deadline is shorter than a client's own 15 seconds. A client treats its own timeout the same way, reads the library before it decides, and sends a create again only with the same `request`.

## Notes accounts

`GET /v1/notes/accounts` answers `200` with every account Notes holds on this Mac, or `503 unavailable`:

```json
{"accounts": [{"active": true, "id": "0F8E…", "kind": "icloud", "name": "iCloud", "type": 1}]}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The account's identifier as Notes stores it: an uppercase UUID, or a name such as `LocalAccount`. |
| `kind` | string | `icloud` when `type` is 1, `local` for the account named `LocalAccount`, and `other` for any other. |
| `type` | number or null | Notes' own number for the account's type. |
| `name` | string or null | The account's name. |
| `active` | boolean | `false` once Notes has marked the account for deletion. |

The answer is `503 unavailable` with the reason `no_account` when no account is active.

## Notes library

`GET /v1/notes/library` answers `200` with every account, every folder and every live note Notes holds on this Mac, and the files of their attachments, or `503 unavailable`:

```json
{
  "accounts": [{"active": true, "id": "0F8E…", "kind": "icloud", "name": "iCloud", "type": 1}],
  "attachments": [
    {
      "id": "3C1D…",
      "mimeType": "image/jpeg",
      "name": "IMG_0001.jpeg",
      "note": "9B20…",
      "sha256": "…",
      "size": 48213
    }
  ],
  "folders": [{"account": "0F8E…", "id": "5E7A…", "name": "Recipes", "parent": null, "shared": false}],
  "next": null,
  "notes": [
    {
      "account": "0F8E…",
      "body": "Preheat the oven.\n\n- [x] Apples",
      "created": "2026-05-01T09:30:00.000Z",
      "etag": "…",
      "folder": "5E7A…",
      "id": "9B20…",
      "links": [],
      "locked": false,
      "modified": "2026-11-20T18:02:11.000Z",
      "pinned": false,
      "shared": false,
      "tags": ["baking"],
      "title": "Apple pie",
      "unreadable": []
    }
  ],
  "revision": "…"
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `accounts` | array | The accounts, as in [Notes accounts](#notes-accounts). |
| `folders` | array | The folders, sorted by `id`. See [Folder fields](#notes-folder-fields). |
| `notes` | array | This page's notes, sorted by `id`. See [Note fields](#note-fields). |
| `attachments` | array | The files of the notes on this page. See [Attachment fields](#notes-attachment-fields). |
| `revision` | string | See [Notes revision](#notes-revision). |
| `next` | string or null | The `page` value that asks for the following page, or `null` on the last one. |

Every instant in the library is ISO 8601 in UTC with milliseconds, such as `2026-12-05T16:20:31.250Z`.

### Notes folder fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The folder's identifier as Notes stores it: an uppercase UUID, or a name such as `DefaultFolder-CloudKit`. |
| `name` | string | The folder's name. `Notes` for a folder with none. |
| `account` | string or null | The `id` of the folder's account, or `null` when its account is gone. |
| `parent` | string or null | The `id` of the folder that holds this one, or `null` for a folder at the top, and for a folder whose parent the bridge doesn't serve or can't read. |
| `shared` | boolean | `true` when the folder, or any folder above it, carries a [sign of sharing](#sharing), or when a folder above it, or its own parent, is one the bridge can't read or doesn't serve. |

### Note fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The note's identifier: an uppercase UUID that is the same on every device. |
| `account` | string or null | The `id` of the account of the note's folder. |
| `folder` | string | The `id` of the folder that holds the note. |
| `title` | string | The note's first line, as Notes shows it in its list. |
| `body` | string or null | The note's text after its first line, as Markdown. `null` for a locked note and when `unreadable` has `body`. |
| `created` | string or null | When the note was made. |
| `modified` | string or null | When the note last changed, as Notes records it. |
| `pinned` | boolean | Whether the note is pinned. |
| `locked` | boolean | Whether the note is locked with a password. The bridge serves a locked note's `title` and its dates, and nothing from inside it: `body` is `null`, `tags` and `links` are empty and the library holds none of its files. The bridge never decrypts a note. |
| `shared` | boolean | `true` when the note, or its folder or any folder above it, carries a [sign of sharing](#sharing). |
| `tags` | array | The note's hashtags without the `#`, in the order they first appear in the note, each once. Two spellings that differ only in case or accents are one tag, and the first spelling is served. |
| `links` | array | The `id` of each note this note links to, in the order the links first appear, each once. The note may be in another account, or on another device only. |
| `unreadable` | array | What the bridge couldn't read of the note, sorted: `body` when the note's text is missing on this Mac or in a form the bridge can't decode, and `attachments` when an attachment the note's text names holds a file and the file is missing on this Mac, isn't a plain file, can't be read whole, or isn't settled (see [Notes attachment fields](#notes-attachment-fields)). A note with an unreadable part is served with everything else it has. |
| `etag` | string | See [`etag`](#notes-etag). |

**The body.** The bridge renders the note's text as Markdown: headings, bold, italic, strikethrough, links, bulleted, numbered and dashed lists, checklists with their state, block quotes, monospaced blocks and tables. The first paragraph is the title and isn't in `body`, except when it holds an attachment, since then it isn't the title. A note that holds only its title has the `body` `""`. An attachment that holds a file is a placeholder in square brackets that names its kind and, when it has one, its name, such as `[Image: IMG_0001.jpeg]`, `[Drawing]`, `[Scanned document]`, `[PDF]`, `[Audio]`, `[Video]`, `[Contact]` or `[Attachment]`; the file itself is in `attachments`. A link to a web page is a Markdown link, and a link to another note is a Markdown link whose destination is the note's `applenotes:` address.

### Sharing

A note or a folder is shared when it, or a folder above it, has any of these:

- a value in a column of Notes' table of objects (`ZICCLOUDSYNCINGOBJECT`) whose name holds `SHAR`, `INVITATION`, `PARTICIPANT`, `ZONEOWNER` or `COLLABOR`, where a number other than 0, or text or bytes that aren't empty, is a value. On macOS 27.0.1 these are `ZSERVERSHAREDATA`, `ZINVITATION`, `ZZONEOWNERNAME` and `ZISSHAREDIRTY`;
- a row, in a table whose name starts with `ZIC` and holds `PARTICIPANT`, `INVITATION` or `SHAR`, that names it in a column `ZNOTE`, `ZFOLDER` or `ZROOTOBJECT`. On macOS 27.0.1 these are `ZICNOTEPARTICIPANT` and `ZICINVITATION`;
- a folder above it, or its own parent, that the bridge doesn't read or doesn't serve: a parent whose row is missing, is marked for deletion, is a smart folder, or isn't yet fetched from iCloud. A folder whose parent is such a folder has `parent` `null`.

The bridge fails closed. A column whose name holds one of these words counts as a sign of sharing when it has a value, even one the bridge has never seen. A table of that kind counts when it has a row that names the object, and the bridge refuses to read in two cases: the table has rows and none of the three columns, or has a row whose `ZNOTE`, `ZFOLDER` and `ZROOTOBJECT` values are all `NULL`. The answer is then `503 unavailable` with the reason `store_shape`, since the row may name a shared object. A client that must never touch a shared note therefore needs no list of columns.

### What isn't served

- Notes in Recently Deleted, and notes in a folder inside it.
- A note, a folder or an attachment that Notes has marked for deletion.
- A smart folder, a folder Notes hasn't yet fetched from iCloud, and the notes in them.
- A row that has no title or no folder.
- The text of a locked note, and its attachments.
- An attachment's bytes inside the library. They are read with [Notes files](#notes-files).

### Notes attachment fields

The library lists the attachments that the note's text names and that hold a file: images, scans, drawings, audio, video and any other file. A drawing is served as its fallback image, and a scanned document as its fallback PDF. A table, a link to a web page, a hashtag and a link to a note aren't files, and aren't in this list; tables are in `body`, and tags and links have their own fields.

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The attachment's identifier, an uppercase UUID. It names the file in [Notes files](#notes-files). |
| `note` | string | The `id` of the note the attachment belongs to. |
| `name` | string | The file's name on this Mac. |
| `mimeType` | string | The type for the file's extension, or `application/octet-stream` when the bridge has none. |
| `size` | number | The file's length in bytes. |
| `sha256` | string | The SHA-256 of the whole file as 64 lowercase hexadecimal digits. |

- Attachments are listed in the order the note's text names them. A row that the text doesn't name, such as one for an attachment that was removed from the text but that Notes still stores, or one page of a scanned document, isn't listed. When the note's `body` is unreadable, the library lists every row the note holds, in the order Notes stored them.
- A drawing is served as its fallback image, `FallbackImage.png`, and a scanned document as its fallback PDF, under the names Notes gives those files.
- The bridge hashes files one at a time in the background, when it starts with `apple-notes` approved, when the plugin is approved later, and whenever the `revision` it answers has moved, and keeps each hash against the file's path, size, modification time and inode. Until every file the library lists has its hash, `GET /v1/notes/library` answers `503 unavailable` with the reason `store_busy` and `retry` `true`, at once, rather than wait on a large file. The first read of a large library therefore answers `store_busy` for a while, and a client tries again.
- A file that isn't on this Mac yet is left out and the note says `attachments` in `unreadable`. When the file arrives with no change to a row, the `revision` and that note's `etag` change, so a client reads the library again.
- A file is settled when it was last modified more than 3 seconds ago and did not change while the bridge last hashed it. The bridge doesn't hash a file that isn't settled, such as one that iCloud is still downloading or an audio recording that is still growing. It treats the file as it treats one that is missing: the note says `attachments` in `unreadable`, the file is left out, and the `revision` and the note's `etag` change when the file settles. Once a file has changed while it was hashed, the bridge hashes it again in the background when it has been quiet, and the library no longer answers `store_busy` on its account. A file that keeps changing therefore costs its note, never the library.

### Notes pages

The bridge serves the library in pages of one snapshot, as [Pages](#pages) says for Reminders, with the same limits:

```
GET /v1/notes/library?page=<next>
```

- Every page of one snapshot holds the same `accounts`, `folders` and `revision`, and its own slice of `notes`, each with its `attachments`. Together the pages hold every note once.
- The bridge keeps one snapshot for each plugin, for 120 seconds, and a request with no `page` replaces it. A `page` value that doesn't name a page of the snapshot the bridge holds for the plugin gets a signed `409 snapshot_expired`.
- A page holds at most 4 MiB of notes and their attachments, or one note that is larger than that.

### One read

The bridge reads the database in one read transaction, and decodes the notes' text with TopoText. After it has read the library, it reads the revision again, and if the revision changed, reads the library again. After three tries the answer is `503 unavailable` with the reason `store_busy`.

**The library is never shorter than the database.** A database whose shape the bridge doesn't know is `503 unavailable` with the reason `store_shape`, not a shorter library. The one exception is a single note's text that the bridge can't decode, which is `unreadable` for that note. The bridge finds Notes' entities by name in its own table of entities and its columns by name, so a macOS that numbers them differently doesn't change what it reads.

### Notes `etag`

A note's `etag` is a hash of the note's row, its folder, whether it is shared, the rows of its attachments, tables and inline tags and links, the length of its text, and which attachments its text names that have no settled file on this Mac. It changes when any of them does, and it doesn't change otherwise: a file replaced in place changes the attachment's `size` and `sha256` and the `revision`, and not the note's `etag`. A client compares it and sends it back; it never computes one. A write may also accept the `etag` it last answered for a note; see [What every Notes write has in common](#what-every-notes-write-has-in-common). The bridge keeps each note it has decoded against its `etag`, and decodes a note again only when its `etag` is new.

## Notes revision

`GET /v1/notes/revision` answers `200`, or `503 unavailable`:

```json
{"revision": "…"}
```

The `revision` is a hash of what the library serves: the accounts, the folders, the notes, and for every attachment row of a note the bridge serves, its file's size and modification time, or that the file is missing or not yet settled. It is the value the library serves in `revision`, and the bridge answers the same value from its first request after it starts. It changes when a note is added, edited, moved or deleted for good, when a folder or an account changes, when the sharing of a note or a folder changes, and when a file arrives, settles, goes, or is replaced by one with another size or modification time.

The bridge reads it without decoding any note and without waiting on a hash, so asking is cheap: it looks at the file system once for each attachment row. It doesn't see a change to a note's text that leaves the note's modification date, title and text length as they were, or a file replaced by another with the same size and modification time. A `revision` that moves also starts the bridge decoding and hashing in the background. A `revision` is an opaque string, and a new version of the bridge may give a different one for the same library.

## Notes files

`GET /v1/notes/files/<id>?offset=<n>&length=<n>` answers `200` with the bytes of a range of an attachment's file, in the order the file holds them. `<id>` is an `id` from `attachments`, in uppercase.

- The body is the raw bytes, with `Content-Type: application/octet-stream`. It is signed like every answer.
- `offset` and `length` are non-negative whole numbers of up to 18 digits. `length` is from 1 to 8,388,608 (8 MiB). A range that runs past the end of the file answers the bytes up to the end, and `offset` equal to the file's length answers an empty body.
- A client that wants a whole file asks for ranges one after the other until it has `size` bytes, and checks them against `sha256`.
- Without both numbers, with one that isn't a whole number, or with a `length` out of range, the answer is a signed `422` with the error code `invalid_request`. An `offset` past the end of the file is the same answer.
- An `<id>` the library doesn't list, such as one of a locked note, a note in Recently Deleted, a row the note's text doesn't name, or a file that is missing, is `404 not_found`. When the note's text is unreadable, every row of the note is listed. The bridge reads the rows again only after the database or its write-ahead log has changed, not for each range. A file that resolves outside Notes' folder through a link is `404 not_found`.
- `<id>` is from 1 to 64 letters, digits and hyphens. Any other spelling matches no route.

## Voice Memos library

`GET /v1/voice-memos/library` answers `200` with every folder and every recording Voice Memos holds on this Mac, with the transcript each recording's audio file holds, or `503 unavailable`:

```json
{
  "folders": [{"id": "5E7A…", "name": "Legacy"}],
  "next": null,
  "recordings": [
    {
      "changed": "2026-12-05T00:58:10.000Z",
      "duration": 1467.2,
      "etag": "…",
      "favorite": false,
      "folder": "5E7A…",
      "id": "9B20…",
      "locale": "en-GB",
      "recorded": "2026-12-05T00:33:39.000Z",
      "title": "New Recording 158",
      "transcript": "Text of Apple's transcript.",
      "transcriptState": "present"
    }
  ],
  "revision": "…"
}
```

The bridge reads the transcript from the recording's audio file, where Voice Memos writes it, and never from the database. It reads the database read only, in one read transaction, and finds its entities and columns by name.

| Field | Type | Meaning |
| --- | --- | --- |
| `folders` | array | Every folder that has an identifier, sorted by `id`, on every page. See [Voice Memos folder fields](#voice-memos-folder-fields). |
| `recordings` | array | This page's recordings, sorted by `id`. See [Voice Memos recording fields](#voice-memos-recording-fields). |
| `revision` | string | See [Voice Memos revision](#voice-memos-revision). On every page. |
| `next` | string or null | The `page` value that asks for the following page, or `null` on the last one. |

Every instant in the library is ISO 8601 in UTC with milliseconds.

### Voice Memos folder fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The folder's identifier in uppercase. |
| `name` | string | The folder's name, or `Untitled Folder` when it has none. |

The built-in folders (Favorites, Recently Deleted and Captured on Watch) aren't folders in the database, so the library doesn't list them.

### Voice Memos recording fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The recording's identifier in uppercase, the same on every device. |
| `title` | string | The recording's title, or its custom label when it has no title, or `""`. |
| `recorded` | string or null | When the recording was made. |
| `duration` | number or null | The length in seconds. |
| `folder` | string or null | The `id` of the recording's folder, or `null` when it has no folder or its folder has no identifier. |
| `favorite` | boolean | `true` when the recording is in Voice Memos' Favorites view. |
| `transcriptState` | string | `present`, `none`, `unknown` or `unreadable`. See below. |
| `transcript` | string or null | The text of Apple's transcript, `null` unless `transcriptState` is `present`. The text is `""` for a recording with no speech. |
| `locale` | string or null | The transcript's locale as a BCP 47 tag, such as `en-GB`. `null` unless `transcriptState` is `present`, and when the transcript names none. |
| `changed` | string or null | The audio file's modification time when the file is on this Mac, else `null`. |
| `etag` | string | See [Voice Memos `etag`](#voice-memos-etag). |

`transcriptState` is:

- `present`: the audio file is on this Mac, settled, and holds a transcript.
- `none`: the audio file is on this Mac, settled, and holds no transcript. Voice Memos may still write one later. A file that doesn't start as an MPEG-4 or QuickTime movie, such as an MP3 stored with an `.m4a` name, can't hold Apple's transcript and is `none`.
- `unknown`: the audio file is missing, empty or not settled, so whether a transcript exists isn't known. A file is unsettled while its modification time is within 3 seconds of now, either side. Any other file is settled, including one dated further ahead. A file that changed while the bridge decoded it is `unknown` too, and so is one the bridge couldn't read, such as with a permission refusal or a read error, which says nothing of its content. The bridge reads that file again once 60 seconds have passed.
- `unreadable`: the audio file is settled and starts as an MPEG-4 or QuickTime movie, but its header or its transcript can't be decoded.

A recording is a favorite when bit 1 (value 1) of its `ZSHAREDFLAGS` column is set. `NULL` and `0` mean it isn't, and the other bits are ignored. Where the database has no `ZSHAREDFLAGS` column, no recording is a favorite and the library is still served. This is what favoriting and unfavoriting one recording in Voice Memos changed on macOS 27.0: only `ZSHAREDFLAGS` and the row's version.

### What isn't served

- A recording in Recently Deleted, which is a recording with an eviction date.
- A row with no identifier.
- A row with no audio anywhere: no path and no audio asset in the database. Voice Memos doesn't show it either. Where the database has no asset columns, a row is served when it has a path.
- A recording's duplicate: when two rows that aren't in Recently Deleted have the same identifier, ignoring case, the bridge serves one, the one with a settled file, then the one with the higher row number.

### Voice Memos pages

As [Notes pages](#notes-pages): the first request reads the library and keeps it as a snapshot for 120 seconds, one for each plugin. A page holds at most 4 MiB of recordings, or one recording that is larger than that. A request with a `page` from `next` answers that page of the snapshot, and one for a snapshot the bridge no longer holds is `409 snapshot_expired`. The `folders` and the `revision` come on every page.

### Where the audio file is

The database names a recording's file in `ZPATH`, inside the `Recordings` folder. The bridge uses only a file name inside that folder: an absolute path keeps its last component, and a path or a link that leads out of the folder counts as a missing file.

### Voice Memos `etag`

A recording's `etag` is a hash of the fields the bridge serves for it except the transcript, the row's version in the database, and the audio file's size, modification time and `transcriptState`. It changes when any of them does: a new title, a change of `favorite`, a move to another folder, an audio file that arrives, settles or is replaced, and a transcript that appears. A client compares it and never computes one. The bridge keeps what it decoded from a file against the file's path, size, modification time and inode, and decodes it again only when one changes.

### One read

The bridge reads the database in one read transaction, decodes the transcripts, and reads the database again. If the second read differs from the first, it starts again, up to 3 attempts in all, then answers `503 store_busy`. A change to an audio file never makes the bridge read again: the library reports the file as it was when the bridge looked at it, and the next `revision` shows the change.

## Voice Memos revision

`GET /v1/voice-memos/revision` answers `200`, or `503 unavailable`:

```json
{"revision": "…"}
```

The `revision` is a hash of the rows the library serves, the folders, and for every served recording's audio file its size and modification time, or that it is missing or not yet settled, or that the bridge couldn't read it and will read it again. It is the value the library serves in `revision`. It changes when a recording is added, changed, favorited or unfavorited, moved or deleted, when a folder changes, and when an audio file arrives, settles, goes or is replaced, which is how a transcript that Voice Memos adds later shows. It changes again when the 60 seconds before a file that couldn't be read is read again have passed.

The bridge reads it without decoding any transcript: it reads the database and looks at the file system once for each served recording. A `revision` is an opaque string, and a new version of the bridge may give a different one for the same library.

## Notes writes

The nine write routes change Notes. Each takes `POST` with a JSON object as its body, and answers `200` with JSON, or one of the errors in [Notes write errors](#notes-write-errors). The bridge writes to Notes only through Notes' own writers, never to its database:

- **Through the shortcut.** A create, an append, a prepend, a checklist item, a pin and a tag run the shortcut "Apple Bridge Notes 1" in Shortcuts. It holds only the actions that Notes and Shortcuts offer to any shortcut. It finds the note by its title and its folder's name, and changes it only when exactly one note has that title in a folder with that name.
- **Through AppleScript.** A move, a delete and a restore send Apple events to Notes. The script finds the note by its Core Data identifier, and checks its title, its folder, and that it is neither locked nor shared before it changes anything. The bridge never sets a note's text or name through AppleScript.

A `note` in an answer is a note exactly as `GET /v1/notes/library` serves it, with its `etag`. A Notes `<id>` in a path is a note's `id` as the library serves it: 1 to 64 letters, digits and hyphens. Any other spelling matches no route.

### What every Notes write has in common

- **`request`**, **one write at a time**, **the read-back** and **a body the route can't read** are as for [Reminders writes](#what-every-write-has-in-common). Notes writes wait in their own queue, so a slow Notes write never holds up a Reminders write.
- **`etag`** is the `etag` of the note as the caller last read it. Every route except a create and a restore takes it. If it isn't the current one, the bridge writes nothing and answers [`409 conflict`](#notes-conflict). Notes sometimes saves a note again a few seconds after a write, with nothing the library serves changed except `etag` and `modified`. So the bridge also accepts the `etag` it last answered for a note, while the note is the same as it answered it apart from those two fields.
- **Shared and locked notes are never written,** and nor is a shared folder.
- **A note in Recently Deleted is changed only by a restore.** Any other write to it is `404 not_found`.
- **Titles and folder names are compared** without regard to case, diacritics or width. Shortcuts' own exact match is stricter, so the bridge counts every name Shortcuts could match.
- **The title is unique.** The bridge writes to a note through the shortcut only when no other note in a folder with the same name has the same title, counting notes in Recently Deleted and in folders the library doesn't serve, such as one not yet fetched from iCloud or one marked for deletion. Otherwise: `422` with the code `title_not_unique`. The Recently Deleted folder itself doesn't count.
- **The title is distinct.** The shortcut looks at every note whose title holds the title. So the bridge refuses a write through the shortcut to a note when more than 50 notes, counting those in Recently Deleted and in folders the library doesn't serve, have a title that holds its title, with `422` and the code `title_too_common`.
- **The checks run again just before the write.** After the bridge has asked Shortcuts for its shortcuts, it reads the database once more and repeats the checks of the note, the folder and the title. A note changed in Notes meanwhile is `409 conflict`, and a note given the same title meanwhile is `422 title_not_unique`.
- **A new note settles first.** Shortcuts didn't find a note 2.2 seconds after Notes first saved it (macOS 27.0.1). A write through the shortcut (an append, a prepend, a checklist item, a pin or unpin, or a tag) to a note whose creation time in the database is less than 5 seconds from now, before or after, is `503 unavailable` with the reason `note_settling` and `retry` `true`. The bridge checks this before it asks Shortcuts for anything, so nothing is written and nothing runs. A client sends the same request again on its next run. A note whose creation time is 5 seconds or more after now, as when another device's clock runs ahead, doesn't wait. A move, a delete and a restore go through AppleScript and don't wait.
- **Notes must be open, and have been for 30 seconds.** Shortcuts finds no note while Notes is closed, and its first searches after Notes opens can find nothing: a search found nothing 11 seconds after Notes opened (macOS 27.0.1). If Notes isn't running, the bridge opens it in the background and answers `503 unavailable` with the reason `notes_starting`, and writes nothing. If Notes has been running for less than 30 seconds, counted from the launch date macOS gives the running app or from when the bridge opened it, whichever is later, a write through the shortcut (a create, an append, a prepend, a checklist item, a pin or unpin, or a tag) gets the same answer, `retry` `true`. The bridge checks this before it runs the shortcut, so nothing is written. A client sends the same request again on its next run. A move, a delete and a restore go through AppleScript and don't wait. While `apple-notes` is approved and has sent a request other than `GET /v1/status` in the last 24 hours, the bridge also checks once a minute that Notes is running, and opens it in the background if it isn't. Only requests since the bridge started count, so after a start the first write opens Notes.
- **The read-back waits about 6 seconds** for the change to show in the database, counting the time its reads take. A read that finds the database busy counts as one where the change doesn't show yet. If it doesn't show, the answer is [`504 outcome_unknown`](#notes-outcome-unknown). The bridge never tries a write again on its own.

### The order of the Notes checks

The first check that fails decides the answer, and the bridge writes nothing.

1. **The note.** For every route except a create and a restore, it exists outside Recently Deleted, isn't shared or locked, its folder is inside the owner's [write limit](#the-owners-notes-write-limit), and the `etag` is current. Otherwise: `404 not_found`, `422 shared_note`, `422 locked_note`, `422 outside_limit` or `409 conflict`.
1. **The folder.** A folder that a create, a move or a restore names is one the library serves, outside Recently Deleted, isn't shared, and is inside the write limit. A move or a restore keeps the note in its account. Otherwise: `422` with the code `folder_not_found`, `shared_folder`, `outside_limit` or `other_account`.
1. **The request.** The values are ones Notes can hold. See [Notes refusals](#notes-refusals).
1. **The way in.** For a write through the shortcut, the note's creation time is at least 5 seconds from now, Shortcuts holds the shortcut, and Notes is running and has been for 30 seconds. For a write through AppleScript, Notes is running and the bridge may control it. Otherwise: `503 unavailable` with the reason `note_settling`, `shortcut_missing`, `notes_starting` or `notes_automation`.
1. **The write.** The bridge runs the shortcut or the script once.
1. **The read-back.** The bridge reads the note from the database, and answers from what it reads.

### Create a note

`POST /v1/notes/notes`

```json
{"request": "…", "folder": "6A2C…", "title": "…", "text": "…", "format": "markdown"}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `folder` | string | Required. The `id` of the folder to make the note in. |
| `title` | string | Required. 1 to 200 characters on one line, with no space at either end. With `format` `markdown`, it can't hold a backslash, a backquote, a vertical bar, or any of `*`, `_`, `[`, `]`, `<`, `>`, `#`, `~` and `&`. |
| `text` | string | The note's text after the title. Absent: none. At most 16 KiB of UTF-8, with no NUL and no U+FFFC. |
| `format` | string | Required. `markdown`: Notes renders `text` as Markdown, and the title is a heading. `text`: plain text. |

The answer:

```json
{"id": "…", "made": "new", "note": {}}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The note's `id`. |
| `made` | string | `new`: this request made the note. `already`: an earlier try with the same `request` made it, and the bridge made nothing now. `deleted`: an earlier try made it and it is now in Recently Deleted; then `note` is `null`. |
| `note` | object or null | The note as the database holds it. |

Shortcuts' Create Note action matches a folder by a part of its name. So the bridge refuses a create, with the code `folder_name_not_unique`, when another folder's name holds the folder's name. A create sent again with the same `request` whose first try ran the shortcut less than 10 minutes ago, and whose note doesn't show yet, gets [`504 outcome_unknown`](#notes-outcome-unknown) and makes nothing.

### Add text to a note

`POST /v1/notes/notes/<id>/append` adds text at the end of the note. `POST /v1/notes/notes/<id>/prepend` adds it straight after the title.

```json
{"request": "…", "etag": "…", "text": "…", "format": "text"}
```

`text` is required, holds at least one character that isn't white space, and follows the limits of a create. `format` is required, as for a create. Appended Markdown starts on a new line. The answer:

```json
{"changed": true, "note": {}}
```

Notes renders Markdown its own way, so the read-back checks that the request's words show, in order, where the text was added, and that the rest of the note is as it was. A note whose text the bridge can't read is `422` with the code `unreadable_note`.

### Add a checklist item

`POST /v1/notes/notes/<id>/checklist`

```json
{"request": "…", "etag": "…", "item": "…"}
```

`item` is 1 to 1,000 characters on one line, with no space at either end. Notes adds it as an unchecked item. The answer is as for adding text.

### Pin a note

`POST /v1/notes/notes/<id>/pin`

```json
{"request": "…", "etag": "…", "pinned": true}
```

The answer is as for adding text. A note that is already as asked answers `"changed": false`, and the bridge writes nothing.

### Tag a note

`POST /v1/notes/notes/<id>/tags`

```json
{"request": "…", "etag": "…", "add": "…"}
```

The body holds one tag, in `add` or in `remove`, never both. A tag is 1 to 64 letters, digits, hyphens and underscores, with at least one letter, without the `#`. The answer is as for pinning: a note that already holds the tag, or doesn't hold the tag to remove, answers `"changed": false`. Notes removes the whole line that holds a tag (macOS 27.0.1), so the bridge removes a tag only when every line that holds it holds nothing else: no other text and no other tag. Otherwise it answers `422` with the code `tag_not_alone`.

### Move a note

`POST /v1/notes/notes/<id>/move`

```json
{"request": "…", "etag": "…", "folder": "6A2C…"}
```

`folder` is the `id` of a folder in the note's own account, because Notes copies a note that moves to another account. The answer is as for adding text, with `"changed": false` when the note is already in the folder.

### Delete a note

`POST /v1/notes/notes/<id>/delete`

```json
{"request": "…", "etag": "…"}
```

The note moves to its account's Recently Deleted folder, where Notes keeps it until Notes removes it. The answer is `{"deleted": true}`, and a note that is already in Recently Deleted answers the same.

### Restore a note

`POST /v1/notes/notes/<id>/restore`

```json
{"request": "…", "folder": "6A2C…"}
```

`folder` is the `id` of the folder to restore the note into, in its own account. The answer:

```json
{"note": {}, "restored": "now"}
```

`restored` is `now`, or `already` when the note wasn't deleted, and then the bridge wrote nothing and the note may be in another folder. A note Notes no longer holds is `404 not_found`.

### Notes capabilities

`/v1/status` reports two capabilities for Notes:

| Capability | What needs it | It is `false` when |
| --- | --- | --- |
| `write` | A create, and every change through the shortcut. | Shortcuts doesn't hold the shortcut, the bridge can't ask Shortcuts for its shortcuts, or the bridge can't read the owner's write limit. |
| `move` | A move, a delete and a restore. | The bridge may not control Notes, or it can't read the owner's write limit. |

A write checks these conditions itself when it runs, so a capability is a report, not a switch.

### The Notes self-test

`apple-bridge test notes` asks the running bridge to test every Notes write on this Mac. The bridge opens Notes in the background if it isn't running, waits until Notes has run for 30 seconds, and asks macOS for permission to control Notes, which shows a prompt the first time. It makes two folders of its own, whose names start with "Apple Bridge self-test", in the iCloud account, or in the first active account when there is none. It runs each write on notes it makes in them, through the same checks a plugin's write passes, reads each back, and deletes its notes and folders after. Its own write limit holds only those two folders, so none of its writes can reach another folder. The deleted notes stay in Recently Deleted until Notes removes them.

### The owner's Notes write limit

The owner can limit the folders `apple-notes` may write, with `apple-bridge limit apple-notes --folders <id>…`, and lift the limit with `--clear`. While a limit is set, a write to a note in a folder outside it, or a create, a move or a restore into a folder outside it, is `422` with the code `outside_limit`. With no limit, the plugin may write every folder that isn't shared. A limit file the bridge can't read refuses every write, as for Reminders.

### Notes write errors

#### Notes conflict

```json
{"error": "conflict", "message": "<a sentence for the owner>", "note": {}}
```

`note` is the note as the database holds it now, with its current `etag`, or `null` when it is no longer live. The bridge wrote nothing. A script also answers `409 conflict` when the note's title or folder changed between the bridge's check and the script's own.

#### Notes refusals

The body is as for [Reminders refusals](#refusals). The bridge wrote nothing.

| `code` | Meaning |
| --- | --- |
| `invalid_request` | The body isn't one this route can read. |
| `shared_note`, `shared_folder` | The note, or a folder the write touches, is shared. |
| `locked_note` | The note is locked. |
| `unreadable_note` | The bridge can't read the note's text, so it can't check the change. |
| `outside_limit` | A folder the write touches is outside the owner's write limit. |
| `folder_not_found` | The folder isn't one the library serves outside Recently Deleted, or Notes has no Recently Deleted folder for the note's account. |
| `folder_name_not_unique` | See [Create a note](#create-a-note). |
| `other_account` | The folder is in another account than the note. |
| `title_not_unique` | Another note in a folder with the same name has the same title. |
| `title_too_common` | More than 50 notes have a title that holds the note's title. See [What every Notes write has in common](#what-every-notes-write-has-in-common). |
| `invalid_title`, `invalid_text`, `invalid_item`, `invalid_tag` | A value Notes can't hold, as each route says. |
| `tag_not_alone` | See [Tag a note](#tag-a-note). |

#### Notes outcome unknown

```json
{"error": "outcome_unknown", "message": "<a sentence for the owner>"}
```

The bridge can't tell whether the write was applied: it didn't finish inside the write deadline, its result didn't show in the database within the bridge's wait, the database can't be read after the write, or a first try with the same `request` is still running. It's also the answer when macOS took too long to start the shortcut, which may still have run; a create sent again with the same `request` then looks for its note. A create sent again whose note the bridge knows but can't find yet also has `id`. A script that fails in any way other than its own checks, or macOS's refusal of the Apple event, is read back like one that finished, including a failure to find an object after the script began its change. The write may still be applied: a client reads the library before it decides, and sends a create again only with the same `request`.

## Music library

`GET /v1/music/library` answers `200` with the folders, playlists, albums and songs of the music library in the Music app on this Mac, or `503 unavailable`:

```json
{
  "account": "3f9a0c2e71b4d856",
  "albums": [{"artist": "…", "artwork": {"sha256": "9b1e…", "size": 412836}, "compilation": false, "discCount": 1, "id": "7A10…", "title": "…", "trackCount": 12, "year": 1997}],
  "folders": [{"id": "0E44…", "name": "…", "parent": null}],
  "next": null,
  "playlists": [
    {
      "description": "",
      "entries": ["1C2D…", "5B9E…"],
      "etag": "…",
      "folder": "0E44…",
      "id": "4D21…",
      "kind": "playlist",
      "name": "…",
      "published": false,
      "readOnly": null,
      "songCount": 2
    }
  ],
  "revision": "…",
  "songs": [
    {
      "added": "2024-03-02T18:11:40.000Z",
      "album": "7A10…",
      "albumArtist": "…",
      "albumTitle": "…",
      "artist": "…",
      "cloudStatus": "subscription",
      "composer": null,
      "discNumber": 1,
      "disliked": false,
      "duration": 241.5,
      "etag": "…",
      "favorite": true,
      "genre": "…",
      "id": "1C2D…",
      "inLibrary": true,
      "lastPlayed": "2026-12-15T08:02:11.000Z",
      "lastSkipped": null,
      "mediaKind": "song",
      "playCount": 31,
      "rating": 80,
      "released": "1997-05-21T00:00:00.000Z",
      "skipCount": 2,
      "title": "…",
      "trackNumber": 3,
      "year": 1997
    }
  ]
}
```

The bridge reads the library through two of Apple's interfaces, and never from Music's files:

- **iTunesLibrary,** Apple's framework for reading the library, gives the songs, the albums, the playlists with their songs in Music's order, and the artwork.
- **Music's scripting,** through Apple events, gives what iTunesLibrary doesn't: each song's love, dislike and the person's own rating, how each library song is held, and each playlist's class and description. It reads each of these as one column for the whole library.

Both need Music running and the bridge allowed to control it: a read that can't have both is `503 unavailable` with the reason `music_starting` or `music_automation`, never an empty library. While `apple-music` is approved and has sent a request other than `GET /v1/status` in the last 24 hours, the bridge checks once a minute that Music is running, and opens it in the background if it isn't. Only requests since the bridge started count, so after a start the first request opens Music.

| Field | Type | Meaning |
| --- | --- | --- |
| `account` | string | The Apple Account Music is signed in to, as the first 8 bytes of the SHA-256 of its numeric identifier, in 16 lowercase hexadecimal digits. A client that sees it change is reading another person's library. On every page. |
| `folders` | array | This page's playlist folders, sorted by `id`. See [Music folder fields](#music-folder-fields). |
| `playlists` | array | This page's playlists, sorted by `id`. See [Music playlist fields](#music-playlist-fields). |
| `albums` | array | This page's albums, sorted by `id`. See [Music album fields](#music-album-fields). |
| `songs` | array | This page's songs, sorted by `id`. See [Music song fields](#music-song-fields). |
| `revision` | string | See [Music revision](#music-revision). On every page. |
| `next` | string or null | The `page` value that asks for the following page, or `null` on the last one. |

Every `id` is Music's persistent ID for the item: 16 uppercase hexadecimal digits, the key Music's scripting uses. It stays the same in one Mac's library, and differs on another Mac. Every instant is ISO 8601 in UTC with milliseconds.

### What the library serves

- **Songs:** every song and music video in the library, and every song or music video in a playlist the library serves that isn't in the library, such as a song from Apple Music added only to a playlist. Other media in the library, such as a podcast episode or an audiobook, isn't served.
- **Playlists:** every playlist and Smart Playlist, including Apple Music playlists added to the library. The library itself, the Music playlist and the playlists Music keeps itself, such as Recently Added and Recently Played, aren't served.
- **Folders:** every playlist folder.
- **Albums:** every album of a song the library serves.

### Music folder fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The folder's persistent ID. |
| `name` | string | The folder's name. |
| `parent` | string or null | The `id` of the folder that holds it, or `null` at the top of the library. |

### Music playlist fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The playlist's persistent ID. |
| `name` | string | The playlist's name. |
| `description` | string | The playlist's description, or `""`. |
| `kind` | string | `playlist`, `smart` for a Smart Playlist, or `apple_music` for an Apple Music playlist added to the library. |
| `published` | boolean or null | `true` when the playlist is published to Apple Music, as a shared or collaborative playlist is: it has an identifier in Apple Music. `null` when the bridge can't tell: on a version of macOS other than 27 (see [Music capabilities](#music-capabilities)), when iTunesLibrary gives a value the bridge doesn't know, and for a playlist that Music's scripting lists and iTunesLibrary doesn't yet. A playlist made collaborative on another device is `false` until iCloud brings the change to this Mac, so the bridge may change it before then. |
| `folder` | string or null | The `id` of the folder that holds it, or `null` at the top of the library. |
| `entries` | array | The `id` of each song in the playlist, in Music's order, holding a song as many times as the playlist does. Only songs the library serves are listed. |
| `songCount` | number | How many items Music holds in the playlist, counting an item as many times as the playlist holds it, including those the library doesn't serve, such as a song only in an Apple Music playlist or a podcast episode. It can be more than the length of `entries`. |
| `readOnly` | string or null | Why the bridge won't change the playlist, or `null` when it may. See below. |
| `etag` | string | A hash of `name`, `description`, `folder` and every item in the playlist, including any the library doesn't serve. A client compares it and never computes one. |

`readOnly` is:

- `smart`: a Smart Playlist. Music chooses its songs by its rules.
- `apple_music`: an Apple Music playlist. Apple Music keeps it up to date.
- `published`: `published` is `true`, so a change could reach other people.
- `unknown`: the bridge can't tell whether a change would reach other people, so it changes nothing: `published` is `null`, Music's scripting gives the playlist a class other than an ordinary user playlist, or the playlist holds an item that isn't a song or a music video.

### Music album fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The album's persistent ID in iTunesLibrary. A song's `album` holds it. |
| `title` | string or null | The album's title. |
| `artist` | string or null | The album artist. |
| `year` | number or null | The earliest year of its songs, or `null` when none has one. |
| `trackCount` | number or null | The album's track count, as Music holds it. |
| `discCount` | number or null | The number of discs. |
| `compilation` | boolean | Whether Music marks the album as a compilation. |
| `artwork` | object or null | The album's artwork, as `size`, its length in bytes, and `sha256`, the SHA-256 of its bytes in 64 lowercase hexadecimal digits. It is the artwork of the first song, by disc and track, whose artwork iTunesLibrary loads, and the bridge keeps it while that song is unchanged even when a later load fails. `null` when no song's loads. See [Music artwork](#music-artwork). |

### Music song fields

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | The song's persistent ID. |
| `title` | string | The song's title. |
| `artist` | string or null | The artist. |
| `albumArtist` | string or null | The album artist. |
| `album` | string | The `id` of the song's album. |
| `albumTitle` | string or null | The album's title. |
| `composer` | string or null | The composer. |
| `genre` | string or null | The genre. |
| `duration` | number | The length in seconds. |
| `trackNumber`, `discNumber` | number or null | The track and the disc number. |
| `year` | number or null | The year. |
| `released` | string or null | The release date. |
| `added` | string or null | When the song was added to the library. |
| `lastPlayed`, `lastSkipped` | string or null | When the song was last played and last skipped. |
| `playCount`, `skipCount` | number | How many times it was played and skipped. |
| `mediaKind` | string | `song` or `music_video`. |
| `inLibrary` | boolean | Whether the song is in the library, rather than only in a playlist. |
| `favorite` | boolean or null | Whether the person loved the song (Music's Favorite). `null` when `inLibrary` is `false`, since Music keeps no love for it. |
| `disliked` | boolean or null | Whether the person marked the song Suggest Less. `null` when `inLibrary` is `false`. |
| `rating` | number or null | The star rating the person set, from 20 for one star to 100 for five. `null` when they set none, including when Music shows a rating it computed from the album's, and when `inLibrary` is `false`. |
| `cloudStatus` | string or null | How the library holds the song, Music's value with spaces as underscores: `purchased`, `matched`, `uploaded`, `subscription` (from Apple Music), `ineligible`, `not_uploaded`, `removed`, `error`, `duplicate`, `prerelease`, `no_longer_available` or `unknown`. `null` when `inLibrary` is `false`. |
| `etag` | string | A hash of `favorite`, `disliked` and `rating`, the fields a [song change](#change-a-song) writes. |

### Music pages

The first request reads the library and keeps it as a snapshot for 120 seconds, one for each plugin. The bridge fills each page in order with folders, then playlists, then albums, then songs, up to 4 MiB of items, or one item that is larger than that, so a kind can start on one page and end on another. A request with a `page` from `next` answers that page of the snapshot, and one for a snapshot the bridge no longer holds, or a `page` it never gave, is `409 snapshot_expired`. The `account` and the `revision` come on every page.

A library of about 15,000 songs and 4,000 albums is about 11 MB in three pages. On an M4 Mac mini, the first read after the bridge starts takes about 7 seconds, since it hashes about 490 MB of artwork, and later reads take about 3.5 seconds. A later read hashes again the artwork of each song whose modification date changed, and of one song in 24 besides, a different share each read, so artwork that changes with no new modification date shows within 24 reads. The later pages answer at once from the snapshot.

## Music revision

`GET /v1/music/revision` answers `200`, or `503 unavailable`:

```json
{"revision": "…"}
```

The `revision` is a hash of the `account` and every item the library serves. It is the value the library serves in `revision`. It changes when anything the library serves changes, including new artwork, which changes an album's `artwork`, except a song's `playCount`, `lastPlayed`, `skipCount` and `lastSkipped`, and a Smart Playlist's `entries` and `etag`: a play or a skip doesn't change it, even when it moves a song in or out of a Smart Playlist that goes by plays, so playing music doesn't start a client's read. A Smart Playlist's other fields still change it. Every library read serves those fields as Music holds them then, so a client that reads on a schedule gets them at its next read.

Computing it reads the whole library, about 3 seconds for 15,000 songs, and hashes artwork as a library read does, so the bridge keeps the last one and answers it at once until something may have changed: iTunesLibrary announces a change to the library, the bridge writes to Music, or 15 minutes have passed. A change that Music doesn't announce shows within those 15 minutes, except artwork that changes with no new modification date, which shows within 24 reads. A `revision` is an opaque string, and a new version of the bridge may give a different one for the same library.

## Music artwork

`GET /v1/music/artwork/<id>?offset=<n>&length=<n>` answers `200` with the bytes of a range of the artwork of the album whose `id` is in the path, in the order the image file Music holds has them. It takes ranges exactly as [Notes files](#notes-files) does:

- The body is the raw bytes, with `Content-Type: application/octet-stream`. It is signed like every answer.
- `offset` and `length` are non-negative whole numbers of up to 18 digits. `length` is from 1 to 8,388,608 (8 MiB). A range that runs past the end of the artwork answers the bytes up to the end, and `offset` equal to its `size` answers an empty body.
- A client that wants the whole image asks for ranges one after the other until it has `size` bytes, and checks them against `sha256`. A mismatch means the artwork changed since the library was read: read the library again.
- Without both numbers, with one that isn't a whole number, or with a `length` out of range, the answer is a signed `422` with the error code `invalid_request`. An `offset` past the end of the artwork is the same answer.
- An `id` that isn't an album the library serves and an album whose `artwork` is `null` are `404 not_found`. So is artwork that iTunesLibrary doesn't load at that moment, which it does now and then for an image it loaded before: try again later.

The bridge loads the image for each range, and doesn't change its format: a client reads the format from its bytes.

## Music writes

The five write routes change playlists and songs in Music. Each takes `POST` with a JSON object as its body, and answers `200` with JSON, or one of the errors in [Music write errors](#music-write-errors). The bridge writes to Music only through Music's own scripting, with Apple events, never to its files.

A `playlist` in an answer is a playlist exactly as `GET /v1/music/library` serves it, read from Music after the write, with its `etag`, except that its `entries` hold every item in the playlist.

### What every Music write has in common

- **`request`**, **`etag`**, **a body the route can't read** and **one write at a time** are as for [Reminders writes](#what-every-write-has-in-common). Music writes wait in their own queue, so a slow Music write never holds up a write to another app.
- **The write deadline is 60 seconds.** A client gives a Music write a longer timeout than that, and treats its own timeout as [`504 outcome_unknown`](#music-outcome-unknown).
- **Read-only playlists are never written:** a Smart Playlist, an Apple Music playlist, a folder, a playlist that is or may be published to Apple Music, and one that holds an item other than a song or a music video. See `readOnly` in [Music playlist fields](#music-playlist-fields). The bridge checks this against Music as it is when the write runs, not against the snapshot.
- **A song is added only from the library.** A song that is only in a playlist is refused with `song_not_in_library`. The bridge adds no song to the library and deletes none from it.
- **Every write is read back twice,** at once and again 3 seconds later, since Music can undo a change a moment after it shows it (Music 1.7). `applied` is `true` only when both reads show the whole write.
- **A change that was cut short is finished first.** Before it changes a playlist, the bridge records the change and the playlist as it was in `music-journal.json`, and clears it once Music holds the change. A create records the steps after Music makes the playlist in the same way. If the bridge stops in between, as when the Mac restarts, a Music write first finishes the change, before anything else. While the change is recorded, every Music read is `503 unavailable` with the reason `music_writing`. Finishing it:
  - goes on only when the playlist is as it was or as one of the change's own steps left it, and then answers the write it came before as usual;
  - drops the change, changes nothing and reports it in `droppedChanges` in [`/v1/status`](#status) when Music no longer holds the playlist, the playlist became read only or left the owner's write limit, the folder the change moves it into is gone, or it changed in Music in any other way, so an edit made in Music meanwhile stays;
  - keeps the change and answers `503 unavailable` with the reason `music_writing` when it fails or Music doesn't answer in time, so a later write or read tries again. A failure counts as a try only when the last counted one was at least 10 minutes ago, and the bridge drops the change as above on the third counted try;
  - keeps the change and answers `503 unavailable` with the reason Music gives, such as `music_busy` or `music_starting`, without counting it as a failure;
  - starts only while `apple-music` is approved, and then goes on to its end even if the approval is taken back. Without an approval, the change stays recorded and no try is counted. If you never approve the plugin again, the playlist stays as the interruption left it, and `music-journal.json` keeps the change, with the IDs of its songs and the playlist's name and description. You can correct the playlist in Music yourself. If you approve the plugin later, the bridge finishes or drops the change by the rules above.
- **A library that shrank is served no more, and written no more.** The bridge keeps the largest number of songs in the library it has read, and of those in iCloud Music Library, in `music-baseline.json`, and only `apple-bridge accept music` lowers them. A read that finds fewer than half of either, and at least 500 fewer, is `503 unavailable` with the reason `music_library_shrank`, so a client never takes a library that lost most of its songs at once or a little at a time, as when iCloud takes them away, for one the person emptied. A write that finds fewer than half the songs in the library, and at least 500 fewer, is refused the same way before it changes anything, so a restore or a create never makes a playlist from the songs that are left.

### The order of the Music checks

The first check that fails decides the answer, and the bridge writes nothing.

1. **The body.** It is one the route can read. Otherwise: `422 invalid_request`.
1. **An earlier try.** A create or a restore sent again with the same `request` answers what the first try made. See [Create a playlist](#create-a-playlist).
1. **What needs no Music.** A song change's values, and a restore's write limit and the bridge's copy of the playlist. Otherwise: `422 invalid_request`, `422 invalid_rating`, `422 outside_limit` or `404 not_found`.
1. **The way in.** Music is running and the bridge may control it. Otherwise: `503 unavailable` with the reason `music_starting` or `music_automation`. A playlist write, and a song change for a song Music doesn't hold, also checks that the library hasn't shrunk, otherwise `503 unavailable` with the reason `music_library_shrank`; a delete checks it once it has found the playlist.
1. **The playlist or the song.** It exists, otherwise `404 not_found`. A playlist isn't read only and is inside the owner's [write limit](#the-owners-music-write-limit), otherwise `422 read_only_playlist` or `422 outside_limit`. A song is in the library, otherwise `422 song_not_in_library`. Then the `etag` is current, otherwise `409 conflict`.
1. **The request.** The values are ones Music can hold, the folder and the songs exist, and the change fits the deadline. See [Music refusals](#music-refusals).
1. **The write.** The bridge runs Music's scripts, one at a time.
1. **The read-back.** The bridge reads the playlist or the song from Music twice, and answers from the second read.

A change that asks for nothing the playlist or the song doesn't already hold answers `200` with `applied` `true`, and the bridge writes nothing.

### Create a playlist

`POST /v1/music/playlists`

```json
{"request": "…", "name": "…", "description": "…", "folder": "0E44…", "songs": ["1C2D…", "5B9E…"]}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `request` | string | Required. |
| `name` | string | Required. 1 to 255 characters on one line. |
| `description` | string | At most 4,096 characters. Absent: none. |
| `folder` | string | The `id` of the folder to make the playlist in. Absent: the top of the library. |
| `songs` | array | The `id` of each song to add, in order, each once, each in the library. At most 2,497. Absent: none. |

The answer:

```json
{"applied": true, "id": "4D21…", "made": "new", "notAdded": [], "playlist": {}}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `applied` | boolean | Whether both reads show the playlist as asked. |
| `id` | string | The new playlist's `id`. |
| `made` | string | `new`: this request made the playlist. `earlier`: an earlier try with the same `request` made it, and the bridge made nothing now. `deleted`: an earlier try made it and Music no longer holds it; then the answer holds only `id`, `made` and `playlist`, which is `null`. |
| `notAdded` | array | The `id` of each song Music didn't add. |
| `playlist` | object | The playlist as Music holds it. |

Music makes the playlist first, then adds the description, moves it into the folder and adds the songs. The bridge records the `request` before Music makes the playlist, and its `id` and the remaining steps once Music answers, so a create cut short after Music made the playlist is finished as any [cut-short change](#what-every-music-write-has-in-common) is. A create sent again with the same `request` answers `made` `earlier`, with `notAdded` the songs of the request the playlist doesn't hold, and `applied` whether Music holds the playlist as the request asked, apart from those songs and a folder Music no longer holds. A create sent again whose first try asked Music less than 10 minutes ago, and whose playlist the bridge doesn't know yet, gets [`504 outcome_unknown`](#music-outcome-unknown) and makes nothing. While the owner's write limit is set, the new playlist joins it.

### Change a playlist

`POST /v1/music/playlists/<id>/change`

```json
{"request": "…", "etag": "…", "name": "…", "description": "…", "folder": "0E44…", "remove": ["5B9E…"], "add": ["8F03…"], "order": ["8F03…", "1C2D…"]}
```

Every field but `request` and `etag` is optional, and the bridge changes only what the body holds:

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | The new name, as for a create. |
| `description` | string | The new description, as for a create. |
| `folder` | string or null | The `id` of the folder to move the playlist into. `null` asks for the top of the library, which Music's scripting can't do: see below. |
| `remove` | array | The `id` of each song to remove, each once. Every copy of the song in the playlist is removed. The bridge removes a song by its `id`, not by its position, so a song another app moved meanwhile is still the one removed. |
| `add` | array | The `id` of each song to add at the end, each once, each in the library. A song the playlist already holds isn't added again. |
| `order` | array | The `id` of every song the playlist holds after the removals and additions, each once, in the new order. |

The answer:

```json
{"applied": true, "id": "4D21…", "notAdded": [], "playlist": {}}
```

`applied`, `notAdded` and `playlist` are as for a create.

- **Moving out of a folder isn't possible.** Music 1.7 on macOS 27 accepts a move of a playlist to the top of the library and leaves it where it was, so the bridge refuses `folder` `null` for a playlist in a folder, with `422 cannot_leave_folder`. The owner moves it in Music. For a playlist already at the top, `null` changes nothing.
- **A playlist that holds a song twice keeps both copies.** The bridge refuses `order` for it, with `422 duplicate_songs`, since a move could drop a copy. `add` and `remove` still work.
- **A song can't be both added and removed** in one change: `422 invalid_request`.
- **A change is at most 2,500 steps in Music:** one for each of `name`, `description` and `folder` the body holds, one for each copy removed and each song added, and one for each song `order` moves. A larger change is `422 too_many_changes`. A client sends it in smaller changes.

The bridge reorders by moving songs to the end one at a time, and leaves the longest start of the new order that is already in place where it is. If Music no longer holds exactly the songs of `order` when it comes to reorder, the bridge leaves the order alone, and `applied` is `false`. Before each move, Music checks that the song at the position is the one the bridge expects. If it isn't, because the playlist changed in Music meanwhile, the bridge stops, keeps the change recorded, and answers [`504 outcome_unknown`](#music-outcome-unknown). The next Music write then finds an edit made in Music and drops the change, as [What every Music write has in common](#what-every-music-write-has-in-common) says.

### Delete a playlist

`POST /v1/music/playlists/<id>/delete`

```json
{"request": "…", "etag": "…"}
```

Music deletes the playlist. Its songs stay in the library. Before it deletes, the bridge keeps a copy of the playlist in `music-deleted.json` for 30 days, for a [restore](#restore-a-playlist). The answer:

```json
{"applied": true, "deleted": true}
```

`deleted` is whether Music no longer holds the playlist at the second read, and `applied` whether neither read found it. A playlist that is already gone, and that the bridge keeps a copy of, answers the same; one it keeps no copy of is `404 not_found`.

### Restore a playlist

`POST /v1/music/playlists/<id>/restore`

```json
{"request": "…"}
```

`<id>` is the `id` of a playlist the bridge deleted in the last 30 days. Music can't bring back a deleted playlist, so the bridge makes a new one from its copy, with the name, the description and the songs, in the folder it was in if that folder still exists, and at the top of the library otherwise. The answer is as for a create, with the new playlist's `id`. The bridge adds no song to the library, so a restore can't bring back a song that isn't in the library now: `notAdded` lists each such song of the copy, and each that Music didn't add. A restore sent again with the same `request` answers as a create does. The bridge restores each copy once: another restore of the same `<id>` is `404 not_found`, with a message that gives the `id` of the playlist it made. While the owner's write limit is set, `<id>` must be in it, and the new playlist joins it. A playlist the bridge keeps no copy of is `404 not_found`.

### Change a song

`POST /v1/music/songs/<id>/change`

```json
{"request": "…", "etag": "…", "favorite": true, "disliked": false, "rating": 80}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `favorite` | boolean | Love the song, or take the love away. |
| `disliked` | boolean | Mark the song Suggest Less, or take the mark away. |
| `rating` | number | The star rating: 0 for none, then 20, 40, 60, 80 or 100 for one to five stars. |

Each is optional, and the bridge changes only what the body holds. `favorite` and `disliked` can't both be `true`. The bridge changes nothing else about a song, and changes only a song in the library: a song only in a playlist is `422 song_not_in_library`. The answer:

```json
{"applied": true, "song": {"disliked": false, "etag": "…", "favorite": true, "id": "1C2D…", "rating": 80}}
```

`song` holds the song's `id`, the three fields and the `etag` as Music holds them after the write, the same as the library's song fields of those names.

### Music capabilities

`/v1/status` reports two capabilities for Music:

| Capability | What needs it | It is `false` when |
| --- | --- | --- |
| `write` | Every write. | The bridge may not control Music, or can't tell yet because Music isn't running, or it can't read the owner's write limit. |
| `published` | Every playlist change and delete. | The Mac runs a version of macOS other than 27, or iTunesLibrary on it doesn't show which playlists are published to Apple Music. The bridge reads that from an identifier iTunesLibrary gives only on macOS 27. Then every playlist is `published` `null` and `readOnly` `unknown`, so the bridge changes no playlist. A create, a restore and a song change still work. |

A write checks these conditions itself when it runs, so a capability is a report, not a switch.

### The Music self-test

`apple-bridge test music` asks the running bridge to test every Music write on this Mac. The bridge opens Music in the background if it isn't running, and needs permission to control Music. It makes a folder and a playlist whose names start with "Apple Bridge self-test", from three songs in the library, and runs each write on them through the same checks a plugin's write passes: a create, the same create again, an addition, a reorder, a rename with a description, a move into the folder, a removal, a refused move out of the folder, a refused stale `etag`, a refused `order`, a refused write outside its limit, a delete, a restore, and a change to one song's rating, which it sets back after. Its own write limit holds only the playlists it made, so none of its writes can reach another playlist. It deletes everything it made after, finding it in Music by the start of its name.

### The owner's Music write limit

The owner can limit the playlists `apple-music` may write, with `apple-bridge limit apple-music --playlists <id>…`, and lift the limit with `--clear`. While a limit is set, a change or a delete of a playlist outside it, and a restore of one, is `422` with the code `outside_limit`, and a playlist the plugin creates or restores joins the limit. The limit doesn't cover song changes. With no limit, the plugin may write every playlist that isn't read only. A limit file the bridge can't read refuses every write, as for Reminders.

### Music write errors

#### Music conflict

```json
{"error": "conflict", "message": "<a sentence for the owner>", "playlist": {}}
```

`playlist` is the playlist as Music holds it now, with its current `etag`. A song change has `song` in its place, as in its answer. The bridge wrote nothing. A change or a song change sent again after it applied gets this answer too, since its `etag` is no longer current: a client compares the answer with what it asked for before it decides.

#### Music refusals

The body is as for [Reminders refusals](#refusals). The bridge wrote nothing.

| `code` | Meaning |
| --- | --- |
| `invalid_request` | The body isn't one this route can read, an `id` in it isn't a persistent ID, an array names a song more than once, a change adds and removes the same song, or a song change asks for both `favorite` and `disliked`. |
| `read_only_playlist` | The playlist is read only, or isn't a playlist: a folder, the library or a playlist Music keeps itself. |
| `outside_limit` | The playlist is outside the owner's write limit. |
| `invalid_name` | A name isn't 1 to 255 characters on one line. |
| `invalid_description` | A description is longer than 4,096 characters. |
| `invalid_rating` | `rating` isn't 0, 20, 40, 60, 80 or 100. |
| `folder_not_found` | `folder` isn't a folder Music holds. |
| `cannot_leave_folder` | See [Change a playlist](#change-a-playlist). |
| `song_not_found` | Music holds no song or music video with that `id`. |
| `song_not_in_library` | The song isn't in the library. |
| `duplicate_songs` | See [Change a playlist](#change-a-playlist). |
| `order_mismatch` | `order` doesn't hold exactly the playlist's songs after the removals and additions. |
| `too_many_changes` | The write needs more than 2,500 steps in Music. |

#### Music outcome unknown

```json
{"error": "outcome_unknown", "message": "<a sentence for the owner>"}
```

The bridge can't tell whether the write was applied: it didn't finish inside the write deadline, a script for Music failed or timed out once the bridge had started to write, a reorder found another song than it expected, Music couldn't be read after the write, or a create's first try with the same `request` asked Music less than 10 minutes ago and the bridge doesn't know its playlist yet. After Music made a playlist, the answer also has `id`, the new playlist's `id`. The write may still be applied: a client reads the library before it decides, and sends a create or a restore again only with the same `request`.

## Test vector

A client implementation reproduces these values exactly. The bridge's tests pin the same values.

| Input | Value |
| --- | --- |
| Key bytes | `0x00`, `0x01`, … `0x1f` (32 bytes) |
| Key | `mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8` |
| Plugin | `apple-reminders` |
| Method and target | `GET /v1/reminders/lists` |
| `ts` | `1764936000` |
| `nonce` | `00112233445566778899aabbccddeeff` |
| Request body | empty |

Canonical request:

```
v1
GET
/v1/reminders/lists
1764936000
00112233445566778899aabbccddeeff
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
```

Request signature: `DUophVgUo3OQoxeZ-kQvtrQkZ9iby5vtHzjKcvLC_Uk`

Header:

```
Authorization: MarfaBridge v1 plugin=apple-reminders, ts=1764936000, nonce=00112233445566778899aabbccddeeff, sig=DUophVgUo3OQoxeZ-kQvtrQkZ9iby5vtHzjKcvLC_Uk
```

For a `200` answer with the body `{"accounts":[],"lists":[]}`, the canonical response is:

```
v1-response
00112233445566778899aabbccddeeff
200
6700ddde9cf4f8f4d3ad238759c6bebcb48ce51e4e96ff770f7d32044730f980
```

Response header:

```
MarfaBridge-Signature: v1 eVrarx3XITQ6gzprzz1lY2zNiCd6c8-g3ip3HDJh1MA
```
