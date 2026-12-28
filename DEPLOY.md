# Deploy

Production deployment runbook for kafun on yomi (Void Linux, Docker).

## What's where

| Path | Owner | Purpose |
|------|-------|---------|
| `/srv/kafun/docker-compose.yml` | (you choose) | Compose file. Builds + runs the container. |
| `/srv/kafun/kafun.env` | (you choose) | Env vars — secrets live here, mode 640. |
| `/srv/kafun/src/` | (you choose) | Vestigial. Source tree from the pre-v0.2.1 build-on-the-box deployment; nothing reads it since releases became published images (§3). |
| `/sanzu/objects/` | (you choose) | ZFS dataset, blob storage + SQLite index. Bind-mounted to `/data` in the container. |
| `/backup/kafun/` | (you choose) | Backup destination for the non-ZFS path (§4). Not needed when ZFS snapshots are the backup. |

The "you choose" ownership rows depend on whether you run the container as
root (matches kavita / booksorter on yomi) or as a specific UID. Either
works; pick what fits your operational reflex.

## 1. Initial deploy on yomi

Assumes `/srv/kafun/{docker-compose.yml,kafun.env}` and `/srv/kafun/src/`
already exist (rsync them from a dev checkout — the templates ship in
this repo at the root).

```sh
cd /srv/kafun

# Sanity-check the env file. KAFUN_ADMIN_SECRET, KAFUN_KEYS, and
# RELEASE_COOKIE should all be populated; KAFUN_BOOTSTRAP_BUCKETS should
# list every bucket clients will push into.
$EDITOR kafun.env

# Build the image. Multi-stage Alpine; ~45 MB final.
docker compose build

# Start it.
docker compose up -d

# Confirm both ports answered:
docker compose logs --tail=30
docker compose ps
```

Expected log lines (early):

```
kafun starting: root=/data db=/data/index.db bind=0.0.0.0:8333
Running Kafun.Router with Bandit ...:8333 (http)
Running Kafun.Admin.Endpoint with Bandit ...:8334 (http)
kafun bootstrap: ensuring 10 bucket(s)
```

Smoke-test from the host:

```sh
curl -sS http://localhost:8333/healthz

# Authenticated read. Three details matter, and getting any of them wrong
# makes this pass without proving anything:
#
#   * `x-amz-date` must be present. Without it the credential cannot be
#     extracted at all, the request falls through to the anonymous path,
#     and you are testing nothing.
#   * KAFUN_KEYS is comma-separated `id:secret` pairs — take one entry,
#     then its id.
#   * Point it at a bucket that is NOT public-read. Anonymous reads
#     succeed on a public bucket, so a public one cannot fail this check.
KEY=$(grep ^KAFUN_KEYS /srv/kafun/kafun.env | cut -d= -f2 | cut -d, -f1 | cut -d: -f1)
DATE=$(date -u +%Y%m%d)
AUTH="AWS4-HMAC-SHA256 Credential=$KEY/$DATE/us-east-1/s3/aws4_request, SignedHeaders=host, Signature=00"
curl -sS -o /dev/null -w 'authed list: %{http_code}\n' \
  -H "Authorization: $AUTH" -H "x-amz-date: $(date -u +%Y%m%dT%H%M%SZ)" \
  "http://localhost:8333/<a-private-bucket>?list-type=2&max-keys=1"
#   200 = the key is recognised and its grants work
#   403 = it is not (or you are hitting the anonymous path anyway)

curl -sS -o /dev/null -w 'admin: %{http_code}\n' http://localhost:8334/buckets
#   200 = admin UI is OPEN (no credential configured yet — see §1b)
#   302 = admin UI requires a login, as it should
```

⚠️ Every key has a real secret and every signature is checked, so
`Signature=00` will be **rejected** — that check as written only tells
you the key is recognised, not that it works. To prove a key end to end,
issue a properly signed request: `aws s3api list-objects-v2
--endpoint-url ...`, or `mix kafun.migrate --dry-run` against the
deployment.

