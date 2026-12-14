# Client module boundaries (text/workbench separation)

Development implementation: stages 1–4, followed by a macOS/Windows artifact
refresh and headless validation. GUI/desktop acceptance remains deferred; see
`../release/README.md` for the overview and `../release/manifest.json` for the
current artifact facts. `cooloo-text` is a full general-purpose
editor product, not an offline messaging UI or a text widget.

The Makefile's source sets enforce the link boundary. Project-owned native code
lives under `src/`; Lua source lives under `lua/`. Both trees group files by
responsibility, including product entry points (`apps/`) and adapters.

## Source layout

```text
src/
  apps/editor/           # text-editor C entry
  apps/workbench/        # headless workbench C entry
  cli/                   # full-client/CLI entry and command dispatch
  client/                # network, config, records and Noise protocol
  platform/              # SDL host, rendering and Lua host integration
    api/                 # Lua-facing platform bindings
  runtime/               # runner and child-process management
  adapters/cooloo/       # native messaging/cache bindings
lua/
  apps/                  # text, GUI and headless composition
  editor/                # Lite core, default plugins and sample themes
  platform/              # Lua platform bridge
  workbench/             # message projection and console session
  plugins/               # workspace and console editor plugins
  adapters/              # local and cooloo providers
  chat.lua               # shared protocol state model
vendor/                  # third-party native sources and upstream provenance
assets/                  # fonts, icons and Windows executable resources
docs/                    # architecture and editor contracts
build/generated/         # generated C bundles/fonts/icon; never hand-edit
```

Lua module names and the portable runtime `data/` layout are unchanged. Bundle
profiles remain explicit in `tools/embed_workbench.py`; moving a file does not
make it part of every product. `BUILD=...` also relocates generated files.
After updating an existing checkout, use a fresh build directory or run
`make distclean` to remove SDL CMake caches containing the old vendor path.

## Dependency boundaries

| Unit | Implementation | Allowed dependencies |
|---|---|---|
| client | `src/client/net.c`, `config.c`, `record.c`, `noise_xx.c` | OS + vendored crypto |
| CLI | `src/cli/main.c`, `cli.c`, `machine.c`, `win_console.c` | client |
| platform | `src/platform/gui.c`, `font.c`, `luabind.c`, `src/platform/api/` | SDL3, Lua 5.4, fonts; client binding excluded for editor |
| editor | `lua/editor/core/` | platform API, no messaging/config API |
| message model/projection | `lua/workbench/messages.lua` | Lua + injected record decoder; no editor |
| workspace plugin | `lua/plugins/workspace/` | editor + message projection + injected provider |
| runtime | `src/runtime/` | Lua; SDL process API for host, no window/client dependency |
| console session | `lua/workbench/console.lua` | Lua + injected runtime; no editor |
| console plugin | `lua/plugins/console/` | editor + console session |
| local adapter | `lua/adapters/local/` | Lua standard library, explicit fixture file |
| cooloo adapter | `src/adapters/cooloo/`, `lua/adapters/cooloo/`, `lua/chat.lua` | client binding, same workspace contract |
| text composition | `lua/apps/editor/main.lua` | editor/platform only, ordinary documents |
| full composition | `lua/apps/workbench/gui.lua` | explicitly installs independent workspace/console plugins |
| headless workbench | `src/apps/workbench/main.c`, `lua/apps/workbench/cli.lua` | model + shared record decoder + Lua runner; no SDL |

`COOLOO_EDITOR_ONLY` excludes client includes, symbols, identity/config APIs and
chat/provider embedded sources. Its source set also excludes the runner/process
runtime, and its explicit `text` bundle excludes all workbench business modules.
`COOLOO_RECORD_ONLY` builds only the existing canonical record parser from
`src/client/record.c`, without cache/config implementations; the CLI never needs to read
credentials. `text`, `gui`, and `cli` bundle manifests are tested for isolation. `COOLOO_CLI_ONLY` excludes SDL, editor and runtime.
`COOLOO_WORKBENCH` adds runner dispatch and explicit script client API to the full
application, without changing normal CLI arguments or Machine API schema.

Provider contract:

- `list()`, `open(id)` (snapshot only), `capabilities(id)`, `send(id,text)`,
  `earlier(id)`, `poll(events)`, `subscribe(id)`, `unsubscribe(id)`, `close()`.
- Optional `revision(id)` avoids rebuilding unchanged projections; `delivery(id)`
  returns pending/sent/rejected/unknown plus detail. IDs are provider identities,
  never document lines or protocol offsets. Messages contain `id/from/text/ts`.
