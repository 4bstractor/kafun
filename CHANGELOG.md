# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.17.0] — 2026-12-28

### Added

- **`kafun-restore`, to bring back deleted files from a ZFS snapshot** (or
  any other copy of the data directory) while kafun keeps running. It shows
  what it would do first, only restores what is missing, and checks each
  file against its checksum. See DEPLOY.md, section 4.
- **Share links can save a file under a name you choose** instead of
  opening it. Over S3, signed GET and HEAD requests honour
  `response-content-disposition`, `response-content-type` and the other
  `response-*` overrides, as S3 does.
- **Image details on an image's page:** dimensions, camera and exposure,
  whether a GPS position is stored in it, and which texts are embedded
  (ComfyUI's prompt and workflow, for example).

## [0.16.0] — 2026-12-28

### Added

- **kafun can make thumbnails and previews itself.** Under *Smaller copies*
  on the bucket page, tick *Make the ones that are missing*. The first
  request for a copy, in the browser or over S3, makes it and keeps it, so
  an application can simply read `my-thumbnails/<name>.jpg`.
  - Thumbnails are 240 px squares; previews are at most 1600 px and never
    enlarged. PNG, JPEG, GIF and WebP images are supported.
  - A replaced image gets new copies, and deleting an image deletes them.
  - Copies need a bucket of their own, and kafun checks that it holds
    nothing else before it starts.
- An image's own page shows its preview, with a link to the original.

### Changed

- The Docker image includes `vipsthumbnail` (about 45 MB). Outside Docker,
  install libvips' command-line tools to use this feature; everything else
  works without them.

## [0.15.0] — 2026-12-27

### Added

- **The image grid can use thumbnails you already have.** If an application
  stores smaller versions of a bucket's images, say where under *Smaller
  copies* on the bucket page, for example `my-thumbnails/{name}.jpg`. The
  grid loads those, and the viewer can load a mid-size preview the same way.
  - Press O in the viewer for the original.
  - An image with no smaller copy, or one older than the image itself,
    shows the original as before.

## [0.14.0] — 2026-12-27

### Changed

- **The full cleanup sweep runs once a day instead of every hour**, at
  `KAFUN_GC_SWEEP_AT` (UTC, default `04:00`, or `off`). It read every
  folder every hour, which on a busy disk could take most of that hour.
  It now does much less reading and rests as much as it works. Abandoned
  uploads are still cleaned up every `KAFUN_GC_INTERVAL_SEC`.
- The `[:kafun, :gc, :run]` telemetry event no longer carries
  `orphan_blobs`. The sweep has its own event, `[:kafun, :gc, :sweep]`.

### Added

- **Cleanup looks inside folders.** Files left by crashed uploads were only
  ever found if their key had no `/`.
- **Empty folders are removed.** Deleting an object used to leave its
  folders on disk for good.
- Cleanup refuses to delete files when more than 1% of them (and over 100)
  have no index entry, since that points to a wrong or damaged index. It
  also leaves alone any file that isn't where kafun would have put it.
- `Kafun.GC.dry_run()` shows what a sweep would delete.

### Fixed

- The admin Status page no longer fails to load while a sweep is running.

## [0.13.1] — 2026-12-26

### Fixed

- **A slow disk no longer fails uploads.** When the disk couldn't keep up,
  for instance while something else wrote tens of gigabytes to the same
  pool, every request failed with a 500 after five seconds, and uploads
  whose client gave up retrying were lost. Now uploads wait, for up to five
  minutes, and are confirmed only once they are saved. Reads of the index
  are no longer held up by writes at all. Clients need a read timeout long
  enough to wait with them.

### Changed

- An access key's "last used" time is now accurate to a minute. It was
  written on every request, so even downloads added to the disk's load.

## [0.13.0] — 2026-12-25

### Added

- **Browse images in the admin UI.** Any folder can be switched from a
  list to a grid of its images. Sorting, search, folders and deleting
  work the same in both.
  - Click an image to see it full size. The arrow keys go through the
    folder and carry on into the next page.
  - Press S there to select an image, then close the viewer and delete
    everything you selected in one go.
  - The grid shows the original files, not thumbnails, and loads each one
    only as you scroll near it.

## [0.12.0] — 2026-12-25

### Added

- **Rename, move or delete a whole folder** in the admin bucket browser.
  You see the file count and total size before anything happens, and
  deleting also asks for the folder's name. It runs in the background,
  with progress and a Stop button, and you can leave the page.
  - Nothing is ever overwritten. If a name is already taken at the new
    path, the move is refused and the clashes are listed.
  - No data is copied: files get their new name in place, so size doesn't
    matter, and dates, metadata and headers are kept.
  - It can stop at any point, even by a crash, without losing a file. Do
    the same move again to finish it.
  - Files uploaded or replaced after you checked are left where they are.
  - Moving needs a filesystem with hard links (ZFS, ext4, XFS and Btrfs
    all have them). Without them it refuses and leaves everything alone.

## [0.11.0] — 2026-12-25

### Added

- **Sortable columns in the admin bucket browser.** Click Key, Modified or
  Size to sort the whole folder, not just the page on screen. Sorted by
  size or date, folders show and rank by the total size and newest file of
  everything inside them. Works on search results too, and carries into
  the folders you open.

## [0.10.0] — 2026-12-25

**Upgrading:** no manual step. One column (`buckets.default_cache_control`)
is added automatically on first boot. Rolling back is safe; older versions
ignore it.

### Added

- **A default `Cache-Control` per bucket**, set under "Caching" on the
  bucket's page. It is sent with every object that was uploaded without
  `Cache-Control` or `Expires`, including those already stored, and takes
  effect as soon as you save it. An object's own headers always win.
- **A guide to presigned URLs**, [docs/presigned-urls.md](./docs/presigned-urls.md):
  creating and using them, limiting what the uploader can do, large
  files, and what each error means.

### Changed

- **A request signed with the old SigV2 scheme now gets an error that says
  so.** boto3 presigns with SigV2 unless told otherwise, and kafun answered
  "request is not authenticated". It is now `400 InvalidRequest` naming the
  setting to change, as on AWS. SigV2 itself is still not supported.

## [0.9.0] — 2026-12-25

### Added

- **Search in the admin bucket browser.** Finds keys containing the text
  you type, in the folder you are in and every folder below it, ignoring
  case (for unaccented letters). The search is part of the URL, and
  paging, reloading, and selecting and deleting all work on the results.

### Fixed

- **Paging no longer resets the "Upload to prefix" box** in the admin
  bucket browser. It only changes when you change folder.

## [0.8.0] — 2026-12-24

### Added

- **Select several objects and delete them together** in the admin bucket
  browser: a checkbox per row, one for the whole page, and a "Delete
  selected" button that says how many it will remove. A selection covers
  the page you are looking at and is dropped when you leave it. Folders
  can't be selected.

### Fixed

- **Destructive buttons in the admin UI ask before acting.** The
  confirmation text was on every button, but the script that shows it was
  never loaded, so deleting an object or bucket, revoking or rotating a
  key, removing a grant, deleting a user and aborting an upload all ran on
  the first click.
- **Names inside a folder with a non-ASCII name are shown in full.** The
  admin bucket browser cut one character off the start of every row for
  each extra byte in the folder's name (`photo.png` under `écran/` showed
  as `hoto.png`). Only the label was wrong; links and deletes were not.
