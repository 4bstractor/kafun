# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

Kafun is an S3-compatible blob service for the homelab. **Elixir / OTP 27 / Bandit** for the HTTP front; **SQLite (WAL)** for the metadata index; the OS filesystem for the bytes themselves. The Python originals (`legacy/bucket.py`, `legacy/migrate.py`) are kept as design reference only — the live implementation is the mix project at the root.

## Layout

| File | Purpose |
| --- | --- |
| `lib/kafun/application.ex`   | Supervision tree: `Phoenix.PubSub` → `Index` → `GC` → `FolderJob` → `Copies.Maker` → S3 `Bandit` → admin `Endpoint`. Reads runtime config; gated on `:start_children?` so tests can suppress it. |
| `lib/kafun/router.ex`        | Plug.Router for the S3 wire. Dispatches POST/PUT/GET/DELETE on object paths into multipart vs object-level handlers based on query params. |
| `lib/kafun/storage.ex`       | Filesystem blob ops. Path scheme `<root>/<bucket>/<aa>/<bb>/<key>` (sha1-sharded); atomic temp+rename writes; Range parsing; multipart concat. |
| `lib/kafun/index.ex`         | SQLite behind two GenServers, a writer and a read-only reader, with prepared statements. Tables: `objects`, `buckets`, `uploads`, `parts`. Listing scanner with prefix + delimiter + paginated continuation lives here. |
| `lib/kafun/multipart.ex`     | Initiate / upload-part / complete / abort orchestration. Computes the `md5-of-md5s-N` ETag. |
| `lib/kafun/copies.ex` + `copies/maker.ex` | Thumbnails and previews: where a bucket's smaller copies live, making missing ones on request, deleting them with their image. |
| `lib/kafun/vips.ex` + `image_info.ex` | The only place that runs libvips' programs, with time and memory limits, on recognised image files. `ImageInfo` reads dimensions, camera data and embedded text names for the object page; nothing is stored. |
| `lib/kafun/restore.ex` + `rel/kafun-restore` | Bring back deleted objects from a ZFS snapshot. The script runs on the host, copies what is needed into `<root>/.restore/`, and has kafun compare and put back; the moduledoc explains the split. Never overwrites. Run the script itself in a container when changing it: ExUnit covers only the Elixir half. |
| `lib/kafun/gc.ex`            | Janitor and its lock. Hourly: abandoned uploads and orphan part dirs. Daily: starts the sweep. Caches its last-run summary for the admin Status page. Emits `[:kafun, :gc, :run]` and `[:kafun, :gc, :sweep]`. |
| `lib/kafun/gc/sweep.ex`      | The daily walk of the whole blob tree: files with no index row, leftover tmps, empty folders. Read its moduledoc before changing what it may delete. |
| `lib/kafun/folder_job.ex`    | Whole-folder move and delete for the admin UI: plan, then run it in the background, one job at a time. Its moduledoc explains the ordering that makes it safe to crash at any point; read it before touching anything that renames or unlinks blobs. |
| `lib/kafun/auth.ex`          | The central inbound-auth gate. `authorize/2` (per-bucket, action-tier) and `authorize_service/2` (ListAllMyBuckets, CreateBucket). Real SigV4 verification + grant lookup + anonymous public-read fallthrough. (Legacy `access_key/1`/`allowed?/1`/`disabled?/0` removed on the pre_publish_polish branch.) |
| `lib/kafun/vault.ex`         | Encryption at rest for `access_keys.secret`. AES-256-GCM, data key derived from `KAFUN_MASTER_KEY`, stored as `enc:v1:<base64>`. Plaintext passthrough when disabled; boot sweeps plaintext rows via `Index.encrypt_plaintext_secrets/0`; rotation via `Vault.rekey/1` (rpc). Fails closed. |
| `lib/kafun/auth/sigv4.ex`    | AWS SigV4. `sign/4` (migrator), `presign/3` (admin UI share links + previews), `verify/2` (inbound gate). Both the header form and the querystring/presigned form are fully verified, including the `X-Amz-Expires` window. |
| `lib/kafun/object_headers.ex` | The standard headers stored with an object (`Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires`): the name list, and `collect/1`, which picks them from a request and strips `aws-chunked` from `Content-Encoding`. |
| `lib/kafun/s3_xml.ex`        | iolist XML builders for every S3 response shape we emit + Saxy parser for the CompleteMultipartUpload and Multi-Object Delete bodies. |
| `lib/kafun/admin/`           | Phoenix admin UI. `Endpoint`/`Router`/`Layouts` + `Accounts`/`Auth`/`SessionController`/`SessionHTML` (login) + `Signing` (presigned links) plus seven LiveViews: `BucketsLive` (index with public-read badges + create/delete), `BucketLive` (paginated browser, prefix nav, drag-and-drop upload, per-row delete, embedded permissions panel), `ObjectLive` (preview + meta view/edit, rename, delete, share link), `UploadsLive` (in-flight multiparts + abort), `StatusLive` (GC + telemetry counters), `KeysLive` (access-key generate/revoke/edit/rotate), `UsersLive` (admin login accounts). Bound to `KAFUN_ADMIN_PORT` (default 8334). |
| `lib/kafun/backup.ex`        | `Kafun.Backup.run/0` — wraps `Index.backup_to/1` (`VACUUM INTO`) with a default `/var/backups/kafun/kafun-<ts>.db` path. Cron-friendly via the release's `rpc` command. No longer the headline backup path — `DEPLOY.md` §4 leads with filesystem snapshots (ZFS/sanoid) and a host-side `VACUUM INTO` + rsync procedure for non-ZFS; this helper is the in-container fallback. |
| `lib/kafun/migrate.ex`       | Pull migrator. Speaks S3 (Req + `Kafun.Auth.SigV4`) against any source endpoint, idempotently copies into the local kafun. `mix kafun.migrate` is the CLI entry point. |
| `lib/mix/tasks/kafun.migrate.ex` | `mix kafun.migrate --src ... --bucket ...` — ergonomic CLI wrapper around `Kafun.Migrate.run/4`. |
| `lib/mix/tasks/kafun.admin_user.ex` | `mix kafun.admin_user list|create|passwd|delete` — admin-UI accounts from the CLI. The way back in when locked out of the UI; in a release use `kafun rpc 'Kafun.Admin.Accounts.put_user(...)'` instead. |
| `rel/`                       | Deploy artifacts: `kafun.env.example` env template (Docker-first; bind-mounts `/sanzu/objects` into `/data`). `sv/kafun/run` + `sv/kafun/log/run` runit tree kept as an "Alternative: bare metal" path documented in `DEPLOY.md`. |
| `.gitea/workflows/` + `.github/workflows/` | Split CI/release: the `.gitea/` copies run on Gitea Actions and publish to giyouden (`artifacts.harvelab.com`); the `.github/` copies run on GitHub Actions and publish to `ghcr.io`. Gitea only falls back to `.github/workflows/` when `.gitea/workflows/` is absent, so both remotes share one branch. A `v*` tag pushed to both remotes publishes both images. |
| `Dockerfile` + `.dockerignore` | Multi-stage Alpine build: `elixir:1.18-otp-27-alpine` builder forces `ELIXIR_MAKE_FORCE_BUILD=true` for the exqlite NIF; `alpine:3.22` runtime carries just the C runtime libs the BEAM needs. **Pin the runtime tag to whatever Alpine the builder is on** — OpenSSL ABI drift is the bug we hit. |
| `config/runtime.exs`         | Env-var ingest. Hardened: prod requires a stable `KAFUN_ADMIN_SECRET`; dev/test fall back to a per-boot value. ACL-related runtime knobs are conditional on env-var presence so `config/test.exs` can override safely. |
| `DEPLOY.md`                  | Production deployment runbook — Docker compose first, NPM upstream, backup cron, rollback, runit/openrc alternative paths. |

