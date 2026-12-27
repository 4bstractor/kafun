defmodule Kafun.GC.SweepTest do
  @moduledoc "The daily walk of the blob tree (tame #3510). What it must NOT delete comes first."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Kafun.{GC, Index, Storage}

  @b "box"

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-sweep-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    start_supervised!({Index, db_path: Path.join(root, "index.db")})
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 60, blob_grace_seconds: 3600})
    :ok = Index.ensure_bucket(@b)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  # A file at `path`, last touched long before the grace window.
  defp old_file(path, body \\ "x") do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.touch!(path, 1_000_000_000)
    path
  end

  defp old_dir(path) do
    File.mkdir_p!(path)
    File.touch!(path, 1_000_000_000)
    path
  end

  defp blob(root, key), do: Storage.blob_path(root, @b, key)

  defp stored(root, key) do
    path = old_file(blob(root, key))
    :ok = Index.put(@b, key, 1, "e", nil, 0)
    path
  end

  test "deletes files with no row at any depth, and temp files, and nothing else", %{root: root} do
    kept = for k <- ["a", "d/a", "d/e/f/a", "ünï/日本 語+.png", "x.tmp.0123456789abcdef"], do: stored(root, k)
    lost = for k <- ["b", "d/b", "d/e/f/b", "ünï/b 語.png"], do: old_file(blob(root, k))
    tmps = for k <- ["a", "d/a"], do: old_file(blob(root, k) <> ".tmp.0123456789abcdef")
    fresh = blob(root, "d/fresh")
    File.mkdir_p!(Path.dirname(fresh))
    File.write!(fresh, "an upload about to commit")

    assert %{orphan_blobs: 6, files: 12, unknown: 0, refused: 0} = GC.run_now()
    assert Enum.all?([fresh | kept], &File.exists?/1)
    refute Enum.any?(lost ++ tmps, &File.exists?/1)
  end

  test "leaves alone what kafun did not put there", %{root: root} do
    # In a shard its name doesn't hash to: misread, or someone else's.
    misplaced = old_file(Path.join([root, @b, "00", "00", "d", "notes.txt"]))
    outside = old_file(Path.join([root, @b, "README"]))
    other_dir = old_dir(Path.join([root, "backups", "daily", "empty"]))

    assert %{orphan_blobs: 0, unknown: 1, empty_dirs: 0} = GC.run_now()
    assert File.exists?(misplaced)
    assert File.exists?(outside)
    assert File.dir?(other_dir)
  end

  test "refuses when too much looks orphaned, unless forced", %{root: root} do
    paths = for i <- 1..101, do: old_file(blob(root, "d/#{i}"))

    log = capture_log(fn -> assert %{orphan_blobs: 0, refused: 101} = GC.run_now() end)
    assert log =~ "Deleted none of them"
    assert Enum.all?(paths, &File.exists?/1)

    assert %{orphan_blobs: 101, refused: 0} = GC.run_now(force: true)
    refute Enum.any?(paths, &File.exists?/1)
  end

  test "a dry run reports and deletes nothing", %{root: root} do
    lost = old_file(blob(root, "d/lost"))
    dir = old_dir(Path.dirname(blob(root, "gone/x")))

    assert %{orphan_blobs: 1, sample: ["box/d/lost"], empty_dirs: n} = GC.dry_run()
    assert n >= 1
    assert File.exists?(lost)
    assert File.dir?(dir)
  end

  test "removes old empty folders, not new ones or the bucket", %{root: root} do
    old = old_dir(Path.dirname(blob(root, "job1/x")))
    new = Path.dirname(blob(root, "job2/x"))
    File.mkdir_p!(new)
    :ok = Index.ensure_bucket("empty")
    bucket = old_dir(Path.join(root, "empty"))

    assert %{empty_dirs: 1} = GC.run_now()
    refute File.exists?(old)
    assert File.dir?(new)
    assert File.dir?(bucket)

    # Its shard folders were modified just now, by that. They go next time.
    File.touch!(Path.dirname(old), 1_000_000_000)
    assert %{empty_dirs: 1} = GC.run_now()
    refute File.exists?(Path.dirname(old))
  end

  test "an empty folder stays while a folder job is running", %{root: root} do
    dir = old_dir(Path.dirname(blob(root, "job/x")))
    GC.exclusively(fn -> assert %{empty_dirs: 0} = GC.run_now() end)
    assert File.dir?(dir)
  end

  test "uploads survive their folder being removed under them", %{root: root} do
    src = Path.join(root, "src")
    File.write!(src, "body")
    dirs = for i <- 1..3, do: Path.dirname(blob(root, "d#{i}/x"))

    # Pausing, as the real sweep never takes the same folder twice in a row.
    # Without a pause this can win every race and fail a correct upload.
    remover =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          for d <- dirs, do: (File.rmdir(d); File.rmdir(Path.dirname(d)))
          Process.sleep(1)
        end)
        |> Stream.run()
      end)

    for n <- 1..3000 do
      key = "d#{rem(n, 3) + 1}/x"
      assert {:ok, 4, _} = Storage.import_file(root, @b, key, src)
      File.rm!(blob(root, key))
    end

    Process.unlink(remover)
    Process.exit(remover, :kill)
  end

  test "status answers during a sweep, and a second run joins it", %{root: root} do
    old_file(blob(root, "d/lost"))
    :sys.suspend(Index)
    :sys.suspend(Index.Reader)
    # The hourly passes read the index too, so go straight to the sweep.
    send(GC, :sweep)
    assert %{sweeping?: true, last_sweep_at: nil} = GC.status()
    :sys.resume(Index.Reader)
    :sys.resume(Index)
    assert %{orphan_blobs: 1, abandoned: 0} = GC.run_now()
    assert %{sweeping?: false, last_sweep_at: at} = GC.status()
    assert is_integer(at)
  end

  test "runs once a day at the time given" do
    day = 86_400
    ten = 10 * 3600
    assert GC.next_sweep(day * 100, {10, 0}) == day * 100 + ten
    assert GC.next_sweep(day * 100 + ten + 1, {10, 0}) == day * 101 + ten
    # A timer that fires a second early must not make it run twice.
    assert GC.next_sweep(day * 100 + ten - 1, {10, 0}) == day * 101 + ten

    assert GC.parse_sweep_at("15:30") == {15, 30}
    assert GC.parse_sweep_at("off") == nil
    assert_raise ArgumentError, fn -> GC.parse_sweep_at("25:00") end
    assert_raise ArgumentError, fn -> GC.parse_sweep_at("") end
  end

  test "the hourly timer does not walk the blob tree", %{root: root} do
    lost = old_file(blob(root, "d/lost"))
    send(GC, :tick)
    assert %{sweeping?: false, last_sweep_at: nil, last_run_at: at} = GC.status()
    assert is_integer(at)
    assert File.exists?(lost)
  end
end
