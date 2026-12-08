# Hosted chat sync v1

The [JSON Schema](chat-sync-v1.schema.json) describes the wire shapes; [synthetic fixtures](../tests/fixtures/chat-sync-v1.json) provide examples. The implementation is `src/lib/native-auth/chat-sync.ts`, with shared validation in `src/lib/chat-sync-contract.ts`. This capability is independent of Memory Vault sync and hosted code workspaces.

## Enablement and authority

`FUSION_CHAT_SYNC_ENABLED=true` enables `/api/native/v1/chat-sync` and advertises `chat-sync-v1` in the authenticated hosted handshake. It defaults off. Discovery advertises server support, not permission to read an account. A Mac account must separately opt in and complete browser consent. Nothing in this protocol authorizes uploading local history before that consent.

Start the existing browser PKCE flow with `scope: "chat-sync-v1"`. To retain an existing vault grant, request `scopes: ["vault-sync-v1", "chat-sync-v1"]` instead. `scope` and `scopes` are mutually exclusive. Arrays are nonempty, unique, and permit at most those two scopes together. Sharing remains a separate grant; combining `share-v1` with another scope is rejected. Existing scalar vault/share/identity flows retain their behavior. The consent page lists every requested permission; no capability is silently inherited from another session. Refresh preserves the consented set.

Send the resulting bearer on every request. The native broker revalidates the WorkOS session, original access grant, and current mutation authority, then rereads the native session so concurrent revocation wins. The owner is derived from the authenticated user exactly as in signed-in web chat: `fusion-` plus the first 32 hexadecimal characters of SHA-256 of the user ID. Requests cannot choose an owner. Identity-only, vault-only, and share-only grants cannot access this endpoint. Viewers and identities without current mutation authority are refused. Missing/revoked sessions return 401, insufficient permission returns 403, and disabled service returns 404.

Use `X-Fusion-Hosted-Protocol: 1`; omission selects v1. Unsupported versions receive 426 before a sync operation. Responses include `Cache-Control: no-store` and `Pragma: no-cache`. The existing public-ingress check still applies before the native route. The route does not bypass that check or accept browser cookies as sync authority.

## Portable records

Times are integer Unix milliseconds. Chat/message IDs are stable identifiers, not filesystem paths. Unknown fields are rejected. A revision is a server-issued opaque 64-character lowercase hexadecimal value; clients must not infer a revision from content.

- A `chat` has `chatId`, `revision`, `title`, `createdAt`, `updatedAt`, `pinned`, and `archived`. An optional `summary` includes summary text, `throughMessageId`, and `createdAt`.
- A `message` has `chatId`, `messageId`, `createdAt`, `role` (`user` or `assistant`), and `text`. Optional `status` is `completed`, `failed`, or `partial`; omission means `completed`. Browser `error` maps to `failed`, `cancelled` to `partial`; streaming is excluded. Optional portable fields are `reasoningSummary`, citation labels and HTTP(S) URLs, `toolSummaries`, and attachment `fileName`/`size` metadata. Optional `attachmentDetailsUnavailable:true` preserves a known legacy attachment whose name/size were not recorded; do not invent descriptors. Messages are immutable under their stable ID; conflicting content must be reviewed, not overwritten.
- A `tombstone` has `chatId`, `revision`, and `deletedAt`. It represents deletion of the whole chat. A stale device must not recreate that chat through an ordinary write. Undo is explicit and revision checked.

Raw provider reasoning, tool arguments/results, provider credentials, CLI state, checkpoints, private workspace descriptors, attachment bytes, and local attachment paths have no wire fields. Browser projection only exports ordinary message text and explicit safe summary metadata; active streaming messages are excluded. Citation URLs reject credentials, queries, and fragments. Attachment names are basenames, excluding separators and control characters. These structural restrictions do not scrub secrets a person has deliberately included in ordinary message text; sync is an explicit transfer of that text to the same hosted account.

## Batches and replay