- **Deleting everything on the last page goes back a page** instead of
  leaving an empty table.

## [0.7.2] — 2026-12-18

### Fixed

- **Reloading a later page inside a folder no longer calls it page 1.**
  The admin bucket browser listed the bucket root before reading the
  URL, so a reload of page 3 of a folder showed page 3's rows under
  "Page 1" with a Previous link to page 1. A page reached without its
  history (a reload or a pasted link) now offers "First page" instead.

## [0.7.1] — 2026-12-16

### Added

- **The admin bucket browser pages through every entry.** It used to
  stop at the first 100 entries under a prefix. The page is now part of the URL
  (`?after=<token>`, the same continuation token the S3 listing uses),
  so Next/Previous links, reloads, shared links and the browser's
  back/forward all land on the right page. Deleting or uploading keeps
  you on the page you were on, and folders page along with objects.

## [0.7.0] — 2026-12-16

**Upgrading:** no manual step. Two columns (`objects.headers`,
`uploads.headers`) are added automatically on first boot. Objects stored
before this release keep today's caching behaviour until they are
uploaded again.

### Added

- **Objects keep their `Cache-Control`, `Content-Disposition`,
  `Content-Encoding`, `Content-Language` and `Expires`.** They were
  accepted on upload and then dropped, so every GET answered
  `max-age=0, private, must-revalidate` whatever the uploader asked for,
  and a page of content-addressed thumbnails was revalidated in full on
  every load. They are now recorded on PutObject, multipart uploads and
  CopyObject (following `x-amz-metadata-directive`, as user metadata
  does), and returned on GET, ranged GET and HEAD. A `304` carries
  `Cache-Control` and `Expires`, so a browser holding an object cached
  under the old default learns its real lifetime on the next
  revalidation. The `aws-chunked` upload framing is not stored as a
  content encoding.
