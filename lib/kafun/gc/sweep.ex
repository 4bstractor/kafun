defmodule Kafun.GC.Sweep do
  @moduledoc """
  The full walk of the blob tree: finds files with no index row, and folders
  nothing lives in any more. `Kafun.GC` runs it once a day.

  A PUT that dies between renaming its blob and committing its row leaves a
  file nobody can reach; one that dies earlier leaves a `.tmp.<hex>`. Deleting
  an object leaves its folders.

  ## What it will and won't delete

  First it only looks. A file is a candidate when it is older than the cutoff,
  has no row, and sits exactly where `Storage.blob_path/3` would put a key of
  that name (or a temp file for it). Anything else isn't ours, or its name was
  read wrongly, so it is counted as `:unknown` and left alone.

  If candidates are over 1% of all files, and over 100, nothing is deleted:
  that looks like a wrong or damaged index, not like crashed uploads.

  Then each candidate is checked again under the `Kafun.GC` lock, behind every
  queued write (`Index.get_after_writes/2`), and unlinked only if it is still
  the same file.

  ## Being a quiet neighbour

  Uncached, reading this many directories kept yomi's disks busy for 40 minutes
  (tame #3527). So a file with a row is never stat'ed, and the walk rests for
  as long as it works.
  """

  require Logger
  alias Kafun.{GC, Index, Storage}

  @hex for a <- ~c"0123456789abcdef", b <- ~c"0123456789abcdef", do: <<a, b>>
  @refuse_over 100
  @keep_candidates 20_000
  @work_ms 20

  @type result :: %{
          files: non_neg_integer(),
          orphan_blobs: non_neg_integer(),
          empty_dirs: non_neg_integer(),
          unknown: non_neg_integer(),
          refused: non_neg_integer(),
          sample: [String.t()]
        }

  @doc """
  Sweep files and folders last modified at or before `cutoff` (unix seconds).

    * `:dry_run` — delete nothing; `:orphan_blobs` and `:empty_dirs` are what
      would go, and `:sample` names some of the files
    * `:force` — delete even when there are suspiciously many candidates
  """
  @spec run(Path.t(), integer(), keyword()) :: result()
  def run(root, cutoff, opts \\ []) do
    ctx = %{cutoff: cutoff, dry_run: Keyword.get(opts, :dry_run, false), bucket: nil}

    acc = %{files: 0, found: 0, candidates: [], empty_dirs: 0, unknown: 0, since: now()}

    acc =
      for bucket <- ls(root), not String.starts_with?(bucket, "."), reduce: acc do
        acc -> bucket(%{ctx | bucket: bucket}, Path.join(root, bucket), acc)
      end

    too_many? = acc.found > max(@refuse_over, div(acc.files, 100)) and not Keyword.get(opts, :force, false)

    deleted =
      cond do
        ctx.dry_run -> acc.found
        too_many? -> 0
        true -> Enum.count(acc.candidates, &delete(&1, cutoff))
      end

    if too_many? do
      Logger.error(
        "kafun gc: #{acc.found} of #{acc.files} files have no index row, which is too many to be " <>
          "crashed uploads. Deleted none of them. Check that the index is the right one; " <>
          "`Kafun.GC.dry_run()` lists some, `Kafun.GC.run_now(force: true)` deletes them."
      )
    end

    %{
      files: acc.files,
      orphan_blobs: deleted,
      empty_dirs: acc.empty_dirs,
      unknown: acc.unknown,
      refused: if(too_many?, do: acc.found, else: 0),
      sample: acc.candidates |> Enum.take(20) |> Enum.map(fn {b, name, _} -> b <> "/" <> name end)
    }
  end

  ## Looking.

  # Only `<aa>/<bb>` directories are blob storage; nothing else is entered.
  defp bucket(ctx, dir, acc) do
    for aa <- ls(dir), aa in @hex, reduce: acc do
      acc ->
        aa_dir = Path.join(dir, aa)

        acc =
          for bb <- ls(aa_dir), bb in @hex, reduce: acc do
            acc ->
              bb_dir = Path.join(aa_dir, bb)
              {left, acc} = contents(Map.put(ctx, :shard, aa <> bb), bb_dir, "", acc)
              acc = if left == 0, do: shard_dir(ctx, bb_dir, acc), else: acc
              rest(acc)
          end

        if ls(aa_dir) == [], do: shard_dir(ctx, aa_dir, acc), else: acc
    end
  end

  # Entries of `dir` that stay, and the updated totals. A folder we can't read
  # counts as occupied.
  defp contents(ctx, dir, prefix, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(names, {0, acc}, fn name, {left, acc} ->
          case entry(ctx, Path.join(dir, name), prefix <> name, acc) do
            {:gone, acc} -> {left, acc}
            {:stays, acc} -> {left + 1, acc}
          end
        end)

      {:error, _} ->
        {1, %{acc | unknown: acc.unknown + 1}}
    end
  end

  defp entry(ctx, path, name, acc) do
    ours? = shard(name) == ctx.shard

    if ours? and match?({:ok, _}, Index.get(ctx.bucket, name)) do
      {:stays, %{acc | files: acc.files + 1}}
    else
      case File.lstat(path, time: :posix) do
        {:ok, %{type: :directory, mtime: mtime}} ->
          {left, acc} = contents(ctx, path, name <> "/", acc)
          if left == 0 and mtime <= ctx.cutoff, do: remove_dir(ctx, path, acc), else: {:stays, acc}

        {:ok, %{type: :regular, mtime: mtime}} ->
          acc = %{acc | files: acc.files + 1}

          cond do
            mtime > ctx.cutoff -> {:stays, acc}
            ours? or shard(without_tmp(name)) == ctx.shard -> {:stays, candidate(acc, {ctx.bucket, name, path})}
            true -> {:stays, %{acc | unknown: acc.unknown + 1}}
          end

        _ ->
          {:stays, acc}
      end
    end
  end

  defp candidate(acc, c) do
    kept = if acc.found < @keep_candidates, do: [c | acc.candidates], else: acc.candidates
    %{acc | found: acc.found + 1, candidates: kept}
  end

  defp shard(name) do
    <<shard::binary-size(4), _::binary>> = :crypto.hash(:sha, name) |> Base.encode16(case: :lower)
    shard
  end

  defp without_tmp(name), do: String.replace(name, ~r/(\.tmp\.[0-9a-f]+)+$/, "")

  ## Deleting.

  defp shard_dir(ctx, dir, acc) do
    case File.lstat(dir, time: :posix) do
      {:ok, %{type: :directory, mtime: mtime}} when mtime <= ctx.cutoff ->
        ctx |> remove_dir(dir, acc) |> elem(1)

      _ ->
        acc
    end
  end

  # rmdir(2) refuses a folder with anything in it. A PUT that finds its folder
  # gone makes it again (`Storage`). A folder job doesn't, hence the lock.
  defp remove_dir(ctx, dir, acc) do
    if ctx.dry_run or GC.if_free(fn -> File.rmdir(dir) end) == :ok,
      do: {:gone, %{acc | empty_dirs: acc.empty_dirs + 1}},
      else: {:stays, acc}
  end

  # If a folder job is running the file stays until tomorrow.
  defp delete({bucket, name, path}, cutoff) do
    GC.if_free(fn ->
      with {:ok, %{type: :regular, mtime: mtime, inode: inode}} when mtime <= cutoff <-
             File.lstat(path, time: :posix),
           :not_found <- Index.get_after_writes(bucket, name) do
        Storage.unlink_if(path, inode)
        not File.exists?(path)
      else
        _ -> false
      end
    end) == true
  end

  ## Pacing.

  defp rest(acc) do
    worked = now() - acc.since

    if worked >= @work_ms do
      Process.sleep(worked)
      %{acc | since: now()}
    else
      acc
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end
end