- Optional `reading(id,focused)` marks only an active foreground chat;
  `toggle_mute(id)` persists local policy; `notifications()` returns the non-muted
  aggregate and live-message attention serial. `list()` includes `unread/muted`.
- Workspace keeps submitted drafts until ACK; rejection/unknown retains text.
  ACK clears only an unchanged draft. No resend. A dedicated SEND connection
  prevents metadata/registration errors from being mistaken for SEND replies.
- Capabilities distinguish read/send/history, offline, known denial, and
  **unverified** delegated write access. Protocol 2 has no permission-query API:
  the adapter cannot claim a grant it has not verified. A forbidden SEND disables
  sending until explicit reconnect/identity reset; a denied read does not erase
  an independent write grant. `Workspace: Address` supports explicit destinations.
- At most 12 room streams plus control/SEND/SENT within 16 transport slots.
  Subscriptions are admitted incrementally, selected room wins, completed
  background streams rotate on five-second leases, stalled background catch-up
  yields after 30 seconds. Unsubscribe closes its foreground stream and filtered
  SENT query; listed rooms remain eligible for incremental background admission.
  Unread reflects synchronized data, not an instantaneous server-side counter.
- Connection tokens are never reused with their slot, so queued old-identity
  events cannot attach to a new connection. Cache callbacks carry an epoch.
- DNS/connect setup and all workbench cache scans/appends/metadata writes run on
  workers, not in UI frames. Network reads are one frame/connection/tick and
  encrypted output queues are bounded to 72 KiB/connection with partial writes.
- Cache worker: 32 jobs, 2000-message initial window, 200-message history pages,
  10000 displayed messages maximum. Queue full fails explicitly. Per-stream
  backpressure keeps END/FOLLOW behind durable appends. Disk format is unchanged;
  scans remain linear on the worker (not an on-disk index). File-lock waits and
  scans are cancelable during shutdown. OS DNS/filesystem calls themselves have
  OS-controlled latency; shutdown joins owned workers, never leaves them running.
- Local mock import is incremental (4 KiB/tick), validates 65536-byte UTF-8 lines,
  and retains the latest 2000 in-memory messages. Fixture text is never executed.

The platform C loop owns the network pump and Lite-style fixed FPS pacing.
`core.step` polls SDL directly through the Lite-derived C `system.poll_event`
(step/poll/draw → coroutine work → sleep remainder); the frame event array is
network-only. See [event contract](EVENTS.md) for SDL3 differences and IME. Lite's `core.run()` is not
invoked; `core.host` reuses `core.init` and the upstream coroutine scheduler.
Text enables project scanning, all default plugins, user and project modules;
`--safe-mode` disables external extension loading. Full workbench retains the
stricter no-discovery/no-project-script policy. Received message text is never
executed. See [EDITOR.md](EDITOR.md) for the extension and trust contract.

Runtime modes:

- `--lua-run FILE`: a fresh Lua VM in a child process for each run.
- `--lua-console`: persistent VM; stdin uses decimal byte length + LF + source.
- stdout/stderr are independently polled (8 KiB/channel/frame); display retains
  256 KiB; console history retains 200 entries. Pending input is bounded to 4096
  source bytes, queued to nonblocking pipes without truncating a partial write.
- Stop/restart terminates and reaps the managed process. Arbitrary descendants
  launched by user scripts are not a managed process tree.
- Isolation is not a sandbox. Scripts have OS file/network/process permissions.

Full-client runners expose `cooloo.request(command, ...)` and
`cooloo.request_as(owner_id, command, ...)`, returning JSONL and status.
Supported commands: whoami, rooms, meta, send, read, sent. These call the **same
headless CLI functions inside the isolated runner**, not a Machine API grandchild.
Stop/restart/GUI exit therefore terminates in-flight managed requests too.
No raw key/connection/UI objects are passed. Default identity is the server default
(parent for mirror credentials), never implicitly the GUI's selection. An explicit
request_as selection is reset after every request. IDENTITY is queried before any
business/cache operation; whoami still reports the actual login credential. `whoami` is read-only login inspection (no registration).
Send requires explicit text, never stdin. Script result capture is capped at
1 MiB; large READ/SENT returns an `output-limit` error rather than unbounded RAM
or temporary-file growth. Request latency is the CLI's blocking latency inside
the runner; Stop remains available in the UI. Trust is configured explicitly
outside this API. Inspect JSONL errors and uncertainty; never blindly resend.
The pure editor has no runner. The standalone workbench runner exposes neither
communication API; full-client runners retain their existing explicit APIs.

