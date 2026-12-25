defmodule Kafun.FolderJobTest do
  use ExUnit.Case, async: false

  alias Kafun.{FolderJob, GC, Index, Storage}

  @b "box"

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-folder-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:kafun, :root)
    Application.put_env(:kafun, :root, root)

    start_supervised!({Phoenix.PubSub, name: Kafun.PubSub})
    start_supervised!({Index, db_path: Path.join(root, "index.db")})
    start_supervised!(FolderJob)
    :ok = Index.ensure_bucket(@b)
    FolderJob.subscribe()

    on_exit(fn ->
      Application.put_env(:kafun, :root, previous)
      Application.put_env(:kafun, :folder_settle_seconds, 0)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp put(root, key, body, meta \\ %{}, headers \\ %{}) do
    src = Path.join(root, "src-#{System.unique_integer([:positive])}")
    File.write!(src, body)
    {:ok, size, etag} = Storage.import_file(root, @b, key, src)
    File.rm!(src)
    :ok = Index.put(@b, key, size, etag, "text/plain", System.system_time(:second), meta, headers)
  end

  defp blob(root, key), do: Storage.blob_path(root, @b, key)
  defp keys, do: Index.list(@b, []) |> elem(0) |> Enum.map(& &1.key)

  defp finished do
    receive do
      {:folder_job, %{state: :running}} -> finished()
      {:folder_job, job} -> job
    after
      20_000 -> flunk("job did not finish")
    end
  end

  defp run!(plan) do
    :ok = FolderJob.start(plan)
    finished()
  end

  # Every row has its own bytes on disk, and they are the right ones.
  defp assert_intact(root) do
    for %{key: key, etag: etag, size: size} <- Index.list(@b, []) |> elem(0) do
      body = File.read!(blob(root, key))
      assert {key, byte_size(body)} == {key, size}
      assert {key, Base.encode16(:crypto.hash(:md5, body), case: :lower)} == {key, etag}
    end
  end

  defp blobs(root), do: root |> Path.join("#{@b}/**") |> Path.wildcard(match_dot: true) |> Enum.reject(&File.dir?/1)

  test "a move keeps bytes, metadata, headers and dates, and leaves nothing behind", %{root: root} do
    put(root, "a/one.txt", "one", %{"k" => "v"}, %{"cache-control" => "no-store"})
    put(root, "a/deep/two.txt", "two")
    put(root, "ab.txt", "a neighbour")
    {:ok, before} = Index.get(@b, "a/one.txt")

    {:ok, plan} = FolderJob.plan_move(@b, "a/", " /new/place ")
    assert %{count: 2, bytes: 6, clashes: [], existing: 0, to: "new/place/"} = plan
    assert %{state: :done, done: 2, failed: 0, left?: false} = run!(plan)

    assert keys() == ~w(ab.txt new/place/deep/two.txt new/place/one.txt)
    assert Index.get(@b, "new/place/one.txt") == {:ok, before}
    assert_intact(root)
    assert length(blobs(root)) == 3
  end

  test "a clash refuses the whole move; merging without one is fine", %{root: root} do
    put(root, "a/x", "mine")
    put(root, "a/y", "mine too")
    put(root, "b/x", "theirs")

    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    assert %{clashes: ["b/x"], existing: 1} = plan
    assert FolderJob.start(plan) == {:error, :clashes}
    assert keys() == ~w(a/x a/y b/x)

    :ok = Index.delete(@b, "a/x")
    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    assert %{state: :done, done: 1} = run!(plan)
    assert keys() == ~w(b/x b/y)
    assert File.read!(blob(root, "b/x")) == "theirs"
  end

  test "destinations that make no sense are refused", %{root: root} do
    put(root, "a/x", "1")
    assert {:error, _} = FolderJob.plan_move(@b, "a/", " / ")
    assert {:error, _} = FolderJob.plan_move(@b, "a/", "a")
    assert {:error, _} = FolderJob.plan_move(@b, "a/", "a/b")
    assert {:error, _} = FolderJob.plan_move(@b, "a/", "../b")
    assert {:error, _} = FolderJob.plan_move(@b, "a/", String.duplicate("x", 1024))
    # Shares a prefix with "a/" only as text.
    assert {:ok, _} = FolderJob.plan_move(@b, "a/", "ab")
  end

  test "files that changed after the plan stay put, on both sides", %{root: root} do
    for k <- ~w(a/same a/replaced a/gone a/blocked), do: put(root, k, "old " <> k)
    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")

    put(root, "a/replaced", "newer and longer")
    put(root, "a/late", "arrived after the plan")
    put(root, "b/blocked", "took the name first")
    :ok = Index.delete(@b, "a/gone")
    :ok = Storage.delete(root, @b, "a/gone")

    job = run!(plan)
    assert %{done: 1, failed: 3, left?: true} = job
    assert job.failures |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ~w(a/blocked a/gone a/replaced)

    assert keys() == ~w(a/blocked a/late a/replaced b/blocked b/same)
    assert File.read!(blob(root, "b/blocked")) == "took the name first"
    assert File.read!(blob(root, "a/blocked")) == "old a/blocked"
    assert_intact(root)
    assert length(blobs(root)) == 5
  end

  test "picks up after dying between any two steps", %{root: root} do
    for k <- ~w(a/linked a/moved a/untouched), do: put(root, k, k)

    # Died after linking: both names, row still old.
    File.mkdir_p!(Path.dirname(blob(root, "b/linked")))
    File.ln!(blob(root, "a/linked"), blob(root, "b/linked"))
    # Died after the commit: both names, row already new.
    File.mkdir_p!(Path.dirname(blob(root, "b/moved")))
    File.ln!(blob(root, "a/moved"), blob(root, "b/moved"))
    [moved] = Index.list(@b, prefix: "a/moved") |> elem(0)
    assert Index.rekey(@b, [{moved, "b/moved"}]) == [true]
    assert_intact(root)

    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    assert %{done: 2, failed: 0} = run!(plan)
    assert keys() == ~w(b/linked b/moved b/untouched)
    assert_intact(root)
  end

  test "an upload caught between its blob and its row is waited for, not torn apart", %{root: root} do
    Application.put_env(:kafun, :folder_settle_seconds, 2)

    for op <- [:move, :delete] do
      put(root, "a/x", "old bytes")
      File.touch!(blob(root, "a/x"), 1_000_000_000)

      {:ok, plan} =
        if op == :move, do: FolderJob.plan_move(@b, "a/", "b"), else: FolderJob.plan_delete(@b, "a/")

      # A PUT, by its two halves: same length, so only the wait can tell.
      src = Path.join(root, "src")
      File.write!(src, "new bytes")
      {:ok, size, etag} = Storage.import_file(root, @b, "a/x", src)
      :ok = FolderJob.start(plan)
      Process.sleep(300)
      :ok = Index.put(@b, "a/x", size, etag, nil, System.system_time(:second))

      assert %{done: 0, failed: 1} = finished()
      assert keys() == ["a/x"]
      assert File.read!(blob(root, "a/x")) == "new bytes"
    end
  end

  test "a stray file at the new path is never overwritten", %{root: root} do
    put(root, "a/x", "mine")
    File.mkdir_p!(Path.dirname(blob(root, "b/x")))
    File.write!(blob(root, "b/x"), "a PUT about to commit")

    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    assert %{done: 0, failures: [{"a/x", "something is already" <> _}]} = run!(plan)
    assert File.read!(blob(root, "b/x")) == "a PUT about to commit"
    assert_intact(root)
  end

  test "delete removes the plan's files only", %{root: root} do
    for k <- ~w(a/1 a/2 a/3 ab), do: put(root, k, k)
    {:ok, plan} = FolderJob.plan_delete(@b, "a/")
    assert %{count: 3, bytes: 9} = plan

    put(root, "a/2", "replaced since")
    put(root, "a/4", "new since")
    # A row whose bytes are already gone still goes.
    :ok = Storage.delete(root, @b, "a/3")

    assert %{state: :done, done: 2, failed: 1, left?: true} = run!(plan)
    assert keys() == ~w(a/2 a/4 ab)
    assert_intact(root)
    assert length(blobs(root)) == 3
  end

  test "stop ends it between batches, one job at a time, and a rerun finishes", %{root: root} do
    Application.put_env(:kafun, :folder_settle_seconds, 1)
    for i <- 100..449, do: put(root, "a/#{i}", "#{i}")
    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")

    # The first batch waits for fresh files to settle: time to act.
    :ok = FolderJob.start(plan)
    assert FolderJob.start(plan) == {:error, :busy}
    :ok = FolderJob.stop()
    job = finished()
    assert %{state: :stopped, left?: true} = job
    assert job.done < 350
    assert length(keys()) == 350
    assert_intact(root)

    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    assert %{state: :done, left?: false} = run!(plan)
    assert Enum.all?(keys(), &String.starts_with?(&1, "b/")) and length(keys()) == 350
    assert_intact(root)
  end

  test "unlink_if leaves a file that isn't the one named", %{root: root} do
    path = Path.join(root, "f")
    File.write!(path, "x")
    inode = File.stat!(path).inode
    :ok = Storage.unlink_if(path, inode + 1)
    assert File.read!(path) == "x"
    :ok = Storage.unlink_if(path, inode)
    refute File.exists?(path)
    assert Path.wildcard(path <> "*") == []
  end

  test "GC and a folder job never overlap", %{root: root} do
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 0, blob_grace_seconds: 0})
    orphan = blob(root, "orphan")
    File.mkdir_p!(Path.dirname(orphan))
    File.write!(orphan, "x")
    File.touch!(orphan, 0)

    GC.exclusively(fn ->
      assert %{orphan_blobs: 0} = GC.run_now()
      assert File.exists?(orphan)
    end)

    assert %{orphan_blobs: 1} = GC.run_now()
  end

  # The real thing: uploads, deletes and GC all hammering the folder while it
  # moves. Nothing may end up missing, mixed up or silently dropped.
  test "under concurrent writes, every row keeps the right bytes", %{root: root} do
    Application.put_env(:kafun, :folder_settle_seconds, 2)
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 3600, blob_grace_seconds: 5})
    names = for i <- 1..400, do: "f#{i}"

    for n <- names do
      put(root, "a/" <> n, "original " <> n)
      # Old enough for GC to take if it ever sees one without a row.
      File.touch!(blob(root, "a/" <> n), 1_000_000_000)
    end

    {:ok, plan} = FolderJob.plan_move(@b, "a/", "b")
    parent = self()

    writers =
      for w <- 1..4 do
        spawn_link(fn ->
          writes =
            Enum.map(1..150, fn i ->
              key = Enum.random(["a/", "a/", "b/"]) <> Enum.random(names)
              put(root, key, "writer #{w} #{i}")
              key
            end)

          send(parent, {:wrote, writes})
        end)
      end

    sweeper = spawn_link(fn -> Stream.repeatedly(fn -> GC.run_now() end) |> Stream.run() end)
    :ok = FolderJob.start(plan)
    written = Enum.flat_map(writers, fn _ -> receive do: ({:wrote, w} -> w) end) |> MapSet.new()
    job = finished()
    Process.unlink(sweeper)
    Process.exit(sweeper, :kill)

    assert job.state == :done
    assert job.done > 0
    assert_intact(root)

    # An original is still somewhere unless a writer replaced it.
    all = MapSet.new(keys())

    for n <- names do
      assert Enum.any?(["a/" <> n, "b/" <> n], &MapSet.member?(all, &1)), "lost #{n}"

      unless MapSet.member?(written, "a/" <> n) or MapSet.member?(written, "b/" <> n) do
        assert File.read!(blob(root, "b/" <> n)) == "original " <> n
      end
    end
  end
end
