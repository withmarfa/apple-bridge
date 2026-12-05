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
| `store_busy` | `true` | A database stayed locked for 2 seconds, or a store file vanished while the bridge was reading, as when macOS replaces its stores. The same request may succeed soon. |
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
| `available` | boolean | Whether a read of the app would succeed now. For Reminders, the bridge reads the lists to find out. |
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
| `shared` | boolean | `true` when any sign of sharing is present, and for any sharing status this bridge doesn't know. A client that writes must refuse a list with `shared` set. |
| `readOnly` | boolean or null | Whether Reminders marks the list read-only, or `null` when the store has no such column. |
| `color` | string or null | The list's color as `#RRGGBB`, or `null` when it has none or the bridge can't read it. |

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
