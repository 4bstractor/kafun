defmodule Kafun.RestoreTest do
  @moduledoc "Bringing back deleted objects from an older copy (tame #279). `rel/kafun-restore` is tried in a container."
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias Exqlite.Sqlite3
  alias Kafun.{GC, Index, Restore, Storage}

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-restore-#{System.unique_integer([:positive])}")
    data = Path.join(root, "data")
    File.mkdir_p!(data)
    previous = Application.get_env(:kafun, :root)
    Application.put_env(:kafun, :root, data)
    start_supervised!({Index, db_path: Path.join(data, "index.db")})
    :ok = Index.ensure_bucket("box")

    on_exit(fn ->
      Application.put_env(:kafun, :root, previous)
      File.rm_rf!(root)
    end)

    %{data: data, snap: Path.join(root, "snap")}
  end

  defp put(data, key, body, opts \\ []) do
    src = Path.join(data, ".src")
    File.write!(src, body)
    {:ok, size, etag} = Storage.import_file(data, "box", key, src)
    :ok = Index.put("box", key, size, opts[:etag] || etag, "text/x-test", opts[:mtime] || 1_700_000_000, opts[:meta] || %{}, opts[:headers] || %{})
  end

  defp delete(data, key), do: (Index.delete("box", key); Storage.delete(data, "box", key))
  defp snapshot(data, snap), do: File.cp_r!(data, snap)

  # The script's part: steps 1 and 3.
  defp plan(data, snap, prefix, into \\ "") do
    dir = Path.join([data, ".restore", "t"])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "blobs"))
    for f <- ["index.db", "index.db-wal"], File.exists?(Path.join(snap, f)), do: File.cp!(Path.join(snap, f), Path.join(dir, f))
    File.write!(Path.join(dir, "request"), "box\n#{prefix}\n#{into}\n")
    {counts, text} = with_io(fn -> Restore.plan("t") end)

    for f <- dir |> Path.join("files") |> File.read!() |> String.split("\n", trim: true), File.exists?(Path.join(snap, f)) do
      to = Path.join([dir, "blobs", f])
      File.mkdir_p!(Path.dirname(to))
      File.cp!(Path.join(snap, f), to)
    end

    {counts, text}
  end

  defp apply!, do: with_io(fn -> Restore.apply("t") end) |> elem(0)
  defp body(data, key), do: File.read!(Storage.blob_path(data, "box", key))

  test "deleted files come back whole, and only those", %{data: data, snap: snap} do
    put(data, "a/ünï 1.txt", "one", meta: %{"who" => "me"}, headers: %{"cache-control" => "no-store"})
    put(data, "a/kept", "kept")
    put(data, "a/changed", "old")
    put(data, "b/other", "outside the folder")
    snapshot(data, snap)
    {:ok, before} = Index.get("box", "a/ünï 1.txt")

    for k <- ["a/ünï 1.txt", "b/other"], do: delete(data, k)
    put(data, "a/changed", "new")

    {counts, text} = plan(data, snap, "a/")
    assert counts == %{restore: 1, same: 1, different: 1, invalid: 0}
    assert text =~ "a/ünï 1.txt" and text =~ "left alone"
    # Planning changes nothing.
    assert Index.get("box", "a/ünï 1.txt") == :not_found

    assert apply!() == %{restored: 1, skipped: []}
    assert Index.get("box", "a/ünï 1.txt") == {:ok, before}
    assert body(data, "a/ünï 1.txt") == "one"
    assert body(data, "a/changed") == "new"
    assert Index.get("box", "b/other") == :not_found

    # The staging copy can go; the restored file does not depend on it.
    File.rm_rf!(Path.join(data, ".restore"))
    assert body(data, "a/ünï 1.txt") == "one"
  end

  test "--into brings an old version back beside the new one", %{data: data, snap: snap} do
    put(data, "a/f", "old")
    snapshot(data, snap)
    put(data, "a/f", "new")
    assert {%{restore: 1}, _} = plan(data, snap, "a/f", "old/")
    assert %{restored: 1} = apply!()
    assert body(data, "a/f") == "new"
    assert body(data, "old/a/f") == "old"
  end

  test "something stored after planning is not overwritten", %{data: data, snap: snap} do
    put(data, "f", "old")
    put(data, "g", "old")
    snapshot(data, snap)
    delete(data, "f")
    delete(data, "g")
    plan(data, snap, "")

    put(data, "f", "new")
    # An upload that has its file in place, but not yet its row.
    File.write!(Storage.blob_path(data, "box", "g"), "newer")

    assert %{restored: 0, skipped: [{"f", _}, {"g", "another file is in its place" <> _}]} = apply!()
    assert body(data, "f") == "new"
    assert body(data, "g") == "newer"
    assert Index.get("box", "g") == :not_found
  end

  test "damaged or missing files are reported, not restored", %{data: data, snap: snap} do
    for k <- ["flipped", "short", "gone", "good"], do: put(data, k, "12345")
    put(data, "multipart", "12345", etag: String.duplicate("a", 32) <> "-2")
    snapshot(data, snap)
    for k <- ["flipped", "short", "gone", "good", "multipart"], do: delete(data, k)
    File.write!(Storage.blob_path(snap, "box", "flipped"), "12_45")
    File.write!(Storage.blob_path(snap, "box", "short"), "123")
    File.rm!(Storage.blob_path(snap, "box", "gone"))

    plan(data, snap, "")
    assert %{restored: 2, skipped: skipped} = apply!()

    assert [{"flipped", "its contents" <> _}, {"gone", "its data is missing" <> _}, {"short", "its size" <> _}] =
             Enum.sort(skipped)

    for k <- ["flipped", "short", "gone"], do: assert(Index.get("box", k) == :not_found)
    assert body(data, "good") == "12345"
  end

  test "an interrupted restore can be run again", %{data: data, snap: snap} do
    put(data, "f", "body")
    snapshot(data, snap)
    delete(data, "f")
    plan(data, snap, "")
    # Died after the link, before the row.
    File.write!(Storage.blob_path(data, "box", "f"), "body")
    assert %{restored: 1, skipped: []} = apply!()
  end

  test "a deleted bucket comes back private", %{data: data, snap: snap} do
    put(data, "f", "body")
    :ok = Index.set_bucket_public_read("box", true)
    snapshot(data, snap)
    delete(data, "f")
    :ok = Index.delete_bucket("box")

    assert {_, text} = plan(data, snap, "")
    assert text =~ "The bucket itself is gone"
    assert %{restored: 1} = apply!()
    assert Index.bucket_exists?("box") and not Index.bucket_public_read?("box")
  end

  test "an index from before later columns existed can be read", %{data: data, snap: snap} do
    put(data, "f", "body")
    snapshot(data, snap)
    delete(data, "f")
    {:ok, db} = Sqlite3.open(Path.join(snap, "index.db"))
    for c <- ["meta", "headers"], do: :ok = Sqlite3.execute(db, "ALTER TABLE objects DROP COLUMN #{c}")
    :ok = Sqlite3.close(db)
    plan(data, snap, "")
    assert %{restored: 1} = apply!()
    assert {:ok, %{meta: meta, headers: headers}} = Index.get("box", "f")
    assert {meta, headers} == {%{}, %{}}
  end

  test "GC does not delete a file between its link and its row", %{data: data, snap: snap} do
    start_supervised!({GC, root: data, interval_ms: 0, abandon_after_seconds: 0, blob_grace_seconds: 0})
    put(data, "f", "body")
    snapshot(data, snap)
    delete(data, "f")
    plan(data, snap, "")
    dir = Path.join([data, ".restore", "t", "blobs"])
    File.touch!(Storage.blob_path(dir, "box", "f"), 1_000_000_000)

    # Hold the row back, with the link already made.
    :sys.suspend(Index)
    restoring = Task.async(fn -> apply!() end)
    Process.sleep(200)
    assert File.exists?(Storage.blob_path(data, "box", "f"))
    assert GC.if_free(fn -> :free end) == :aborted
    :sys.resume(Index)
    assert %{restored: 1} = Task.await(restoring)
    assert %{orphan_blobs: 0} = GC.run_now()
    assert body(data, "f") == "body"
  end
end