## 1b. Admin UI login

The admin UI is **open to anyone who can reach port 8334 until you
configure a credential**. Do that before exposing it.

The credential is an account in the `admin_users` table — a username and
a PBKDF2-hashed password — and you sign in once at `/login` and stay
signed in for `KAFUN_ADMIN_SESSION_DAYS` (default 30). Three ways to get
the first account in:

```sh
# a) Bootstrap from the env file, before the first start. Ignored on
#    every later boot once an account exists, so it will not clobber a
#    password you change in the UI later.
#    (It is a plaintext password in a file — remove it once you are in.)
echo 'KAFUN_ADMIN_BOOTSTRAP_USER=colin'        >> /srv/kafun/kafun.env
echo 'KAFUN_ADMIN_BOOTSTRAP_PASSWORD=…'        >> /srv/kafun/kafun.env
docker compose up -d

# b) Against a running container, no restart, nothing written to disk:
docker exec -it kafun /app/bin/kafun rpc \
  'Kafun.Admin.Accounts.put_user("colin", "the-password")'

# c) From a dev checkout, prompted rather than passed on the command line:
mix kafun.admin_user create colin
```

Then visit `/users` in the UI to add or remove accounts. The **last
account cannot be deleted** — that is the lockout guard.

Two older credentials are still accepted at the same form, so an
existing deployment stays reachable across this upgrade:

- an access key flagged "Admin UI" on `/keys` — key id as the username,
  its secret as the password;
- `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` from the env file.

Once you have a real account, retire both: unflag the key on `/keys`,
drop the env pair, restart.

**If you lock yourself out**, any of these gets you back in without
losing data:

```sh
# Add an account directly (works even with the UI unreachable):
docker exec -it kafun /app/bin/kafun rpc \
  'Kafun.Admin.Accounts.put_user("rescue", "a-temporary-password")'

# Or reopen the UI entirely, from the host, no restart needed:
sqlite3 /sanzu/objects/index.db "DELETE FROM admin_users; UPDATE access_keys SET admin_ui=0"
# …then unset KAFUN_ADMIN_PASSWORD in the env file if it is set.
```

## 1c. A key that can sign preview links

The admin UI renders image previews and share links as presigned URLs,
which means it needs an access key it can sign them *with*: active, a
real (non-empty) secret, and a grant on the bucket being viewed. If no
such key exists, previews on private buckets will not render and the
share button reports that it has nothing to sign with.

Two things commonly leave a deployment without one:

- **A key with no secret cannot sign.** Kafun no longer creates such keys
  (§1d), but one seeded by an older version may still be in the table; it
  can hold a global admin grant and still be unusable here.
- **An `admin_ui`-flagged key is not automatically granted anything.**
  The flag controls dashboard login, not bucket access.

Public-read buckets need no key, since their plain URL already works.

Give it a key of its own rather than reusing the one you log in with:

```
/keys → Generate ("admin UI link signing") → grant it read on *
```

Share links name the key that signed them, and rotating that key is the
only way to revoke a link before it expires. Keeping it separate means
changing your admin login does not invalidate every link you have handed
out, and killing a leaked link does not lock you out of the dashboard.

## 1d. Access keys

Keys are seeded from `KAFUN_KEYS`, a comma-separated list of `id:secret`
pairs. Each one that is new gets a row in `access_keys` and a global
`* : admin` grant. Only the first colon separates, so a secret may
contain them.

**A bare id — no colon, no secret — is refused, with a startup error
naming it.** Earlier versions accepted one and created a key with an
empty secret, which skipped signature verification entirely. That is a
sharper edge than it sounds: for such a key the access key **id is the
whole credential**, and an id is not handled like a secret by anything.
It appears in client config, in URLs, in logs, in error messages and in
documentation examples, on the assumption that it is useless without the
matching secret. Kafun no longer creates keys for which that assumption
is false.