Workspace navigation extensions live in `lua/plugins/workspace/`:
`tree.lua` groups nickname paths without replacing provider IDs; `files.lua`
follows the provider's room directory, with optional session-only overrides;
`sidebar.lua` subclasses View. `navigation.lua` owns resource/view registration
and target-pane routing, separate from the browser's room. Chat resources are
keyed by room ID within a provider identity epoch; files use canonical full paths.
Both open through the same pane-local lookup. File activation never changes the
browser room. File rows carry immutable room/path context, and left selection
and right title are derived from one browser state.

`chatview.lua` is a composite View, deliberately not a DocView. Its focused-child
`.doc` supports editing/IME but is never the resource identity. `chatcommands.lua`
registers Chat-local aliases of existing editor operation functions without
replacing original commands or predicates. Child update/draw scopes focus/IME
identity and restores it on return or error. Chat split shortcuts create a full
ChatView. For native `Root: Split` commands, the navigator recognizes newly split
blank descendants of a Chat leaf and fills them before painting, via the owned
sidebar's update callback after input events. No editor hooks/classes are patched.
The navigator reconciles all live Chat views; the model unsubscribes only after
the last view closes. History/draft Docs and delivery guards remain shared per
room, while scroll, child focus and divider are per-view. File Docs opened through
native editor commands/splits are recognized by the same canonical resource key.

`drafts.lua` loads and atomically saves room `draft.txt` files using existing
filesystem APIs; the model retains subscriptions and ACK/version guards.
The Lua cooloo adapter supplies `directory(id)` and `prepare_directory(id)`;
the latter uses an existing async cache read to create a missing room directory.
No native cache format, protocol, editor, platform or C source changes are needed.

`transcripts.lua` atomically writes the same UTF-8 projection used by ChatView to
`messages.chat` beside `messages.jsonl`. This is a regenerable snapshot of loaded
history, not a full-history export or a write-back format. Updates are coalesced
for 0.5 seconds (without postponing indefinitely under continuous traffic), failed
writes are reported and retried, and normal close/quit flushes pending snapshots.
Unavailable directories are retried; local fixtures without a directory stay in
memory. Identity reset drops pending snapshots before the new identity is used.
The generated room file opens as a read-only ordinary DocView snapshot in the
chosen split; other `.chat` files remain normal editable files. Only `draft.txt`
redirects to ChatView. An already open snapshot is not a live history view.

`historyview.lua` extends WrappedView within Workbench and colors only sender
names, using structured byte spans from the projection and a deterministic sender
ID hash into eight colors chosen for the default dark theme. Collisions are
allowed; names remain the identity label. The adapter retains sender IDs separately
from display nicknames, so renaming does not change the color. Providers without
IDs fall back to their display name. Timestamp and body text use theme colors;
message bodies cannot masquerade as colored headers. No editor syntax registration
or editor core patch is required. Light/custom-theme palette tuning and desktop
visual acceptance remain pending.

The existing quit hook flushes drafts before console cleanup and asks about
pending delivery. The ChatView iteration has syntax/build checks only; automated
and runtime tests were explicitly skipped. Desktop acceptance is pending.

`workbench/readstate.lua` owns the local monotonic read watermark, mute flag and
pending received endpoints. `adapters.cooloo` loads it from the authenticated room
directory and reconstructs unread from cache pages (including beyond the display
cap) before resuming READ/FOLLOW. Selection alone never clears unread. The workspace
passes actual window focus plus active ChatView resource, then sends one aggregate
to `system.set_unread(count,attention)`. Native code renders the Windows taskbar
overlay/macOS Dock badge and uses SDL flash; it owns no messaging state. Cached
history and own/filtered SENT messages never request attention. The small local
state file uses the existing synchronous atomic writer, like drafts; JSONL scans
and appends remain on the cache worker. `read-state.json` contains canonical
`{"version":1,"read_offset":N}`; mute lives in `read-state.json.local` and is not
uploaded. Only JSON read-state is supported; old three-line `read-state` files
are ignored and are not migrated. Text content at the JSON path is rejected.
Missing files baseline the existing cache once; malformed/unreadable files stop
that stream with a visible error. Write failure does not advance the watermark.
The adapter uses a dedicated Native file connection, round-robin GET/merge/CAS,
and client-side max; conflicts and uncertain writes retry by GET. Shared watermarks
never advance download cursors. Unknown-command servers retain local-only behavior
until reconnect. See server `SYNC_FILES.md` for the opaque file wire contract.
Private `scripts/` and singular `config/` folders now sync in the same effective
identity, never across room members. Folder sessions use complete LIST + exact-byte
persistent baselines (`.cooloo-sync/`), chunked transfers up to 1 MiB, CAS and durable
tombstones. Conflicting local edits are retained under `.cooloo-conflicts/`; incoming
scripts/config are not executed or activated. `configs/` is not automatically migrated.
Filesystem reconciliation is synchronous with depth/entry/file-size caps; larger
workspace responsiveness still needs desktop benchmarking. Future room-owner
`server-config/server-scripts` deployment/runtime is deliberately separate and absent.
New clients query STREAM before loading history. Epoch changes archive/reset message
cache on the worker and reset the read watermark, while shared JSON v2 is namespaced
by generation (`self/read/<generation>/read-state.json`). First upgrade binds existing
local state; legacy servers retain old behavior. After restoring history, operators
must rotate epochs offline before clients reconnect; arbitrary live history edits
are unsupported. Concurrent processes using the same cache directory are unsupported.
Client release binaries must be rebuilt before these source features reach desktops.