`POST /api/native/v1/chat-sync` accepts JSON `{action:"batch", operationId, changes}` with 1–100 changes. No query parameters are accepted on POST. Operations are applied in request order within one database transaction; the receipt commits with the mutations. An error that aborts the transaction cannot leave a completed receipt or a partial batch.

- Create a chat with `{kind:"write", expectedRevision:null, entry:<chat>}`. The supplied chat entry has a syntactically valid revision placeholder; use the server revision returned in the result for future changes.
- Change chat metadata with `kind:"write"` and its current `expectedRevision`.
- Append a message with `{kind:"write", expectedRevision:null, entry:<message>}` after its chat exists. A non-null expected revision for a message is invalid. Exact existing content returns `unchanged`; a different message under the same ID returns a conflict.
- Delete or undo a chat with `{kind:"delete"|"undo", chatId, expectedRevision}`. Undo republishes the messages so devices that removed them can restore the chat.

Signed-in browser users on a chat-sync-enabled server receive `{undo:{threadId,revision}}` after deleting a chat. The delete dialog offers immediate Undo using `PATCH /api/chat` with `{threadId,undoRevision}`. This route rechecks current mutation authority, derives the owner from the signed-in session, and uses the same revision check and 30-day undo window as native sync. Closing the dialog dismisses its immediate recovery action; it does not remove the durable tombstone.

Results retain request order and contain identifiers, statuses, revisions and conflict codes, never a copy of message content. HTTP 409 means all changes conflicted; mixed, successful, or unchanged batches use HTTP 200. Conflicts require fetching current state and a deliberate new operation. Account ownership is checked before exposing another account's content or revision.

An `operationId` is required: a nonzero-leading 13-digit Unix millisecond timestamp, colon, and lowercase UUID v4. Persist both that ID and the exact UTF-8 request bytes before sending. Receipts bind the owner, ID, and SHA-256 of those exact bytes, including whitespace and key order. An identical replay returns the original status/result without reapplying changes. Different bytes under the same ID return 409 `operation_id_conflict`, even if the JSON means the same thing.

`GET ?operationId=<id>` returns `{operationId,status:"completed",httpStatus,result}`. A missing or foreign receipt returns 404 `operation_not_found`. A missing receipt does not prove an uncertain request cannot still commit: retry its same ID and bytes within the window. The replay window expires seven days after the operation timestamp. IDs at or beyond that age or over five minutes in the future receive 410 `operation_expired` for lookup and write. An expired uncertain operation requires reconciliation; assigning a new ID is not evidence that repeating it is safe.

## Feed and full resync

`GET /api/native/v1/chat-sync` returns `{changes:[{sequence,entry}],cursor,hasMore}`. The default page size is 50; `limit` accepts 1–100. Pass the returned opaque cursor to continue. Sequences must be contiguous within one owner. The server reconciles current durable browser chat rows into the same sync feed; imported native chats are stored in the browser's existing chat database. A foreign, malformed, or ahead cursor receives 409 `cursor_invalid` with `recovery:"full_resync"`. A missing or expired sequence receives 409 `feed_gap` with the same recovery instruction. `recovery=snapshot` may be supplied but is not required for typed gap recovery.

On full resync, request `GET ?snapshot=1&limit=50`. Continue with `snapshot=1&pageToken=<nextPageToken>`. A page contains `snapshotId`, `capturedAt`, `expiresAt`, `entries`, `hasMore`, `nextPageToken`, and `cursor`. All pages come from one immutable capture. Intermediate pages have `cursor:null`; only the final page has the captured feed cursor and `nextPageToken:null`. Later writes are followed from that cursor after the snapshot is installed.

One owner-private snapshot lease lasts 15 minutes. For local file storage, a first-page request starts background capture and returns HTTP 503 `snapshot_busy` with `error.retryAfter: 5` and `Retry-After: 5`. The client retries the same first-page request. The server returns the completed capture on retry, and replaces the previous lease only after the new capture commits. A server admits one in-flight capture per owner and up to two per process. Excess requests receive the same 503. Continuation pages and receipts read committed rows without consuming capture slots. Expired rows are reclaimed at expiry while the server is running and on the next capture after a restart. Local file storage uses asynchronous libSQL queries and bounded database and statement caches. Foreign, expired, replaced, or out-of-range continuation tokens receive 409 `snapshot_invalid`; discard incomplete staging and capture again. Stage and validate the complete inventory before replacing the local hosted inventory/cursor together. Preserve unsent local edits and resolve conflicts first. Never infer authoritative absence from an incomplete page. Tombstones survive snapshot recovery; a snapshot is not permission to clear a deletion record or recreate a deleted chat.