An id already in the table is **left completely alone** on boot. A secret
you rotated in the UI, a grant you narrowed, a key you revoked — none of
them are undone by a restart, and the env value is not re-applied. The
practical consequence is that `KAFUN_KEYS` describes how a deployment was
*seeded*, not what is currently active. Check the table, not the env:

```sh
sqlite3 -readonly /sanzu/objects/index.db \
  "SELECT id, status, COALESCE(datetime(last_used_at,'unixepoch'),'never')
   FROM access_keys;"
```

The global `* : admin` grant the bootstrap hands out is broader than most
clients need. For anything beyond getting a deployment running, generate
a key on `/keys` and grant it only the buckets it uses — `last_used_at`
above then tells you when an over-broad key has gone quiet and is safe to
revoke.

## 2. NPM upstream

Point `objects.harvelab.com` at `yomi:8333`. (Same upstream the seaweed
container used to live behind — no NPM-side change required if you
already had it set up.) For the admin UI, `kafun-admin.harvelab.com` →
`yomi:8334` is the recommended pattern; you can also leave admin
LAN-only and skip an NPM entry.

## 3. Updates

### Code changes

Releases are published as images by CI, so an update is a tag bump — yomi
does not build anything. Pushing a `v*` tag to both remotes publishes
`artifacts.harvelab.com/harvelab/kafun:<version>` from Gitea Actions and
`ghcr.io/4bstractor/kafun:<version>` from GitHub Actions.

```sh
# 1. On your dev box: cut the release and push the tag to both remotes.
#    (The version in mix.exs and a CHANGELOG entry go in first.)
git push origin vX.Y.Z && git push github vX.Y.Z

# 2. Wait for the Gitea Actions run to finish, then confirm the image
#    exists before touching the running deployment:
docker manifest inspect artifacts.harvelab.com/harvelab/kafun:vX.Y.Z >/dev/null \
  && echo published

# 3. On yomi: point the compose file at the new tag and replace.
cd /srv/kafun
cp docker-compose.yml docker-compose.yml.bak-$(grep -oP 'kafun:\Kv[\d.]+' docker-compose.yml)
sed -i 's|kafun:vOLD|kafun:vX.Y.Z|' docker-compose.yml
docker compose pull
docker compose up -d
```

The tag is pinned in `docker-compose.yml` on purpose — `:latest` would
make "what is actually running" depend on when the last pull happened,
which is the thing you most want to know during an incident.

`/srv/kafun/src/` is a leftover from the pre-v0.2.1 deployment, when the
image was built on the box from rsynced source. Nothing reads it now.

### Env-only changes

```sh
$EDITOR /srv/kafun/kafun.env
docker compose up -d         # picks up env_file changes on recreate
```

## 4. Backups

Two things to protect, both under `KAFUN_ROOT`: the blob tree (plain
files, immutable once published — the temp+rename write discipline
means a blob is never modified in place) and the SQLite index (WAL
mode). The two stores tolerate small drift — the GC reconciles on the
next sweep — so a good backup doesn't require stopping the service.

### If the data lives on ZFS (or btrfs / LVM-thin): snapshot the filesystem

A filesystem snapshot captures blobs and index at a single instant —
stronger consistency than anything below, and the recommended path.
SQLite in WAL mode is crash-consistent: a snapshot is a crash image,
and SQLite replays the `-wal` on next open.

Schedule and prune with [sanoid], replicate offsite with `syncoid` /
`zfs send`:

```ini
# /etc/sanoid/sanoid.conf
[sanzu/objects]
        use_template = production

[template_production]
        hourly = 24
        daily = 14
        monthly = 3
        autosnap = yes
        autoprune = yes
```

Restore is a ZFS operation (`zfs rollback` or clone-and-copy); nothing
kafun-specific. Do stop the container before rolling the live dataset
back.

