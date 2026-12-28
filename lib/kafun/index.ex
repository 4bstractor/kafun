defmodule Kafun.Index do
  @moduledoc """
  Metadata index backed by SQLite (WAL), with prepared statements for the hot
  paths. Listing is an indexed range query on `(bucket, key)` — never a
  filesystem walk.

  Two processes, each with its own connection and both running this module:

    * the writer (registered as `Kafun.Index`) makes every change, in order;
    * the reader (`Kafun.Index.Reader`, opened read-only) answers everything
      else, so a write stuck on a slow disk doesn't hold up reads.

  A write returns once it is committed, and the reader sees every committed
  write, so a caller always reads back what it wrote. What the reader does NOT
  see is a write still queued by someone else. Before deleting or overwriting
  something because a row is missing, ask `get_after_writes/2` or
  `get_upload_after_writes/1`: they wait in the writer's queue.
  """

  use GenServer
  alias Exqlite.Sqlite3

  @name __MODULE__
  @reader __MODULE__.Reader

  # Long on purpose. When the disk is swamped, ZFS has held a write for three
  # minutes; failing the request then loses an upload that waiting would save.
  @timeout :timer.minutes(5)

  # `last_used_at` is written at most this often per key. Every authenticated
  # request touches it, so otherwise every GET is also a write.
  @touch_every_seconds 60

  # Placeholders in the `get_any` statement.
  @get_any 10

  defmodule State do
    @moduledoc false
    defstruct [:conn, :stmts, touched: %{}]
  end

  ## Public API

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  # The reader starts second: the writer creates and migrates the database.
  def start_link(opts) do
    children = [
      %{id: :writer, start: {GenServer, :start_link, [__MODULE__, opts, [name: @name]]}},
      %{
        id: :reader,
        start: {GenServer, :start_link, [__MODULE__, {:reader, opts}, [name: @reader]]}
      }
    ]

    Supervisor.start_link(children, strategy: :rest_for_one)
  end

  defp read(request), do: GenServer.call(@reader, request, @timeout)
  defp write(request), do: GenServer.call(@name, request, @timeout)

  @doc """
  Write an object's index row. `meta` is `x-amz-meta-*` user metadata;
  `headers` is the stored standard-header set (`Kafun.ObjectHeaders`).

  A put REPLACES the row, `headers` included — as an S3 PUT does. A caller
  rewriting an existing object's row (a metadata edit, a rename) must pass
  the current `headers` through, or they are dropped.
  """
  @spec put(String.t(), String.t(), non_neg_integer(), String.t(), String.t() | nil, integer(),
            %{optional(String.t()) => String.t()}, Kafun.ObjectHeaders.t()) :: :ok
  def put(bucket, key, size, etag, content_type, mtime, meta \\ %{}, headers \\ %{}) do
    write({:put, bucket, key, size, etag, content_type, mtime, meta, headers})
  end

  @spec get(String.t(), String.t()) ::
          {:ok,
           %{
             size: non_neg_integer(),
             etag: String.t(),
             content_type: String.t() | nil,
             mtime: integer(),
             meta: %{optional(String.t()) => String.t()},
             headers: Kafun.ObjectHeaders.t()
           }}
          | :not_found
  def get(bucket, key), do: read({:get, bucket, key})

  @doc """
  `get/2`, but answered after every write already queued. For callers about to
  delete or overwrite something on the strength of the answer.
  """
  def get_after_writes(bucket, key), do: write({:get, bucket, key})

  @spec delete(String.t(), String.t()) :: :ok
  def delete(bucket, key), do: write({:delete, bucket, key})

  @spec ensure_bucket(String.t()) :: :ok
  def ensure_bucket(name), do: write({:ensure_bucket, name})

  @spec list_buckets() :: [%{name: String.t(), created_at: integer()}]
  def list_buckets, do: read(:list_buckets)

  @doc """
  Per-bucket aggregates — object count and total bytes — for the admin UI's
  buckets index. One scan over `objects` grouped by bucket; fine at homelab
  scale (sqlite handles a few million rows in milliseconds).
  """
  @spec bucket_stats() :: [
          %{
            name: String.t(),
            object_count: non_neg_integer(),
            total_bytes: non_neg_integer(),
            created_at: integer(),
            public_read: boolean()
          }
        ]
  def bucket_stats, do: read(:bucket_stats)

  @spec bucket_exists?(String.t()) :: boolean()
  def bucket_exists?(name), do: read({:bucket_exists?, name})

  @doc """
  Drop a bucket from the index. Errors if it doesn't exist or still holds
  any objects (S3's `BucketNotEmpty` semantics). Removing the on-disk
  shard tree is the caller's job.
  """
  @spec delete_bucket(String.t()) :: :ok | {:error, :not_found | :not_empty}
  def delete_bucket(name), do: write({:delete_bucket, name})

  @doc """
  ListObjectsV2 with prefix + delimiter + pagination.

  Options:
    * `:prefix` — string prefix
    * `:delimiter` — string delimiter (typically "/") to roll up common prefixes
    * `:start_after` — strict (`>`) lower bound from S3 client
    * `:continuation` — inclusive (`>=`) lower bound used for our own continuation tokens
    * `:max_keys` — page size cap (default/cap 1000)

  Returns `{entries, common_prefixes, truncated?, next_lower_bound}`. When truncated,
  `next_lower_bound` is the inclusive lower bound for the next page (caller encodes it).
  """
  @spec list(String.t(), keyword()) ::
          {[%{key: String.t(), size: non_neg_integer(), etag: String.t(), mtime: integer()}],
           [String.t()],
           boolean(),
           String.t() | nil}
  def list(bucket, opts \\ []), do: read({:list, bucket, opts})

  @doc """
  Keys containing `term`, anywhere below `:prefix`. Not an S3 operation; it
  backs the admin UI's search box.

  Matches the part of the key after the prefix, so searching for "std" inside
  `std/` doesn't match everything there. Case is ignored for ASCII letters only
  (SQLite's `lower()`).

  This reads every key under the prefix until it has a page of matches, on the
  one connection everything shares: about 65 ms for a miss over 127k keys on
  yomi. Fine for a person typing; don't put it on a request path.

  Options: `:prefix`, `:continuation` and `:max_keys`, as for `list/2`.
  Returns `{entries, truncated?, next_lower_bound}`.
  """
  def search(bucket, term, opts \\ []) when term != "",
    do: read({:search, bucket, term, opts})

  @doc """
  Re-key rows: `[{%{key:, etag:, size:, mtime:}, new_key}]`. Everything else on
  the row, mtime included, is untouched. Returns one boolean per row: false
  if the row is no longer the one described, or `new_key` exists.

  One transaction, fsynced before this returns, because the caller goes on to
  remove the old blob paths. The index normally runs `synchronous = NORMAL`,
  where a power cut can undo the latest commits; here that would bring back
  rows whose files are gone.
  """
  @spec rekey(String.t(), [{map(), String.t()}]) :: [boolean()]
  def rekey(bucket, moves), do: write({:rekey, bucket, moves})

  @doc "Delete the rows that are still as described. As `rekey/2` otherwise."
  @spec delete_unchanged(String.t(), [map()]) :: [boolean()]
  def delete_unchanged(bucket, files),
    do: write({:delete_unchanged, bucket, files})

  @doc """
  One folder's contents in an order the key index can't give: by `:size`,
  `:mtime` or `:name`, `:asc` or `:desc`. For the admin UI.

  Folders are rows too (`folder?: true`), carrying the total size and newest
  mtime of everything inside them, and sort among the files by those. With
  `:search` the rows are instead the matching keys at any depth, as `search/3`.

  Every page scans the whole prefix: about 70 ms for 127k keys on yomi. The
  same warning as `search/3` applies.

  Options: `:prefix`, `:search`, `:max_keys`, `:continuation` (the returned
  `next`, valid only for the same order). Returns `{rows, truncated?, next}`.
  """
  def list_sorted(bucket, by, dir, opts \\ [])
      when by in [:name, :size, :mtime] and dir in [:asc, :desc],
      do: read({:list_sorted, bucket, by, dir, opts})

  @spec init_upload(String.t(), String.t(), String.t(), String.t() | nil,
                    %{optional(String.t()) => String.t()}, Kafun.ObjectHeaders.t()) :: :ok
  def init_upload(upload_id, bucket, key, content_type, meta \\ %{}, headers \\ %{}) do
    write({:init_upload, upload_id, bucket, key, content_type, meta, headers})
  end

  @spec get_upload(String.t()) ::
          {:ok,
           %{
             bucket: String.t(),
             key: String.t(),
             content_type: String.t() | nil,
             meta: %{optional(String.t()) => String.t()},
             headers: Kafun.ObjectHeaders.t()
           }}
          | :not_found
  def get_upload(upload_id), do: read({:get_upload, upload_id})

  @doc "`get_upload/1`, answered after every write already queued."
  def get_upload_after_writes(upload_id), do: write({:get_upload, upload_id})

  @spec record_part(String.t(), pos_integer(), non_neg_integer(), String.t(), integer()) :: :ok
  def record_part(upload_id, part_number, size, etag, mtime) do
    write({:record_part, upload_id, part_number, size, etag, mtime})
  end

  @spec list_parts(String.t()) ::
          [%{part_number: pos_integer(), size: non_neg_integer(), etag: String.t(), mtime: integer()}]
  def list_parts(upload_id), do: read({:list_parts, upload_id})

  @doc """
  Paginated `parts` listing. `part_number_marker` is exclusive (S3 semantics).
  Returns `{entries, truncated?, next_marker}`.
  """
  @spec list_parts_paged(String.t(), keyword()) ::
          {[%{part_number: pos_integer(), size: non_neg_integer(), etag: String.t(), mtime: integer()}],
           boolean(), pos_integer() | nil}
  def list_parts_paged(upload_id, opts \\ []) do
    read({:list_parts_paged, upload_id, opts})
  end

  @doc """
  Paginated multipart-upload listing for a bucket.

  Options: `:prefix`, `:key_marker` (default ""), `:upload_id_marker` (default ""),
  `:max_uploads` (default/cap 1000). Cursor is the `(key, upload_id)` pair —
  matches S3 semantics. Returns `{entries, truncated?, next_key, next_upload_id}`.
  """
  @spec list_uploads(String.t(), keyword()) ::
          {[%{key: String.t(), upload_id: String.t(), initiated_at: integer()}],
           boolean(), String.t() | nil, String.t() | nil}
  def list_uploads(bucket, opts \\ []), do: read({:list_uploads, bucket, opts})

  @spec clear_upload(String.t()) :: :ok
  def clear_upload(upload_id), do: write({:clear_upload, upload_id})

  @spec list_abandoned_uploads(integer()) :: [String.t()]
  def list_abandoned_uploads(before_unix_seconds) do
    read({:list_abandoned_uploads, before_unix_seconds})
  end

  @doc """
  Cross-bucket listing of every in-flight multipart upload, newest first.
  For the admin UI; not paginated since a homelab won't realistically have
  more than a few dozen at once.
  """
  @spec list_all_uploads() ::
          [%{bucket: String.t(), key: String.t(), upload_id: String.t(),
             initiated_at: integer(), parts: non_neg_integer()}]
  def list_all_uploads, do: read(:list_all_uploads)

  @doc """
  Snapshot the SQLite database to `target_path` via `VACUUM INTO`. Produces
  a single consistent file even with WAL enabled and concurrent writers.
  Caller is responsible for the destination directory existing and being
  writeable. Times out at 30s — `VACUUM INTO` on a multi-GB index can be
  slow and we don't want to block the GenServer for arbitrarily long.
  """
  @spec backup_to(Path.t()) :: :ok | {:error, term()}
  def backup_to(target_path), do: write({:backup_to, target_path})

  ## Access keys + grants — ACL surface.

  @type access_key_record :: %{
          id: String.t(),
          secret: String.t(),
          description: String.t(),
          status: :active | :revoked,
          created_at: integer(),
          revoked_at: integer() | nil,
          last_used_at: integer() | nil,
          admin_ui: boolean()
        }

  @type permission :: :read | :write | :admin

  @doc "Insert a new access key. Idempotent — re-creating an existing id replaces nothing (no-op)."
  @spec create_access_key(String.t(), String.t(), String.t()) :: :ok
  def create_access_key(id, secret, description \\ "") do
    write({:create_access_key, id, Kafun.Vault.encrypt(secret), description})
  end

  @spec get_access_key(String.t()) :: {:ok, access_key_record()} | :not_found
  def get_access_key(id), do: read({:get_access_key, id})

  @doc "Lists every key, both active and revoked. Caller filters."
  @spec list_access_keys() :: [access_key_record()]
  def list_access_keys, do: read(:list_access_keys)

  @spec revoke_access_key(String.t()) :: :ok | :not_found
  def revoke_access_key(id), do: write({:revoke_access_key, id})

  @spec set_access_key_secret(String.t(), String.t()) :: :ok | :not_found
  def set_access_key_secret(id, secret) do
    write({:set_access_key_secret, id, Kafun.Vault.encrypt(secret)})
  end

  @doc "Allow (or disallow) this key to authenticate to the admin UI. See `Kafun.Admin.Auth`."
  @spec set_access_key_admin_ui(String.t(), boolean()) :: :ok | :not_found
  def set_access_key_admin_ui(id, allowed?) do
    write({:set_access_key_admin_ui, id, allowed?})
  end

  @doc "True when at least one active, non-empty-secret key has admin_ui — i.e. key auth is in play."
  @spec admin_ui_keys?() :: boolean()
  def admin_ui_keys?, do: read(:admin_ui_keys?)

  ## Admin UI users.
  ##
  ## Separate from `access_keys` on purpose: an access key is a machine
  ## credential for the S3 wire, a user is a person logging into the admin
  ## UI. They authenticate through the same form (see `Kafun.Admin.Accounts`)
  ## but nothing else about them is shared — a user has no grants and can
  ## never sign an S3 request.

  @type admin_user_record :: %{
          username: String.t(),
          password_hash: String.t(),
          created_at: integer(),
          last_login_at: integer() | nil
        }

  @doc """
  Create the user, or replace an existing user's password hash. The caller
  is responsible for hashing — the Index never sees a plaintext password.
  """
  @spec put_admin_user(String.t(), String.t()) :: :ok
  def put_admin_user(username, password_hash) do
    write({:put_admin_user, username, password_hash})
  end

  @spec get_admin_user(String.t()) :: {:ok, admin_user_record()} | :not_found
  def get_admin_user(username), do: read({:get_admin_user, username})

  @spec list_admin_users() :: [admin_user_record()]
  def list_admin_users, do: read(:list_admin_users)

  @spec delete_admin_user(String.t()) :: :ok | :not_found | :last_user
  def delete_admin_user(username), do: write({:delete_admin_user, username})

  @doc "How many admin users exist. Zero means password login is not configured yet."
  @spec count_admin_users() :: non_neg_integer()
  def count_admin_users, do: read(:count_admin_users)

  @doc "Best-effort touch of last_login_at. Cast — never blocks the login path."
  @spec touch_admin_user_login(String.t()) :: :ok
  def touch_admin_user_login(username) do
    GenServer.cast(@name, {:touch_admin_user_login, username, System.system_time(:second)})
  end

  @doc """
  One-way migration: encrypt any plaintext, non-empty secrets under the
  current master key. No-op when the vault is disabled. Returns the number
  of rows rewritten. Called on boot by `Kafun.Application`.
  """
  @spec encrypt_plaintext_secrets() :: non_neg_integer()
  def encrypt_plaintext_secrets, do: write(:encrypt_plaintext_secrets)

  @doc """
  Rotation: decrypt every encrypted secret with `old_master`, re-encrypt
  under the current `KAFUN_MASTER_KEY` (or back to plaintext when unset).
  Plaintext rows are picked up too when the vault is enabled. All-or-nothing:
  if any row fails to decrypt, nothing is written.
  """
  @spec rekey_secrets(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def rekey_secrets(old_master), do: write({:rekey_secrets, old_master})

  @spec set_access_key_description(String.t(), String.t()) :: :ok | :not_found
  def set_access_key_description(id, description) do
    write({:set_access_key_description, id, description})
  end

  @doc """
  Best-effort touch of last_used_at, to within a minute. Cast — no reply, never
  blocks the request path.
  """
  @spec touch_access_key_last_used(String.t()) :: :ok
  def touch_access_key_last_used(id) do
    GenServer.cast(@name, {:touch_access_key_last_used, id, System.system_time(:second)})
  end

  @doc "Upsert a per-bucket grant. `bucket` may be the sentinel `\"*\"` for global."
  @spec upsert_grant(String.t(), String.t(), permission()) :: :ok
  def upsert_grant(access_key_id, bucket, permission) when permission in [:read, :write, :admin] do
    write({:upsert_grant, access_key_id, bucket, permission})
  end

  @spec delete_grant(String.t(), String.t()) :: :ok
  def delete_grant(access_key_id, bucket) do
    write({:delete_grant, access_key_id, bucket})
  end

  @spec list_bucket_grants(String.t()) ::
          [%{access_key_id: String.t(), permission: permission(), granted_at: integer()}]
  def list_bucket_grants(bucket), do: read({:list_bucket_grants, bucket})

  @spec list_grants_for_key(String.t()) ::
          [%{bucket: String.t(), permission: permission(), granted_at: integer()}]
  def list_grants_for_key(access_key_id) do
    read({:list_grants_for_key, access_key_id})
  end

  @doc """
  The effective permission this `access_key_id` holds on `bucket`. Considers
  both the specific-bucket grant and any global `*` grant; returns the
  *highest* tier across both. The sentinel `\"*\"` access_key_id models
  anonymous access — anonymous-public buckets get a read grant materialised
  on toggle.
  """
  @spec effective_grant(String.t(), String.t()) :: permission() | :none
  def effective_grant(access_key_id, bucket) do
    read({:effective_grant, access_key_id, bucket})
  end

  @spec set_bucket_public_read(String.t(), boolean()) :: :ok
  def set_bucket_public_read(bucket, public?) do
    write({:set_bucket_public_read, bucket, public?})
  end

  @spec bucket_public_read?(String.t()) :: boolean()
  def bucket_public_read?(bucket), do: read({:bucket_public_read?, bucket})

  @doc """
  The `Cache-Control` served for objects in `bucket` that were stored with
  neither `Cache-Control` nor `Expires`. `""` means none is set. Applied when
  serving (`Kafun.ObjectHeaders.effective/1`), so a change covers objects
  already in the bucket.
  """
  @spec bucket_default_cache_control(String.t()) :: String.t()
  def bucket_default_cache_control(bucket),
    do: read({:bucket_default_cache_control, bucket})

  @doc "Set it; `\"\"` clears it. Refuses a value that isn't valid `Cache-Control` syntax."
  @spec set_bucket_default_cache_control(String.t(), String.t()) :: :ok | {:error, :invalid}
  def set_bucket_default_cache_control(bucket, value) do
    if value == "" or Kafun.ObjectHeaders.valid_cache_control?(value) do
      write({:set_bucket_default_cache_control, bucket, value})
    else
      {:error, :invalid}
    end
  end

  @doc "Where the smaller copies of this bucket's images are: `Kafun.Copies`."
  @spec bucket_copy_patterns(String.t()) :: Kafun.Copies.patterns()
  def bucket_copy_patterns(bucket), do: read({:bucket_copy_patterns, bucket})

  def set_bucket_copy_patterns(bucket, thumb, preview, make \\ false),
    do: write({:set_bucket_copy_patterns, bucket, thumb, preview, make})

  @doc "The buckets whose copies kafun makes, with their patterns."
  def making_buckets, do: read(:making_buckets)

  @doc "Which of up to #{@get_any} keys exist, as listing rows."
  def get_any(bucket, keys) when length(keys) <= @get_any, do: read({:get_any, bucket, keys})

  @doc """
  Put old rows back, for `Kafun.Restore`, unless their key exists. `meta` and
  `headers` are the stored JSON. Returns one boolean per row: true if it went in.
  """
  def restore_rows(bucket, rows), do: write({:restore_rows, bucket, rows})

  ## Server

  @impl true
  def init({:reader, opts}) do
    Process.flag(:trap_exit, true)
    {:ok, conn} = Sqlite3.open(Keyword.fetch!(opts, :db_path), mode: :readonly)

    for pragma <- ["temp_store = MEMORY", "mmap_size = 268435456", "busy_timeout = 5000"],
        do: :ok = Sqlite3.execute(conn, "PRAGMA #{pragma}")

    {:ok, %State{conn: conn, stmts: prepare_all(conn)}}
  end

  def init(opts) do
    Process.flag(:trap_exit, true)
    db_path = Keyword.fetch!(opts, :db_path)
    File.mkdir_p!(Path.dirname(db_path))
    {:ok, conn} = Sqlite3.open(db_path)

    Enum.each(
      [
        "PRAGMA journal_mode = WAL",
        "PRAGMA synchronous = NORMAL",
        "PRAGMA temp_store = MEMORY",
        "PRAGMA mmap_size = 268435456",
        "PRAGMA busy_timeout = 5000",
        "PRAGMA foreign_keys = ON"
      ],
      &(:ok = Sqlite3.execute(conn, &1))
    )

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS objects (
        bucket       TEXT NOT NULL,
        key          TEXT NOT NULL,
        size         INTEGER NOT NULL,
        etag         TEXT NOT NULL,
        content_type TEXT,
        mtime        INTEGER NOT NULL,
        meta         TEXT NOT NULL DEFAULT '{}',
        headers      TEXT NOT NULL DEFAULT '{}',
        PRIMARY KEY (bucket, key)
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS buckets (
        name        TEXT PRIMARY KEY,
        created_at  INTEGER NOT NULL,
        public_read INTEGER NOT NULL DEFAULT 0,
        default_cache_control TEXT NOT NULL DEFAULT '',
        thumb_pattern TEXT NOT NULL DEFAULT '',
        preview_pattern TEXT NOT NULL DEFAULT '',
        make_copies INTEGER NOT NULL DEFAULT 0
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS access_keys (
        id           TEXT PRIMARY KEY,
        secret       TEXT NOT NULL DEFAULT '',
        description  TEXT NOT NULL DEFAULT '',
        status       TEXT NOT NULL DEFAULT 'active',
        created_at   INTEGER NOT NULL,
        revoked_at   INTEGER,
        last_used_at INTEGER
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS admin_users (
        username      TEXT PRIMARY KEY,
        password_hash TEXT NOT NULL,
        created_at    INTEGER NOT NULL,
        last_login_at INTEGER
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS bucket_grants (
        access_key_id TEXT NOT NULL,
        bucket        TEXT NOT NULL,
        permission    TEXT NOT NULL,
        granted_at    INTEGER NOT NULL,
        PRIMARY KEY (access_key_id, bucket)
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS uploads (
        upload_id    TEXT PRIMARY KEY,
        bucket       TEXT NOT NULL,
        key          TEXT NOT NULL,
        content_type TEXT,
        initiated_at INTEGER NOT NULL,
        meta         TEXT NOT NULL DEFAULT '{}',
        headers      TEXT NOT NULL DEFAULT '{}'
      ) WITHOUT ROWID
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE IF NOT EXISTS parts (
        upload_id   TEXT NOT NULL,
        part_number INTEGER NOT NULL,
        size        INTEGER NOT NULL,
        etag        TEXT NOT NULL,
        mtime       INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (upload_id, part_number)
      ) WITHOUT ROWID
      """)

    # Idempotent migrations for legacy DBs.
    Enum.each(
      [
        "ALTER TABLE parts ADD COLUMN mtime INTEGER NOT NULL DEFAULT 0",
        "ALTER TABLE objects ADD COLUMN meta TEXT NOT NULL DEFAULT '{}'",
        "ALTER TABLE uploads ADD COLUMN meta TEXT NOT NULL DEFAULT '{}'",
        "ALTER TABLE buckets ADD COLUMN public_read INTEGER NOT NULL DEFAULT 0",
        "ALTER TABLE access_keys ADD COLUMN admin_ui INTEGER NOT NULL DEFAULT 0",
        "ALTER TABLE objects ADD COLUMN headers TEXT NOT NULL DEFAULT '{}'",
        "ALTER TABLE uploads ADD COLUMN headers TEXT NOT NULL DEFAULT '{}'",
        "ALTER TABLE buckets ADD COLUMN default_cache_control TEXT NOT NULL DEFAULT ''",
        "ALTER TABLE buckets ADD COLUMN thumb_pattern TEXT NOT NULL DEFAULT ''",
        "ALTER TABLE buckets ADD COLUMN preview_pattern TEXT NOT NULL DEFAULT ''",
        "ALTER TABLE buckets ADD COLUMN make_copies INTEGER NOT NULL DEFAULT 0"
      ],
      fn sql ->
        case Sqlite3.execute(conn, sql) do
          :ok -> :ok
          {:error, _already_exists} -> :ok
        end
      end
    )

    # Indexes for the multipart-listing and GC paths. PK on `uploads` is
    # `upload_id` so listing-by-bucket would otherwise scan the whole table.
    :ok =
      Sqlite3.execute(conn, """
      CREATE INDEX IF NOT EXISTS uploads_bucket_key
      ON uploads(bucket, key, upload_id)
      """)

    :ok =
      Sqlite3.execute(conn, """
      CREATE INDEX IF NOT EXISTS uploads_initiated_at
      ON uploads(initiated_at)
      """)

    {:ok, %State{conn: conn, stmts: prepare_all(conn)}}
  end

  defp prepare_all(conn) do
    %{
      put:
        prep(conn, """
        INSERT INTO objects (bucket, key, size, etag, content_type, mtime, meta, headers)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (bucket, key) DO UPDATE SET
          size = excluded.size,
          etag = excluded.etag,
          content_type = excluded.content_type,
          mtime = excluded.mtime,
          meta = excluded.meta,
          headers = excluded.headers
        """),
      get:
        prep(conn, """
        SELECT size, etag, content_type, mtime, meta, headers,
               COALESCE((SELECT default_cache_control FROM buckets WHERE name = objects.bucket), '')
        FROM objects WHERE bucket = ? AND key = ?
        """),
      restore_row:
        prep(conn, """
        INSERT OR IGNORE INTO objects (bucket, key, size, etag, content_type, mtime, meta, headers)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """),
      delete: prep(conn, "DELETE FROM objects WHERE bucket = ? AND key = ?"),
      delete_unchanged:
        prep(conn, """
        DELETE FROM objects WHERE bucket = ? AND key = ? AND etag = ? AND size = ? AND mtime = ?
        """),
      rekey:
        prep(conn, """
        UPDATE objects SET key = ?6
        WHERE bucket = ?1 AND key = ?2 AND etag = ?3 AND size = ?4 AND mtime = ?5
          AND NOT EXISTS (SELECT 1 FROM objects WHERE bucket = ?1 AND key = ?6)
        """),
      ensure_bucket:
        prep(conn, "INSERT OR IGNORE INTO buckets (name, created_at) VALUES (?, ?)"),
      list_buckets: prep(conn, "SELECT name, created_at FROM buckets ORDER BY name"),
      bucket_stats:
        prep(conn, """
        SELECT b.name,
               b.created_at,
               COALESCE((SELECT COUNT(*) FROM objects WHERE bucket = b.name), 0),
               COALESCE((SELECT SUM(size) FROM objects WHERE bucket = b.name), 0),
               b.public_read
        FROM buckets b ORDER BY b.name
        """),
      bucket_exists: prep(conn, "SELECT 1 FROM buckets WHERE name = ? LIMIT 1"),
      bucket_has_objects: prep(conn, "SELECT 1 FROM objects WHERE bucket = ? LIMIT 1"),
      delete_bucket: prep(conn, "DELETE FROM buckets WHERE name = ?"),
      bucket_public_read: prep(conn, "SELECT public_read FROM buckets WHERE name = ? LIMIT 1"),
      bucket_default_cache_control:
        prep(conn, "SELECT default_cache_control FROM buckets WHERE name = ? LIMIT 1"),
      bucket_copy_patterns:
        prep(conn, "SELECT thumb_pattern, preview_pattern, make_copies FROM buckets WHERE name = ? LIMIT 1"),
      making_buckets:
        prep(conn, "SELECT name, thumb_pattern, preview_pattern FROM buckets WHERE make_copies = 1"),
      get_any:
        prep(conn, """
        SELECT key, size, etag, mtime FROM objects
        WHERE bucket = ? AND key IN (#{Enum.map_join(1..@get_any, ", ", fn _ -> "?" end)})
        """),
      set_bucket_copy_patterns:
        prep(conn, "UPDATE buckets SET thumb_pattern = ?, preview_pattern = ?, make_copies = ? WHERE name = ?"),
      set_bucket_default_cache_control:
        prep(conn, "UPDATE buckets SET default_cache_control = ? WHERE name = ?"),
      set_bucket_public_read: prep(conn, "UPDATE buckets SET public_read = ? WHERE name = ?"),
      create_access_key:
        prep(conn, """
        INSERT OR IGNORE INTO access_keys (id, secret, description, status, created_at)
        VALUES (?, ?, ?, 'active', ?)
        """),
      get_access_key:
        prep(conn, """
        SELECT id, secret, description, status, created_at, revoked_at, last_used_at, admin_ui
        FROM access_keys WHERE id = ?
        """),
      list_access_keys:
        prep(conn, """
        SELECT id, secret, description, status, created_at, revoked_at, last_used_at, admin_ui
        FROM access_keys ORDER BY created_at DESC
        """),
      revoke_access_key:
        prep(conn, "UPDATE access_keys SET status = 'revoked', revoked_at = ? WHERE id = ?"),
      set_access_key_secret:
        prep(conn, "UPDATE access_keys SET secret = ? WHERE id = ?"),
      set_access_key_description:
        prep(conn, "UPDATE access_keys SET description = ? WHERE id = ?"),
      set_access_key_admin_ui:
        prep(conn, "UPDATE access_keys SET admin_ui = ? WHERE id = ?"),
      upsert_admin_user:
        prep(conn, """
        INSERT INTO admin_users (username, password_hash, created_at)
        VALUES (?, ?, ?)
        ON CONFLICT(username) DO UPDATE SET password_hash = excluded.password_hash
        """),
      get_admin_user:
        prep(conn, """
        SELECT username, password_hash, created_at, last_login_at
        FROM admin_users WHERE username = ?
        """),
      list_admin_users:
        prep(conn, """
        SELECT username, password_hash, created_at, last_login_at
        FROM admin_users ORDER BY username
        """),
      delete_admin_user: prep(conn, "DELETE FROM admin_users WHERE username = ?"),
      count_admin_users: prep(conn, "SELECT COUNT(*) FROM admin_users"),
      touch_admin_user_login:
        prep(conn, "UPDATE admin_users SET last_login_at = ? WHERE username = ?"),
      admin_ui_keys:
        prep(conn, """
        SELECT 1 FROM access_keys
        WHERE status = 'active' AND admin_ui = 1 AND secret != '' LIMIT 1
        """),
      touch_access_key_last_used:
        prep(conn, "UPDATE access_keys SET last_used_at = ? WHERE id = ?"),
      upsert_grant:
        prep(conn, """
        INSERT INTO bucket_grants (access_key_id, bucket, permission, granted_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT (access_key_id, bucket) DO UPDATE SET
          permission = excluded.permission,
          granted_at = excluded.granted_at
        """),
      delete_grant:
        prep(conn, "DELETE FROM bucket_grants WHERE access_key_id = ? AND bucket = ?"),
      list_bucket_grants:
        prep(conn, """
        SELECT access_key_id, permission, granted_at FROM bucket_grants
        WHERE bucket = ? ORDER BY granted_at
        """),
      list_grants_for_key:
        prep(conn, """
        SELECT bucket, permission, granted_at FROM bucket_grants
        WHERE access_key_id = ? ORDER BY bucket
        """),
      effective_grant:
        prep(conn, """
        SELECT permission FROM bucket_grants
        WHERE access_key_id = ? AND bucket IN (?, '*')
        """),
      list_open:
        prep(conn, """
        SELECT key, size, etag, mtime FROM objects
        WHERE bucket = ? AND key >= ?
        ORDER BY key LIMIT ?
        """),
      search:
        prep(conn, """
        SELECT key, size, etag, mtime FROM objects
        WHERE bucket = ? AND key >= ? AND key < ?
          AND instr(lower(substr(key, length(?) + 1)), lower(?)) > 0
        ORDER BY key LIMIT ?
        """),
      list_range:
        prep(conn, """
        SELECT key, size, etag, mtime FROM objects
        WHERE bucket = ? AND key >= ? AND key < ?
        ORDER BY key LIMIT ?
        """),
      init_upload:
        prep(conn, """
        INSERT INTO uploads (upload_id, bucket, key, content_type, initiated_at, meta, headers)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """),
      get_upload:
        prep(conn, """
        SELECT bucket, key, content_type, meta, headers FROM uploads WHERE upload_id = ?
        """),
      record_part:
        prep(conn, """
        INSERT INTO parts (upload_id, part_number, size, etag, mtime)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (upload_id, part_number) DO UPDATE SET
          size = excluded.size, etag = excluded.etag, mtime = excluded.mtime
        """),
      list_parts:
        prep(conn, """
        SELECT part_number, size, etag, mtime FROM parts
        WHERE upload_id = ? ORDER BY part_number
        """),
      list_parts_paged:
        prep(conn, """
        SELECT part_number, size, etag, mtime FROM parts
        WHERE upload_id = ? AND part_number > ?
        ORDER BY part_number LIMIT ?
        """),
      drop_parts: prep(conn, "DELETE FROM parts WHERE upload_id = ?"),
      drop_upload: prep(conn, "DELETE FROM uploads WHERE upload_id = ?"),
      abandoned_uploads:
        prep(conn, "SELECT upload_id FROM uploads WHERE initiated_at < ? ORDER BY initiated_at"),
      list_uploads_all:
        prep(conn, """
        SELECT key, upload_id, initiated_at FROM uploads
        WHERE bucket = ?
          AND (key > ? OR (key = ? AND upload_id > ?))
        ORDER BY key, upload_id LIMIT ?
        """),
      list_all_uploads:
        prep(conn, """
        SELECT u.bucket, u.key, u.upload_id, u.initiated_at,
               COALESCE((SELECT COUNT(*) FROM parts WHERE upload_id = u.upload_id), 0)
        FROM uploads u
        ORDER BY u.initiated_at DESC
        """),
      list_uploads_prefix:
        prep(conn, """
        SELECT key, upload_id, initiated_at FROM uploads
        WHERE bucket = ?
          AND (key > ? OR (key = ? AND upload_id > ?))
          AND key >= ? AND key < ?
        ORDER BY key, upload_id LIMIT ?
        """)
    }
  end

  defp prep(conn, sql) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    stmt
  end

  @impl true
  def handle_call({:put, b, k, sz, etag, ct, mt, meta, headers}, _from, state) do
    run(state, :put, [b, k, sz, etag, ct, mt, encode_meta(meta), encode_meta(headers)])
    ensure_bucket_inline(state, b)
    {:reply, :ok, state}
  end

  def handle_call({:get, b, k}, _from, state) do
    case fetch_one(state, :get, [b, k]) do
      [size, etag, ct, mtime, meta_json, headers_json, default_cc] ->
        {:reply,
         {:ok,
          %{
            size: size,
            etag: etag,
            content_type: ct,
            mtime: mtime,
            meta: decode_meta(meta_json),
            headers: decode_meta(headers_json),
            # The bucket's, not the object's: kept out of `headers` so that
            # callers copying a row's headers don't store it on the object.
            default_cache_control: default_cc
          }}, state}

      nil ->
        {:reply, :not_found, state}
    end
  end

  def handle_call({:delete, b, k}, _from, state) do
    run(state, :delete, [b, k])
    {:reply, :ok, state}
  end

  def handle_call({:ensure_bucket, name}, _from, state) do
    ensure_bucket_inline(state, name)
    {:reply, :ok, state}
  end

  def handle_call(:list_buckets, _from, state) do
    rows = fetch_all(state, :list_buckets, [])
    out = Enum.map(rows, fn [n, ts] -> %{name: n, created_at: ts} end)
    {:reply, out, state}
  end

  def handle_call(:bucket_stats, _from, state) do
    rows = fetch_all(state, :bucket_stats, [])

    out =
      Enum.map(rows, fn [n, ts, count, bytes, public_read] ->
        %{
          name: n,
          created_at: ts,
          object_count: count,
          total_bytes: bytes || 0,
          public_read: public_read == 1
        }
      end)

    {:reply, out, state}
  end

  def handle_call({:bucket_exists?, name}, _from, state) do
    exists =
      case fetch_one(state, :bucket_exists, [name]) do
        [_] -> true
        _ -> false
      end

    {:reply, exists, state}
  end

  def handle_call({:delete_bucket, name}, _from, state) do
    reply =
      cond do
        fetch_one(state, :bucket_exists, [name]) == nil ->
          {:error, :not_found}

        fetch_one(state, :bucket_has_objects, [name]) != nil ->
          {:error, :not_empty}

        true ->
          run(state, :delete_bucket, [name])
          :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:bucket_public_read?, name}, _from, state) do
    reply =
      case fetch_one(state, :bucket_public_read, [name]) do
        [1] -> true
        _ -> false
      end

    {:reply, reply, state}
  end

  def handle_call({:bucket_default_cache_control, name}, _from, state) do
    reply =
      case fetch_one(state, :bucket_default_cache_control, [name]) do
        [value] -> value
        nil -> ""
      end

    {:reply, reply, state}
  end

  def handle_call({:bucket_copy_patterns, name}, _from, state) do
    [thumb, preview, make] = fetch_one(state, :bucket_copy_patterns, [name]) || ["", "", 0]
    {:reply, %{thumb: thumb, preview: preview, make: make == 1}, state}
  end

  def handle_call({:set_bucket_copy_patterns, name, thumb, preview, make}, _from, state) do
    run(state, :set_bucket_copy_patterns, [thumb, preview, bool_to_int(make), name])
    {:reply, :ok, state}
  end

  def handle_call(:making_buckets, _from, state) do
    rows = fetch_all(state, :making_buckets, [])
    {:reply, for([b, thumb, preview] <- rows, do: %{bucket: b, thumb: thumb, preview: preview}), state}
  end

  def handle_call({:get_any, bucket, keys}, _from, state) do
    padded = keys ++ List.duplicate(nil, @get_any - length(keys))

    rows =
      for [k, size, etag, mtime] <- fetch_all(state, :get_any, [bucket | padded]),
          do: %{key: k, size: size, etag: etag, mtime: mtime}

    {:reply, rows, state}
  end

  def handle_call({:set_bucket_default_cache_control, name, value}, _from, state) do
    run(state, :set_bucket_default_cache_control, [value, name])
    {:reply, :ok, state}
  end

  def handle_call({:set_bucket_public_read, name, public?}, _from, state) do
    run(state, :set_bucket_public_read, [bool_to_int(public?), name])
    {:reply, :ok, state}
  end

  def handle_call({:create_access_key, id, secret, description}, _from, state) do
    run(state, :create_access_key, [id, secret, description, System.system_time(:second)])
    {:reply, :ok, state}
  end

  def handle_call({:get_access_key, id}, _from, state) do
    case fetch_one(state, :get_access_key, [id]) do
      nil -> {:reply, :not_found, state}
      row -> {:reply, {:ok, access_key_row(row)}, state}
    end
  end

  def handle_call(:list_access_keys, _from, state) do
    rows = fetch_all(state, :list_access_keys, [])
    {:reply, Enum.map(rows, &access_key_row/1), state}
  end

  def handle_call({:revoke_access_key, id}, _from, state) do
    if fetch_one(state, :get_access_key, [id]) == nil do
      {:reply, :not_found, state}
    else
      run(state, :revoke_access_key, [System.system_time(:second), id])
      {:reply, :ok, state}
    end
  end

  def handle_call({:set_access_key_secret, id, secret}, _from, state) do
    if fetch_one(state, :get_access_key, [id]) == nil do
      {:reply, :not_found, state}
    else
      run(state, :set_access_key_secret, [secret, id])
      {:reply, :ok, state}
    end
  end

  def handle_call({:set_access_key_description, id, desc}, _from, state) do
    if fetch_one(state, :get_access_key, [id]) == nil do
      {:reply, :not_found, state}
    else
      run(state, :set_access_key_description, [desc, id])
      {:reply, :ok, state}
    end
  end

  def handle_call({:set_access_key_admin_ui, id, allowed?}, _from, state) do
    if fetch_one(state, :get_access_key, [id]) == nil do
      {:reply, :not_found, state}
    else
      run(state, :set_access_key_admin_ui, [bool_to_int(allowed?), id])
      {:reply, :ok, state}
    end
  end

  def handle_call(:admin_ui_keys?, _from, state) do
    {:reply, fetch_one(state, :admin_ui_keys, []) != nil, state}
  end

  def handle_call({:put_admin_user, username, hash}, _from, state) do
    run(state, :upsert_admin_user, [username, hash, System.system_time(:second)])
    {:reply, :ok, state}
  end

  def handle_call({:get_admin_user, username}, _from, state) do
    case fetch_one(state, :get_admin_user, [username]) do
      nil -> {:reply, :not_found, state}
      row -> {:reply, {:ok, admin_user_row(row)}, state}
    end
  end

  def handle_call(:list_admin_users, _from, state) do
    {:reply, state |> fetch_all(:list_admin_users, []) |> Enum.map(&admin_user_row/1), state}
  end

  def handle_call({:delete_admin_user, username}, _from, state) do
    cond do
      fetch_one(state, :get_admin_user, [username]) == nil ->
        {:reply, :not_found, state}

      # Refuse to remove the last account — that is how an operator locks
      # themselves out of their own admin UI. `Kafun.Admin.Accounts` surfaces
      # this as an error on the /users page.
      admin_user_count(state) <= 1 ->
        {:reply, :last_user, state}

      true ->
        run(state, :delete_admin_user, [username])
        {:reply, :ok, state}
    end
  end

  def handle_call(:count_admin_users, _from, state) do
    {:reply, admin_user_count(state), state}
  end

  def handle_call(:encrypt_plaintext_secrets, _from, state) do
    count =
      if Kafun.Vault.enabled?() do
        state
        |> fetch_all(:list_access_keys, [])
        |> Enum.count(fn [id, secret | _] ->
          if secret != "" and not Kafun.Vault.encrypted?(secret) do
            run(state, :set_access_key_secret, [Kafun.Vault.encrypt(secret), id])
            true
          else
            false
          end
        end)
      else
        0
      end

    {:reply, count, state}
  end

  def handle_call({:rekey_secrets, old_master}, _from, state) do
    alias Kafun.Vault

    rows = fetch_all(state, :list_access_keys, [])

    # Resolve every row to plaintext first; write nothing unless all decrypt.
    resolved =
      Enum.map(rows, fn [id, secret | _] ->
        cond do
          secret == "" -> {:skip, id}
          not Vault.encrypted?(secret) -> {:plain, id, secret}
          true ->
            case Vault.decrypt_with(secret, old_master) do
              {:ok, plaintext} -> {:plain, id, plaintext}
              :error -> {:undecryptable, id}
            end
        end
      end)

    case Enum.filter(resolved, &match?({:undecryptable, _}, &1)) do
      [] ->
        rewritten =
          Enum.count(resolved, fn
            {:plain, id, plaintext} ->
              stored = Vault.encrypt(plaintext)
              run(state, :set_access_key_secret, [stored, id])
              true

            {:skip, _} ->
              false
          end)

        {:reply, {:ok, rewritten}, state}

      bad ->
        {:reply, {:error, {:undecryptable, Enum.map(bad, fn {_, id} -> id end)}}, state}
    end
  end

  def handle_call({:upsert_grant, key_id, bucket, permission}, _from, state) do
    run(state, :upsert_grant, [key_id, bucket, permission_to_string(permission), System.system_time(:second)])
    {:reply, :ok, state}
  end

  def handle_call({:delete_grant, key_id, bucket}, _from, state) do
    run(state, :delete_grant, [key_id, bucket])
    {:reply, :ok, state}
  end

  def handle_call({:list_bucket_grants, bucket}, _from, state) do
    rows = fetch_all(state, :list_bucket_grants, [bucket])

    out =
      Enum.map(rows, fn [key_id, perm, ts] ->
        %{access_key_id: key_id, permission: permission_from_string(perm), granted_at: ts}
      end)

    {:reply, out, state}
  end

  def handle_call({:list_grants_for_key, key_id}, _from, state) do
    rows = fetch_all(state, :list_grants_for_key, [key_id])

    out =
      Enum.map(rows, fn [bucket, perm, ts] ->
        %{bucket: bucket, permission: permission_from_string(perm), granted_at: ts}
      end)

    {:reply, out, state}
  end

  def handle_call({:effective_grant, key_id, bucket}, _from, state) do
    rows = fetch_all(state, :effective_grant, [key_id, bucket])

    perm =
      rows
      |> Enum.map(fn [p] -> permission_from_string(p) end)
      |> highest_permission()

    {:reply, perm, state}
  end

  def handle_call({:list, bucket, opts}, _from, state) do
    prefix = Keyword.get(opts, :prefix, "")
    delimiter = Keyword.get(opts, :delimiter)
    max_keys = opts |> Keyword.get(:max_keys, 1000) |> max(1) |> min(1000)

    initial_lower =
      cond do
        cont = opts[:continuation] -> max(cont, prefix)
        sa = opts[:start_after] -> max(sa <> <<0>>, prefix)
        true -> prefix
      end

    upper = if prefix == "", do: nil, else: upper_bound(prefix)

    result = scan(state, bucket, prefix, delimiter, initial_lower, upper, max_keys)
    {:reply, result, state}
  end

  def handle_call({:search, bucket, term, opts}, _from, state) do
    prefix = Keyword.get(opts, :prefix, "")
    max_keys = opts |> Keyword.get(:max_keys, 1000) |> max(1) |> min(1000)
    lower = max(opts[:continuation] || "", prefix)

    # SQLite sorts every BLOB after every TEXT, so a blob is "no upper bound".
    upper = (prefix != "" && upper_bound(prefix)) || {:blob, <<0xFF>>}

    # One row beyond the page tells us whether there is a next one.
    rows = fetch_all(state, :search, [bucket, lower, upper, prefix, term, max_keys + 1])
    {page, more} = Enum.split(rows, max_keys)
    entries = for [k, sz, etag, mt] <- page, do: %{key: k, size: sz, etag: etag, mtime: mt}
    next = if more != [], do: List.last(entries).key <> <<0>>

    {:reply, {entries, more != [], next}, state}
  end

  def handle_call({:rekey, bucket, moves}, _from, state) do
    args = for {f, to} <- moves, do: [bucket, f.key, f.etag, f.size, f.mtime, to]
    {:reply, durably(state, :rekey, args), state}
  end

  def handle_call({:restore_rows, bucket, rows}, _from, state) do
    if rows != [], do: ensure_bucket_inline(state, bucket)
    args = for r <- rows, do: [bucket, r.key, r.size, r.etag, r.content_type, r.mtime, r.meta, r.headers]
    {:reply, durably(state, :restore_row, args), state}
  end

  def handle_call({:delete_unchanged, bucket, files}, _from, state) do
    args = for f <- files, do: [bucket, f.key, f.etag, f.size, f.mtime]
    {:reply, durably(state, :delete_unchanged, args), state}
  end

  def handle_call({:list_sorted, bucket, by, dir, opts}, _from, state) do
    prefix = Keyword.get(opts, :prefix, "")
    term = Keyword.get(opts, :search, "")
    max_keys = opts |> Keyword.get(:max_keys, 1000) |> max(1) |> min(1000)
    upper = (prefix != "" && upper_bound(prefix)) || {:blob, <<0xFF>>}

    # By name, every row has the same value. Not a bare `0`: ORDER BY would
    # read that as a column number.
    value = Map.fetch!(%{name: "0 * folder", size: "size", mtime: "mtime"}, by)
    {order, past} = Map.fetch!(%{asc: {"ASC", ">"}, desc: {"DESC", "<"}}, dir)
    range = "FROM objects WHERE bucket = ?1 AND key >= ?2 AND key < ?3"
    rest = "substr(key, length(?4) + 1)"

    rows_sql =
      if term == "" do
        """
        SELECT key AS name, size, etag, mtime, 0 AS folder #{range} AND instr(#{rest}, '/') = 0
        UNION ALL
        SELECT substr(key, 1, length(?4) + instr(#{rest}, '/')), SUM(size), '', MAX(mtime), 1
        #{range} AND instr(#{rest}, '/') > 0 GROUP BY 1
        """
      else
        """
        SELECT key AS name, size, etag, mtime, 0 AS folder #{range}
          AND instr(lower(#{rest}), lower(?5)) > 0
        """
      end

    {where, cursor_args} =
      case sorted_cursor(opts[:continuation]) do
        nil -> {"", []}
        {v, name} -> {"WHERE (#{value}, name) #{past} (?7, ?8)", [v, name]}
      end

    # Built per call: a person clicking a header, not a hot path.
    stmt =
      prep(state.conn, """
      SELECT name, size, etag, mtime, folder FROM (#{rows_sql}) #{where}
      ORDER BY #{value} #{order}, name #{order} LIMIT ?6
      """)

    :ok = Sqlite3.bind(stmt, [bucket, prefix, upper, prefix, term, max_keys + 1 | cursor_args])
    rows = drain(state.conn, stmt, [])
    :ok = Sqlite3.release(state.conn, stmt)

    {page, more} = Enum.split(rows, max_keys)

    entries =
      for [name, size, etag, mtime, folder] <- page,
          do: %{key: name, size: size, etag: etag, mtime: mtime, folder?: folder == 1}

    next =
      if more != [] do
        last = List.last(entries)
        "#{Map.get(last, by, 0)}:#{last.key}"
      end

    {:reply, {entries, more != [], next}, state}
  end

  def handle_call({:init_upload, id, b, k, ct, meta, headers}, _from, state) do
    run(state, :init_upload, [
      id, b, k, ct, System.system_time(:second), encode_meta(meta), encode_meta(headers)
    ])
    {:reply, :ok, state}
  end

  def handle_call({:get_upload, id}, _from, state) do
    case fetch_one(state, :get_upload, [id]) do
      [b, k, ct, meta_json, headers_json] ->
        {:reply,
         {:ok,
          %{
            bucket: b,
            key: k,
            content_type: ct,
            meta: decode_meta(meta_json),
            headers: decode_meta(headers_json)
          }}, state}

      nil ->
        {:reply, :not_found, state}
    end
  end

  def handle_call({:record_part, id, n, sz, etag, mtime}, _from, state) do
    run(state, :record_part, [id, n, sz, etag, mtime])
    {:reply, :ok, state}
  end

  def handle_call({:list_parts, id}, _from, state) do
    rows = fetch_all(state, :list_parts, [id])
    out =
      Enum.map(rows, fn [n, sz, etag, mtime] ->
        %{part_number: n, size: sz, etag: etag, mtime: mtime}
      end)
    {:reply, out, state}
  end

  def handle_call({:list_parts_paged, id, opts}, _from, state) do
    marker = Keyword.get(opts, :part_number_marker, 0)
    max_parts = opts |> Keyword.get(:max_parts, 1000) |> max(1) |> min(1000)
    rows = fetch_all(state, :list_parts_paged, [id, marker, max_parts + 1])

    {entries, truncated} =
      if length(rows) > max_parts do
        {Enum.take(rows, max_parts), true}
      else
        {rows, false}
      end

    out =
      Enum.map(entries, fn [n, sz, etag, mtime] ->
        %{part_number: n, size: sz, etag: etag, mtime: mtime}
      end)

    next = if truncated, do: List.last(out).part_number, else: nil
    {:reply, {out, truncated, next}, state}
  end

  def handle_call({:list_uploads, bucket, opts}, _from, state) do
    prefix = Keyword.get(opts, :prefix, "")
    key_marker = Keyword.get(opts, :key_marker, "")
    upload_id_marker = Keyword.get(opts, :upload_id_marker, "")
    max_uploads = opts |> Keyword.get(:max_uploads, 1000) |> max(1) |> min(1000)

    rows =
      case prefix do
        "" ->
          fetch_all(state, :list_uploads_all, [
            bucket,
            key_marker,
            key_marker,
            upload_id_marker,
            max_uploads + 1
          ])

        _ ->
          case upper_bound(prefix) do
            nil ->
              fetch_all(state, :list_uploads_all, [
                bucket,
                max(key_marker, prefix),
                key_marker,
                upload_id_marker,
                max_uploads + 1
              ])

            upper ->
              fetch_all(state, :list_uploads_prefix, [
                bucket,
                key_marker,
                key_marker,
                upload_id_marker,
                prefix,
                upper,
                max_uploads + 1
              ])
          end
      end

    {entries, truncated} =
      if length(rows) > max_uploads do
        {Enum.take(rows, max_uploads), true}
      else
        {rows, false}
      end

    out =
      Enum.map(entries, fn [k, uid, ts] ->
        %{key: k, upload_id: uid, initiated_at: ts}
      end)

    {next_key, next_uid} =
      if truncated do
        last = List.last(out)
        {last.key, last.upload_id}
      else
        {nil, nil}
      end

    {:reply, {out, truncated, next_key, next_uid}, state}
  end

  def handle_call({:clear_upload, id}, _from, state) do
    run(state, :drop_parts, [id])
    run(state, :drop_upload, [id])
    {:reply, :ok, state}
  end

  def handle_call({:list_abandoned_uploads, before}, _from, state) do
    rows = fetch_all(state, :abandoned_uploads, [before])
    {:reply, Enum.map(rows, fn [id] -> id end), state}
  end

  def handle_call(:list_all_uploads, _from, state) do
    rows = fetch_all(state, :list_all_uploads, [])

    out =
      Enum.map(rows, fn [b, k, uid, init, parts] ->
        %{bucket: b, key: k, upload_id: uid, initiated_at: init, parts: parts}
      end)

    {:reply, out, state}
  end

  def handle_call({:backup_to, path}, _from, state) do
    # SQLite's VACUUM INTO is safe with WAL and produces a clean copy; the
    # path is embedded in SQL with single-quote-doubling because it can't
    # be parameterised.
    sql = "VACUUM INTO '#{String.replace(path, "'", "''")}'"

    {:reply, Sqlite3.execute(state.conn, sql), state}
  end

  @impl true
  def handle_cast({:touch_access_key_last_used, id, ts}, state) do
    if abs(ts - Map.get(state.touched, id, 0)) >= @touch_every_seconds do
      run(state, :touch_access_key_last_used, [ts, id])
      {:noreply, put_in(state.touched[id], ts)}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:touch_admin_user_login, username, ts}, state) do
    run(state, :touch_admin_user_login, [ts, username])
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %State{conn: conn, stmts: stmts}) do
    Enum.each(stmts, fn {_, s} -> Sqlite3.release(conn, s) end)
    Sqlite3.close(conn)
    :ok
  end

  ## Internals

  # Run `key` once per args list in a single fsynced transaction; whether each
  # changed a row. Any failure crashes us, which rolls the whole batch back.
  defp durably(state, key, args_list) do
    :ok = Sqlite3.execute(state.conn, "PRAGMA synchronous = FULL")
    :ok = Sqlite3.execute(state.conn, "BEGIN IMMEDIATE")

    changed =
      for args <- args_list do
        run(state, key, args)
        {:ok, n} = Sqlite3.changes(state.conn)
        n == 1
      end

    :ok = Sqlite3.execute(state.conn, "COMMIT")
    :ok = Sqlite3.execute(state.conn, "PRAGMA synchronous = NORMAL")
    changed
  end

  defp run(%State{conn: conn, stmts: stmts}, key, args) do
    s = Map.fetch!(stmts, key)
    :ok = Sqlite3.bind(s, args)
    :done = Sqlite3.step(conn, s)
    :ok = Sqlite3.reset(s)
  end

  defp fetch_one(%State{conn: conn, stmts: stmts}, key, args) do
    s = Map.fetch!(stmts, key)
    :ok = Sqlite3.bind(s, args)

    result =
      case Sqlite3.step(conn, s) do
        {:row, row} -> row
        :done -> nil
      end

    :ok = Sqlite3.reset(s)
    result
  end

  # `<sort value>:<name>` of the last row shown. Anything else (a cursor from
  # another sort order, a mangled URL) starts from the top. The range check
  # matters: SQLite can't bind a bigger integer, and failing to would take
  # down this process, and S3 with it, over a hand-edited link.
  defp sorted_cursor(cursor) do
    case Integer.parse(cursor || "") do
      {value, ":" <> name} when value in -0x8000000000000000..0x7FFFFFFFFFFFFFFF -> {value, name}
      _ -> nil
    end
  end

  defp fetch_all(%State{conn: conn, stmts: stmts}, key, args) do
    s = Map.fetch!(stmts, key)
    :ok = Sqlite3.bind(s, args)
    rows = drain(conn, s, [])
    :ok = Sqlite3.reset(s)
    rows
  end

  defp drain(conn, stmt, acc) do
    case Sqlite3.step(conn, stmt) do
      {:row, row} -> drain(conn, stmt, [row | acc])
      :done -> Enum.reverse(acc)
    end
  end

  # User metadata is stored as a JSON object of {String.t => String.t}. We use
  # OTP 27's built-in `:json` module so there's no extra dep, and the column
  # stays human-inspectable from the sqlite3 CLI.
  defp encode_meta(meta) when is_map(meta) do
    meta
    |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  defp decode_meta(""), do: %{}
  defp decode_meta(nil), do: %{}

  defp decode_meta(json) when is_binary(json) do
    case :json.decode(json) do
      m when is_map(m) -> m
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  ## ACL helpers — string ↔ atom and permission ordering

  defp permission_to_string(:read), do: "read"
  defp permission_to_string(:write), do: "write"
  defp permission_to_string(:admin), do: "admin"

  defp permission_from_string("read"), do: :read
  defp permission_from_string("write"), do: :write
  defp permission_from_string("admin"), do: :admin

  defp permission_rank(:none), do: 0
  defp permission_rank(:read), do: 1
  defp permission_rank(:write), do: 2
  defp permission_rank(:admin), do: 3

  defp highest_permission([]), do: :none

  defp highest_permission(perms) do
    Enum.max_by(perms, &permission_rank/1, fn -> :none end)
  end

  defp bool_to_int(true), do: 1
  defp bool_to_int(false), do: 0

  defp admin_user_row([username, password_hash, created_at, last_login_at]) do
    %{
      username: username,
      password_hash: password_hash,
      created_at: created_at,
      last_login_at: last_login_at
    }
  end

  defp admin_user_count(state) do
    case fetch_one(state, :count_admin_users, []) do
      [n] -> n
      nil -> 0
    end
  end

  defp access_key_row([id, secret, desc, status, created_at, revoked_at, last_used_at, admin_ui]) do
    %{
      id: id,
      secret: Kafun.Vault.decrypt(secret),
      description: desc,
      status: status_atom(status),
      created_at: created_at,
      revoked_at: revoked_at,
      last_used_at: last_used_at,
      admin_ui: admin_ui == 1
    }
  end

  # Not String.to_existing_atom/1: in dev's interactive mode nothing may
  # have interned :revoked yet when the first row comes back, and the
  # column is a closed two-value enum anyway.
  defp status_atom("active"), do: :active
  defp status_atom("revoked"), do: :revoked

  defp ensure_bucket_inline(state, name) do
    run(state, :ensure_bucket, [name, System.system_time(:second)])
  end

  @doc false
  # Smallest binary strictly greater than every binary starting with `prefix`.
  # Returns nil if `prefix` is all 0xFF (no upper bound expressible).
  def upper_bound(prefix) when is_binary(prefix) do
    case do_upper(:binary.bin_to_list(prefix) |> Enum.reverse()) do
      :overflow -> nil
      rev -> rev |> Enum.reverse() |> :binary.list_to_bin()
    end
  end

  defp do_upper([0xFF | rest]), do: do_upper(rest)
  defp do_upper([b | rest]), do: [b + 1 | rest]
  defp do_upper([]), do: :overflow

  ## ListObjectsV2 scanner with prefix + delimiter support.
  ## Emits Contents and CommonPrefixes; returns next-page lower bound when truncated.

  defp scan(state, bucket, prefix, delim, lower, upper, max_keys) do
    scan_loop(state, bucket, prefix, delim, lower, upper, max_keys, [], [], nil, nil)
  end

  defp scan_loop(state, bucket, prefix, delim, lower, upper, max_keys, contents, cps, last_lower, in_cp) do
    emitted = length(contents) + length(cps)

    cond do
      emitted >= max_keys ->
        finalize(state, bucket, upper, contents, cps, last_lower)

      true ->
        fetch_n = (max_keys - emitted) * 2 + 1
        rows = fetch_range(state, bucket, lower, upper, fetch_n)

        case process_batch(rows, prefix, delim, max_keys, contents, cps, last_lower, in_cp) do
          {:hit_max, c2, cp2, ll2} ->
            finalize(state, bucket, upper, c2, cp2, ll2)

          {:exhausted, c2, cp2, ll2, in_cp2, last_key} ->
            cond do
              length(rows) < fetch_n ->
                {Enum.reverse(c2), Enum.reverse(cp2), false, nil}

              true ->
                new_lower = last_key <> <<0>>

                scan_loop(
                  state,
                  bucket,
                  prefix,
                  delim,
                  new_lower,
                  upper,
                  max_keys,
                  c2,
                  cp2,
                  ll2,
                  in_cp2
                )
            end
        end
    end
  end

  # We've filled `max_keys` — peek at the next row to decide if truncation is real.
  defp finalize(state, bucket, upper, contents, cps, next_lower) do
    case fetch_range(state, bucket, next_lower, upper, 1) do
      [] ->
        {Enum.reverse(contents), Enum.reverse(cps), false, nil}

      _ ->
        {Enum.reverse(contents), Enum.reverse(cps), true, next_lower}
    end
  end

  defp process_batch(rows, prefix, delim, max_keys, contents, cps, last_lower, in_cp) do
    do_process(rows, prefix, delim, max_keys, contents, cps, last_lower, in_cp, nil)
  end

  defp do_process([], _, _, _, c, cp, ll, in_cp, last_key) do
    {:exhausted, c, cp, ll, in_cp, last_key}
  end

  defp do_process([row | rest], prefix, delim, max_keys, c, cp, ll, in_cp, _last) do
    [key, sz, etag, mt] = row

    cond do
      in_cp != nil and String.starts_with?(key, in_cp) ->
        do_process(rest, prefix, delim, max_keys, c, cp, ll, in_cp, key)

      true ->
        case classify(key, prefix, delim) do
          :content ->
            new_c = [%{key: key, size: sz, etag: etag, mtime: mt} | c]
            new_ll = key <> <<0>>

            if length(new_c) + length(cp) >= max_keys do
              {:hit_max, new_c, cp, new_ll}
            else
              do_process(rest, prefix, delim, max_keys, new_c, cp, new_ll, nil, key)
            end

          {:cp, cp_str} ->
            new_cp = [cp_str | cp]
            new_ll = upper_bound(cp_str) || cp_str <> <<0xFF>>

            if length(c) + length(new_cp) >= max_keys do
              {:hit_max, c, new_cp, new_ll}
            else
              do_process(rest, prefix, delim, max_keys, c, new_cp, new_ll, cp_str, key)
            end
        end
    end
  end

  defp classify(_key, _prefix, nil), do: :content

  defp classify(key, prefix, delim) do
    rest = binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix))

    case :binary.match(rest, delim) do
      :nomatch ->
        :content

      {pos, len} ->
        cp_len = byte_size(prefix) + pos + len
        {:cp, binary_part(key, 0, cp_len)}
    end
  end

  defp fetch_range(state, bucket, lower, nil, limit) do
    fetch_all(state, :list_open, [bucket, lower, limit])
  end

  defp fetch_range(state, bucket, lower, upper, limit) do
    fetch_all(state, :list_range, [bucket, lower, upper, limit])
  end
end
