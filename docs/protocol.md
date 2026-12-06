# Apple bridge protocol, version 1

This page is the reference for the HTTP protocol the Apple bridge serves to Marfa plugins on a Mac. A client that follows it can talk to any bridge that reports protocol version 1 from `GET /v1/hello`.

## Transport

- The bridge listens on `127.0.0.1` only, never on another interface. The port is 47219 unless the owner sets another with `apple-bridge port <n>`.
- The bridge speaks HTTP/1.1 only, with no TLS.
- The bridge never moves to another port on its own. If another program holds the port, the bridge doesn't start, and its menu says so.

## Limits

| Limit | Value |
| --- | --- |
| Request body | 64 KiB. A larger `Content-Length` gets `413 too_large` before the body is read. |
| Header field | 8 KiB per field, 32 KiB in all, and 64 fields. |
| Timestamp window | 120 seconds either side of the bridge's clock. |
| Nonces kept | 10,000 at a time for each plugin, for verified requests whose timestamps are inside the window. A plugin that fills its own limit is refused without affecting another plugin. |
| Request deadline | 10 seconds for a request to arrive in full, and 10 seconds of idle time between requests on one connection. The bridge closes the connection after either one. |
| Connections | 32 open at a time. Further connections wait until one closes. |
| Library page | 4 MiB of reminders, or one reminder that is larger than that. The accounts and lists come on top of that in every page. |
| Library snapshot | One for each plugin, kept for 120 seconds after the bridge read it. |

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

The bridge matches a route on the path before any `?`. The signature covers the whole request target, query included.

Each plugin may reach one app only:

| Plugin | App |
| --- | --- |
| `apple-reminders` | Reminders |
| `apple-notes` | Notes |
| `apple-voice-memos` | Voice Memos |

The bridge decides `wrong_app` from the app of the matched route, never from a prefix of the path.

## Keys

The owner approves a plugin with `apple-bridge approve <plugin>`, which prints the plugin's key once. A key is `mab1_` followed by 32 random bytes in base64url without padding: 48 characters in all. The bridge refuses any other spelling of the same bytes.

Approving a plugin again replaces its key. Revoking it with `apple-bridge revoke <plugin>` deletes the key. A running bridge reads the change on the next request.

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

Every answer has `Content-Type: application/json` and `Cache-Control: no-store`. JSON keys are sorted, and every field in the tables below is always present, with `null` when it has no value.

An error answer has this body:

```json
{"error":"<code>","message":"<a sentence for the owner>"}
```

| Status | `error` | Signed | Meaning |
| --- | --- | --- | --- |
| 400 | `bad_target` | No | The request target failed the check before routing. |
| 400 | `bad_request` | No | The request head failed another check before routing. |
| 400 | (empty body) | No | The HTTP parser refused the request. |
| 401 | `not_approved` | No | The `Authorization` header is missing or malformed, the plugin is unknown or not approved, or the signature doesn't verify. |
| 401 | `replay` | Yes | The timestamp is outside the window, or the nonce was used before. |
| 403 | `forbidden_origin` | No | The request has an `Origin` header, or its `Host` header is wrong. |
| 403 | `wrong_app` | Yes | The route belongs to an app the plugin may not reach. |
| 404 | `not_found` | Yes | The bridge has no such route. |
| 405 | `method_not_allowed` | Yes, except on `/v1/hello` | The route takes another method. |
| 409 | `snapshot_expired` | Yes | A page of the library was asked from a read the bridge no longer holds. See [Pages](#pages). |
| 413 | `too_large` | No | The request body is over 64 KiB. |
| 429 | `rate_limited` | Yes | The plugin's nonce cache is full. Try again once its older requests leave the window. |
| 503 | `unavailable` | Yes | The bridge can't read the app now. See [Unavailable](#unavailable). |

### Unavailable

A `503` answer says why the bridge can't read the app, so a client never takes a failed read for an empty one:

```json
{"error":"unavailable","message":"<a sentence for the owner>","reason":"<reason>","retry":false}
```

| `reason` | `retry` | Meaning |
| --- | --- | --- |
| `full_disk_access` | `false` | The program running the bridge can't read the app's data. The owner turns on Full Disk Access for it, or allows its access to the app's data in Privacy & Security, then quits and reopens it. |
| `store_missing` | `false` | The app has no data on this Mac yet. |
| `store_shape` | `false` | A database has a shape this bridge doesn't know, such as after a macOS update, or the bridge can't list the stores folder for a reason other than permission. The message names the macOS version and build. |
| `store_busy` | `true` | A database stayed locked for 2 seconds, a store file vanished while the bridge was reading, as when macOS replaces its stores, or the databases kept changing while the bridge read the library. The same request may succeed soon. |
| `no_account` | `false` | The app has no account on this Mac. |
| `not_supported` | `false` | This version of the bridge can't read the app. |

`message` names the program that holds the permissions, such as "Apple Bridge WithMarfa (Dev)". A client shows it to the owner as it is.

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
  "capabilities": {},
  "message": "…",
  "permissions": {"fullDiskAccess": "denied", "reminders": "notDetermined"},
  "reason": "full_disk_access"
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `app` | string | `reminders`, `notes` or `voice-memos`. |
| `available` | boolean | Whether a read of the app would succeed now. For Reminders, the bridge reads the whole library to find out. |
| `reason` | string or null | The [unavailable reason](#unavailable), or `null` when `available` is `true`. |
| `message` | string or null | The unavailable message, or `null` when `available` is `true`. |
| `permissions.fullDiskAccess` | string | `granted`, `denied`, or `unknown` when the app's data folder is missing. `denied` whenever `reason` is `full_disk_access`, including when the folder lists but a database in it can't be read. For Notes and Voice Memos, always `unknown` in this version. |
| `permissions.reminders` | string or null | The bridge's access to Reminders through EventKit: `fullAccess`, `writeOnly`, `denied`, `restricted` or `notDetermined`. `null` for other apps. The bridge never asks for access when it answers. |
| `capabilities` | object | Features that can turn off on their own, each `true` while it works. Empty in this version. |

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
