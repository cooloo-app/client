# CLI machine API — schema 1 (client v0.2.3)

Opt in with `cooloo --json <command>`. Existing human output and `read --raw` remain
available. This is an output adapter around the existing C Native client, not a new
server protocol or long-running RPC service. This source requires the matching
Protocol 3 server with UUIDv4 SEND and IDENTITY support. Default operations use the parent for
mirror credentials; WHOAMI remains the actual login identity.

## Invocation

Global flags must precede the command: `--json`, `--tofu`/`-y`, `--as <owner-id>`.
Bare `cooloo` prints short human help; `--help` prints full human help.
GUI-only flags are not message flags. `--gui` explicitly launches the GUI;
combining it with a command or --json is an error. `version` is local/offline.
Use argv arrays, never shell command strings; SEND stdin preserves UTF-8 bytes including
newlines (1–65536 bytes, no NUL). Machine stdin/stdout use binary mode on Windows.
COOLOO_CONFIG and COOLOO_HOST retain their ordinary meaning; no automatic registration.

Machine mode never prompts for TOFU. Unknown server -> server-untrusted, changed pin ->
server-key-changed. Explicit --tofu permits first-use trust only. AS failure terminates
without fallback. WHOAMI/register are login operations: --as with these is rejected.

## Output

UTF-8 JSONL on stdout, one event per line, every event has schema=1 and type. Strings
are JSON escaped; additive fields are allowed, consumers must ignore unknown fields.
Diagnostics only on stderr. Stream message events flush immediately. Exit 0 succeeds,
1 is runtime failure, 2 is usage failure. Errors normally have code/message; crashes,
external termination and broken output pipes may have no error event.

| Command | Events / fields |
|---|---|
| version | result: binary_version, schema_versions, capabilities |
| keygen | result: id |
| whoami [--register nickname] | result: id, nickname ("-" unregistered) |
| create nickname / avatar slot child-id nickname / mirror slot child-id nickname | result: id, nickname |
| identity | result: authenticated_id, effective_id |
| meta id | result: id, kind, owner ("-" if none), slot (integer), nickname |
| rename / room-mode / delegate / detach | result |
| send / join | sending(message_id), then result(end_offset,message_id,ts) or error |
| rooms | room(id,nickname)* then end |
| read id offset | message* then end(next_offset) |
| follow id offset | message* until failure/cancellation, no normal end |
| sent peer offset | message* then end(scan_offset), including empty matches |

Message: `{"schema":1,"type":"message","end_offset":123,"message":{"ts":1,"from":"...","to":"...","content":"...","id":"550e8400e29b41d4a716446655440000"}}`.
Error: `{"schema":1,"type":"error","code":"forbidden","message":"..."}`.
Machine history/chat/help are not supported. Use ordinary help for human documentation.

## Stable IDs and explicit retry

`send <destination> [--message-id <32-lowercase-hex-UUIDv4>] [text...]` generates
an OS-random ID if omitted. Persist a caller-supplied ID before launching CLI when
recovery across process loss is required. The nonterminal `sending` event flushes
before transmission; it is not a delivery result. Successful ACK includes original
server timestamp and actual cursor. Reuse the ID only with the same effective
identity, canonical destination and exact body. Changed content is a new send.
`id-conflict` and `duplicate-content` are explicit rejections. No automatic retry.

## Cursors and failures

READ/FOLLOW machine mode never writes metadata/message caches. FOLLOW requires an explicit
nonnegative byte cursor; ordinary human FOLLOW still resumes its local cache. Every
message retains the server's actual offset, never a JSON re-encoding approximation.
Business callers save offsets only after successful processing; no exactly-once promise.
Filtered SENT scan_offset is independent from the last matching message, and sparse data
must not enter the normal contiguous cache. Finite operations require a terminal event
AND exit 0; partial output or EOF alone is not success.

`delegate child bits` configures the parent's access **to** an ordinary child.
It no longer grants the child access to the parent. Mirrors cannot send as themselves
or receive messages; `detach` removes the relationship without deleting either account.

Server errors preserve their code. Local codes include invalid-argument, identity-missing,
identity-create-failed, server-untrusted, server-key-changed, network-error, protocol-error,
identity-selection-failed. SEND without an acknowledgement after transmission begins is
send-outcome-unknown: the server might have persisted it. Never blindly retry. SDK timeout
while sending is likewise conservatively unknown. No automatic retry/keepalive/reconnect.
Python deadlines control subprocess lifetime; the blocking native CLI itself has no new
network deadline flag. FOLLOW may close on the server idle timeout.

See python-sdk repository for subprocess API and wheel distribution. Client version alone
does not establish remote server feature support. This breaking upgrade requires
Protocol 3; old greetings and old records are rejected.
