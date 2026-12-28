defmodule Kafun.CopiesTest do
  @moduledoc "Smaller copies kafun makes and looks after (tame #101)."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Plug.Test

  alias Kafun.{Copies, FolderJob, GC, Index, Router, Storage}
  alias Kafun.Copies.Maker

  @png <<0x89, "PNG\r\n", 0x1A, "\n">>

  # Stands in for vipsthumbnail: "shrinks" by naming the size it was asked for
  # and repeating the input. An image saying BAD fails, SLOW takes a while.
  @fake """
  #!/bin/sh
  dir=$(dirname "$0"); echo run >> "$dir/runs"
  grep -q BAD in && { echo "corrupt data"; exit 1; }
  grep -q SLOW in && while [ ! -e "$dir/go" ]; do sleep 0.02; done
  { echo "$3" | cut -dx -f1 | tr -d '\\n'; printf ':'; tail -c +9 in; } > out.jpg
  """

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-copies-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, ".fake"))
    fake = Path.join([root, ".fake", "shrink"])
    File.write!(fake, @fake)
    File.chmod!(fake, 0o755)
    previous = Application.get_env(:kafun, :root)
    Application.put_env(:kafun, :root, root)
    Application.put_env(:kafun, :thumbnailer, fake)
    start_supervised!({Phoenix.PubSub, name: Kafun.PubSub})
    start_supervised!({Index, db_path: Path.join(root, "index.db")})
    start_supervised!(Maker)
    for b <- ~w(pics thumbs views other), do: :ok = Index.ensure_bucket(b)

    on_exit(fn ->
      Application.put_env(:kafun, :root, previous)
      Application.delete_env(:kafun, :thumbnailer)
      File.rm_rf!(root)
    end)

    %{root: root, runs: fn -> runs(root) end}
  end

  # How many times the program was started.
  defp runs(root) do
    case File.read(Path.join([root, ".fake", "runs"])) do
      {:ok, lines} -> lines |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp turn_on(thumb \\ "thumbs/{name}.jpg", preview \\ "views/{name}/1600.jpg") do
    assert Copies.check_making("pics", thumb, preview) == :ok
    :ok = Index.set_bucket_copy_patterns("pics", thumb, preview, true)
  end

  defp req(method, path, body \\ ""), do: Router.call(conn(method, path, body), Router.init([]))
  defp put(path, body), do: assert(req(:put, path, @png <> body).status == 200)
  defp body(path), do: req(:get, path) |> then(&{&1.status, if(&1.status == 200, do: &1.resp_body)})
  defp gone?(path), do: ([b, k] = String.split(path, "/", parts: 2); Index.get(b, k) == :not_found)

  test "a missing copy is made when asked for, once, and kept", %{runs: runs, root: root} do
    put("/pics/d/a b+.png", "cat")
    assert body("/thumbs/d/a%20b+.jpg") == {404, nil}

    turn_on()
    conn = req(:get, "/thumbs/d/a%20b+.jpg")
    assert {conn.status, conn.resp_body} == {200, "240:cat"}
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/jpeg"]
    assert body("/views/d/a%20b+/1600.jpg") == {200, "1600:cat"}
    assert body("/thumbs/d/a%20b+.jpg") == {200, "240:cat"}
    assert runs.() == 2
    assert File.ls!(Path.join(root, ".renders")) == []

    put("/pics/head.png", "x")
    assert req(:head, "/thumbs/head.jpg").status == 200
    # Nothing to make it from.
    assert body("/thumbs/nope.jpg") == {404, nil}
    assert body("/thumbs/unrelated.txt") == {404, nil}
    assert runs.() == 3
  end

  test "a replaced image gets a new copy, even within the same second" do
    turn_on()
    put("/pics/a.png", "one")
    assert body("/thumbs/a.jpg") == {200, "240:one"}
    put("/pics/a.png", "two")
    assert body("/thumbs/a.jpg") == {200, "240:two"}
  end

  test "copies an application made are used while no older than their image", %{runs: runs} do
    turn_on()
    :ok = Index.put("pics", "a.png", 1, "e", "image/png", 100)
    {:ok, _, n, etag} = Storage.stream_put(conn(:put, "/", "theirs"), Application.fetch_env!(:kafun, :root), "thumbs", "a.jpg")
    :ok = Index.put("thumbs", "a.jpg", n, etag, "image/jpeg", 100)
    assert body("/thumbs/a.jpg") == {200, "theirs"}
    assert runs.() == 0
  end

  test "an out-of-date copy that can't be remade is not served" do
    turn_on()
    put("/pics/a.png", "one")
    assert body("/thumbs/a.jpg") == {200, "240:one"}
    put("/pics/a.png", "BAD")
    assert capture_log(fn -> assert body("/thumbs/a.jpg") == {404, nil} end) =~ "corrupt data"
  end

  test "a broken image, or a file that only claims to be one, is not retried for every viewer", %{runs: runs} do
    turn_on()
    put("/pics/bad.png", "BAD")
    assert req(:put, "/pics/fake.png", "<svg/>").status == 200

    capture_log(fn ->
      for _ <- 1..3, k <- ["bad", "fake"], do: assert(body("/thumbs/#{k}.jpg") == {404, nil})
    end)

    assert runs.() == 1
  end

  test "many viewers at once make each copy once", %{runs: runs, root: root} do
    turn_on()
    for i <- 1..8, do: put("/pics/#{i}.png", "SLOW#{i}")
    asks = for _ <- 1..5, i <- 1..8, do: Task.async(fn -> body("/thumbs/#{i}.jpg") == {200, "240:SLOW#{i}"} end)
    Process.sleep(300)
    # Four at a time.
    assert runs.() == 4
    File.write!(Path.join([root, ".fake", "go"]), "")
    assert Enum.all?(Task.await_many(asks))
    assert runs.() == 8
  end

  test "an image deleted while its copy is being made leaves no copy", %{root: root} do
    turn_on()
    put("/pics/a.png", "SLOW")
    ask = Task.async(fn -> capture_log(fn -> assert body("/thumbs/a.jpg") == {404, nil} end) end)
    Process.sleep(200)
    assert req(:delete, "/pics/a.png").status == 204
    File.write!(Path.join([root, ".fake", "go"]), "")
    Task.await(ask)
    assert gone?("thumbs/a.jpg")
  end

  describe "deleting" do
    test "every way of deleting an image takes its copies along", %{root: root} do
      turn_on()
      start_supervised!(FolderJob)
      FolderJob.subscribe()

      for k <- ~w(one two f/three g/four stays) do
        put("/pics/#{k}.png", k)
        for c <- ["/thumbs/#{k}.jpg", "/views/#{k}/1600.jpg"], do: assert({200, _} = body(c))
      end

      req(:delete, "/pics/one.png")
      conn = conn(:post, "/pics?delete", "<Delete><Object><Key>two.png</Key></Object></Delete>")
      assert Router.call(conn, Router.init([])).status == 200
      {:ok, plan} = FolderJob.plan_delete("pics", "f/")
      :ok = FolderJob.start(plan)
      assert_receive {:folder_job, %{state: :done}}, 5000
      {:ok, plan} = FolderJob.plan_move("pics", "g/", "h")
      :ok = FolderJob.start(plan)
      assert_receive {:folder_job, %{state: :done, op: :move}}, 5000

      for k <- ~w(one two f/three g/four), c <- ["thumbs/#{k}.jpg", "views/#{k}/1600.jpg"] do
        assert gone?(c)
        [b, key] = String.split(c, "/", parts: 2)
        refute File.exists?(Storage.blob_path(root, b, key))
      end

      refute gone?("thumbs/stays.jpg")
      # At its new name, a moved image has copies again.
      assert body("/thumbs/h/four.jpg") == {200, "240:g/four"}
    end

    test "a copy two images share stays until both are gone, and isn't guessed at" do
      turn_on()
      put("/pics/a.png", "png")
      assert body("/thumbs/a.jpg") == {200, "240:png"}
      put("/pics/a.webp", "webp")
      req(:delete, "/pics/a.webp")
      # Before asking for it, which would make it again.
      refute gone?("thumbs/a.jpg")
      assert body("/thumbs/a.jpg") == {200, "240:png"}

      put("/pics/b.png", "png")
      put("/pics/b.jpg", "jpg")
      assert body("/thumbs/b.jpg") == {404, nil}
    end

    test "nothing is deleted when kafun was only told where to look" do
      :ok = Index.set_bucket_copy_patterns("pics", "thumbs/{name}.jpg", "", false)
      put("/pics/a.png", "x")
      put("/thumbs/a.jpg", "theirs")
      req(:delete, "/pics/a.png")
      refute gone?("thumbs/a.jpg")
    end

    test "something that isn't a copy is neither overwritten nor deleted" do
      turn_on()
      put("/pics/a.png", "x")
      :ok = Index.put("thumbs", "a.jpg", 1, "e", "image/png", 0)
      assert capture_log(fn -> assert body("/thumbs/a.jpg") == {404, nil} end) =~ "occupied"
      req(:delete, "/pics/a.png")
      refute gone?("thumbs/a.jpg")
    end
  end

  describe "turning it on is refused when" do
    test "a pattern could reach originals" do
      put("/pics/a.png", "x")
      put("/other/holiday.jpg", "an original")

      for {thumb, preview, why} <- [
            {"pics/{key}", "", "a bucket of their own"},
            {"pics/small/{name}.jpg", "", "a bucket of their own"},
            {"other/{name}.jpg", "", "copies of something else"},
            {"other/x/{name}.jpg", "", "already holds files that aren't copies, such as holiday.jpg"},
            {"thumbs/{name}.jpg", "thumbs/{name}.jpg", "different places"},
            {"thumbs/{name}/{key}.jpg", "", "not both"},
            {"", "", "say where"}
          ] do
        assert {:error, message} = Copies.check_making("pics", thumb, preview)
        assert message =~ why
      end
    end

    test "copies would feed copies" do
      turn_on()
      assert {:error, m} = Copies.check_making("other", "pics/{name}.jpg", "")
      assert m =~ "made of its own images"
      assert {:error, m} = Copies.check_making("thumbs", "other/{name}.jpg", "")
      assert m =~ "holds the copies of another"
    end

    test "private images would become public, and later too" do
      put("/pics/a.png", "x")
      :ok = Index.set_bucket_public_read("thumbs", true)
      assert {:error, m} = Copies.check_making("pics", "thumbs/{name}.jpg", "")
      assert m =~ "would become public"

      :ok = Index.set_bucket_public_read("thumbs", false)
      turn_on()
      :ok = Index.set_bucket_public_read("thumbs", true)
      assert body("/thumbs/a.jpg") == {404, nil}
      :ok = Index.set_bucket_public_read("pics", true)
      assert body("/thumbs/a.jpg") == {200, "240:x"}
    end

    test "the program is missing" do
      Application.put_env(:kafun, :thumbnailer, "no-such-program")
      assert {:error, m} = Copies.check_making("pics", "thumbs/{name}.jpg", "")
      assert m =~ "vipsthumbnail"
    end

    test "but copies an application already made are fine, a few strays included" do
      for i <- 1..20 do
        put("/pics/#{i}.png", "x")
        put("/thumbs/#{i}.jpg", "t")
        put("/views/#{i}/1600.jpg", "v")
      end

      put("/thumbs/stray.jpg", "its image is gone")
      turn_on()
    end
  end

  test "{key} tells images apart that differ only in their extension" do
    turn_on("thumbs/{key}.jpg", "")
    put("/pics/a.png", "png")
    put("/pics/a.webp", "webp")
    assert body("/thumbs/a.png.jpg") == {200, "240:png"}
    assert body("/thumbs/a.webp.jpg") == {200, "240:webp"}
  end

  test "GC leaves copies and work in progress alone", %{root: root} do
    start_supervised!({GC, root: root, interval_ms: 0, abandon_after_seconds: 0, blob_grace_seconds: 0})
    turn_on()
    put("/pics/a.png", "SLOW")
    ask = Task.async(fn -> body("/thumbs/a.jpg") end)
    Process.sleep(200)
    assert %{orphan_blobs: 0} = GC.run_now()
    File.write!(Path.join([root, ".fake", "go"]), "")
    assert Task.await(ask) == {200, "240:SLOW"}
    assert %{orphan_blobs: 0} = GC.run_now()
    assert body("/thumbs/a.jpg") == {200, "240:SLOW"}
  end
end
