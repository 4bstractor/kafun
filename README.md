# kafun

A small S3-compatible blob service. Filesystem for the bytes, SQLite for
the metadata index, BEAM for everything else. Single node. Built for the
homelab — one supervised box behind a reverse proxy, ZFS doing the
heavy lifting underneath.

[![ci](https://github.com/4bstractor/kafun/actions/workflows/ci.yml/badge.svg)](https://github.com/4bstractor/kafun/actions/workflows/ci.yml)

![bucket browser — listing, drag-and-drop upload, per-bucket permissions](docs/screenshots/bucket.png)

## When to use kafun

You probably want kafun if:

- You have one box (or want to act like you do) with a big disk pool
  and need an S3 endpoint for the things that already speak S3 — backups,
  image pipelines, build artifacts, static asset stores.
- You want bytes in a directory tree you can `ls`/`rsync`/`zfs snapshot`
  directly, not opaque object chunks.
- You want metadata in a single SQLite file you can copy off the box,
  inspect with `sqlite3`, or back up with one `cp`.
- You're comfortable trusting your network at the edge and gating
  access with per-key ACLs inside.

You probably don't want kafun if:

- You need HA, replication, or multi-node anything. (Use [Garage] or
  [SeaweedFS].)
- You need IAM, SSE, versioning, object lock, lifecycle rules, or
  any other big-S3 feature. (Use [SeaweedFS] or actual S3. MinIO's
  community edition was archived in early 2026.)
- You're storing billions of objects. SQLite + a single writer
  serializes the metadata path; it's fine for tens of millions, not
  designed for billions.

The longer, honest version — including what happens to your bytes on
disk under each system — is in [COMPARISON.md](./COMPARISON.md).

[Garage]: https://garagehq.deuxfleurs.fr/
[SeaweedFS]: https://github.com/seaweedfs/seaweedfs

## Quickstart

Generate a session-signing secret once and put it in `.env` next to your
compose file:

```sh
echo "KAFUN_ADMIN_SECRET=$(openssl rand -hex 32)" >> .env
echo "KAFUN_ADMIN_PASSWORD=change-me"             >> .env
echo "KAFUN_KEYS=AKIAEXAMPLEKEY:$(openssl rand -base64 30 | tr -d =/+ | cut -c1-40)" >> .env
```

```yaml
# docker-compose.yml
services:
  kafun:
    image: gitea.harvelab.com/harvelab/kafun:latest
    restart: unless-stopped
    ports:
      - "8333:8333"   # S3 API
      - "8334:8334"   # admin UI
    volumes:
      - /your/big/pool:/data
    environment:
      KAFUN_ROOT: /data
      KAFUN_KEYS: ${KAFUN_KEYS}
      KAFUN_ADMIN_PASSWORD: ${KAFUN_ADMIN_PASSWORD}
      KAFUN_ADMIN_SECRET: ${KAFUN_ADMIN_SECRET}
```

```sh
docker compose up -d
```

Sanity check it's alive:

```sh
curl http://localhost:8333/healthz
```

Then point boto3 / aws-cli at `http://localhost:8333` with the
`id:secret` pair from `KAFUN_KEYS`. Real production
deployment notes — NPM upstream, env hardening, day-2 ops — live in
[DEPLOY.md](./DEPLOY.md).

## Admin UI

A second port (`KAFUN_ADMIN_PORT`, default 8334) serves a Phoenix
LiveView dashboard:

- Bucket browser with paginated listing, drag-and-drop upload,
  inline preview, rename, delete. Key search, sortable columns, and
  whole-folder rename, move and delete.
- Image grid with a full-screen, keyboard-driven viewer.
- Per-bucket permissions panel: public-read toggle + per-key grants.
- Access-key management: generate, revoke, rotate secret, edit
  description.
- In-flight multipart uploads view + abort.
- GC and telemetry counter status.

The S3 surface and the admin UI are separate auth concerns by design.
The admin UI has a login form and a signed session cookie: sign in once
and stay signed in for `KAFUN_ADMIN_SESSION_DAYS` (default 30). Accounts
live on the `/users` page; create the first one there, with
`mix kafun.admin_user create <name>`, or from
`KAFUN_ADMIN_BOOTSTRAP_USER` / `KAFUN_ADMIN_BOOTSTRAP_PASSWORD` on a
fresh deployment. Passwords are stored as PBKDF2-HMAC-SHA512 (600k
iterations, per-user salt) — no plaintext, and no NIF to compile.

Two older credentials still work at the same form, so an existing
deployment keeps working across the upgrade: an access key flagged
"Admin UI" on `/keys` signs in as `<key id>` / `<secret>`, and so does
the `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` env pair. The UI is open
only when none of the three is configured. The S3 surface is gated by
SigV4 + the access key model below.

![object detail — inline image preview, metadata, x-amz-meta round-trip](docs/screenshots/object.png)

![access keys — generate, revoke, rotate](docs/screenshots/keys.png)

(Want this locally? `priv/dev/seed_demo.exs` seeds the demo data these
screenshots were taken against.)

## Auth

Three permission tiers per `(access_key, bucket)` pair:

- `read` — GetObject, HeadObject, ListObjectsV2
- `write` — read + PutObject, DeleteObject, CopyObject, multipart
- `admin` — write + CreateBucket, DeleteBucket, permission management

A grant on the sentinel bucket `*` applies globally. Anonymous requests
are allowed only when the action is read AND the bucket has
`public_read = true`.

SigV4 signatures are verified for every request that carries a
credential — there is no unverified mode. `KAFUN_KEYS` entries are
`id:secret` pairs; a bare id is refused at startup rather than becoming a
key that cannot authenticate.

`KAFUN_AUTH_DISABLED=true` is a recovery-only escape hatch that
short-circuits all gating to allow.

**Presigned URLs** work for both GET and PUT, generated by any S3 client
(`boto3.generate_presigned_url`; `aws s3 presign` for GET) or by kafun itself via
`Kafun.Auth.SigV4.presign/3`. The signature, the HTTP method, the object
path, and the expiry are all covered — a URL minted for an upload cannot
be replayed as a read, and `X-Amz-Expires` is capped at 7 days as in S3.
This is what lets a machine that holds no credential deposit an object:
mint a short-lived PUT URL from a key that has `write` on the bucket, and
hand only the URL to the uploader. The admin UI uses the same mechanism
for its image previews and its per-object "Share link" button.
[docs/presigned-urls.md](./docs/presigned-urls.md) has working examples,
how to limit what the uploader can do, and what each error means. The one
to know up front: boto3 needs `Config(signature_version="s3v4")`.

Secrets are stored in the SQLite index — plaintext by default (the
original trusted-box model), or encrypted at rest with AES-256-GCM when
`KAFUN_MASTER_KEY` is set. Existing rows are encrypted on the next
boot; rotate with `kafun rpc 'Kafun.Vault.rekey("old-master-key")'`.
Losing the master key means re-generating secrets, not losing data.

## Configuration

| Env var                                 | Default                  | Notes |
|-----------------------------------------|--------------------------|-------|
| `KAFUN_ROOT`                            | `${tmp}/kafun` (dev)     | Required in prod. Blob root + default DB location. |
| `KAFUN_DB`                              | `<root>/index.db`        | SQLite metadata file. |
| `KAFUN_HOST` / `KAFUN_PORT`             | `0.0.0.0` / `8333`       | S3 surface. |
| `KAFUN_ADMIN_HOST` / `KAFUN_ADMIN_PORT` | `0.0.0.0` / `8334`       | Admin UI. |
| `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` | `admin` / *(empty)*  | Bootstrap login pair. Prefer an account on `/users`. |
| `KAFUN_ADMIN_BOOTSTRAP_USER` / `..._PASSWORD` | *(empty)*          | Seeds the first `/users` account on boot. Ignored once one exists. |
| `KAFUN_ADMIN_SESSION_DAYS`              | `30`                     | How long "stay signed in" lasts. Enforced server-side. |
| `KAFUN_ADMIN_SECRET`                    | *(per-boot in dev)*      | Session signing key, **required in prod**. 64+ bytes. |
| `KAFUN_ADMIN_ALLOWED_ORIGINS`           | *(empty)*                | Comma-separated CORS origins for the LiveView socket. Empty = no origin check. |
| `KAFUN_PUBLIC_S3_URL`                   | *(falls back to host:port)* | Externally reachable URL of the S3 surface, used for admin UI image previews. |
| `KAFUN_KEYS`                            | *(empty)*                | Bootstrap access keys as `id:secret` pairs → access_keys row + global admin grant. Existing ids are left untouched. |
| `KAFUN_BOOTSTRAP_BUCKETS`               | *(empty)*                | Comma-separated bucket names. Created on boot if absent. |
| `KAFUN_MASTER_KEY`                      | *(empty = plaintext)*    | Encrypts access-key secrets at rest (AES-256-GCM). See Auth. |
| `KAFUN_AUTH_DISABLED`                   | `false`                  | Recovery escape hatch. |
| `KAFUN_LOG_LEVEL`                       | `info`                   | |
| `KAFUN_GC_INTERVAL_SEC`                 | `3600`                   | How often abandoned uploads are cleaned up. `0` disables all scheduled GC. |
| `KAFUN_GC_SWEEP_AT`                     | `04:00`                  | Daily full sweep for orphan blobs and empty folders: `HH:MM` UTC, or `off`. |
| `KAFUN_GC_ABANDON_AFTER_SEC`            | `86400`                  | Multipart uploads older than this get aborted. |
| `KAFUN_GC_BLOB_GRACE_SEC`               | `3600`                   | Orphan blobs / `.tmp.*` older than this get reaped. |
| `KAFUN_ADMIN_MAX_UPLOAD_MB`             | `256`                    | Per-file cap on admin UI upload. |
| `KAFUN_ADMIN_MAX_UPLOAD_FILES`          | `50`                     | Per-wave size for admin UI uploads. Any number of files can be dropped; they upload this many at a time. |

## S3 surface

Implemented and verified against real boto3 + aws-cli:

- **Service:** `ListAllMyBuckets`.
- **Bucket:** `Create`, `Head`, `Delete`, `ListObjectsV2` (delimiter,
  pagination, encoding-type, fetch-owner), `DeleteObjects`.
- **Object:** `Put` (with `If-Match`/`If-None-Match`), `Get` (Range +
  all four conditional headers), `Head`, `Delete`, `Copy` (with the
  `x-amz-copy-source-if-*` namespace), user metadata round-trip
  (`x-amz-meta-*`).
- **Multipart:** `Initiate`, `UploadPart`, `Complete`, `Abort`,
  `ListMultipartUploads`, `ListParts`, `UploadPartCopy`.
- **Sub-resources:** stub responses for `?location|acl|versioning`;
  proper 404 codes for `?policy|cors|lifecycle|tagging`.
- **Wire:** aws-chunked unwrap, `x-amz-request-id` on every response,
  `x-amz-error-code` on HEAD 404s.

Out of scope (not coming): versioning, IAM, SSE-KMS, object lock,
replication, lifecycle rules, bucket policies, website hosting. Use a
different tool if you need those.

Tier-2 polish parked: multi-range Range, `x-amz-bucket-region` header,
list-buckets pagination, object-level tagging stubs, POST-form upload.

## Telemetry

Every handler emits one terminal event with `:duration` (μs) and `:size`
where applicable. Nothing pre-attaches — call
`:telemetry.attach_many/4`.

| Event                                | Measurements                                                   |
|--------------------------------------|----------------------------------------------------------------|
| `[:kafun, :put, :stop]`              | `size`, `duration`                                             |
| `[:kafun, :get, :stop]`              | `size`, `duration`                                             |
| `[:kafun, :delete, :stop]`           | —                                                              |
| `[:kafun, :list, :stop]`             | `count`, `duration`                                            |
| `[:kafun, :multipart, :initiate]`    | —                                                              |
| `[:kafun, :multipart, :upload_part]` | `duration`                                                     |
| `[:kafun, :multipart, :complete]`    | `size`, `parts`, `duration`                                    |
| `[:kafun, :multipart, :abort]`       | —                                                              |
| `[:kafun, :delete_objects, :stop]`   | `count`, `deleted`, `errors`, `duration`                       |
| `[:kafun, :gc, :run]`                | `abandoned_uploads`, `orphan_dirs`, `orphan_blobs`, `duration` |

## Architecture

Two-tier storage. Bytes live at `<root>/<bucket>/<aa>/<bb>/<key>`
(sha1-sharded, two-level fanout). Metadata lives in `<root>/index.db`
keyed by `(bucket, key) WITHOUT ROWID`. Listings hit the index, never
the filesystem. The two stores can drift on a crash mid-write; the GC
reconciles by walking the blob tree and reaping unreferenced files
older than the grace window.

Streaming PUT: `<final>.tmp.<rand>` → drain `Plug.Conn.read_body` in
64 KiB chunks → MD5 inline → `:file.rename` to publish. Multi-GB PUTs
never materialize in memory. aws-chunked encoding is unwrapped in the
same path.

Multipart Complete is ordered: index commit happens *after* the rename,
so a crash leaves an orphan blob (GC reaps) but never a half-installed
index entry.

For the gory details — listing pagination, GC pass design, ACL gate
flow, conditional request ordering — see `CLAUDE.md`.

## Development

```sh
mix deps.get
mix test
KAFUN_ROOT=/tmp/kafun mix run --no-halt
```

Single-test run: `mix test test/kafun_test.exs:LINE`.

## License

[Apache 2.0](./LICENSE)