[sanoid]: https://github.com/jimsalterjrs/sanoid

#### Bringing back deleted files

`kafun-restore` puts deleted objects back from a snapshot, details and all,
while kafun keeps running. It ships in the image but runs on the host, since a
container can't read ZFS snapshots:

```sh
docker exec kafun cat /app/host/kafun-restore > /srv/kafun/kafun-restore
chmod +x /srv/kafun/kafun-restore

kafun-restore list                                   # what there is to choose from
kafun-restore --at "2 hours ago" photos 2026/        # show what would come back
kafun-restore --at "2 hours ago" --yes photos 2026/  # do it
```

It only restores what is missing. Files that exist now are never overwritten;
to get an old version of one, add `--into old/`. Every file is checked against
its recorded size and checksum first. `--from DIR` reads any other copy of the
data directory instead of a snapshot. Set `KAFUN_DATA` if yours isn't
`/sanzu/objects`, and `KAFUN_CONTAINER` if it isn't `kafun`.

### If not (ext4 / xfs): index snapshot, then blob rsync

Without atomic snapshots, take the two stores in this order — index
first, blobs second. Every row in the index copy references a blob
that already existed when the rsync started (the index commit always
happens *after* the blob rename), so the blob copy is a superset of
what the index copy needs. The residue is harmless in both directions:
keys deleted during the window leave dangling index rows (those GETs
404 — the data was deleted anyway), keys written during the window
leave orphan blobs (the GC reaps them after the grace window).

```sh
#!/bin/sh -e
# /usr/local/bin/kafun-backup — run daily from cron.
ROOT=/sanzu/objects        # KAFUN_ROOT on the host
DEST=/backup/kafun         # wherever your backups land
TS=$(date -u +%Y%m%d-%H%M%S)

# 1. Index first. VACUUM INTO is a consistent point-in-time copy and
#    is safe to run against the live WAL database from the host.
mkdir -p "$DEST/index"
sqlite3 "$ROOT/index.db" "VACUUM INTO '$DEST/index/kafun-$TS.db'"

# 2. Blob tree second. Published blobs never change, so a live rsync
#    is safe. Skip the live index files, in-flight multipart parts,
#    and temp files — none of them belong in a backup.
rsync -a --delete \
  --exclude 'index.db*' \
  --exclude '.uploads/' \
  --exclude '*.tmp.*' \
  "$ROOT/" "$DEST/blobs/"

# 3. Prune old index snapshots.
find "$DEST/index" -name 'kafun-*.db' -mtime +14 -delete
```

```cron
0 3 * * * /usr/local/bin/kafun-backup
```

For versioned or offsite backups, swap step 2's rsync for restic or
borg pointed at the same source with the same excludes — the ordering
argument is unchanged. If you'd rather not install `sqlite3` on the
host, `docker exec kafun /app/bin/kafun rpc 'Kafun.Backup.run("/data/.backups")'`
produces the same `VACUUM INTO` snapshot from inside the container.

### Stop-the-world (simplest correct thing)

If a few seconds of nightly downtime is acceptable, skip the ordering
argument entirely:

```sh
docker compose stop kafun
cp / rsync / tar ...            # everything under $ROOT, minus .uploads/ and *.tmp.*
docker compose start kafun
```

### Restore

1. Stop the container.
2. Put the blob tree back under `KAFUN_ROOT`.
3. Put the chosen index snapshot back as `<root>/index.db`. Delete any
   stale `index.db-wal` / `index.db-shm` sitting next to it — they
   belong to the dead database, not the restored one.
4. Start the container, then reconcile the drift window immediately
   instead of waiting for the next sweep:
   `docker exec kafun /app/bin/kafun rpc 'Kafun.GC.run_now()'`

## 5. Rollback

If a release is bad, roll the tag back. Every published version stays in
the registry, so this is the same operation as an update pointed
backwards — no rebuild, and no dev box involved:

