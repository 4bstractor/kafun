defmodule Kafun.IndexStallTest do
  @moduledoc """
  What happens while the disk can't take writes (tame #3527). Suspending the
  writer is that situation as callers see it: writes queue, nothing answers.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias Kafun.{GC, Index, Router, Storage}

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-stall-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:kafun, :root)
    Application.put_env(:kafun, :root, root)
    start_supervised!({Index, db_path: Path.join(root, "index.db")})
    :ok = Index.ensure_bucket("box")

    on_exit(fn ->
      Application.put_env(:kafun, :root, previous)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp request(method, path, body \\ "", headers \\ []) do
    conn = conn(method, path, body)
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    Router.call(conn, Router.init([]))
  end

  # Returns once the writer has `n` more requests waiting.
  defp queued(n) do
    {:message_queue_len, len} = Process.info(Process.whereis(Index), :message_queue_len)
    if len < n, do: (Process.sleep(5); queued(n)), else: :ok
  end

  test "reads carry on, and an upload waits past five seconds and is then saved" do
    assert request(:put, "/box/old.png", "old").status == 200
    :sys.suspend(Index)
    upload = Task.async(fn -> request(:put, "/box/new.png", "new") end)

    # Five seconds was the old limit, where this upload died with a 500.
    assert Task.yield(upload, 5_500) == nil
    assert request(:get, "/box/old.png").resp_body == "old"
    assert request(:get, "/box?list-type=2").status == 200
    # Not saved yet, so nobody is told that it is.
    assert request(:head, "/box/new.png").status == 404

    :sys.resume(Index)
    assert Task.await(upload).status == 200
    assert request(:get, "/box/new.png").resp_body == "new"
  end

  test "GC does not delete a blob whose row is still queued", %{root: root} do
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 0, blob_grace_seconds: 0})
    path = Storage.blob_path(root, "box", "a.png")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "bytes")
    File.touch!(path, System.os_time(:second) - 100)

    :sys.suspend(Index)
    put = Task.async(fn -> Index.put("box", "a.png", 5, "e", nil, 0) end)
    queued(1)
    gc = Task.async(fn -> GC.run_now() end)
    Process.sleep(200)
    :sys.resume(Index)

    assert Task.await(put) == :ok
    Task.await(gc)
    assert File.read!(path) == "bytes"
  end

  test "GC does not delete the parts of an upload whose row is still queued", %{root: root} do
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 60, blob_grace_seconds: 0})
    part = Path.join([root, ".uploads", "UP", "1"])
    File.mkdir_p!(Path.dirname(part))
    File.write!(part, "bytes")

    :sys.suspend(Index)
    init = Task.async(fn -> Index.init_upload("UP", "box", "k", nil) end)
    queued(1)
    gc = Task.async(fn -> GC.run_now() end)
    Process.sleep(200)
    :sys.resume(Index)

    assert Task.await(init) == :ok
    Task.await(gc)
    assert File.read!(part) == "bytes"
  end

  test "If-None-Match: * sees an upload that is still queued" do
    :sys.suspend(Index)
    first = Task.async(fn -> request(:put, "/box/once", "first") end)
    queued(1)
    second = Task.async(fn -> request(:put, "/box/once", "second", [{"if-none-match", "*"}]) end)
    Process.sleep(200)
    :sys.resume(Index)

    assert Task.await(first).status == 200
    assert Task.await(second).status == 412
    assert request(:get, "/box/once").resp_body == "first"
  end

  test "last_used_at is written at most once a minute per key" do
    :ok = Index.create_access_key("K", "s", "")
    now = System.system_time(:second)

    seen =
      for ts <- [now, now + 59, now + 60] do
        GenServer.cast(Index, {:touch_access_key_last_used, "K", ts})
        :sys.get_state(Index)
        {:ok, key} = Index.get_access_key("K")
        key.last_used_at - now
      end

    assert seen == [0, 0, 60]
  end

  test "a reader crash is recovered from without touching the writer" do
    writer = Process.whereis(Index)
    reader = Process.whereis(Index.Reader)
    ref = Process.monitor(reader)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    Process.sleep(100)
    assert Index.bucket_exists?("box")
    assert Process.whereis(Index) == writer
  end
end