Workspace and console plugins install their own commands and lifecycle handlers;
the full composition only selects dependencies and schedules them. Virtual/read-only
Doc and wrapped View remain editor mechanisms, not message-specific types.
Message projections use stable message IDs and logical-line anchors. GUI chat
uses local time by default, while headless rendering stays on UTC. CLI file
IDs use byte endpoints; source revisions are input byte lengths (not content hashes).
Projection is not a write-back format. Console session state has no Doc dependency;
only the plugin creates input/output documents. Third-party Lua editor plugins
are loaded only by text's explicit composition policy; no hot-unload contract
or OS sandbox is introduced.

## Chat settings

Under `<config-root>/cache/<server-fingerprint>/<effective-identity>/`, each
chat evaluates Identity `settings.lua`, Room `rooms/<id>/settings.lua`, then
Identity and Room `settings.local.lua` in that order. The CLI, legacy root
settings file, arbitrary file browser bindings and synced `config/` and `scripts/`
folders do not participate. See [examples and upgrade steps](../README.md#chat-settings).

The GUI polls the Native File API with `AS` and the `self` scope. Fixed paths
`settings.lua` and `rooms/<id>/settings.lua` use FREAD and revision-checked
FBEGIN/FCHUNK/FCOMMIT or FDELETE. No directory listing is needed for these
known paths. Only the effective identity's other devices receive them. This
includes mirror logins using that identity. The adapter rotates through eligible
cached conversations, interleaving settings with read-state and folder sessions.
Sync is eventual; it requires a server supporting the chunked file commands.

Each scope stores an exact-byte baseline in `.cooloo-sync/`. The client skips a
file with unsaved edits. Clean editor views refresh on download or deletion.
Divergent changes preserve the working copy and save the incoming revision or
deletion notice under `.cooloo-conflicts/` **without activating it**. Review the
versions, edit and save a merged working copy if desired, then select Keep local
or Keep remote. The next poll checks both the chosen revision and local bytes;
a changed conflict requires a new decision. Keeping remote archives a displaced
local edit. Never put secrets in synchronized settings.

- `room.id` is the destination ID. `room.name` is the listed nickname or ID;
  `room.kind` is nil until metadata arrives. A changed nickname or kind triggers
  re-evaluation. Treat these values as data, not code.
- Each environment provides read-only room fields, mutable `settings`, basic
  iteration, conversion and assertion functions, `math` (without random state),
  `string`, `table`, `utf8` and `os.date/time/difftime`. No `require`, file,
  network or process API is supplied to settings scripts. The GUI evaluates text
  only in a separate Lua state (4 MiB allocator budget, 100,000 Lua instructions
  per evaluation or custom timestamp). This is not OS isolation or a wall-clock
  timeout on native functions. Trust the server and devices using this identity.
- `settings.chat.time_format` is an `os.date` format without a leading `!`.
  `custom_time(ts, format)` must return a nonempty single-line UTF-8 label
  (max 256 bytes). Keep it fast and deterministic: it runs per message, and
  selecting Custom tests it with the current timestamp before saving.
- Missing files inherit silently. A failed reload keeps the last good settings;
  first load falls back to the longest valid layer prefix or defaults. A failing time
  formatter reports once and falls back to local `%H:%M` until re-evaluation.
  A malformed managed block or failed write prevents the command from applying.

## Vendor provenance

For vendor provenance see `vendor/lite/README.md` and LICENSE. Lua core is based
on rxi/lite, not Lite XL. The 16 default plugins and Lite-style Lua extension
model are supported as described in EDITOR.md; arbitrary native/third-party
plugin compatibility is not promised.