## Limits and validation

Requests and serialized JSON response pages are limited to 1,000,000 bytes. A complete serialized message entry, including JSON overhead, is limited to 256 KiB. Response pages may contain fewer records than requested to fit the byte bound. Oversized requests receive 413 `request_limit`; oversized submitted messages receive 413 `message_limit`; a single response record that cannot fit receives 413 `page_limit`. The storage layer also enforces message and owner limits with typed 413 errors. No successful truncated upload is returned.

The bounded owner envelope is authoritative for both web and native fixture tests (table keys are stable):

| Key | Value | Unit |
| --- | ---: | --- |
| maxTitleBytes | 1024 | UTF-8 bytes per chat title |
| maxMessageBytes | 262144 | serialized UTF-8 JSON bytes per message entry |
| maxChats | 5000 | chats, including retained tombstones |
| maxMessages | 250000 | messages, including retained deleted-message records |
| maxOwnerBytes | 536870912 | aggregate serialized UTF-8 JSON entry bytes |

Aggregate bytes sum the compact JSON encoding of each current portable record, including tombstones and retained deleted-message records, without array separators or page envelopes. Use unescaped slashes and literal Unicode (with required JSON control escapes) when measuring native entries. The server also bounds raw browser chat/message row counts before projecting them. An already larger legacy owner receives HTTP 413 `owner_limit` on feed or new snapshot capture; new writes exceeding any ceiling receive the same error and roll back the whole transaction and receipt. The error includes `actual: { chats, messages, bytes? }` and `limits: { chats: 5000, messages: 250000, bytes: 536870912 }`; `bytes` is omitted only when raw row counts reject before projection. No entries are truncated or deleted to fit. A previously captured in-envelope lease stays immutable.

Titles permit 1,024 UTF-8 bytes; summaries permit 64 KiB; a message permits at most 64 citations, 64 tool summaries, and 32 attachment descriptors. JSON Schema documents shapes and character ceilings; the application additionally checks UTF-8 round trips, serialized byte sizes, URL parsing, revision preconditions, and owner/lease/time constraints. Query parameters are strings, may not repeat, and may not combine distinct read operations.

The first reconciliation reads the owner's inventory in bounded batches. Later operations reconcile chats marked as changed by the database. A feed or write request blocked by a local capture may also receive the typed retry response. Retried writes keep the same operation ID and request bytes.

Feed history retains at least 30 days before an expired prefix can be compacted. Tombstones are durable current records and remain after old feed events expire. Retention and snapshot recovery do not silently remove unsent client edits. A deleted chat's historical receipt contains only result metadata, not its transcript.

## Development and deployment conditions

Run `npm run test:native-auth` for broker/consent regressions and `npm run test:chat-sync` for wire/store fixtures. Tests use temporary file-backed libSQL databases initialized by the installed Mastra memory store. They require no WorkOS sign-in, network service, real account, or live chat/vault. Do not substitute the application's production database or real identity for these fixtures. SQLite `:memory:` is unsuitable for this harness because the driver may change connections during a transaction.

Keep the flag off until the reviewed source, native client, and server are deployed together and actual installed acceptance is authorized and complete. The environment must already satisfy native broker/public-ingress configuration, canonical HTTPS issuer, current membership policy, and durable database requirements. Backup and rollback verification must cover the same chat database and its additive sync tables. Existing scalar sessions remain compatible with older brokers; combined sessions fail closed on rollback to an older broker and need a fresh compatible consent flow. Synthetic tests establish source behavior, not live authorization, deployment completion, Mac background lifecycle acceptance, or roadmap-gate closure.