## Run

```
mix deps.get
mix test
KAFUN_ROOT=/sanzu/objects KAFUN_KEYS=key1:secret1,key2:secret2 mix run --no-halt
```

Single-test run: `mix test test/kafun_test.exs:LINE` or `mix test --only describe:"Index round-trip"`.

For prod deployment see `DEPLOY.md`. The release build is `MIX_ENV=prod mix release`; the systemd unit and env template live under `rel/`. The release bundles ERTS so the target host needs no Elixir/Erlang.

## Configuration

| Env var                       | Default                | Notes |
| ----------------------------- | ---------------------- | ----- |
| `KAFUN_ROOT`                  | `${tmp}/kafun` in dev  | Required in prod. Blob root + default DB location. |
| `KAFUN_DB`                    | `<root>/index.db`      | SQLite metadata file. |
| `KAFUN_HOST` / `KAFUN_PORT`   | `0.0.0.0` / `8333`     | |
| `KAFUN_KEYS`                  | *(empty)*              | Comma-separated `id:secret` pairs. On first boot each lands in `access_keys` with a global `*` admin grant. Only the first colon separates, so a secret may contain them. A **bare id is refused** with a startup error — it used to create an empty-secret key that skipped verification, which made the id itself the credential. Existing ids are left untouched: a rotated secret, a narrowed grant, or a revocation all survive a restart. |
| `KAFUN_AUTH_DISABLED`         | `false`                | Operator escape hatch. `true` short-circuits `Auth.authorize/2` to `:ok`. `config/test.exs` sets this for unsigned-conn tests; flip in prod for recovery scenarios (locked out of admin, rotated cookie, etc.). |
| `KAFUN_BOOTSTRAP_BUCKETS`     | *(empty)*              | Comma-separated bucket names. On boot, each gets `Index.ensure_bucket/1` + `mkdir_p`. Idempotent. |
| `KAFUN_LOG_LEVEL`             | `info`                 | |
| `KAFUN_GC_INTERVAL_SEC`       | `3600`                 | How often abandoned uploads are cleaned up. `0` disables all scheduled GC, the daily sweep included. |
| `KAFUN_GC_SWEEP_AT`           | `04:00`                | When the daily full sweep runs, `HH:MM` **UTC**, or `off`. |
| `KAFUN_GC_ABANDON_AFTER_SEC`  | `86400`                | Multipart uploads older than this get aborted. |
| `KAFUN_GC_BLOB_GRACE_SEC`     | `3600`                 | Orphan blobs / `.tmp.*` older than this get GC'd. |
| `KAFUN_ADMIN_HOST` / `KAFUN_ADMIN_PORT` | `0.0.0.0` / `8334` | Phoenix admin UI bind. |
| `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` | `admin` / *(empty)* | Legacy shared credential, still accepted at the login form. Preferred model: an account on `/users`. |
| `KAFUN_ADMIN_BOOTSTRAP_USER` / `KAFUN_ADMIN_BOOTSTRAP_PASSWORD` | *(empty)* | Seeds the first `admin_users` row on boot. **Only when the table is empty** — so leaving them in a compose file never resets a password set in the UI. |
| `KAFUN_ADMIN_SESSION_DAYS`    | `30`                   | Lifetime of a "stay signed in" admin session. The cookie is signed for 400 days; the real deadline is an `expires_at` sealed into the session and checked server-side on every request, so lowering this takes effect for every login after the change. Unchecking "stay signed in" gives 12 hours instead. |
| `KAFUN_MASTER_KEY`            | *(empty = plaintext)*  | Enables `Kafun.Vault` encryption at rest for `access_keys.secret`. Existing plaintext rows are encrypted on next boot. Rotate: `kafun rpc 'Kafun.Vault.rekey("old")'`. |
| `KAFUN_ADMIN_SECRET`          | *(generated per boot)* | 64+ byte session signing key. Set to keep sessions across restarts. **Required in prod.** |
| `KAFUN_ADMIN_ALLOWED_ORIGINS` | *(empty = no check)*   | Comma-separated CORS origins for the LiveView websocket. Empty disables origin checking — appropriate for trusted LAN behind NPM. Set explicitly to lock down (e.g. `https://kafun.harvelab.com,http://yomi:8334`). |
| `KAFUN_PUBLIC_S3_URL`         | *(empty = falls back to KAFUN_HOST:KAFUN_PORT)* | Externally reachable URL of the S3 surface. The admin's image-preview `<img src=…>` uses this base so the browser can fetch images from a different machine than the admin UI. |
| `KAFUN_ADMIN_MAX_UPLOAD_MB`   | `256`                  | Per-file cap for the admin UI drag-and-drop upload. Browser-side rejects files larger than this. |
| `KAFUN_ADMIN_MAX_UPLOAD_FILES` | `50`                  | Per-wave size for the admin upload (LiveView `max_entries`). The `BatchedUpload` JS hook (root layout) queues any size of selection client-side and feeds it in waves of this many; the server pushes `upload-wave-done` when a wave drains, and skipped files (conflict/invalid/too-large/over-cap) accumulate in the `upload_report` assign rendered as a skipped-files list. The `validate` handler still auto-cancels errored + surplus entries — LV's `:too_many_files` is a config-level error invisible on entry rows, so without the cancel they'd sit at 0% forever (the no-JS safety net). |

## Architecture notes

