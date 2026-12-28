defmodule Kafun.Restore do
  @moduledoc """
  Brings back deleted objects from an older copy of the data directory, such as
  a ZFS snapshot. The kafun half of `rel/kafun-restore`, which is what an
  operator runs.

  The container can't read ZFS snapshots, and only this process may write the
  live index, so the work is split over a staging folder,
  `<root>/.restore/<id>/`:

    1. The script copies the old `index.db` (and WAL) there, and a `request`.
    2. `plan/1` compares it with the live index and writes `files`, the blobs
       that are needed.
    3. The script copies those from the snapshot into `blobs/`.
    4. `apply/1` checks each one and puts it back.

  Only what is missing is restored. A key that exists now is never touched, by
  `link(2)` for the blob and `INSERT OR IGNORE` for the row, even if it appears
  while this runs. A blob must match its row's size and, except for multipart
  uploads, its MD5. Rows come back whole: type, dates, metadata and headers.

  The leading dot keeps `.restore` out of GC and off the bucket names.
  """

  alias Exqlite.Sqlite3
  alias Kafun.{GC, Index, Storage}

  @batch 100

  @doc "Step 2. Prints what `apply/1` would do. Returns the counts."
  def plan(id) do
    dir = dir(id)
    [bucket, prefix, into | _] = dir |> Path.join("request") |> File.read!() |> String.split("\n")
    {:ok, db} = Sqlite3.open(Path.join(dir, "index.db"))

    try do
      ["ok"] = one(db, "PRAGMA quick_check(1)")
      rows = old_rows(db, bucket, prefix)

      found =
        Enum.group_by(rows, fn row ->
          to = into <> row.key

          case Index.get(bucket, to) do
            :not_found -> if Storage.valid_key?(to), do: :restore, else: :invalid
            {:ok, %{etag: etag}} when etag == row.etag -> :same
            {:ok, _} -> :different
          end
        end)

      restore = Map.get(found, :restore, [])
      File.write!(Path.join(dir, "plan"), :erlang.term_to_binary({bucket, into, restore}))

      File.write!(
        Path.join(dir, "files"),
        Enum.map(restore, &[Path.relative_to(Storage.blob_path("/", bucket, &1.key), "/"), "\n"])
      )

      count = &length(Map.get(found, &1, []))
      report(bucket, prefix, into, restore, rows, count)
      %{restore: length(restore), same: count.(:same), different: count.(:different), invalid: count.(:invalid)}
    after
      Sqlite3.close(db)
    end
  end

  defp report(bucket, prefix, into, restore, rows, count) do
    bytes = restore |> Enum.map(& &1.size) |> Enum.sum()
    IO.puts("In that copy, #{bucket}/#{prefix} has #{length(rows)} file(s).")
    IO.puts("  missing now, to restore:       #{length(restore)} (#{Float.round(bytes / 1_048_576, 1)} MiB)")
    IO.puts("  still here:                    #{count.(:same)}")

    if count.(:different) > 0,
      do: IO.puts("  here, but with other contents: #{count.(:different)}, left alone (--into restores old versions elsewhere)")

    if count.(:invalid) > 0, do: IO.puts("  name too long with --into:     #{count.(:invalid)}, skipped")
    if restore != [] and not Index.bucket_exists?(bucket), do: IO.puts("  The bucket itself is gone. It comes back private, with default settings.")

    for row <- Enum.take(restore, 10), do: IO.puts("    #{into}#{row.key}")
    if length(restore) > 10, do: IO.puts("    ... and #{length(restore) - 10} more")
  end

  @doc "Step 4. Returns `%{restored: n, skipped: [{key, reason}]}`."
  def apply(id) do
    dir = dir(id)
    {bucket, into, rows} = dir |> Path.join("plan") |> File.read!() |> :erlang.binary_to_term()

    result =
      rows
      |> Enum.chunk_every(@batch)
      |> Enum.reduce(%{restored: 0, skipped: []}, fn batch, acc ->
        # Between the link and the row, a blob with an old date and no row is
        # exactly what GC deletes.
        {restored, skipped} = GC.exclusively(fn -> restore(batch, bucket, into, Path.join(dir, "blobs")) end)
        %{restored: acc.restored + restored, skipped: acc.skipped ++ skipped}
      end)

    IO.puts("Restored #{result.restored} of #{length(rows)} file(s).")
    for {key, why} <- Enum.take(result.skipped, 50), do: IO.puts("  skipped #{key}: #{why}")
    if length(result.skipped) > 50, do: IO.puts("  ... and #{length(result.skipped) - 50} more")
    result
  end

  defp restore(batch, bucket, into, blobs) do
    {ready, skipped} =
      Enum.reduce(batch, {[], []}, fn row, {ready, skipped} ->
        to = into <> row.key

        with :ok <- intact(Storage.blob_path(blobs, bucket, row.key), row),
             :ok <- place(Storage.blob_path(blobs, bucket, row.key), Storage.blob_path(root(), bucket, to), row) do
          {[{to, row} | ready], skipped}
        else
          {:error, why} -> {ready, [{to, why} | skipped]}
        end
      end)

    ready = Enum.reverse(ready)
    inserted = Index.restore_rows(bucket, for({to, row} <- ready, do: %{row | key: to}))
    lost = for {{to, _}, false} <- Enum.zip(ready, inserted), do: {to, "something was stored there meanwhile"}
    {Enum.count(inserted, & &1), Enum.reverse(skipped) ++ lost}
  end

  defp intact(path, row) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size == row.size ->
        if String.contains?(row.etag, "-") or md5(path) == row.etag,
          do: :ok,
          else: {:error, "its contents don't match its checksum"}

      {:ok, _} ->
        {:error, "its size doesn't match the index"}

      {:error, _} ->
        {:error, "its data is missing from that copy"}
    end
  end

  # link(2) fails if the path is taken. The same bytes already there are what
  # an interrupted restore leaves behind.
  defp place(from, to, row) do
    with :ok <- File.mkdir_p(Path.dirname(to)) do
      case :file.make_link(from, to) do
        :ok -> :ok
        {:error, :eexist} -> if intact(to, row) == :ok, do: :ok, else: {:error, "another file is in its place on disk"}
        {:error, reason} -> {:error, "could not be put back (#{reason})"}
      end
    else
      {:error, reason} -> {:error, "could not be put back (#{reason})"}
    end
  end

  defp md5(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:md5), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  ## Reading the old index.

  # Snapshots can predate the later columns.
  defp old_rows(db, bucket, prefix) do
    have = db |> all("PRAGMA table_info(objects)", []) |> MapSet.new(&Enum.at(&1, 1))
    column = &if(MapSet.member?(have, &1), do: &1, else: "'{}'")
    upper = (prefix != "" && Index.upper_bound(prefix)) || {:blob, <<0xFF>>}

    sql = """
    SELECT key, size, etag, content_type, mtime, #{column.("meta")}, #{column.("headers")}
    FROM objects WHERE bucket = ? AND key >= ? AND key < ? ORDER BY key
    """

    for [key, size, etag, type, mtime, meta, headers] <- all(db, sql, [bucket, prefix, upper]),
        do: %{key: key, size: size, etag: etag, content_type: type, mtime: mtime, meta: meta, headers: headers}
  end

  defp one(db, sql), do: db |> all(sql, []) |> hd()

  defp all(db, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, args)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    rows
  end

  defp root, do: Application.fetch_env!(:kafun, :root)

  defp dir(id) do
    true = id =~ ~r/\A[A-Za-z0-9_-]+\z/
    Path.join([root(), ".restore", id])
  end
end