```sh
cd /srv/kafun
sed -i 's|kafun:vBAD|kafun:vPREVIOUS|' docker-compose.yml
docker compose up -d
```

If you kept the `docker-compose.yml.bak-vPREVIOUS` that §3 writes, moving
it back into place is the same thing and needs no editing under pressure.

The blob tree and SQLite index live outside the container on
`/sanzu/objects/`, so rolling back the image never loses data. If a
bad migration corrupted the index, restore your most recent index
snapshot (see §4) following the Restore steps there — blobs stay in
place, only `index.db` is swapped.

## 6. Day-2 ops

| Task | Command |
|------|---------|
| Container status | `docker compose ps` |
| Live logs | `docker compose logs -f --tail=100` |
| Restart | `docker compose restart` |
| Stop | `docker compose down` |
| Start | `docker compose up -d` |
| Rebuild + apply | `docker compose build && docker compose up -d` |
| Trigger GC | `docker exec kafun /app/bin/kafun rpc 'Kafun.GC.run_now()'` |
| GC status | `docker exec kafun /app/bin/kafun rpc 'Kafun.GC.status()'` |
| Run backup ad hoc | `docker exec kafun /app/bin/kafun rpc 'Kafun.Backup.run("/data/.backups")'` |
| Remote console | `docker exec -it kafun /app/bin/kafun remote` |
| Add/reset an admin login | `docker exec -it kafun /app/bin/kafun rpc 'Kafun.Admin.Accounts.put_user("colin", "new-password")'` |
| List admin logins | `docker exec kafun /app/bin/kafun rpc 'Kafun.Admin.Accounts.list_users() \|> Enum.map(& &1.username)'` |
| Reopen a locked-out admin UI | `sqlite3 /sanzu/objects/index.db "DELETE FROM admin_users; UPDATE access_keys SET admin_ui=0"` (host, no restart) |
| Mint a presigned upload URL | `docker exec kafun /app/bin/kafun rpc 'Kafun.Auth.SigV4.presign(:put, "https://objects.harvelab.com/bucket/key", access_key: "…", secret_key: "…", expires_in: 3600)'` |
| Bucket counts | `docker exec kafun /app/bin/sqlite3 -readonly /data/index.db "SELECT bucket, COUNT(*) FROM objects GROUP BY bucket"` (`sqlite3` not currently in image; run from host instead) |
| Bucket counts (host) | `sqlite3 -readonly /sanzu/objects/index.db "SELECT bucket, COUNT(*) FROM objects GROUP BY bucket"` |

## 7. Migrating from another S3 source

Not part of the initial cutover — we purged seaweed and reconstructed
from origin pipelines. Tooling stays in the repo for any future
S3-to-S3 ingest:

```sh
# From a checkout with deps installed:
mix kafun.migrate \
  --src https://other-s3-host \
  --src-key <ACCESS> \
  --src-secret <SECRET> \
  --dst https://objects.harvelab.com \
  --dst-key <KAFUN_KEY> \
  --bucket some-bucket \
  --concurrency 8
```

Idempotent (HEAD-then-skip on each key); safe to interrupt and resume.
See `lib/kafun/migrate.ex` and `lib/mix/tasks/kafun.migrate.ex` for
the full flag list.

## 8. Alternative: bare-metal / runit

If kafun ever moves to its own dedicated Void VM (or any host where
Docker would be overhead), the `rel/sv/kafun/` runit service +
`rel/kafun.env.example` cover that path. The release built by
`MIX_ENV=prod mix release` is self-contained (bundled ERTS); install
to `/opt/kafun`, drop `kafun.env` at `/etc/kafun/`, symlink the runit
service into `/var/service/`. The `chpst -u` line in the run script
becomes the user gate. Tighter, no Docker daemon, but redundant on a
multi-service box like yomi.

To let kafun make thumbnails, install libvips' command-line tools too: it
runs `vipsthumbnail`. Without it that one setting is refused.
