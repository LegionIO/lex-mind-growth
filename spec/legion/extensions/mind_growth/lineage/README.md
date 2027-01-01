# Mind Growth lineage ledger

The lineage support code lives under `Legion::Extensions::MindGrowth::Lineage`.
It writes caller-provided paths as append-only UTF-8 JSONL; it does not hardcode
an evidence directory or copy agent data.

## Record schema (version 1)

Each JSONL record has these fields:

| Field | JSON type | Required value |
| --- | --- | --- |
| `schema_version` | integer | `1` |
| `generation_id` | string | Generation identifier, for example `G0`, `G1`, or `G2` |
| `parent_generation_id` | string or `null` | Immediately preceding record's `generation_id`; `null` for first record |
| `base_snapshot_digest` | string | Lowercase 64-character SHA-256 hex digest of the base snapshot |
| `selection_ref` | string | Durable path/URI for selection evidence |
| `approval_ref` | string | Durable path/URI for independent approval evidence |
| `restart_proof_ref` | string | Durable path/URI for invocation-after-restart proof |
| `rollback_target` | string | Durable path/URI or digest identifying the rollback target |
| `actor` | string | Runtime outcome-handler identity, not an agent identity |
| `appended_at` | string | RFC 3339 UTC timestamp |
| `prev_record_hash` | string or `null` | SHA-256 hash of the preceding record, or `null` for first |
| `record_hash` | string | Lowercase 64-character SHA-256 hex digest of this record |

`record_hash` is `Digest::SHA256.hexdigest(canonical_json)`, where canonical
JSON contains every field except `record_hash`, converts keys to strings, sorts
keys lexicographically, and uses Ruby `JSON.generate`. `prev_record_hash` is the
previous stored `record_hash`.

## API

```ruby
ledger = Legion::Extensions::MindGrowth::Lineage::Ledger.new(path: path)
ledger.append_record(
  generation_id: 'G1',
  parent_generation_id: 'G0',
  base_snapshot_digest: snapshot_sha256,
  selection_ref: selection_ref,
  approval_ref: approval_ref,
  restart_proof_ref: restart_proof_ref,
  rollback_target: rollback_target,
  actor: 'growth-outcome-handler'
)
```

`append_record` takes keyword arguments, returns the generated `record_hash`,
and appends exactly one line after enforcing the parent chain. `ledger.read`
returns `Array<Hash>` with symbol keys. `ledger.validate!` returns `:ok` or
raises `ChainIntegrityError` with `#reason` set to `:hash_mismatch`,
`:hash_link_mismatch`, `:parent_mismatch`, `:duplicate_generation`, or
`:malformed_record`.