- **The admin object page lists these headers**, and editing an
  object's metadata or renaming it keeps them.

### Changed

- **The bucket grant form is harder to get wrong.** The key menu shows
  full key ids (masked ids made two keys easy to confuse) and any grant
  the key already holds on the bucket; the permission menu has no
  default, so a submit that only picked a key no longer grants `read`;
  and changing an existing grant says what it replaced.

### Fixed

- **The migrator copies bodies byte-for-byte.** Its HTTP client
  decompressed `Content-Encoding: gzip` objects in transit, so they were
  stored decompressed, their ETag never matched the source, and every
  run copied them again. It now also carries the headers above across.

## [0.6.3] — 2026-12-12

### Fixed

- **Keys containing `+` are listed under their real name.** With
  `encoding-type=url` — which boto3 sets on every ListObjectsV2 — keys,
  prefixes, delimiters and common prefixes were encoded with
  `URI.encode/1`, leaving reserved characters bare. boto3 decodes those
  fields form-style, so `a (1)+b%c.txt` was listed as `a (1) b%c.txt`
  and a list-then-GET client asked for a key that does not exist. Only
  unreserved characters and `/` are now left literal; everything else
  is percent-encoded, which decodes the same either way. Stored objects
  were never affected.

## [0.6.2] — 2026-12-11

### Fixed

- **Keys that need URL-escaping no longer fail signature checks.** A
  boto3 `PutObject` for `sprites/Adelheid/deep kiss.webp` was refused
  with `SignatureDoesNotMatch`. The verifier built the SigV4 canonical
  URI from the request path as received, which is already
  percent-encoded, and then encoded it again (`%20` → `%2520`). Any key
  containing a space, `( ) + %` or non-ASCII was affected. Each segment
  is now decoded, then encoded exactly once; `+` stays a literal plus.
- **`SigV4.sign/4` and `presign/3` had the same double-encoding**, which
  is why kafun's own clients (admin share links, the migrator against
  kafun) never noticed. The migrator pulling such a key from real S3
  would have been refused. Both now match botocore byte-for-byte; the
  regression tests compare against botocore-generated fixtures rather
  than against kafun's own signer.

## [0.6.1] — 2026-08-22

### Fixed

- **Boot no longer claims auth is disabled when it isn't.** An empty
  `KAFUN_KEYS` triggered a prod warning saying the S3 surface was
  "running with auth disabled". That was true when `KAFUN_KEYS` was the
  allow-list; since grants landed, the `access_keys` table is the source
  of truth and `KAFUN_AUTH_DISABLED` is the switch that actually turns
  the gate off. After 0.6.0 an empty value is the *correct* steady state
  for any deployment past its first boot, so the warning fired on healthy
  production deployments — and it used `IO.warn`, printing a stack trace
  with it.

### Added

- **A boot warning for `KAFUN_AUTH_DISABLED=true`**, which really does
  accept every S3 request unauthenticated and previously said nothing at
  all. It is a recovery switch, used in exactly the circumstances where
  it is likely to be forgotten, and a deployment running with it on is
  otherwise indistinguishable from one running correctly. Logged through
  Logger, so it follows `KAFUN_LOG_LEVEL` and lands with the other boot
  lines.

## [0.6.0] — 2026-08-22

**Upgrading:** if any of your access keys has an empty secret, it stops
working. Give it a real secret on `/keys`, or replace it, *before*
deploying this — `SELECT id FROM access_keys WHERE secret = '' AND
status = 'active'` tells you whether that applies. `KAFUN_KEYS` also
changes format; bare ids in it are now refused at startup with an error
naming them, and are safe to remove entirely once the keys exist in the
index, since boot never re-applies the variable to an id already there.

### Removed

- **The empty-secret verification bypass.** An access key with no secret
  was previously accepted without checking its signature — which meant
  that for such a key the access key *id* was the entire credential, and
  ids are not handled like secrets by anything: they appear in client
  config, URLs, logs, error messages and documentation examples. Such a
  key is now refused as though it did not exist, with a warning logged
  for the operator. `SigV4.verify/2`'s success case collapses from
  `{:ok, :verified | :unverified, id}` to `{:ok, id}` — reaching it now
  means the signature was checked.

### Changed

