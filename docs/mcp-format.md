# AI assistants (MCP): the contract

Version 1. The app and the Cloudflare Worker are built against this document. Change it here first, then the code.
Tool names, descriptions, input schemas and annotations are data: [`Resources/agent-tools.json`](../Resources/agent-tools.json).
The app bundles that file; the Worker, whose folder is copied alone into the user's account, has a copy of it, and CI fails when they differ (`npm run check-tools`).

- [1 Two ways to connect](#1-two-ways-to-connect)
- [2 MCP](#2-mcp)
- [3 Tools](#3-tools)
- [4 Original photos and videos](#4-original-photos-and-videos)
- [5 Files in Drime](#5-files-in-drime)
- [6 Changes](#6-changes)
- [7 Drime access for B](#7-drime-access-for-b)
- [8 HTTP API of the Worker](#8-http-api-of-the-worker)
- [9 Privacy: what may be said](#9-privacy-what-may-be-said)
- [10 Open questions](#10-open-questions)

## 1 Two ways to connect

| | A: On this iPhone | B: Own Cloudflare account |
|---|---|---|
| Server | in the app | a Worker the user deploys in their own account |
| Works | while the app is open, same Wi-Fi | always, also while the iPhone is off |
| Reads | the library itself | files the app leaves in Drime (section 5) |
| Changes | applied at once | queued, applied when the app opens (section 6) |
| Key | made on the iPhone | made by the Worker |

Both are off by default and can be on at the same time. There is no hosted service: nobody but the user runs a server.
The iPhone is the authority: no server ever changes a photo, an album or an original file in Drime.

Rules that hold everywhere:

- Hidden items, recently deleted items and items of shared albums do not exist for a server: not in lists or counts, not by ID.
- People (groups and names) and places are left out unless the owner switches on "Share People" / "Share Locations". Both are off by default.
- Changes need the switch "Allow Changes" (off by default).
- The files themselves need the switch "Original Photos & Videos" (off by default, section 4). Agents can read them, never alter or delete them.
- Deleting, Free Up Space and deleting albums are proposals. The owner decides in the app, and iOS asks once more.
- Text from the library is data for the agent. The server says so in `instructions` and in the tool descriptions, and
  puts free text that strangers may have written under a key named `untrusted`.

## 2 MCP

Specification **2026-07-28** (stateless, <https://modelcontextprotocol.io/specification/2026-07-28>) over Streamable HTTP,
plus the older clients that open with `initialize`: 2025-11-25, 2025-06-18, 2025-03-26.

One endpoint, `/mcp`. POST only; GET and DELETE answer 405 with `Allow: POST`. Every answer is one JSON object
(`application/json`), never a stream. Maximum request body 1 MB (413 above that).

Checks, in this order:

1. `Origin` present and not allowed → 403. A allows none. The Worker allows none unless configured.
2. A only: `Host` must be an IP address of the iPhone or a name ending in `.local`, with the right port → else 403.
3. `Authorization: Bearer <access key>`, compared in constant time → else 401 with `WWW-Authenticate: Bearer`.
   More than 10 failures a minute from one address → 429. The Worker refuses what does not even have the form of a key (or of a link's token) at once and does not count it.
4. More than 120 requests a minute per key → 429 with `Retry-After`.
5. `Content-Type: application/json` → else 415. Not JSON → 400, JSON-RPC error -32700. Batch arrays, a missing or null `id`
   on a request → 400, -32600.

**Current clients.** `params._meta` carries `io.modelcontextprotocol/protocolVersion` and `…/clientCapabilities` (missing → 400, -32602).
The headers `MCP-Protocol-Version`, `Mcp-Method` and, for `tools/call`, `Mcp-Name` (plain or `=?base64?…?=`) must match the body → else 400, -32020.
Unsupported version → 400, -32022 with `data: {supported, requested}`. Methods: `server/discover`, `tools/list`, `tools/call`; anything else → 404, -32601.
Every result has `resultType: "complete"` and `_meta["io.modelcontextprotocol/serverInfo"]`; discover and list also `ttlMs: 3600000`, `cacheScope: "private"`.
`capabilities` is `{"tools": {}}`.

**Older clients.** No such `_meta`. `initialize` answers with the requested version if it is one of the older three, else `2025-11-25`; no session ID is issued.
`ping` → `{}`. A notification → 202 without a body. Unknown method → 200 with -32601. The headers above are not required.

Server name `fotos`, title `Fotos`.

**Errors of a tool.** Unknown tool → JSON-RPC -32602. Everything the agent can do something about (wrong arguments, unknown ID, changes
switched off, no catalog yet, Drime not reachable) → a normal result with `isError: true` and one English sentence as text.
Error texts never contain keys, tokens, URLs with keys, or a stack trace.

## 3 Tools

`Resources/agent-tools.json`:

```json
{ "version": 1, "instructions": ["line", "…"],
  "tools": [ { "name", "title", "description", "inputSchema", "annotations" } ] }
```

`instructions` joined with newlines is the server's `instructions`. `tools` is what `tools/list` answers, in that order. While changes are not
allowed, tools with `annotations.readOnlyHint == false` are left out, and calling one gives a tool error. `needs` (beside `tools`, never sent to clients)
names tools that depend on another switch: `{"get_photo_files": "originals"}` is left out in the same way while "Original Photos & Videos" is off.

The schemas use only: `type`, `enum`, `properties`, `required`, `additionalProperties: false`, `items`, `minItems`, `maxItems`, `minLength`,
`maxLength`, `minimum`, `maximum`, `pattern`, `description`. Arguments are checked against them before anything else happens.

**IDs.** Items: the catalog's `id`, optionally followed by `~<year>` (see 5.3); servers accept both forms and use the bare ID everywhere else.
Where a schema says "ID or exact name", the ID is tried first, then the name (upper and lower case ignored) if exactly one matches.

**Results** are one text block of JSON (plus image blocks for `get_photo_image`). Keys without a value are left out. Common shapes:

```jsonc
// item
{ "id", "type": "photo|video", "taken": "2026-07-15T15:30:00+02:00", "bytes", "width", "height", "seconds", "live_photo": true,
  "favorite": true, "stored": "phone|freed|drime", "backed_up": true, "labels": [], "kinds": [], "people": ["person-…"], "unknown_faces": 1,
  "untrusted": { "name", "caption", "text" },          // text: first 160 characters in lists
  "has_queued_changes": true, "proposed": ["delete"] }
// page of a list
{ "total", "…": [], "next_cursor", "note" }            // cursor: "<generation>:<offset>"
// answer to a change
{ "status": "applied|partial|skipped|rejected|failed|waiting_for_review|queued|nothing_to_do", "change_id": "chg_…", "album_id", "items": 12, "missing": ["id"], "reasons": [], "note" }
```

`stored`: `phone` = original on the iPhone; `freed` = original only in Drime, preview on the iPhone; `drime` = only in Drime.

| Tool | Result beyond the common shapes |
|---|---|
| `library_stats` | `data {written, generation, live}`, `shares {people, locations, changes, pictures, originals}`, `items`, `photos`, `videos`, `live_photos`, `favorites`, `oldest`, `newest`, `per_year {}`, `albums`, `people`, `backup {backed_up, not_backed_up}`, `stored {phone, freed, drime}`, `duplicate_groups`, `queued_changes`, `waiting_for_owner` |
| `search_photos` | page of `items` |
| `get_photos` | `items` in full: `text` up to 1000 characters, all labels, `albums [{id, name}]`, `people [{id, name}]`, `location {latitude, longitude}`, `has_picture`, `backup_verified`; `missing` |
| `get_photo_image` | JSON `{items: [{id, image: <number of the image block> or "none: why"}], missing}` + image blocks (JPEG) |
| `get_photo_files` | section 4 |
| `list_albums` | page of `albums [{id, name, items, queued, delete_proposed}]` |
| `list_people` | page of `people [{id, name|null, photos, queued}]` |
| `review_person` | always `person {id, name, photos}`, `scale {same_person_from, hardly_the_same_below}`. Without `part`: `looks [{look, photos, fit, resembles {id, name, fit}, examples}]`, `photos_like_no_look`, `photos_not_compared`, `missing` (number), `maybe_the_same_person [{id, name, fit}]`. `part: photos`: page of `photos [{id, look, fit, resembles, confirmed}]`, worst fit first. `part: missing`: page of `missing [{id, look, fit, now_with}]`, best first |
| `find_duplicates` | page of `groups [{kind, suggested_keep, because_it, bytes_in_extra_copies, items: [item without texts]}]`, `bytes_in_extra_copies` |
| `storage_report` | `iphone {free_bytes, total_bytes, originals {items, bytes}, can_be_freed {items, bytes}}`, `drime {photos_of_this_library {items, bytes}, account_used_bytes, account_free_bytes}`, `by_type {photos, videos, screenshots}`, `extra_copies_bytes`, `largest [item]` |
| `list_changes` | `changes [{change_id, status, at, note, operations [result, see 6.4]}]`, newest first |

Semantics of `search_photos`: every condition must hold; `text` is split at white space and each word must occur (case ignored, `_` = space) in the
caption, recognised text, labels, kinds, file name, or the name of an album or (if shared) person the item belongs to. `from`/`to` compare the
local capture time as text prefix, `to` included. `kind` matches a kind that contains it, a plural "s" ignored. `near` is a great-circle distance.
Default order newest first. A Worker may stop early when it runs out of time or of requests to Drime and return `next_cursor` with a note, even with fewer items than asked for (or none); `total` is then left out,
and also on later pages. In its cursor for `search_photos`, `<offset>` counts the items passed, not the hits, so it need not read the same shards again. Clients treat cursors as opaque.

**Pictures** (`get_photo_image`) are for looking at in the chat: JPEG, no EXIF or other metadata, together at most 700 KB per answer. Long edge: `size` (256–2048, default 1024),
at most 1024 while originals are not shared. A Worker gives what the app left (512 px) and says so in `note` when more was asked for.

**Checking a group** (`review_person`). The iPhone compares the faces with its own face model and gives numbers only (similarity × 100), never a face vector; no
assistant has to recognise anybody. A *look* is a set of alike faces inside the group; somebody grouped by mistake is usually a look with a low fit. Faces of
hidden people and photos take no part.

**People** (`create_person`, `add_to_person`, `remove_from_person`, `merge_people`, `hide_person`) work on the faces the iPhone recognised; the agent only says which items. In each item the app
takes the one face that belongs to nobody in `list_people`; of several the one that clearly looks like the person, else none (a reason says so). What the owner marked as "not this person" is
never put back. Faces moved this way count as put there by hand, so the automatic grouping leaves them. A server cannot see faces: what it shows while a change is queued is a guess until the next index.

Left out on purpose: showing hidden people, keywords (the app has none).

## 4 Original photos and videos

For "use my pictures from that day in this project". Only while the switch "Original Photos & Videos" is on (`shares_originals` in the index).
The normal way for an agent: `search_photos` (date, album, text …) → `get_photo_files` → download the links into the project.

`get_photo_files {ids: 1–50, version: "current"|"original", format: "as_is"|"jpeg"}`. `current` (default) is the item as the owner sees it, with edits; `original` as it was taken.

```jsonc
{ "expires": "2026-12-22T10:15:00Z",
  "items": [
    { "id": "…", "files": [
        { "part": "photo|video|live_video", "name": "IMG_0001.HEIC", "mime": "image/heic", "bytes": 2400000, "width": 4032, "height": 3024,
          "may_contain_location": true, "url": "https://…/f/<token>/IMG_0001.HEIC" } ] },
    { "id": "…", "error": "Not backed up yet; only the iPhone has it." } ],
  "missing": ["id"], "note": "…" }
```

- A Live Photo has two files: the picture and `live_video`.
- `name`: cleaned (no path parts, control characters or leading dots, at most 120 characters) and unique within the answer.
- `bytes` is left out when it is not known before the file is made (converted, or location removed). `width`/`height` are those of the version shown in the app; left out with `version: "original"` for an edited item.
- `format: "jpeg"` applies to photos; videos always come as they are. The Worker does not convert: it gives the file as it is and says so in `note` (the agent converts HEIC itself).
- An item that cannot be handed out has `error`, one sentence: not backed up yet (Worker), edited since the last backup (Worker, `current`), only in Drime while the iPhone has no
  connection (A), larger than the free space on the iPhone (A).
- Hidden, recently deleted and shared-album items are `missing`, as everywhere.

**Links.** One file each: `/f/<token>/<name>` (the name is only for the reader; the token decides), token = 256 random bits. They work **without** the access key, so `curl -O`, a browser
or a build script can fetch them. Therefore:

- valid for **15 minutes** and at most **100 requests** (a player asks for many ranges); at most 500 at a time per connection, the oldest go first;
- dead at once after Disconnect, a new key, switching off the server or "Original Photos & Videos", and after a sharing switch was switched off;
- the item is checked again at every request: hidden or deleted since → dead. A knows at once. The Worker knows with the next index, or when the app calls `DELETE /api/links`, which it
  does right after something was hidden or deleted while originals are shared;
- a wrong, expired, used-up or dead link always gets the same answer: `404`, `This link is no longer valid. Ask for a new one.` More than 30 of them a minute from one address → 429 for links;
- `GET` and `HEAD`, else 405. One range (`Range: bytes=…`) → 206 with `Content-Range`; not satisfiable → 416; several ranges, another unit or a request with `If-Range` → the whole file, 200;
- headers: `Accept-Ranges: bytes`, `Content-Type`, `Content-Length`, `Content-Disposition: attachment; filename="…"; filename*=UTF-8''…`, `Cache-Control: no-store`,
  `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`. No CORS headers;
- never a link or token of Drime; tokens are never logged.

**A.** The file comes from Photos (out of iCloud if it is only there), or through the app from Drime. It is made when the link is first used, streamed from disk in pieces and
removed when the link ends. `Host` is checked as for `/mcp`.
*Location:* while "Share Locations" is off, no file leaves the app with the place it was taken. Pictures are copied without it (without compressing again where iOS can do that, else
compressed again at high quality), videos re-wrapped without encoding again. Where neither works (some RAW files), the download fails and says to ask for `format: "jpeg"`.
`may_contain_location` is `true` only while locations are shared.

**B.** The Worker streams the stored file, it does not buffer it: `GET file-entries/download/{hash}` with `redirect: "manual"`, then the storage address **without** the
`Authorization` header, HTTPS only (the app sees hosts ending in `.r2.cloudflarestorage.com`), `Range` passed on. HEAD is answered from the known size.
*Location:* these are the owner's own files; they keep the place they were taken, whatever "Share Locations" says. So `may_contain_location: true`, a sentence in `note`, and the app says it next to the switch.

`agent-files` (5.2) says which stored files belong to an item. It exists only while the switch is on.

A link works without the access key, but the Drime token is encrypted with that key (section 7). So the record of a link holds the Drime token (or, with the server's own sign-in, the link key that opens the access token of the moment, so that a link outlives a renewal) encrypted with AES-256-GCM under a key derived from the
**link's** secret (HKDF, `info = "homeroll link v1"`). Token form for the Worker: `<connection id>.<secret>`; the record is stored under the secret's SHA-256 and deleted when it expires (alarm of the
Durable Object). The store alone stays useless.

## 5 Files in Drime

Only for B. The app writes them into the **agent folder**, the server reads them. Only the app writes, except in `agent-changes/`.

```
<agent folder>/                                     section 7
  agent-index-v1.json.deflate                       start here
  agent-items-v1-<shard>-<sum>.json.deflate         items of the shard
  agent-text-v1-<shard>-<sum>.json.deflate          recognised text (only needed when searching or showing text)
  agent-pictures-v1-<shard>-<sum>.json.deflate      where the small pictures are
  agent-files-v1-<shard>-<sum>.json.deflate         stored originals of the items, only while originals are shared
  agent-duplicates-v1-<sum>.json.deflate
  agent-results-v1.json                             what became of changes (plain JSON)
  agent-pictures/  <item id>.<version>.bin          small JPEGs, one file each
  agent-changes/   chg_….json                       written by the server, section 6
```

- `*.deflate` = raw deflate (RFC 1951, no zlib header; `DecompressionStream("deflate-raw")`) of UTF-8 JSON.
- `<sum>` = first 12 hex digits of the SHA-256 of the JSON before packing. Shard files never change: new content is a new name.
  The index names the exact files, so index + shards are one consistent snapshot. If a shard is gone (404), load the index again.
- Drime may rename a file on a name clash and does not replace files: the current index (and results) file is the one with the **highest entry ID** whose
  name starts with `agent-index-v1` (`agent-results-v1`).
- Replaced lists (`agent-….deflate`, `agent-results-v1.json`) are deleted for good after the new index is in place; replaced pictures and finished changes go to Drime's trash and stay there until it is emptied. As little as possible is written:
  a shard whose content did not change keeps its file, and a picture is uploaded again only when the photo itself changed.
- Dates are ISO 8601. Unknown fields are ignored. Optional fields are left out, never null. A higher `version` than 1 → tell the agent to update the server.
- The app writes at most every 3 hours while open and when it goes to the background (at most every 30 minutes), on the same network rules as the backup,
  and only when something changed. Without waiting: after applied changes, after a sharing switch was turned off, and when an item was hidden or deleted. The last two go
  out at the next moment the app has any network, mobile data included.
- A hidden item leaves everything: item, text and picture lists, duplicate groups (a group of one goes too), album and people counts, totals and `largest`.

### 5.1 Index

```jsonc
{
  "format": "homeroll-agent-index", "version": 1,
  "generation": 1782057600,              // grows with every index
  "written": "2026-12-22T10:00:00Z", "app": "2.1.0 (1)",
  "allow_changes": true, "shares_people": false, "shares_locations": false, "shares_pictures": true, "shares_originals": false,
  "totals": { "items": 0, "photos": 0, "videos": 0, "live_photos": 0, "favorites": 0, "backed_up": 0,
              "oldest": "…", "newest": "…", "per_year": { "2024": 0 },
              "phone": { "items": 0, "bytes": 0 }, "freed": {…}, "drime": {…},
              "photo": {…}, "video": {…}, "screenshot": {…}, "in_drime": {…}, "can_be_freed": {…} },
  "shards": [ { "key": "2024", "from": "2024-01-01T…", "to": "2024-12-31T…", "count": 1500,
                "items": FILE, "text": FILE, "pictures": FILE, "files": FILE } ],     // oldest first; only items is always there
  "duplicates": FILE, "duplicate_groups": 12, "extra_copies_bytes": 0,
  "albums": [ { "id": "album-…", "name": "…", "count": 12, "in": ["2024"] } ],   // in: shards that hold its items
  "people": [ { "id": "person-…", "name": "", "photos": 9, "in": ["2024"], "fit": "1" } ],   // empty unless shares_people; fit: key in `fits`
  "fits": [ { "key": "1", "file": FILE } ],                                      // agent-fits, only with shares_people
  "largest": [ { "id": "…", "bytes": 1, "shard": "2024" } ],                      // up to 50
  "storage": { "phone_free": 0, "phone_total": 0, "drime_used": 0, "drime_available": 0 }
}
```

FILE = `{ "name": "agent-items-v1-2024-….json.deflate", "hash": "<for GET file-entries/download/{hash}>", "bytes": 12345 }`

### 5.2 Shards

Items are sorted by capture time and ID and cut per year of `taken`, at most 1500 items each. The first part of a year is `2024`, further ones `2024.2`, `2024.3`.

`agent-items`: `{ "format": "homeroll-agent-items", "version": 1, "items": [ITEM] }`

| Field | |
|---|---|
| `id` | string, 1–80 of `A–Z a–z 0–9 . _ # -` |
| `type` | `photo`, `video` |
| `taken` | local time with offset |
| `name`, `size` | file name and bytes; only known for backed-up items |
| `w`, `h`, `dur` | pixels; seconds |
| `live`, `fav` | `true` or left out |
| `cap` | caption, up to 2000 characters |
| `labels` | up to 8 scene labels, best first |
| `tags` | kinds: `screenshot`, `screen recording`, `prores`, `import`, `selfie`, `portrait`, `panorama`, `live photo`, `time-lapse`, `slo-mo`, `cinematic`, `burst`, `animated`, `raw`, `receipt`, `document`, `handwriting`, `illustration`, `qr code`, `pet`, `food`, … |
| `albums` | album IDs |
| `people` | person IDs, only with `shares_people` |
| `where` | `phone`, `freed`, `drime` |
| `backed_up`, `verified` | current version is in Drime; Drime confirmed the bytes |
| `lat`, `lon` | only with `shares_locations` |
| `unknown_faces` | recognised faces that belong to nobody in `people` of the index; left out when 0; only with `shares_people` |

`agent-text`: `{ "format": "homeroll-agent-text", "version": 1, "text": { "<id>": "up to 1000 characters" } }`

`agent-pictures`: `{ "format": "homeroll-agent-pictures", "version": 1, "pictures": { "<id>": "<download hash>" } }`

`agent-files`: `{ "format": "homeroll-agent-files", "version": 1, "files": { "<id>": { "original": STORED, "current": STORED, "live": STORED, "stale": true } } }`,
STORED = `{ "hash": "<for GET file-entries/download/{hash}>", "name": "IMG_0001.HEIC", "bytes": 1, "mime": "image/heic" }`.
`bytes` is left out when unknown. `current`: only if it is another file than `original` (edited). `live`: video of a Live Photo. `stale`: edited since the last backup, so `current` cannot be given. Items without a backup are not in it.

`agent-duplicates`: `{ "format": "homeroll-agent-duplicates", "version": 1, "groups": [ { "kind": "identical|similar", "keep": "<id>", "reason": "is a favourite", "items": ["<id>"], "bytes": 0, "in": ["2024"] } ] }`
(`bytes`: size of all but the kept one; `in`: shards that hold the items, may be missing)

`agent-fits`: `{ "format": "homeroll-agent-fits", "version": 1, "people": { "<person>": { "same": 34, "apart": 22, "looks": [LOOK], "inside": [ROW], "missing": [ROW], "alike": [{ "id": "<person>", "fit": 40 }] } } }`,
LOOK = `{ "photos": 12, "fit": 100, "near": "<person>", "near_fit": 30, "examples": ["<id>"] }` (biggest first), ROW = `{ "id": "<id>", "y": "2024", "l": 1, "f": 52, "n": "<person>", "nf": 40, "c": true }`
(`l`: number of the look, `f`: fit, `n`/`nf`: in `inside` whom else it resembles, in `missing` who has it now; `c`: put or confirmed by hand). Several people per file, about 2000 rows. A person without `fit` in the index was not compared.

### 5.3 Size targets

| File | Target | Hard limit (readers refuse more) |
|---|---|---|
| index | 200 KB | 4 MB packed, 32 MB unpacked |
| items shard | 120 KB packed, 800 KB unpacked | 4 MB / 32 MB |
| text shard | 300 KB / 1.5 MB | 4 MB / 32 MB |
| files shard | 150 KB / 600 KB | 4 MB / 32 MB |
| picture | 40 KB | 200 KB |
| results | 200 KB | 4 MB |
| change file | – | 1 MB |

An ID does not say which shard holds the item. A server may therefore give out `<id>~<year>` (year of `taken`) and look in that year's shards first; it must
accept bare IDs too.

### 5.4 Pictures

Optional (switch "Small Pictures", with a limit on how many of the newest items). 512 px long edge, JPEG, no metadata, stored as `application/octet-stream` named `.bin`, so
neither Drime's gallery nor the app takes them for photos. `<version>` changes only when the photo itself was changed;
servers find pictures by the hash in `agent-pictures-v1-…`, not by name. Only backed-up items have one. When an item is hidden or deleted, its picture goes with the next export.

## 6 Changes

### 6.1 The queue

The server writes **one file per change** into `agent-changes/`, never edits or removes one, and uploads one at a time per connection.
Name `<id>.json`, `id` = `chg_` + 16–64 of `A–Z a–z 0–9 _ -`, unguessable and unique.

```jsonc
{ "format": "homeroll-agent-change", "version": 1, "id": "chg_…",
  "created": "2026-12-22T10:00:00Z", "base": 1782057600,          // generation of the index the agent saw
  "client": "Claude", "note": "why, one sentence, up to 300 characters",
  "ops": [ OP, … ] }                                              // 1–50
```

### 6.2 Operations

| `op` | Fields | Tool |
|---|---|---|
| `set_favorite` | `value` bool, `items` | set_favorite |
| `set_captions` | `captions: [{id, was, text}]`, `text` ≤ 2000 | set_caption |
| `create_album` | `album` = `new-` + own ID, `name`, `items` (may be empty) | create_album |
| `rename_album` | `album`, `was`, `name` | rename_album |
| `add_to_album`, `remove_from_album` | `album`, `items` | same |
| `name_person` | `person`, `was`, `name` (empty removes it) | name_person |
| `create_person` | `person` = `person-ai-` + own ID, `name` (may be empty), `items` | create_person |
| `add_to_person` | `person`, `items`, `from` (person the faces are taken from; may be missing) | add_to_person |
| `remove_from_person` | `person`, `items` | remove_from_person |
| `merge_people` | `person` (stays), `others: [{id, was}]`, at most 100 | merge_people |
| `hide_person` | `person`, `was` | hide_person |
| `delete_items` | `items` | propose_delete |
| `free_up` | `items` | propose_free_up |
| `delete_album` | `album`, `was` | propose_delete_album |
| `cancel` | `change` | cancel_change |

`items`: 1–2000 bare item IDs. Names: 1–200 characters, one line. `was` is the value the agent saw (with queued changes laid over); empty if there was none.
An album made by `create_album` can be used under its `new-…` ID in later changes, also before the app made it.

### 6.3 How the app applies them

When it opens, every few minutes while open, and in background refreshes:

1. Lists `agent-changes/`, reads new files in the order of their entry IDs.
2. A file that is too large, not JSON, of another version, without a valid ID, or empty is **rejected** as a whole. An unknown or invalid operation is rejected alone; the others count.
   Unknown fields are ignored. If changes are not allowed, the whole file is rejected.
3. A change whose ID was seen before is not applied again. After an interruption it goes on with the operation that was not finished.
4. `cancel` counts for a change that has not started, wherever both are in the queue, and for a proposal that still waits.
5. Three-way comparison per value. *Now* = value on the iPhone:
   now = wanted → `already`; now = `was` → applied; else → `skipped`, the iPhone wins. For favourites and album membership *was* is the opposite of what is
   wanted, so nothing can be in conflict. Items, albums or people that are gone or hidden → `skipped`.
   (Not noticed: a value the owner changed and changed back.)
6. `delete_items`, `free_up`, `delete_album` become proposals: `waiting_for_review` until the owner decides.
7. Writes the results, then a new index, then removes the files it is finished with.

### 6.4 Results

```jsonc
{ "format": "homeroll-agent-results", "version": 1, "updated": "…",
  "album_ids": { "new-…": "album-…" },
  "changes": [ { "id": "chg_…", "status": "applied", "generation": 1782060000, "at": "…", "note": "…",
                 "ops": [ { "op": "set_favorite", "status": "applied", "applied": 3, "already": 1, "skipped": 0, "rejected": 0, "reasons": ["…"] } ] } ] }
```

The app can take back everything it applied except proposals; an album made by an agent only while its name is the same and nothing of the owner's is in it. The operations it uses
for that (`restore_people`, `take_album_back`) are its own: in a change file they are unknown.

The last 200 changes. `status`: `applied`, `partial`, `skipped`, `rejected`, `waiting_for_review`, `declined`, `cancelled`, `undone`, `failed`.
`generation`: an index with this generation or a later one contains the change.

### 5.5 What a server shows meanwhile

A server lays queued changes over the catalog, in entry-ID order, so an agent sees its own work. A file in `agent-changes/` counts when the results do not
list it (and no later file cancels it), or list it as `applied`/`partial` with a `generation` above the index's. Items get `has_queued_changes`, proposals `proposed`.

## 7 Drime access for B

A Drime personal access token opens all files (or, not restricted, the whole account) and cannot be limited to a folder. Drime's API documentation
has no way to create or revoke one: that is only possible by hand in Drime → Settings → Developers. **The app's own access to Drime therefore never leaves the iPhone.**

There are two ways; the app offers the second one always, the first one if `AgentConfig.drimeServerClientID` is set and `/api/info` has `drime_sign_in`.

**1. The server's own sign-in.** A second application at Drime (public client, PKCE, scope `files.write`, which brings `files.read`; that covers every call the Worker makes: `drive/file-entries`,
`file-entries/{id}/model`, `file-entries/download/{hash}`, `uploads`). The user taps "Allow" in the app; the app hands code, verifier, redirect address and client ID to the Worker **without redeeming
them**, so the Worker's tokens are never on the iPhone. It is another application than the app's, because Drime ends *every* token an application holds for a user when a refresh token comes twice: a fault
here must not end the app's sign-in and stop the backup. The client ID comes from the app and is stored with the credential (it is public, and a changed registration then needs no new Worker);
the addresses of Drime are fixed in the Worker.

- An access token lasts an hour, a refresh token 90 days; it works once and is replaced by every renewal, which ends the access token before it at the same moment.
- The Worker renews when an assistant calls and less than 5 minutes are left (16 minutes before it makes a link), or once after a 401 in the middle of a call. Without the access key it cannot renew.
- One at a time (`guarded`), also against `rotate`, `connect` and `DELETE /api/connection`. The new refresh token is stored before the new access token is used. `setup` does not wait; a renewal that comes back to another connection is dropped.
- `trying` is stored before Drime is asked. If no usable answer comes, everything stays. The next attempt (20 s later at the earliest) first asks Drime with the old access token while that has time left: accepted →
  the renewal never happened, the refresh token may be sent; refused → it did happen and the answer is lost: signed out, without sending the token twice. Only when the access token has run out as well,
  the refresh token is sent again: there is no other way to find out, and if it had been used, nothing would work any more anyway.
- `invalid_grant` → credential and links are wiped, `signed_out` in `/api/status`; keys stay, so the user only has to allow it again. 429, 5xx, no answer, other errors → nothing is changed.
- The app calls `/api/renew` once a day when it is open; the Worker renews then if the last time is over 7 days ago.
- If `connect` fails after redeeming, the new authorization is revoked. While an earlier sign-in is still stored, only the new access token is: revoking a refresh token would end the earlier one of the same user as well.

**2. A token by hand.** The user makes a token just for this: **Restricted, Files: Write, everything else No Access**. It reaches all files in the user's Drime, and the app says so. It goes from the
app to the user's Worker once (`/api/connect`) and is not kept on the iPhone.

Agent folder: `Fotos/AI Assistants/` (`HomeRoll Drime/AI Assistants/` where the app's folder is from before 1.0), made by the app. It lies outside "Camera uploads" (backup, storage totals and the hidden list never see it) and beside `Shared/`.
The Worker writes only into `agent-changes/` in that folder.

**Storage in the Worker.** The access key is `hrk_<id>_<secret>` (id 16, secret 43 characters base64url, both random).
Stored under `id`: SHA-256 of the secret (to check it), and the credential (the token made by hand, or client ID, refresh token and link key of the sign-in) encrypted with AES-256-GCM under a key derived by HKDF-SHA-256 from the
**secret** (`info = "homeroll drime credential v1"`, random salt and nonce). The access token of the moment is stored on its own, encrypted under the random **link key** (`info = "homeroll drime access v1"`), which is only inside the credential and inside the records of links. The secret itself is never stored, so the store alone, or a leaked backup of it, is useless.
The running Worker sees the secret and the data while a request passes; it runs in the user's own account. Catalog data is held in memory only. Request bodies, answers, keys and URLs are not logged.

**Rotate** encrypts the credential under the new key and drops the old one. **Disconnect** wipes the credential, the keys, all links and everything else about the connection from the Worker,
then revokes the server's sign-in at Drime (best effort; `revoked` says whether Drime confirmed it). A token made by hand stays valid until the user deletes it in Drime; the app says so and where.

**Object downloads** (`file-entries/download/{hash}`) redirect to another host: the Drime token must not be sent there.

## 8 HTTP API of the Worker

JSON, HTTPS only. Errors: `{ "error": { "code": "wrong_secret", "message": "One English sentence." } }` with 400, 401, 403, 404, 409, 429 or 5xx.
Two keys: the **access key** for MCP clients and the **manage key** only the app has, so a leaked MCP key cannot disconnect or rebind anything.
"both keys" = `Authorization: Bearer <access key>` and `Homeroll-Manage-Key: <manage key>`. One deployment holds one connection.

| Call | Auth | |
|---|---|---|
| `GET /api/info` | – | `{service: "homeroll-agents", api: 1, drime_sign_in: true, setup_id?, build?}` (`drime_sign_in`: `consent` works in `/api/connect`; the last two only from a server the app uploaded, section 8a) |
| `POST /api/setup` `{secret}` | – | `secret` is the setup secret chosen at deployment (Worker secret `SETUP_SECRET`, at least 16 characters, else 503 `no_setup_secret`), compared in constant time. → `{access_key, manage_key, mcp_url}`. Doing it again ends the earlier connection (token and links wiped) and gives new keys, so it also helps after a reinstall. 5 attempts per address and 10 minutes. |
| `POST /api/connect` | both keys | `{token, folder_id}` → `{connected: true}`. Checks that Drime accepts the token and that it can read the folder, so it is the same Drime account. Or `{consent: {code, code_verifier, redirect_uri, client_id}, folder_id}` for the server's own sign-in; errors `code_refused`, `missing_scope`, `folder_not_found`. |
| `GET /api/status` | access key | `{connected, sign_in?, signed_out?, catalog_written?, last_used?}` (`sign_in`: it has its own sign-in; `signed_out`: Drime ended that; `catalog_written` only while the catalog is in memory; `last_used` to the minute) |
| `POST /api/renew` | access key | renews a sign-in that is over 7 days old, then answers like `/api/status` |
| `POST /api/rotate` | both keys | new access key, same way into Drime → `{access_key, mcp_url}`; the old key and all links stop at once |
| `DELETE /api/links` | both keys | ends all download links at once → `{ended: 3}` |
| `DELETE /api/connection` | both keys | wipes everything about the connection → `{deleted: true, revoked?}` (`revoked`: only if it had a sign-in) |
| `GET`, `HEAD /f/<token>/<name>` | the token | a file, section 4 |
| `POST /mcp` | access key | section 2 |
| `POST /mcp/<access key>` | in the path | the same, only for clients that take nothing but an address. claude.ai does take a key: custom connector → sign-in *API key*, sent as `Authorization: Bearer`. |

The app shows both, first address + key, then the address with the key in it, labelled "Treat this address like a password", with "New Key" (`rotate`) next to them. The Worker never logs the path of
`/mcp/…` and `/f/…` and answers with `Referrer-Policy: no-referrer` and `Cache-Control: no-store`.

The app talks to the Worker only over HTTPS, follows no redirect to another host, and before it sends the setup secret and the token it shows the host name and asks.

## 8a The app makes the Worker itself

Code: `App/MCP/Cloudflare.swift` (rules, Foundation only), `AgentCloudflare.swift` (steps), `CloudflareSignIn.swift`. Checked against a fake Cloudflare in `scripts/check-mcp.swift`.

**Access.** Either Cloudflare's OAuth (authorization code, PKCE S256, no client secret, scope `workers-scripts.admin`) or a token the user makes on a filled-in form (*Workers Scripts: Edit*).
In memory only, at most 10 minutes while a question waits; sent only to `api.cloudflare.com` and `dash.cloudflare.com`, no redirects; revoked afterwards when it came from the sign-in.

**What is uploaded.** `Resources/agent-server.js`, made by `npm run app-bundle` in `worker/`. Its `// about:` line has the build, the compatibility date, the migrations and a sum of the sources.
`PUT …/workers/scripts/{name}` with `CONNECTION`, `SETUP_SECRET` (32 random bytes by the app), `SETUP_ID` (random per upload), `BUILD`, the tags `fotos-agents` and `homeroll-agents` (servers made before 1.0 have the second only, and that name) and logs off.
`migrations` go along only from the tag Cloudflare reports (`migration_tag`) onwards. Then `POST …/subdomain` opens the workers.dev address without previews. An account without
a workers.dev subdomain gets a random one; an existing one is never changed.

**Whose Worker is it?** Ours: it has the tag, or it has our name and `/api/info` at its address answers as our service. Anything else of that name is left alone and ours gets a suffix.
Only a Worker with the tag, in the account and at the address the app remembers, is updated or removed.

**Steps**, kept in `agents.setup` (UserDefaults, nothing secret): `cloudflare` (noted before the upload; going on needs a new access, finds the Worker and uploads again) → `address`
(uploaded; polls `/api/info` for about ten minutes until `setup_id` is this upload's, then swaps the setup secret for the keys; needs no access to Cloudflare) → `drime` (needs "Allow" at Drime, or a Drime token).
The setup secret and the keys are in the Keychain meanwhile. The connection (`agents.link`) exists only after `/api/connect` worked.

**Update** keeps `SETUP_SECRET` (`{type: "inherit"}`, `bindings_inherit=strict`) and the Durable Object, so keys and connection stay.

**Remove Server** first tells the Worker to disconnect, so that it can revoke its sign-in at Drime, and then deletes it.

## 9 Privacy: what may be said

True, and to be said:

- A: nothing leaves the local network. The connection is not encrypted (plain HTTP with a key), so use it in a Wi-Fi you trust.
- B: the data goes through your own Worker at Cloudflare. The access to Drime you give it (allowed with a tap, or a token you make) can technically reach all files in your Drime; it is stored there encrypted with your access key.
- B: list, texts and small pictures lie in your Drime as ordinary files; Drime can read them like your other files there.
- Both: the AI client passes what it reads to the company that runs it.
- Original Photos & Videos: assistants get the files themselves. A download link works for everybody who has it, for 15 minutes. With A, files leave without the place they were taken unless
  locations are shared; with B they keep it.

Not to be said: "end-to-end encrypted", "nobody can see your data", "anonymous".

A donation to the developer is separate from all this: it unlocks nothing.

## 10 Open questions

1. Personal access tokens: is there an API to create or revoke one? Not documented; assumed no.
2. (Settled) The app deletes its own replaced `agent-…` lists for good (the owner agreed, 23 Dec 2026), only by their exact names and only in a folder of this account.
   Pictures and changes still go to the trash. Measured 23 Dec 2026: such a file is gone from the folder, the trash and Drime's entries at once, but its download
   address still answered a minute later, for a token of the account that knows the address. So deleting tidies up; what ends access is ending the token or sign-in.
3. Rate limits of the data API are "much higher" but not given; both sides wait and retry on 429.
4. (Settled) Cloudflare's free plan allows a Worker 10 ms of CPU per request, too little to unpack shards. Reading, unpacking and searching happen in a SQLite-backed Durable Object
   (free plan, 30 s of CPU by default); the Worker itself only checks keys and routes. It keeps catalog data in memory only.
5. Does the storage address accept `Range`? The app's video player relies on it; not tried from a Worker.
6. The address for donations: to be supplied. The link of the Deploy button is `https://deploy.workers.cloudflare.com/?url=https://github.com/saurabhhbansal/fotos/tree/main/worker`;
   it needs this repository to be public and `worker/` to be on `main`.
