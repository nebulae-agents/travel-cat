# AgentX platform tools and approvals

## Supported scope

Sandboxed Pi supports exactly `read_file(path)` and `write_file(path,text)` through the trusted host. Native HTTP remains text-only. Tools do not expose shell, arbitrary HTTP, credentials, package installation, or external registrations. Runtime dependencies are fixed host-selected assets. Tool-mode Pi has **no direct application file grants**; it can connect only to its exact run gateway loopback port. The host applies current M4 grants at request and execution time.

## Protocol and bounds

- Paths are application-relative under `state/`, `artifacts/`, or `payload/`; `AppFileAccess` maps them under `apps/<appID>/` and enforces no-follow traversal and single-link regular files. `payload/` is read-only. `..`, `.`, empty components, absolute paths, backslashes, colon, control/format characters and non-NFC UTF-8 spellings are rejected rather than silently normalized.
- Each tool argument is a strict string-only JSON object with exactly `path`, or exactly `path` and `text`. Duplicate and unknown keys are rejected, including escaped duplicate keys. Input JSON is at most 131,072 bytes; read and write text is at most 65,536 UTF-8 bytes. Text bytes are preserved.
- Canonical arguments are UTF-8 JSON with sorted keys and unescaped slashes. The binding hash is SHA-256 of `agentx-tool-v1\n`, tool name, `\n`, and canonical argument bytes. Paths require byte-equal NFC; write contents are not Unicode-normalized.
- The host rebuilds provider tool definitions; child-provided schemas never reach the provider. SSE buffers a single tool call until a valid finish, validates its ID/name/arguments, and rejects raw or JSON-escaped provider credential reflection.
- A run permits at most eight model submissions and seven tool calls, with only one pending tool at a time. Each accepted model submission consumes and rotates its random model capability. A separate tool capability can submit/check only the exact host-observed call and arguments. It cannot approve. No next model request is accepted while the previous tool is pending.
- The tool-mode run has a 300-second total deadline. Each upstream HTTP model call retains its configured timeout. Each approval expires at the earlier of 120 seconds after creation or the run deadline. Plain text runs retain their existing timeout.
- Each model turn has an independent billing ID and durable budget reservation; usage is settled per turn and accumulated for the owning request. Workflow steps retain separate request IDs. Missing/untrusted usage continues holding the corresponding reservation.

## Approval and event contract

Every approval binds a random ID, app ID, run ID, tool, canonical argument hash, normalized path, text byte count, content SHA-256, creation and expiry. Private approval storage can retain the full write preview while pending/approved. Generic events never retain write/read content, credentials, or child tokens. Terminal states remove previews.

States are `pending`, `approved`, `denied`, `expired`, and `consumed`. A write requires an authenticated platform decision. Reads require current grants and durable permission events but no human decision. An approved record is durably consumed before file access. Its initial outcome is `uncertain_reconciliation_required`; only a durable result changes that outcome to `completed`. A consumed record is never executable again, including after restart.

The manager ledger is `manager/tool-approvals-v1.json`. App tool event journals live under `apps/<appID>/events/tool-events-v1.json`, containing only attributable event metadata. App event projection and manager commit must agree before a later operation can execute. A partially committed transaction fails closed across store instances and restarts, requiring reconciliation; it is not silently replayed. The file broker fsyncs new file contents and the parent directory after rename.

Stopping a run fences the gateway synchronously before acknowledging cancellation. Termination, cancellation, expiry and startup recovery invalidate unused approvals. Current grants are checked again immediately before consumption, with no suspension before side effects. A post-effect persistence failure reports uncertainty and never blindly retries.

## Platform access

The platform Inbox displays the tool, run, escaped path, byte count, content digest, argument hash, expiry and full scrollable escaped text preview. Approve is single-use; denial/expiry/replay cannot be changed into approval. Displayed model text is plain text, never interpreted as Markdown or HTML.

Authenticated owner endpoints:

- `GET /v1/apps/<app>/approvals`
- `POST /v1/apps/<app>/approvals/<id>/decide`, body `{"decision":"approve|deny","hash":"<displayed hash>"}`

These use the desktop owner endpoint credential. Pi receives neither that credential nor access to its endpoint file. Controller-hosted and desktop-managed tools share the same approval storage and Inbox.

```sh
Scripts/agentx --root /path/to/private/root approval list --app alpha
Scripts/agentx --root /path/to/private/root approval approve --app alpha --approval ID --hash HASH
Scripts/agentx --root /path/to/private/root approval deny --app alpha --approval ID --hash HASH
```

The CLI escapes non-ASCII/control characters in JSON output. Listing does not approve anything. Decisions must include the exact displayed argument hash.

## Verification boundary

`Scripts/run-agentx-tools-approvals-acceptance.py` uses a temporary `.app`, isolated root, installed Node/Pi dependencies read-only, and a local simulated model. It checks automatic permitted reads with exact returned text, pending-with-zero-write, explicit owner CLI approval, one execution, exact write receipt, final model answer, cumulative usage, hostile direct writes receiving OS permission errors, callback tamper/cross-app/replay, forged owner authorization, links, cancellation, restart and real approval expiry. `--skip-expiry` is for development diagnosis only and cannot establish complete acceptance.

No real supplier, formal installation, production data migration, keychain export, or public merge is part of this verification. Swift/Node tests, isolated end-to-end acceptance, visual Inbox acceptance and publication remain separate claims.

## Local verification, 2026-11-27

- The complete isolated acceptance passed with expiry enabled: three temporary desktop starts and fourteen loopback simulated-model requests. Both read and write continuations validate the exact tool result. App permission/approval/consumption/result ordering was checked, including one durable consumption per successful tool.
- AgentX regression: XCTest 361 passed and 4 conditionally skipped; Swift Testing 62 passed and 4 conditionally skipped; zero failures. Skips are not counted as acceptance.
- The mandatory M4 gate passed all 36 tests (13 XCTest and 23 Swift Testing), with no skips: the prior 35 tests plus the new cumulative tool-usage test.
- Pi runner: 12 passed. Owner CLI: 4 passed. AgentXAppSDK: 14 passed.
- Path and preview regressions first reproduced the omitted C1 controls, then passed after using Unicode control/format categories. Write body bytes remain unchanged.
- Specification and independent code reviews found no remaining blocking issue. This is local automated acceptance, not visual Inbox interaction acceptance, a production migration, installation, real-provider verification, or remote publication.