- **`KAFUN_KEYS` entries are now `id:secret` pairs.** A bare id is
  refused with a startup error naming it, rather than creating a key that
  cannot authenticate. Only the first colon separates, so secrets may
  contain them. Ids already present are still left completely alone, so a
  rotated secret, a narrowed grant or a revocation is never undone by a
  restart.
- The migrate task's usage example no longer prints a real access key and
  secret.
- `DEPLOY.md`: describes the actual deploy (bump the pinned image tag and
  pull) instead of the pre-v0.2.1 rsync-and-build procedure; documents
  the key the admin UI signs preview links with; fixes a §1 smoke test
  that could not fail.

## [0.5.0] — 2026-08-21

### Added

- **Presigned URLs.** `Kafun.Auth.SigV4.presign/3` mints them and
  `verify/2` now genuinely checks them — GET and PUT, cross-verified
  against URLs minted by real boto3. The signature covers the HTTP
  method, the object path and the query, so a URL minted for an upload
  cannot be replayed as a read, and `X-Amz-Expires` is enforced against
  `X-Amz-Date` with the S3 cap of 7 days. This is what lets a machine
  that holds no credential deposit an object: mint a short-lived PUT URL
  from a key with write on the bucket and hand over only the URL.
- **Admin UI login accounts.** A new `admin_users` table, a `/users`
  page, and `mix kafun.admin_user` for creating accounts without a
  browser. Passwords are PBKDF2-HMAC-SHA512 (600k iterations, per-user
  salt) via OTP's `:crypto` — no new dependency and no NIF to compile.
  `KAFUN_ADMIN_BOOTSTRAP_USER` / `KAFUN_ADMIN_BOOTSTRAP_PASSWORD` seed
  the first account, and only while the table is empty, so leaving them
  in a compose file cannot reset a password set in the UI.
- **Share links** on the object page — presigned, 15 m / 1 h / 24 h /
  7 d, naming the key that signed since rotating it is the only way to
  revoke a link early.
- `KAFUN_ADMIN_SESSION_DAYS` (default 30).

### Changed

- **The admin UI now has a login form instead of HTTP Basic.** Sign in
  once at `/login`; a signed session cookie carries you from there, with
  a real sign-out and a "stay signed in" option. Browsers keep no
  durable handle on Basic credentials, which is why the key id and
  secret ended up being kept in a file to paste from.
  **Existing credentials keep working at the same form** — an access key
  flagged for admin use signs in as key id / secret, and so does the
  `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` pair — so a deployment
  locked to a flagged key needs no change before upgrading. Scripts that
  drove the admin UI with an `Authorization: Basic` header will need to
  sign in and carry the cookie.
- Admin image previews are now presigned rather than relying on an
  unverified credential in the query string. **`KAFUN_PUBLIC_S3_URL`
  matters more than it did**: the signature covers `Host`, so it must
  match what the browser actually requests, not merely be reachable.

### Security

- **A querystring naming a known access key is no longer accepted as
  authentication.** `verify/2` previously took any request carrying
  `X-Amz-Credential=<known key id>/…` as authenticated without checking
  a signature, so knowing a key's *id* was enough to read the buckets
  that key could reach. Keys that have a secret must now present a valid
  signature. Keys bootstrapped from `KAFUN_KEYS` have no secret on file
  and still pass unverified, exactly as they do on the header path —
  rotating them to real secrets closes the last of this.
- Admin login rejections are indistinguishable from one another in both
  message and timing, so the form cannot be used to enumerate usernames
  or access-key ids. The session id is renewed on sign-in, and
  `return_to` is restricted to local paths.

## [0.4.2] — 2026-07-05

### Changed