**Two-tier storage.** Bytes live at `<root>/<bucket>/<aa>/<bb>/<key>` (sha1-sharded, two-level fanout). Metadata lives in `<root>/index.db` keyed by `(bucket, key) WITHOUT ROWID`. Listings hit the index — never the filesystem. The two stores can drift if a crash lands between blob `rename(2)` and SQL commit; the GC's third pass reconciles by walking the blob tree and deleting unreferenced files older than the grace window. **Don't try to make the two stores transactional** — the value isn't worth the complexity.

**Streaming PUT.** `Storage.stream_put/4` and `stream_part_put/4` share an inner `stream_to_disk/2` helper: open `<final>.tmp.<rand>`, drain `Plug.Conn.read_body` in 64 KiB chunks, hash MD5 inline, then `:file.rename` to publish. ETag is the canonical S3 single-part value (hex MD5). Multi-GB PUTs never materialize in memory.

**aws-chunked unwrap.** Modern boto3 (≥1.36) and aws-cli send PUT bodies as `Content-Encoding: aws-chunked` with `x-amz-content-sha256: STREAMING-…` and an optional CRC32 trailer. The wire body is `<hex-size>[;chunk-signature=…]\r\n<data>\r\n` repeated, terminated by `0\r\n[trailers]\r\n`. `Storage.aws_chunked?/1` detects this from headers, and `Storage.consume_chunked/6` is a streaming state machine (`:size_line | {:data, n} | :data_crlf | :trailer`) that reads the wire body in 64 KiB pulls, writes only the data segments to disk, and discards extensions and trailers. ETag is computed over the unwrapped bytes. The same unwrap covers `stream_put` and `stream_part_put` because both go through `stream_to_disk`. Without this, every byte of chunk overhead lands in the stored object — a silent +N corruption.

