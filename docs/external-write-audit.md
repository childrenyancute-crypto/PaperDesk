# PaperDesk external-write audit

This audit covers persistent writes by connected clients in PaperDesk 1.0.0.
The tool schemas and reader checks define the current contract. The comparison
below records how the fixed forms evolved.

## Transport-owned fields

An MCP helper never trusts these values from model tool arguments. The stdio
server overwrites them before the request reaches the reader
(`Sources/PaperDeskMCP/main.swift`, `invokeReader`):

| Field | Source |
| --- | --- |
| `_bound_paper_id` / `_bound_document_hash` | Command-line binding |
| `_client_name` / `_client_version` | `initialize` `clientInfo` |
| `_client_pid` | Helper process |
| `_conversation_id` | Helper session (a model cannot spoof it) |
| `_question_request` | `--question-request` for app-launched questions |

`reading_goal_turn` is a bridge-only method, not an MCP tool. Its turn id is now
taken from the `start` event even when `finish` reports a later message id, and
its archived text comes only from `type === "text"` message parts.

## MCP write tools

Definitions: `Sources/PaperDeskCore/MCPProtocol.swift`.
Handlers: `Sources/PaperDeskApp/ReaderTools.swift`.

| Tool | Required (before) | Required (after) | Side effect |
| --- | --- | --- | --- |
| `capture_reading_state` | none | none | Freezes a reading snapshot |
| `cite_passage` | `snapshot_id` + one locator | unchanged | Adds a numbered snapshot citation |
| `save_discussion` | `snapshot_id`, `question`, `answer`, `source_context_ids`, `idempotency_key` | `answer` plus the snapshot and question when they cannot be supplied by the app or an explicit turn | Archives one Q&A pair |
| `propose_reading_goal` | `snapshot_id`, `options` | unchanged | Pending goal draft |
| `replace_reading_goal_proposal` | `proposal_id`, `revision`, `options` | unchanged | Replaces a pending draft |
| `withdraw_reading_goal_proposal` | `proposal_id`, `revision` | unchanged | Withdraws a pending draft |
| `set_reading_goal` | `goal` | unchanged | Legacy reading instructions |
| `submit_note_draft` | `content`, `idempotency_key` | unchanged | Draft note for review |
| `verify_reference` | `reference_id`, `authors`, `title`, `year` | plus one authoritative identifier (`evidence_url`, `doi`, `arxiv_id`, or `url`) | Verified bibliography metadata |
| `save_extractive_summary` | `paper_id`, `document_hash`, `candidate_ids`, `idempotency_key` | unchanged | Draft extractive summary |
| `import_reference_paper` | n/a | `reference_id`, `snapshot_id`, `citation_page_index`, `citation_quote`, `goal_title`, `goal_reason`, `completion` | Imports or reuses a paper and prepares its project and reading goal |
| `validate_write` | `tool` | n/a (read-only) | Dry-run field check; no write |

## Fixed-form rules for `save_discussion`

`save_discussion` is now a single fixed form. The server fills what it can:

- `snapshot_id` defaults to the pending app question. External chats pass
  the snapshot returned by `capture_reading_state`. When the project's
  lifecycle bridge supplies a turn snapshot, pass it to capture as
  `turn_snapshot_id` to keep both paths on the same turn.
- `question` defaults to the pending question or the question attached to
  the supplied bridge snapshot. Otherwise the caller supplies it.
- `idempotency_key` defaults to the pending archive key or the turn key; if
  still absent it is derived from `snapshot_id` and `question`.
- `source_context_ids` defaults to `[]`.
- `previous_discussion_id` and `conversation_id` continue to be resolved from
  the transport, the turn, or the previous answer.
- `citations` still accepts the legacy `{context_id,label}` entries. A new
  `citation_anchors` array accepts the same locators as `cite_passage`
  (`selection_context_id`, or `page_index` + `quote`/`region`). The server
  resolves them, assigns footnote numbers, and renumbers `⟦n⟧` in the answer.
  Anchor `i` may be written as `⟦i⟧` before the call; the server corrects the
  number and reports a warning if the first-occurrence order differs.
- Reference marks and the archived answer commit together. Ambiguous or unknown
  markers stay as plain text with a warning. Retrying a completed request
  returns the stored answer and citations, even if reader settings have changed.

## Fixed-form rules for other writes

- `validate_write` returns `{valid, tool, missing, unexpected, invalid}` for any
  write tool by checking its declared `inputSchema`. It performs no semantic or
  persistent change, so it is safe to call before a write.
- `verify_reference` now refuses to store "verified" metadata when no
  authoritative identifier is supplied. Callers must provide `evidence_url`,
  `doi`, `arxiv_id`, or `url`. The store API itself is unchanged, so internal
  imports and existing records are unaffected.
- Retries of note drafts preserve the original page and source anchors.
  Extractive summary requests bind their retry key to the submitted source list
  and return the current draft or reviewed note on replay.

## Reference imports

Use `import_reference_paper` only when the reader requests the cited paper.
The parent paper, frozen snapshot, permitted citation passage and bibliography
entry must agree. The optional `pdf_url` must lead to a public HTTPS PDF.
Downloading it contacts the remote host. PaperDesk limits redirects and the
download size (80 MiB). A proposed goal requires reader confirmation. See
`ReferencePDFDownload.swift` and `ReferencePaperImport.swift` in the app target.

## Reading-goal turn bridge

`Sources/PaperDeskApp/ReadingGoalTurnBridge.swift` installs a per-project
`codex` hook and an `opencode` plugin. The bridge now:

1. Captures only `type === "text"` parts. `reasoning`, `tool`, and `step`
   parts never enter an archived answer.
2. Keeps each turn's identity and completion in the library, including when
   delayed events arrive after a restart.
3. Reuses an already archived answer only when it was written for the same
   bridge turn. A repeated question has its own turn and answer.

## Invariants kept

- The explicit external question and snapshot fields remain supported.
- Paper/reference scope and version checks are unchanged.
- `cite_passage` remains available and is still the path used by goal evidence
  anchors.
- Store-level verification and import paths are unchanged.