- Keys page: the Admin UI toggle is now an explicit button ("Enable
  login" / "✓ Enabled") — the previous bare "—" was indistinguishable
  from the empty-value dashes in neighboring columns and didn't read
  as clickable.

## [0.4.1] — 2026-07-05

### Fixed

- Batched uploads (v0.4.0) raced LiveView's deferred entry cleanup:
  consumed entries leave `uploads.files.entries` via messages from their
  upload-channel processes, so the next wave could register while
  leftovers lingered — overflowing `max_entries` and skipping a valid
  file as "over the per-wave cap" (or stalling the batch entirely when
  waves completed quickly). Wave completion is now counted down from a
  hook-announced wave size, and `upload-wave-done` is only pushed after
  the drops have landed, so a wave can never overflow the next one.
  Also hardened cancels against dead upload-channel pids (would crash
  the LiveView and silently reset mid-batch) and added a stalled-entry
  sweep so a wedged file can't hang a batch. Verified with a real
  browser driving 143-file drops (fresh + all-conflict reruns).
- Boot now always logs vault status when `KAFUN_MASTER_KEY` is set —
  previously the log line only appeared if plaintext rows were swept,
  so a fresh vault-enabled boot looked like nothing happened.

## [0.4.0] — 2026-07-05

### Added

- Admin UI batched uploads: drop any number of files and the new
  `BatchedUpload` hook queues them client-side and feeds LiveView in
  waves of `KAFUN_ADMIN_MAX_UPLOAD_FILES` (now the *per-wave* size,
  default back to 50 — no longer a cap on the selection). A progress
  line tracks the whole batch ("Uploading… 137 / 600") and skipped
  files (existing key, invalid key, over size cap) accumulate in an
  explicit skipped-files list with per-file reasons instead of
  requiring a manual diff of the bucket afterwards.

### Changed

- `KAFUN_ADMIN_MAX_UPLOAD_FILES` semantics: per-wave upload size
  (default 50), not a batch cap. The v0.3.1 skip-with-notice behavior
  remains only as the no-JS fallback.

## [0.3.1] — 2026-07-04

### Fixed

- Admin UI upload: dropping more files than the batch cap left the
  surplus stuck at 0% forever with no visible error (LiveView's
  `:too_many_files` is config-level, and the template only rendered
  per-entry errors). Surplus files are now auto-cancelled with a
  visible "N file(s) skipped" notice, the cap is raised from a
  hardcoded 50 to 500 and configurable via
  `KAFUN_ADMIN_MAX_UPLOAD_FILES`, and config-level upload errors
  render in the form. First LiveView test scaffolding landed with the
  regression test (`test/admin_live_test.exs`).

## [0.3.0] — 2026-07-03

`mix.exs` project version now tracks release tags (was frozen at 0.1.0).

### Added

- Encryption at rest for access-key secrets (`Kafun.Vault`): set
  `KAFUN_MASTER_KEY` and secrets are stored AES-256-GCM-encrypted in the
  SQLite index. Existing plaintext rows are encrypted on next boot;
  rotation via `kafun rpc 'Kafun.Vault.rekey("old-master")'` (also
  rotates back to plaintext when the vault is disabled). Unset means
  plaintext — the original homelab default — and empty (env-bootstrap)
  secrets are never encrypted.
- Admin-UI login with access keys: flag a key with "Admin UI" on the
  `/keys` page and authenticate as `<key id>:<secret>` over HTTP Basic.
  The shared `KAFUN_ADMIN_USER`/`KAFUN_ADMIN_PASSWORD` credential stays
  as the bootstrap path; the UI is open only when neither is configured.

### Removed

- Orphaned pre-ACL functions `Kafun.Auth.access_key/1`, `allowed?/1`,
  `disabled?/0` (nothing called them since the access-control-lists
  branch).

## [0.2.2] — 2026-07-03

### Added

- `COMPARISON.md` — positioning vs Garage, SeaweedFS, and MinIO
  (community edition archived Feb 2026), linked from the README.
- Admin UI screenshots in the README (`docs/screenshots/`), plus
  `priv/dev/seed_demo.exs` to regenerate the demo dataset behind them.

### Fixed

- Access-key listing crashed the Index GenServer in dev
  (`String.to_existing_atom("revoked")` before any module interning
  `:revoked` had loaded — dev loads modules lazily; prod releases were
  unaffected). The status column now maps through an explicit
  two-clause function.
- Object detail page: dropped `loading="lazy"` from the image preview —
  it's the page's sole above-the-fold content, so lazy-loading only
  delayed first paint.

### Changed

- `DEPLOY.md` backup section rewritten as a tiered story: filesystem
  snapshots (sanoid/ZFS) as the recommended path, an ordered
  `VACUUM INTO` + rsync procedure for non-ZFS hosts, a stop-the-world
  variant, and explicit restore steps. Replaces the docker-exec
  `Kafun.Backup.run/0` cron as the headline recommendation (the helper
  remains as the in-container fallback).

## [0.2.1] — 2026-07-03

First release published to both registries: `ghcr.io/4bstractor/kafun`
(public) and the homelab registry.

### Changed

- Split CI/release workflows by host: `.gitea/workflows/` publishes the
  homelab image to giyouden (artifacts.harvelab.com); `.github/workflows/`
  publishes the public image to ghcr.io. Gitea skips `.github/workflows/`
  when `.gitea/workflows/` exists, so one branch serves both remotes.

## [0.2] — 2026-05-18

### Changed

- Release workflow publishes to the giyouden homelab registry
  (artifacts.harvelab.com) instead of ghcr.io.

## [0.1.1] — 2026-05-10

### Fixed

- Gitea Actions compatibility in CI and release workflows
  (`runs-on: ubuntu-22.04`, local packaging fixes).

## [0.1] — 2026-05-09

First tagged cut. Production-deployed on yomi since 2026-05-03.

### Added

- S3 wire surface: ListAllMyBuckets, CreateBucket, HeadBucket, DeleteBucket,
  ListObjectsV2 (delimiter, pagination, encoding-type, fetch-owner),
  PutObject, GetObject (Range + all four conditional headers), HeadObject,
  DeleteObject, CopyObject, UploadPartCopy, multipart Initiate /
  UploadPart / Complete / Abort / ListMultipartUploads / ListParts,
  DeleteObjects (multi-delete), `?location|acl|versioning` stubs and
  proper `NoSuchBucketPolicy|CORS|Lifecycle|TagSet` 404s.
- aws-chunked unwrap (modern boto3 / aws-cli streaming PUTs).
- User metadata round-trip (`x-amz-meta-*`) on PUT, CopyObject, and
  multipart Initiate → Complete.
- Conditional requests (`If-Match`, `If-None-Match`, `If-Modified-Since`,
  `If-Unmodified-Since`, plus the `x-amz-copy-source-if-*` namespace).
- `x-amz-request-id` on every response; HEAD 404s emit
  `x-amz-error-code` since they have no body.
- Mutable access keys + per-bucket grants + 3-tier permission model
  (read ⊂ write ⊂ admin) + real SigV4 signature verification +
  anonymous public-read buckets.
- Phoenix admin UI on a separate port: buckets, objects, in-flight
  multiparts, GC status, access keys, per-bucket permissions.
- Filesystem GC: tick-based janitor with three reconciliation passes
  (abandoned uploads, orphan part dirs, orphan blobs / leftover tmps).
- Migrator (`mix kafun.migrate`) for pulling from any S3 source via
  Req + a hand-rolled SigV4 signer.
- Telemetry: terminal `[:kafun, <op>, :stop]` events on every handler.
- Production deploy artifacts: multi-stage Alpine Dockerfile,
  `docker-compose.yml`, env template, runbook (`DEPLOY.md`).

### Known limits

- Streaming-signed payload bodies (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD`)
  rejected with 400 for verified keys. Modern boto3 defaults to the
  unsigned variant; aws-cli accepts a config flip.
- Single-shot PUT in the migrator caps at 4 GiB.
- List-buckets does not paginate.
- `access_keys.secret` stored in plain text in SQLite (homelab model).
- Backup story still the docker-exec `Kafun.Backup.run/0` path; ZFS
  snapshot rework deferred.

[Unreleased]: https://github.com/4bstractor/kafun/compare/v0.17.0...HEAD
[0.17.0]: https://github.com/4bstractor/kafun/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/4bstractor/kafun/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/4bstractor/kafun/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/4bstractor/kafun/compare/v0.13.1...v0.14.0
[0.13.1]: https://github.com/4bstractor/kafun/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/4bstractor/kafun/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/4bstractor/kafun/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/4bstractor/kafun/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/4bstractor/kafun/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/4bstractor/kafun/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/4bstractor/kafun/compare/v0.7.2...v0.8.0
[0.7.2]: https://github.com/4bstractor/kafun/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/4bstractor/kafun/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/4bstractor/kafun/compare/v0.6.3...v0.7.0
[0.6.3]: https://github.com/4bstractor/kafun/compare/v0.6.2...v0.6.3
[0.6.2]: https://github.com/4bstractor/kafun/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/4bstractor/kafun/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/4bstractor/kafun/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/4bstractor/kafun/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/4bstractor/kafun/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/4bstractor/kafun/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/4bstractor/kafun/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/4bstractor/kafun/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/4bstractor/kafun/compare/v0.2.2...v0.3.0
[0.2.2]: https://github.com/4bstractor/kafun/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/4bstractor/kafun/compare/v0.2...v0.2.1
[0.2]: https://github.com/4bstractor/kafun/compare/v0.1.1...v0.2
[0.1.1]: https://github.com/4bstractor/kafun/compare/v0.1...v0.1.1
[0.1]: https://github.com/4bstractor/kafun/releases/tag/v0.1