**Listing.** Prefix queries are converted to a half-open byte range via `Index.upper_bound/1` (rightmost-non-`0xFF` byte +1, carrying through trailing `0xFF`s). Delimiter / common-prefixes is implemented as a multi-page scanner in `Index.scan_loop/11`: classify each row as `:content` or `{:cp, prefix}`; when emitting a CP, set `in_cp` to skip subsequent rows starting with it, and the next-page lower bound becomes `upper_bound(cp)` so a re-query naturally jumps the whole subtree. Cursors are `>=` (inclusive) — the continuation token is `Base.url_encode64(lower_bound)`. `start-after` from S3 callers maps to `key <> <<0>>` so we keep one SQL shape. After hitting `max_keys`, a 1-row peek confirms whether truncation is real (avoids the trailing-empty-page footgun). When clients pass both `continuation-token` and `start-after`, CT wins (S3 spec). `encoding-type=url` is echoed in the response and URL-encodes `<Key>`, `<Prefix>`, `<Delimiter>`, and `<CommonPrefixes>`, keeping only unreserved characters and `/` literal. botocore sets `encoding-type=url` itself and decodes with `unquote_plus`, so anything reserved left bare is misread; until v0.6.3 `URI.encode/1` left `+` bare and boto3 listed `a+b` as `a b` (tame #3263). Test listings by decoding the way botocore does (`URI.decode_www_form/1`), not by asserting our encoder's output. `fetch-owner=true` emits a fixed `<Owner><ID>kafun</ID><DisplayName>kafun</DisplayName></Owner>` block on `<Contents>` (we don't model per-object ownership).

**Multipart.** `POST /:bucket/:key?uploads` initiates and returns an opaque `UploadId` (18 random bytes, url-safe base64). `PUT /:bucket/:key?partNumber=N&uploadId=…` streams the part to `<root>/.uploads/<id>/<n>` with the same temp+rename dance. `POST /:bucket/:key?uploadId=…` parses the client-supplied parts list (Saxy `SimpleForm.parse_string`), validates each `(partNumber, etag)` against what we recorded, concatenates in client-supplied order into the final blob, and writes the index entry. Final ETag is `md5(decode_hex(part1) || …)` plus `-N`. The two stores are ordered: index commit happens *after* the rename, so a crash mid-Complete leaves an orphan blob and orphan upload row but never a half-installed index entry. Cleanup is the GC's job, not the request path's. Multipart listing (`?uploads`, `?uploadId=…`) is paginated by `(key, upload_id)` and `partNumber` markers respectively.

**Server-side copy.** `PUT` with `x-amz-copy-source: /srcBucket/srcKey` triggers `Storage.copy_blob/5` — a `:file.copy/3` between the sharded paths under the same temp+rename discipline. The destination inherits the source's ETag and content-type from the index (bytes are identical, no rehash). `UploadPartCopy` (the same header on a part-PUT) goes through `Storage.copy_part/6`, which honours `x-amz-copy-source-range: bytes=A-B` by `:file.position/2`-seeking the source FD before streaming exactly that window into the part slot, computing MD5 inline. Source paths in the header may be URL-encoded and may carry a `?versionId=…` suffix (we strip it — versioning is out of scope). Both flavours surface `NoSuchKey`/`NoSuchBucket`/`NoSuchUpload` per S3 semantics; mid-route races (index says yes, blob already gone) also fall through to `NoSuchKey`.

**Multi-Object Delete.** `POST /:bucket?delete` with a `<Delete><Object><Key>…</Key></Object>…[<Quiet>true</Quiet>]</Delete>` body (Saxy parsed via `S3XML.parse_delete_body/1`). Up to 1000 keys per request; body capped at 1 MiB. Each key is run through `Storage.valid_key?/1` and reported as either `<Deleted>` (always idempotent — deleting a non-existent key is a no-op success) or `<Error Code="InvalidKey">`. Quiet mode suppresses `<Deleted>` blocks but always emits `<Error>`. Status is always 200 even on per-key errors; clients dispatch on the response body. Telemetry: `[:kafun, :delete_objects, :stop]` with `:count`, `:deleted`, `:errors`, `:duration`.

**Bucket existence gating.** `Index.bucket_exists?/1` is a prepared `SELECT 1 FROM buckets WHERE name = ? LIMIT 1` and runs in `with_object/5`, the bucket-level `GET`, the bucket-level `POST ?delete`, and `HEAD /:bucket`. Operations against a never-created bucket return `404 NoSuchBucket` instead of silently empty results or auto-creating. CreateBucket (`PUT /:bucket`) is the only path that still calls `Index.ensure_bucket/1`. Note: `Index.put/8` *also* still calls `ensure_bucket_inline` — that's intentional so direct API callers in tests work, but the router always passes through the existence guard before reaching it. **DeleteBucket** (`DELETE /:bucket`) is gated by `Index.delete_bucket/1`, which checks `bucket_has_objects` (a separate prepared statement) before issuing the row delete and returns `:not_empty` for the `BucketNotEmpty` 409. The router additionally calls `File.rmdir/1` on the bucket subdir after a successful index delete — we let it fail silently because in some test scenarios the dir was never created.

**Bucket sub-resources.** `GET /:bucket?location|acl|versioning` return minimal stubs (`us-east-1`, single FULL_CONTROL grant to a fixed `kafun` owner, empty versioning config). `?policy|cors|lifecycle|tagging` return their proper `NoSuchBucketPolicy`/`NoSuchCORSConfiguration`/`NoSuchLifecycleConfiguration`/`NoSuchTagSet` 404 error codes — boto3 expects these specific codes and silently treats them as "feature not configured." Without these branches, ListObjectsV2 would fire instead and clients would get a list of objects when they asked for a config document.

**Request id.** `:stamp_request` plug is the second plug in the pipeline (right after `Plug.Logger`). Each request gets a `:crypto.strong_rand_bytes(8)` upper-hex id assigned to `conn.assigns[:request_id]` and emitted as `x-amz-request-id` on every response. The same id is carried into `<RequestId>` and `<HostId>` of error XML bodies (we don't differentiate the two; real S3 has two distinct values for AWS-internal tracing, irrelevant here). The `error/4` helper detects `conn.method == "HEAD"` and emits empty body + `x-amz-error-code: <Code>` header instead of the XML body — HEAD has no body to carry the code, so the header is the only signal.

**Index concurrency.** Two processes, each with its own SQLite connection, both running `Kafun.Index` under a small supervisor: the writer (`Kafun.Index`) makes every change in order, and the reader (`Kafun.Index.Reader`, read-only) answers everything else. WAL lets reads proceed while a write is stuck. Until v0.13.1 one process did both with a 5 s call limit, so a disk stall turned every request into a 500 and lost uploads (tame #3527: ZFS took 181 s to sync while large models were being pulled onto the same pool). Rules to keep:
- **A write is acknowledged only after it commits.** Queued writes wait in memory for up to 5 minutes (`@timeout`). Don't answer sooner: a crash would then lose data the client was told is safe.
- **The reader can't see a write that is still queued.** Before deleting or overwriting something because a row is missing, use `Index.get_after_writes/2` or `get_upload_after_writes/1`. GC, conditional PUT and the admin UI's upload and rename clash checks do; with a plain `get`, a stall could make GC delete a live blob.
- `last_used_at` is written at most once a minute per key, because every authenticated request touches it.

`test/index_stall_test.exs` covers these, except the two admin UI checks, by suspending the writer. If reads become the bottleneck, add more readers. Two indexes were added beyond the implicit PKs: `uploads(bucket, key, upload_id)` for ListMultipartUploads and `uploads(initiated_at)` for the GC abandoned-upload query. Idempotent `ALTER TABLE` migrations run in `Index.init/1` for legacy DBs: `parts.mtime`, `objects.meta`, `uploads.meta`, `buckets.public_read`, `access_keys.admin_ui`, `objects.headers`, `uploads.headers`, `buckets.default_cache_control`, `buckets.thumb_pattern`, `buckets.preview_pattern`, `buckets.make_copies`. The ACL tables (`access_keys`, `bucket_grants`) are `CREATE TABLE IF NOT EXISTS` so they materialize on first boot without a separate migration step.

**User metadata.** `x-amz-meta-*` headers on PUT, CopyObject, and InitiateMultipartUpload are collected into a `%{name => value}` map by `Router.collect_user_meta/1`, JSON-encoded via OTP 27's built-in `:json` module, and stored in `objects.meta` (or `uploads.meta` until Complete promotes it). On GET/HEAD, `Router.put_user_meta/2` walks the decoded map and emits each entry as `x-amz-meta-<name>: <value>`. CopyObject follows `x-amz-metadata-directive`: COPY (the default) carries source metadata to the destination; REPLACE takes the request's, and what the request omits is gone. Multipart uploads stash meta at Initiate, read it from the `uploads` row at Complete, and pass it to `Index.put`.

**Stored standard headers.** `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language` and `Expires` are system metadata, kept in their own `objects.headers` / `uploads.headers` JSON column apart from user meta (as S3 keeps them). They follow exactly the same paths: PUT, multipart Initiate→Complete, and CopyObject under the same directive. GET (full and ranged) and HEAD send them back. A 304 sends `Cache-Control` and `Expires` only, per RFC 9110 §15.4.5, because without them a browser holding an object cached under the old default would never learn its real lifetime. An object stored with no `Cache-Control` gets Plug's default `max-age=0, private, must-revalidate`, which is what every object got before v0.7.0 (tame #1405). Two traps:
- `Index.put/8` **replaces** the set, like an S3 PUT. Any caller rewriting an existing row must pass `cur.headers` through. The admin metadata edit and rename do, with tests; a new caller that forgets will silently strip `Cache-Control`.
- `Content-Encoding` loses its `aws-chunked` token in `ObjectHeaders.collect/1`. That token names the wire framing kafun unwraps, not the stored bytes; storing it would make every GET claim a framing the body doesn't have.

**Bucket default `Cache-Control`** (`buckets.default_cache_control`, set in `BucketLive`) is applied when serving, by `ObjectHeaders.effective/1`, to objects stored with neither `Cache-Control` nor `Expires`. `Index.get/2` returns it as its own `:default_cache_control` field and never inside `:headers`: callers pass `cur.headers` back to `Index.put`, and a default mixed in there would be saved onto the object, where changing the bucket could no longer reach it. The migrator only sees the wire, so it does store a kafun source's default on the copies.

**`response-*` overrides** (`?response-content-disposition=…`, `-content-type`, `-cache-control`, …) replace those headers for one GET or HEAD: `ObjectHeaders.override/2`. Only for a request whose signature verifies, checked with `Auth.signed?/1`. `authorize/2` returning `:ok` is not enough: a public bucket lets anonymous requests through, stray `X-Amz-Signature` and all, and then anyone could write a link that makes a public file answer as HTML.

The migrator carries the set across. It drops a `Cache-Control` equal to Plug's default, because a kafun source sends that for objects that have none, and a kafun destination serves the same default anyway. It also requests with `raw: true, compressed: false`. Req otherwise decompresses `Content-Encoding: gzip` bodies in flight, which used to land gzip objects decompressed with a mismatched ETag, so they were re-copied on every run.

**Conditional requests.** `eval_get_preconditions/2`, `eval_put_preconditions/2`, and `eval_copy_preconditions/2` implement RFC 7232 ordering: If-Match overrides If-Unmodified-Since; If-None-Match overrides If-Modified-Since. Etag comparison strips quotes and accepts `*` as a wildcard. PUT honours `If-Match: *` (must exist) and `If-None-Match: *` (must not exist) for atomic write-once semantics. CopyObject reads the same four headers in the `x-amz-copy-source-if-*` namespace against the source's metadata. Date parsing handles RFC 1123 only (`"Sat, 02 May 2026 06:01:23 GMT"`); other forms are treated as missing — same lenience as S3. Failures return either 304 NotModified (safe-method conditional miss) or 412 PreconditionFailed.

**GC.** Two schedules. Every `KAFUN_GC_INTERVAL_SEC`, `Kafun.GC` aborts `uploads` rows older than `:abandon_after` and removes `<root>/.uploads/<id>/` dirs with no row. Once a day at `KAFUN_GC_SWEEP_AT`, it starts `Kafun.GC.Sweep` in its own linked process, which walks every bucket's shard tree, at any depth, for files with no `objects` row, `.tmp.<hex>` leftovers and empty folders. Until v0.14.0 the walk ran hourly, stat'ed every file, and never looked inside folders; uncached it took 40 minutes on yomi and found nothing (tame #3510, #3527).

What keeps the sweep from deleting something live, each with a test in `test/gc_sweep_test.exs`, `test/index_stall_test.exs` or `test/folder_job_test.exs` that fails without it:
- Nothing newer than `KAFUN_GC_BLOB_GRACE_SEC` is touched.
- A file must sit in the shard its name hashes to, or it is counted as `unknown` and left. This also covers a name the VM decoded wrongly.
- Over 1% of all files (and over 100) without a row means a wrong index, not crashed PUTs: it deletes no files and logs an error. `run_now(force: true)` overrides.
- Each candidate is rechecked under the GC lock behind queued writes, then unlinked by inode (`Storage.unlink_if/2`).
- Folders go by `rmdir` only. Writers therefore open their temp file through `Storage.open_tmp/2`, which remakes a folder that vanished between mkdir and open; **a new blob writer must use it too**.

`Kafun.GC.dry_run/0` (via `kafun rpc`) reports without deleting. `run_now/0` does everything and waits, regardless of schedules.

**Access keys, grants, and the gate.** `Kafun.Auth.authorize/2` is the central inbound check. Every gated route (object-level via `with_object/5`, bucket-level inline) calls it with `action: :read | :write | :admin` and the bucket name. Flow:

1. Extract SigV4 credentials from the `Authorization` header (or `X-Amz-Credential` querystring).
2. Look up `access_keys.secret` by id. Missing → `:unknown_key`. Status revoked → `:revoked_key`. Empty secret → also `:unknown_key`: there is nothing to verify against.
3. Verify the signature via `Kafun.Auth.SigV4.verify/2`. Mismatch → `:invalid_signature`.
4. Look up `Index.effective_grant(key_id, bucket)` — returns the highest tier across the specific-bucket grant and the `*` global grant.
5. Compare against the action's required tier (3-tier model: read ⊂ write ⊂ admin). Insufficient → `:forbidden`.

**Anonymous public-read.** When step 1 fails (no credentials at all) AND the action is `:read` AND the bucket has `public_read = true` (column on `buckets`), the request is allowed. Writes are never anonymous.

**Schema.** Two tables added in the access-control-lists branch:

- `access_keys (id PK, secret, description, status, created_at, revoked_at, last_used_at)` — soft-delete via `status = 'revoked'`. `last_used_at` updated via cast from the gate so it doesn't block the request path.
- `bucket_grants (access_key_id, bucket, permission, granted_at, PRIMARY KEY (access_key_id, bucket))` — `bucket = '*'` is the sentinel for global grants. The same `*` is invalid as a real bucket name (regex rejects it), so there's no ambiguity. `permission` is one of `'read' | 'write' | 'admin'`.

- `admin_users (username PK, password_hash, created_at, last_login_at)` — admin-UI login accounts. Deliberately not `access_keys`: an access key is a machine credential for the S3 wire, a user is a person logging into the dashboard, and a person's password should not double as something that ends up in a config file. Created via `CREATE TABLE IF NOT EXISTS`, so it materialises on first boot with no migration step.

`buckets.public_read` is a single-column boolean — the canonical public-read knob. The original spec considered `bucket_grants('*', bucket, 'read')` as the materialized form, but in practice nothing uses that form and the gate just checks the boolean. Simpler.

**KAFUN_KEYS bootstrap.** On `Kafun.Application.start/2`, after Index is up, every `KAFUN_KEYS` entry is parsed as `id:secret` and seeded into `access_keys` with a global `*` admin grant. Idempotent, and the idempotency is load-bearing now that entries carry secrets: an id already in the table is left *completely* alone, so a restart never reverts a rotated secret, re-widens a narrowed grant, or resurrects a revoked key. A malformed entry is logged as a startup error naming it and skipped — the rest still seed.

**There is no unverified mode.** `SigV4.verify/2` has exactly one success case, `{:ok, key_id}`, and reaching it means the signature was checked. Keys with an empty secret used to be accepted without any check, which made the access key **id** the entire credential — and ids travel in client config, URLs, logs and doc examples on the assumption that they are useless alone. That assumption failed concretely: one such id was published in this repo's own migrate example and opened every bucket on prod (tame #750). The bypass, and the `:empty_secret` sentinel behind it, are gone; such a key is now refused as though absent, with a warning logged for the operator.

**Streaming-signed payloads (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD`)** are deliberately rejected with 400 for verified keys — verifying them requires per-chunk signature checks during body read, which would complicate the streaming PUT path. Modern boto3 defaults to `STREAMING-UNSIGNED-PAYLOAD-TRAILER` (which we accept) and aws-cli accepts a config flip. Reject is ~30 LOC; full implementation would be ~150.

**Auth-disabled escape hatch.** `KAFUN_AUTH_DISABLED=true` short-circuits `Auth.authorize/2` and `Auth.authorize_service/2` to `:ok`. `config/test.exs` sets this true so existing unsigned-conn tests keep working without bootstrapping a key per test. In prod it's an operator recovery valve. The `auth_disabled?` env var is only read at runtime.exs when present, so the test config setting wins by default.

**Origin checking on the admin LiveView socket.** Phoenix's default `check_origin` compares `Origin:` against `url: [host: "localhost"]` from compile-time config. Behind NPM with a custom hostname this rejects the upgrade and forms silently fail. `KAFUN_ADMIN_ALLOWED_ORIGINS` is the env-driven allow-list; empty disables origin checking entirely (trusted-LAN default).

**Path traversal protection.** `Storage.valid_key?/1` rejects empty / >1024-byte keys, control bytes (`\0\n\r`), keys starting with `/`, and any key whose `Path.split/1` contains a `.` or `..` segment. This matters because the on-disk layout uses the raw key as the leaf filename — without validation, a key like `"../../../../tmp/pwned"` would write to `/tmp/pwned` after traversing out of `<root>/<bucket>/<aa>/<bb>/`. The validator runs in the router's `with_object/5` wrapper alongside the bucket-existence check, so every object-level handler is gated. Same validator also gates each key inside `DeleteObjects` so a batch delete can't smuggle an `../escape`.

**Folder jobs.** `Kafun.FolderJob` moves a folder by hard link, then row re-key, then unlink, and never copies bytes. The rules, each with a test that fails without it: `link(2)` is what prevents overwrites; old paths are unlinked only after an fsynced commit (`Index.rekey/2` raises `synchronous` to FULL for that one transaction) and only if the inode is still the one moved (`Storage.unlink_if/2`); blobs younger than 10 s (`:folder_settle_seconds`, 0 in tests) are waited for, because a PUT renames its blob into place before committing its row; a row that no longer matches the plan is skipped. It holds the GC lock (`GC.exclusively/1`) throughout. A crash can leave a second name for a blob at a path with no row. The daily GC sweep removes it.

**Telemetry.** Every handler emits one terminal `[:kafun, <op>, :stop]` event with `:duration` (μs) and `:size` where applicable. Multipart family: `[:kafun, :multipart, :initiate | :upload_part | :complete | :abort]`. GC: `[:kafun, :gc, :run]` hourly, `[:kafun, :gc, :sweep]` daily. Metadata always carries `:bucket` and `:key` for object ops (or `:upload_id` for multipart). Nothing pre-attaches — consumers call `:telemetry.attach_many/4`. Adding a new event is one line via the router's `emit/3` helper.

**Test isolation.** `config/test.exs` sets `start_children?: false` so `Kafun.Application.start/2` doesn't bring up the shared Index/Bandit/GC/Admin endpoint. Tests `start_supervised!` their own Index pointing at a per-test tmp DB and start GC with `interval_ms: 0` to disable the tick. Multipart tests `Application.put_env(:kafun, :root, tmp)` to redirect the storage root. The admin endpoint's `server: …` config also keys off `start_children?`, so the test env doesn't need PubSub or a free port. If you introduce another long-lived process, gate it on the same flag.

**Admin UI.** A Phoenix endpoint on a separate port (`KAFUN_ADMIN_PORT`, default 8334) serves the operator dashboard. Seven LiveViews:

- `BucketsLive` — list with object-count + total-size aggregations from `Index.bucket_stats/0`, public-read badges, inline create/delete.
- `BucketLive` — paginated browser using the existing delimiter-aware listing (100 rows a page; the page is `?after=<continuation token>` in the URL, and the socket keeps earlier pages' cursors for Previous; a reload or pasted link past page 1 has no history and shows "First page" instead — `mount` deliberately lists nothing, so the first listing is always the URL's own prefix), with breadcrumbs, per-row delete, bulk select + delete (page-scoped: `select/2` intersects the selection with the rows on screen on every reload, so nothing unseen is ever deleted; folders are not selectable), key search (`?q=`, via `Index.search/3`: a substring match over every key under the prefix, admin UI only because it scans), sortable columns (`?sort=`, via `Index.list_sorted/4`, which also scans: every order except plain key order reads the whole folder per page, and its cursors are `<value>:<name>`, not S3 tokens), drag-and-drop upload, and an embedded **Permissions panel** (public-read toggle + per-key grants table + add-grant form pulling from `KeysLive`'s active-keys list).
- `ObjectLive` — inline image preview, metadata view, edit-content-type-and-meta form, rename, delete, share link. Preview and download both go out as *presigned* URLs from `Kafun.Admin.Signing` (previews at 15 min); the share-link menu offers 15 m / 1 h / 24 h / 7 d and names the key that signed, since rotating that key is the only way to revoke the link early. `KAFUN_PUBLIC_S3_URL` is the env-driven base and must match the `Host` the browser sends.
- `UploadsLive` — cross-bucket in-flight multiparts via `Index.list_all_uploads/0`, with abort.
- `StatusLive` — GC `Kafun.GC.status/0` + telemetry counters attached per-LV-process and detached on terminate.
- `KeysLive` — `/keys` page. Generate (id+secret shown once in a green panel with "save now" warning), revoke (soft delete), edit description inline, rotate secret. Generated keys land with no grants — operator attaches per-bucket grants via `BucketLive`'s permissions panel.
- `UsersLive` — `/users` page. Admin-UI login accounts: create, change password, delete. The last account can't be deleted (`Index.delete_admin_user/1` returns `:last_user`) — that is how an operator locks themselves out. Also states plainly when the UI is currently open, and what the other two credential paths are.

Edit-metadata writes directly via `Index.put/8`, bypassing HTTP since same-key meta-only update is just an index row update. Rename is `Storage.copy_blob` + `Index.put` + `Storage.delete` + `Index.delete`. Drag-and-drop upload uses Phoenix LV's `allow_upload` primitives + a `Storage.import_file/4` helper that does the same temp+rename + inline-MD5 dance as a wire PUT.

**Image grid and viewer.** `?view=grid` on `BucketLive` renders the same rows as tiles, and the `Gallery` hook in the root layout runs the viewer entirely client-side (a `<dialog phx-update="ignore">`). Things that are easy to undo by accident:
- Tiles and viewer load smaller copies where the bucket has them (next paragraph), otherwise full-size originals. The server renders `data-lazy`, never `src`; the hook sets `src` when a tile nears the screen, and the LiveSocket's `onBeforeElUpdated` keeps it across patches. Native `loading="lazy"` fetched nearly all 100.
- Which files are images is decided by extension, because listings don't carry the content type.
- `Signing.image_urls/3` signs as of the start of the hour, so URLs are the same on reload and the browser cache works. URLs are made in `load_page`, not in `render`.
- After a patch, the hook's `updated()` runs *before* the address changes. Compare tiles, not `location`.

LiveViewTest sees none of this. Check it in a browser, Chromium as well as Firefox.

**Smaller copies** (`Kafun.Copies`, set per bucket in `BucketLive`: `buckets.thumb_pattern`, `preview_pattern`, `make_copies`). A pattern such as `imouto-thumbnails/{name}.jpg` says where the smaller copy of an image lives. The grid (thumb), viewer and object page (preview) load copies instead of originals. With `make_copies` on, a GET or HEAD for a missing or outdated copy makes it first, and deleting an image by any route deletes its copies. So an application can read `imouto-thumbnails/<id>.jpg` without ever writing it. Rules to keep, each with a test in `test/copies_test.exs`:
- **This is the one place kafun writes and deletes objects nobody asked it to.** `check_making/3` refuses unless the copies' bucket is a different one holding only copies of this bucket, isn't itself a source, and wouldn't make private images public (checked again at request time). An object that isn't a JPEG or marked as ours is never overwritten or deleted.
- A copy we made carries `x-amz-meta-kafun-source: <image etag>` and is current while that matches. One an application made is current if no older than its image. An outdated copy that can't be remade is a 404, not the wrong picture.
- A copy that could belong to two images (`a.png` and `a.jpg` under `{name}`) is not made, and not deleted until both are gone.
- **Any new way of deleting or renaming an object must call `Copies.cleanup/2`.**
- LIST only shows copies that exist. Anything that lists a copies bucket to see what is missing will find gaps that a GET would fill.

`Kafun.Copies.Maker` runs `vipsthumbnail` (Alpine `vips-tools`), four at once, through `Kafun.Vips`: a separate process with time and memory limits, on a hard link of the blob in `<root>/.renders/`. A program, not a NIF, so that a hostile image can't take the server down. Sizes and qualities are imouto's; previews came out pixel-identical to its Pillow ones (tame #101), which its perceptual hashes rely on, so don't change them casually. Tests use a stand-in program; try the real one in the Docker image.

**Admin UI auth model.** A login form at `/login` and a signed session cookie. HTTP Basic is gone: browsers keep no durable handle on it, so there was no sign-out, no "stay signed in", and operators ended up storing the credential in a text file to paste from — which defeats the point of having one.

`Kafun.Admin.Accounts.authenticate/2` is the single decision point and accepts three credential sources, in order:

1. **`admin_users` row** — the normal path. `(username PK, password_hash, created_at, last_login_at)`, managed on `/users`, by `mix kafun.admin_user`, or seeded from `KAFUN_ADMIN_BOOTSTRAP_*`.
2. **`admin_ui`-flagged access key** — `<key id>` as username, secret as password. Kept so a deployment locked to a flagged key (yomi was) survives the upgrade; retire it once a user exists.
3. **`KAFUN_ADMIN_USER`/`KAFUN_ADMIN_PASSWORD`** — the env bootstrap pair.

Open only when none of the three is configured. Rejections are indistinguishable from each other by both message and timing — the not-found branch runs a full hash against a fixed decoy so a missing username costs the same as a wrong password.

**Password hashing** is PBKDF2-HMAC-SHA512 via `:crypto.pbkdf2_hmac/5` — 600k iterations (~190 ms here, well above OWASP's 210k floor for SHA-512), 16-byte random salt, 64-byte derived key, stored as `pbkdf2-sha512$<iters>$<b64 salt>$<b64 hash>`. **No new dependency and no NIF** — deliberate, given the Alpine/OpenSSL ABI drift the Dockerfile already has to pin around. The iteration count travels with each hash, so raising `@iterations` does not invalidate existing passwords.

**Two gates, both required.** `Kafun.Admin.Auth.call/2` is the plug on the `:authenticated` pipeline (page renders); `Kafun.Admin.Auth.on_mount/4` is the hook on the `live_session` (the websocket). The socket is a second connection that never passes through the plug — without the hook, the plug would be decoration. Session expiry is server-side: `Plug.Session` signs the cookie for 400 days, but the session carries an `expires_at` that the gate checks on every request, so `KAFUN_ADMIN_SESSION_DAYS` is enforced without needing to be known at compile time. `sign_in/3` renews the session id (session fixation). `return_to` is sanitised to a local path only — a full URL or `//host` falls back to `/`.

The S3 surface and the admin UI remain separate auth concerns by design: an admin user has no grants and can never sign an S3 request.

**Presigned URLs.** `SigV4.presign/3` mints them, `verify/2` checks them. The querystring form differs from the header form in three ways, all handled in `sigv4.ex`: credential material lives in `X-Amz-*` params instead of `Authorization`, `X-Amz-Signature` is excluded from the canonical query it signs, and the payload hash is the literal `UNSIGNED-PAYLOAD` rather than a body digest. On top of the signature there is an `X-Amz-Expires` window measured from `X-Amz-Date`, capped at 7 days (the S3 limit) with a 300 s backwards allowance for clock skew. Verified against real boto3-minted GET *and* PUT URLs.

**SigV2 is refused, clearly.** boto3's `generate_presigned_url` defaults to SigV2 on any client without `signature_version="s3v4"`. The router's `:unauthenticated` branch detects that shape and answers `400 InvalidRequest` naming the setting. The check runs only once access has been denied, so public-read GETs carrying stray V2 params still work. `docs/presigned-urls.md` is the consumer guide; every claim and error in it was checked against real boto3 and curl, so re-check it when changing the gate.

**Canonical URI.** Every path `canonical_uri/1` sees is a *wire* path — `conn.request_path` on verify, `URI.parse(url).path` on sign/presign — so it is already percent-encoded. Each segment is decoded (`URI.decode`, never form-decoding: `+` in a path is a literal plus) and then encoded exactly once. Until v0.6.2 it was encoded a second time, so any key needing escaping (`deep kiss.webp`) failed `SignatureDoesNotMatch` from boto3 (tame #1789). Our own signer had the identical bug, which is why the self-signed tests never caught it: **signing tests must check against botocore-generated fixtures, not against our own `sign/4`.** The `botocore_conn` fixtures in `kafun_test.exs` were made with `S3SigV4Auth`/`S3SigV4QueryAuth` with the clock pinned to 2026-05-05T12:00Z.

**This tightened an existing hole.** Before, *any* querystring bearing `X-Amz-Credential=<known key id>/...` was accepted unverified — naming a real key was enough to read its buckets. Now every key must present a full valid signature. (v0.5.0 left empty-secret keys falling through to `:unverified` on both the header and querystring paths for compatibility; that exemption was removed once prod had no such keys left.)

**Admin share links.** `Kafun.Admin.Signing` mints the presigned URLs the browser fetches for `<img>` previews and the per-object "Share link" button. Which key signs, in order: the signed-in identity's own key if it is an access key with a grant on the bucket; otherwise any active key with a real secret and a grant on that bucket, preferring one with a global `*` grant; otherwise no signature at all when the bucket is public-read or `KAFUN_AUTH_DISABLED` is set. Borrowing a key grants the operator nothing they did not already have through the UI — it just lets the browser do what the server would otherwise do for them. When nothing can sign, the UI says so rather than emitting a link that will 403. **The signature covers `Host`**, so `KAFUN_PUBLIC_S3_URL` must match what the browser actually requests — behind a proxy that rewrites `Host`, set it explicitly.

## What's left for S3 parity

Done: ListAllMyBuckets, CreateBucket, HeadBucket, DeleteBucket, ListObjectsV2 (delimiter / pagination / encoding-type / fetch-owner), `?location|acl|versioning|policy|cors|lifecycle|tagging` stubs, PutObject (with `If-Match`/`If-None-Match`), GetObject (Range, all four conditional headers), HeadObject, DeleteObject, multipart Initiate/UploadPart/Complete/Abort/ListMultipartUploads/ListParts (Initiate carries user metadata through to Complete), CopyObject (with `x-amz-copy-source-if-*`), UploadPartCopy, DeleteObjects (multi-delete), aws-chunked unwrap, user metadata round-trip (`x-amz-meta-*`), NoSuchBucket gating, x-amz-request-id + error RequestId/HostId, x-amz-error-code on HEAD 404, **mutable access keys + per-bucket grants + 3-tier permission model + real SigV4 signature verification + anonymous public-read buckets** (the access-control-lists branch), **`response-*` header overrides on signed GET and HEAD**, **presigned URLs — generation (`SigV4.presign/3`) and verification, GET and PUT, with expiry** (the presign branch). End-to-end verified against real boto3 (990-image migration; presigned GET/PUT cross-checked against `boto3.generate_presigned_url`) and via curl wire tests.

### Tier 2 — nice-to-haves with realistic clients

- **Multi-range GET** (`Range: bytes=0-100,200-300`) returning `multipart/byteranges`. Single-range only today. aws-cli doesn't issue these; some video tooling does.
- **`x-amz-bucket-region` header on HeadBucket success.** Real S3 emits this so clients can route cross-region. Single fixed value (`us-east-1`) here.
- **List-buckets pagination.** S3 caps at 1000 buckets per page; we don't paginate. Real homelab user is unlikely to hit this.
- **Object-level tagging** (`PUT/GET/DELETE /:bucket/:key?tagging`). Distinct from bucket tagging (already stubbed as 404). boto3 sometimes calls these, mostly tolerable as 404 NoSuchTagSet.
- **POST-form upload** (browser direct upload via signed policy). aws-cli doesn't use; web frontends do.
- **Strict `If-Match`/`If-None-Match` etag-list semantics.** We currently honour wildcards and a single etag; multi-etag lists (`"a", "b"`) parse but the precedence around quoting/whitespace hasn't been stress-tested against odd clients.

### Tier 3 — explicitly out of scope unless asked

- **Versioning, IAM, server-side encryption (SSE-S3/KMS/C), object lock, replication, lifecycle rules, inventory, intelligent-tiering, CORS, website hosting.** Deferred — homelab use doesn't need them. If implemented later, most are stub responses; only versioning would touch the index schema.
- **Bucket policies (the JSON-document kind).** The simple grant model (read/write/admin per (key, bucket)) is the contract. Policy documents would be a parallel model.
- **Encryption at rest for `access_keys.secret`.** Done on the pre_publish_polish branch — `Kafun.Vault`, `KAFUN_MASTER_KEY`-derived AES-256-GCM, boot auto-migration, `Vault.rekey/1` rotation. Plaintext remains the default when the env var is unset.

### Other known unknowns

- **Header case.** Bandit lowercases response headers; aws-cli/boto3 are tolerant, hand-rolled SigV4 clients may not be. No known incident.
- **Strict prefix-cursor on degenerate `0xFF` keys.** The all-`0xFF` prefix branch in `list_uploads` falls back to a non-prefix-bounded scan and is approximate. Affects literally no real key.
- **Read-connection pool.** One reader since v0.13.1. Add more only when profiling says it is the bottleneck.
- **Content-addressed dedupe.** Rename on-disk file to `sha256(body)` and add a refcount column. Worth it on a homelab where the same backup tarball lands in multiple buckets.
- **Hash-named on-disk files.** Defense in depth beyond the validator — store as `<root>/<bucket>/<aa>/<bb>/<sha256(key)>`. Trades human-readable filenames for one fewer attack surface. The validator is doing the job today.

## Roadmap

Status as of v0.17.0 (2026-12-28): the original roadmap is done and live on yomi. `CHANGELOG.md` has the detail; in outline:
- v0.2.1–v0.4.2: public release Phase 1, Vault encryption at rest, batched admin uploads.
- v0.5.0–v0.6.1: presigned URLs, admin login accounts, and the end of the unverified (empty-secret) mode.
- v0.6.2–v0.6.3: keys that need escaping work from real S3 clients, for both signatures and listings.
- v0.7.0–v0.7.2: stored `Cache-Control` and the other standard headers, a safer grant form, bucket-browser pagination.
- v0.8.0: bulk select + delete, and confirmation prompts that actually appear (`data-confirm` needs `phoenix_html.js`, which the layout had never loaded).
- v0.9.0: key search in the bucket browser.
- v0.10.0: default `Cache-Control` per bucket, the presigned URL guide, and a clear error for SigV2.
- v0.11.0: sortable columns in the bucket browser.
- v0.12.0: rename, move and delete whole folders.
- v0.13.0: image grid and full-screen viewer.
- v0.13.1: uploads wait out a slow disk instead of failing, and reads no longer queue behind writes.
- v0.14.0: the full cleanup sweep runs daily, looks inside folders and removes empty ones.
- v0.15.0: the image grid and viewer use thumbnails an application already made.
- v0.16.0: kafun makes missing thumbnails and previews itself, and deletes them with their image.
- v0.17.0: `kafun-restore` for snapshots, download names on share links, image details.

Everything below is forward-looking. Near-term follow-ups are tracked as tame tasks (`project:kafun`); the latest session closeout is linked from that tag's description.

**Near-term (tame tasks):**
- A second copy of yomi's data on another machine (Colin has a plan). Snapshots run since 2026-12-28 (sanoid, managed by Ansible) and `kafun-restore` uses them, but they share the pool with the data.

**Tier-2 S3 wire polish (parked):** listed under "What's left for S3 parity" above, plus the migrator's single-shot PUT cap (4 GiB). Revisit if a client surprises us. (Historical card #46.)

**Admin UI polish (parked; historical cards #50–52):**
- Visual: loading states, sidebar nav, mobile collapse, empty-state illustrations.
- Functional gaps: none on the list. (Batched drag-and-drop upload + skip reporting: done in v0.4.x. Bucket-browser pagination: done in v0.7.1. Bulk select + delete: done in v0.8.0. Key search: done in v0.9.0. Sortable columns: done in v0.11.0. Folder rename, move and delete: done in v0.12.0.)
- Image-aware: EXIF in object detail. (Grid view and full-screen viewer: done in v0.13.0.)

**Smaller follow-ups:**
- LiveView test coverage — scaffolding seeded in `test/admin_live_test.exs` (endpoint with `server: false`, per-test Index + root, `lazy_html` test dep). BucketLive (uploads, grant form, pagination), ObjectLive's header handling, login and UsersLive are covered; KeysLive, UploadsLive, StatusLive and the rest of ObjectLive are still to be written on that pattern. Browser-level upload testing: `priv/dev/upload_repro.js` (playwright-firefox).
- Bare-metal `rel/openrc/` and `rel/systemd/` siblings if shipping to non-Void targets.
