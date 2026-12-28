defmodule KafunAdminLiveTest do
  # First LiveView test scaffolding for the admin UI. The endpoint runs with
  # `server: false` in test, so no port is bound — Phoenix.LiveViewTest talks
  # to it in-process. Each test gets its own Index + storage root.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Kafun.Index

  @endpoint Kafun.Admin.Endpoint

  setup do
    tmp = Path.join(System.tmp_dir!(), "kafun-lv-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    db = Path.join(tmp, "index.db")

    previous_root = Application.get_env(:kafun, :root)
    Application.put_env(:kafun, :root, tmp)

    start_supervised!({Phoenix.PubSub, name: Kafun.PubSub})
    start_supervised!({Index, db_path: db})
    start_supervised!(Kafun.Admin.Endpoint)

    :ok = Index.ensure_bucket("upbucket")
    File.mkdir_p!(Path.join(tmp, "upbucket"))

    previous_password = Application.get_env(:kafun, :admin_password)
    Application.put_env(:kafun, :admin_password, nil)

    on_exit(fn ->
      Application.put_env(:kafun, :root, previous_root)
      Application.put_env(:kafun, :admin_password, previous_password)
      Application.delete_env(:kafun, :admin_max_upload_files)
      File.rm_rf!(tmp)
    end)

    :ok
  end

  defp entries(n) do
    for i <- 1..n do
      %{
        name: "file-#{i}.bin",
        content: String.duplicate("x", 100) <> "#{i}",
        type: "application/octet-stream"
      }
    end
  end

  describe "BucketLive uploads" do
    test "a batch under the cap uploads every file" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket")

      # One file_input per drop: the test UploadClient's shared socket closes
      # once the server consumes an entry (consume-on-done in handle_progress),
      # so multi-entry structs can't be driven to completion sequentially.
      # Entries are consumed on completion, so assert the success flash
      # rather than a lingering 100% bar.
      for i <- 1..3 do
        input = file_input(lv, "#upload-form", :files, [Enum.at(entries(3), i - 1)])
        assert render_upload(input, "file-#{i}.bin") =~ "uploaded file-#{i}.bin"
      end

      {keys, _cps, _trunc, _next} = Index.list("upbucket", max_keys: 10)
      names = Enum.map(keys, & &1.key) |> Enum.sort()
      assert names == ["file-1.bin", "file-2.bin", "file-3.bin"]
    end

    test "files beyond the batch cap are cancelled with a visible notice, not stuck" do
      Application.put_env(:kafun, :admin_max_upload_files, 3)

      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket")

      input = file_input(lv, "#upload-form", :files, entries(5))

      # On the wire, the change event carries the upload metadata and the
      # channel registers entries (put_entries → :too_many_files) *before*
      # dispatching validate. LiveViewTest splits those into two calls.
      assert {:ok, _} = preflight_upload(input)
      html = render_change(lv, "validate", %{})

      assert html =~ "2 file(s) skipped"
      assert html =~ "max 3 per batch"

      # The surplus are gone from the pending list (not stuck at 0%), and
      # the config-level error cleared with them.
      html = render(lv)
      refute html =~ "file-4.bin"
      refute html =~ "file-5.bin"
      refute html =~ "too many files in this batch"

      # Clear the three still-pending survivors via their ✕ buttons (also
      # exercises the cancel path), then prove a fresh drop goes through.
      for ref <- Regex.scan(~r/phx-value-ref="([^"]+)"/, html) |> Enum.map(&Enum.at(&1, 1)) do
        render_click(lv, "cancel-upload", %{"ref" => ref})
      end

      assert render(lv) =~ "No objects under this prefix."

      fresh = file_input(lv, "#upload-form", :files, [%{name: "after.bin", content: "ok"}])
      assert render_upload(fresh, "after.bin") =~ "uploaded after.bin"

      {keys, _cps, _trunc, _next} = Index.list("upbucket", max_keys: 10)
      assert Enum.map(keys, & &1.key) == ["after.bin"]
    end

    test "batched uploads: report accumulates across waves, wave-done is pushed, failures listed" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket")

      # The hook announces the full selection before feeding wave 1.
      lv |> element("#upload-dropzone") |> render_hook("upload-batch-start", %{"total" => 3})

      assert render(lv) =~ "Uploading… 0 / 3"

      # Wave 1 (one file per input — see the shared-socket note above).
      input = file_input(lv, "#upload-form", :files, [%{name: "batch-1.bin", content: "one"}])
      html = render_upload(input, "batch-1.bin")

      # Report counts it, no per-file flash, and the hook is told to feed on.
      assert html =~ "Uploading… 1 / 3"
      refute html =~ "uploaded batch-1.bin"
      assert_push_event(lv, "upload-wave-done", %{})

      input = file_input(lv, "#upload-form", :files, [%{name: "batch-2.bin", content: "two"}])
      assert render_upload(input, "batch-2.bin") =~ "Uploading… 2 / 3"

      # Wave 3 collides with an existing key → recorded as skipped, batch
      # completes with a summary instead of leaving the user to diff the
      # bucket. The final notice lands via the :finish_wave message (it
      # waits out the deferred entry drops), so re-render after the push.
      input = file_input(lv, "#upload-form", :files, [%{name: "batch-1.bin", content: "dupe"}])
      render_upload(input, "batch-1.bin")
      assert_push_event(lv, "upload-wave-done", %{}, 1000)

      html = render(lv)
      assert html =~ "uploaded 2 file(s), skipped 1"
      assert html =~ "batch-1.bin"
      assert html =~ "already exists"

      {keys, _cps, _trunc, _next} = Index.list("upbucket", max_keys: 10)
      assert Enum.map(keys, & &1.key) |> Enum.sort() == ["batch-1.bin", "batch-2.bin"]
    end
  end
  describe "ObjectLive keeps stored headers (tame #1405)" do
    @immutable "public, max-age=31536000, immutable"

    setup do
      root = Application.get_env(:kafun, :root)
      path = Kafun.Storage.blob_path(root, "upbucket", "albums/a.webp")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "webp")

      :ok =
        Index.put("upbucket", "albums/a.webp", 4, "e", "image/webp", 0, %{"src" => "biwa"},
          %{"cache-control" => @immutable})

      :ok
    end

    test "the detail page shows Cache-Control" do
      {:ok, _lv, html} = live(build_conn(), "/buckets/upbucket/albums/a.webp")
      assert html =~ "Cache-Control"
      assert html =~ @immutable
    end

    test "editing metadata does not drop it" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket/albums/a.webp")
      render_click(lv, "edit", %{"mode" => "meta"})

      lv
      |> form("form[phx-submit=save_meta]", %{"content_type" => "image/png", "meta_text" => "src: edited"})
      |> render_submit()

      assert {:ok, %{content_type: "image/png", meta: %{"src" => "edited"}, headers: headers}} =
               Index.get("upbucket", "albums/a.webp")

      assert headers == %{"cache-control" => @immutable}
    end

    test "renaming does not drop it" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket/albums/a.webp")
      render_click(lv, "edit", %{"mode" => "rename"})

      lv
      |> form("form[phx-submit=save_rename]", %{"new_key" => "albums/b.webp"})
      |> render_submit()

      assert :not_found = Index.get("upbucket", "albums/a.webp")
      assert {:ok, %{headers: %{"cache-control" => @immutable}}} = Index.get("upbucket", "albums/b.webp")
    end
  end

  describe "bucket default Cache-Control" do
    setup do
      path = Kafun.Storage.blob_path(Application.fetch_env!(:kafun, :root), "upbucket", "a.webp")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "webp")
      :ok = Index.put("upbucket", "a.webp", 4, "e", "image/webp", 0)
      :ok
    end

    defp save_default(lv, v), do: lv |> form("#cache-form", value: v) |> render_submit()

    test "set, refuse a typo, clear" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")

      assert save_default(lv, " public, max-age=60 ") =~ "default Cache-Control set to public, max-age=60"
      assert Index.bucket_default_cache_control("upbucket") == "public, max-age=60"

      html = save_default(lv, "max-age: 60")
      assert html =~ "is not a valid Cache-Control value" and html =~ ~s(value="max-age: 60")
      assert Index.bucket_default_cache_control("upbucket") == "public, max-age=60"

      assert save_default(lv, "") =~ "default Cache-Control cleared"
      assert Index.bucket_default_cache_control("upbucket") == ""
    end

    test "the object page shows it, and editing or renaming doesn't store it on the object" do
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket/a.webp")
      refute html =~ "bucket default"

      :ok = Index.set_bucket_default_cache_control("upbucket", "max-age=60")
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket/a.webp")
      assert html =~ "max-age=60" and html =~ "bucket default"

      render_click(lv, "edit", %{"mode" => "meta"})
      lv |> form("form[phx-submit=save_meta]", %{"content_type" => "image/png", "meta_text" => ""}) |> render_submit()
      assert {:ok, %{content_type: "image/png", headers: h}} = Index.get("upbucket", "a.webp")
      assert h == %{}

      render_click(lv, "edit", %{"mode" => "rename"})
      lv |> form("form[phx-submit=save_rename]", %{"new_key" => "b.webp"}) |> render_submit()
      assert {:ok, %{headers: h}} = Index.get("upbucket", "b.webp")
      assert h == %{}
    end
  end

  describe "BucketLive grant form (tame #1405)" do
    setup do
      :ok = Index.create_access_key("OSKVNZLIEXBWI86XP6RG", "s1", "")
      :ok = Index.create_access_key("OSKVAAAAAAAAAAAXP6RG", "s2", "")
      :ok
    end

    defp grant(lv, key_id, perm) do
      lv
      |> form("form[phx-submit=add_grant]", %{"access_key_id" => key_id, "permission" => perm})
      |> render_submit()
    end

    test "keys are listed by full id, so two lookalikes are distinguishable" do
      {:ok, _lv, html} = live(build_conn(), "/buckets/upbucket")
      # The visible option text, not just the value attribute.
      for id <- ["OSKVNZLIEXBWI86XP6RG", "OSKVAAAAAAAAAAAXP6RG"] do
        assert html =~ ~r/<option value="#{id}">\s*#{id}/
      end
    end

    test "there is no default permission; submitting without one grants nothing" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket")
      assert grant(lv, "OSKVNZLIEXBWI86XP6RG", "") =~ "pick a permission"
      assert Index.list_bucket_grants("upbucket") == []
    end

    test "re-granting says what it replaced, and the menu shows the existing grant" do
      {:ok, lv, _html} = live(build_conn(), "/buckets/upbucket")
      assert grant(lv, "OSKVNZLIEXBWI86XP6RG", "write") =~ "granted write on upbucket"

      html = grant(lv, "OSKVNZLIEXBWI86XP6RG", "read")
      assert html =~ "changed OSKVNZLIEXBWI86XP6RG on upbucket from write to read"
      assert html =~ "OSKVNZLIEXBWI86XP6RG (has read)"
    end
  end

  describe "BucketLive pagination (tame #91)" do
    # Keys sort as k000..k249, so page n holds k(100n-100)..k(100n-1).
    setup do
      for i <- 0..249 do
        :ok = Index.put("upbucket", "k" <> String.pad_leading("#{i}", 3, "0"), 1, "e", nil, 0)
      end

      :ok
    end

    defp keys_on(html), do: Regex.scan(~r|/buckets/upbucket/(k\d{3})"|, html, capture: :all_but_first) |> List.flatten()

    defp next(lv), do: lv |> element("a", "Next →") |> render_click()
    defp prev(lv), do: lv |> element("a", "← Previous") |> render_click()

    test "pages forward to the end and back to the start" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket")
      assert length(keys_on(html)) == 100
      assert hd(keys_on(html)) == "k000"
      assert html =~ "Page 1"
      refute html =~ "← Previous"

      html = next(lv)
      assert keys_on(html) |> hd() == "k100"
      assert List.last(keys_on(html)) == "k199"
      assert html =~ "Page 2"

      html = next(lv)
      assert keys_on(html) == for(i <- 200..249, do: "k#{i}")
      assert html =~ "Page 3"
      refute html =~ "Next →"

      html = prev(lv)
      assert hd(keys_on(html)) == "k100" and html =~ "Page 2"

      html = prev(lv)
      assert hd(keys_on(html)) == "k000" and html =~ "Page 1"
      refute html =~ "← Previous"
    end

    test "the page is in the URL, and the browser's back button keeps Previous right" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      next(lv)
      page2 = assert_patch(lv)
      assert page2 =~ "after="
      next(lv)
      _page3 = assert_patch(lv)

      # Browser back: the URL changes to page 2's without a click on our link.
      html = render_patch(lv, page2)
      assert hd(keys_on(html)) == "k100" and html =~ "Page 2"
      html = prev(lv)
      assert hd(keys_on(html)) == "k000"
    end

    test "a pasted link to a later page loads it, offering First page when earlier pages are unknown" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      next(lv)
      page2 = assert_patch(lv)
      next(lv)
      page3 = assert_patch(lv)

      # A fresh mount knows no history, even for page 2.
      {:ok, _, html} = live(build_conn(), page2)
      assert hd(keys_on(html)) == "k100" and html =~ "First page"
      refute html =~ "Page 2"

      # Page 3's predecessors are not, so no page number and no Previous.
      {:ok, _, html} = live(build_conn(), page3)
      assert hd(keys_on(html)) == "k200"
      assert html =~ "First page"
      refute html =~ "← Previous"
      refute html =~ "Page 3"
    end

    test "reloading a later page inside a folder does not call it page 1" do
      for i <- 0..249 do
        :ok = Index.put("upbucket", "std/f" <> String.pad_leading("#{i}", 3, "0"), 1, "e", nil, 0)
      end

      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?prefix=std%2F")
      lv |> element("a", "Next →") |> render_click()
      page2 = assert_patch(lv)

      # A reload, or a pasted link: a fresh mount straight onto page 2.
      {:ok, _, html} = live(build_conn(), page2)
      assert html =~ "std/f100"
      assert html =~ "First page"
      refute html =~ "← Previous"
      refute html =~ "Page 1"
    end

    test "deleting on page 2 stays on page 2" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      next(lv)

      html = lv |> element(~s{button[phx-value-key="k150"]}) |> render_click()
      assert html =~ "deleted k150"
      assert hd(keys_on(html)) == "k100"
      refute "k150" in keys_on(html)
    end

    test "deleting the only row of the last page steps back a page" do
      :ok = Index.put("upbucket", "k250", 1, "e", nil, 0)
      for i <- 200..249, do: :ok = Index.delete("upbucket", "k#{i}")

      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      next(lv)
      assert_patch(lv)
      next(lv)
      page3 = assert_patch(lv)

      lv |> element(~s{button[phx-value-key="k250"]}) |> render_click()
      html = render(lv)
      assert hd(keys_on(html)) == "k100"
      assert html =~ "Page 2" and html =~ "deleted k250"
      refute html =~ "Next →"

      # Same, but arriving by link, so the previous page is unknown.
      :ok = Index.put("upbucket", "k250", 1, "e", nil, 0)
      {:ok, lv, _} = live(build_conn(), page3)
      lv |> element(~s{button[phx-value-key="k250"]}) |> render_click()
      html = render(lv)
      assert hd(keys_on(html)) == "k000" and html =~ "Page 1"
    end

    test "folders page too, and a folder resets to its own page 1" do
      for i <- 0..149 do
        :ok = Index.put("upbucket", "dir" <> String.pad_leading("#{i}", 3, "0") <> "/x", 1, "e", nil, 0)
      end

      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket")
      # 150 folders + 250 keys = 400 rows: four pages.
      assert html =~ "dir000/"
      html = next(lv)
      assert html =~ "dir100/" and html =~ "dir149/"
      refute html =~ "dir099/"

      html = lv |> element("a", "dir120/") |> render_click()
      assert html =~ "x"
      refute html =~ "Next →"
      refute html =~ "Page 2"
    end
  end

  describe "confirmation prompts" do
    # data-confirm is only an attribute; phoenix_html.js is what acts on it.
    # LiveViewTest clicks straight through either way, so check the page
    # really loads the script, ahead of LiveView's own click handler.
    test "the layout loads the script that implements data-confirm" do
      html = build_conn() |> get("/buckets") |> html_response(200)
      scripts = Regex.scan(~r|src="(/assets/[^"?]+)|, html, capture: :all_but_first) |> List.flatten()
      assert scripts == ~w(/assets/phoenix.js /assets/phoenix_html.js /assets/phoenix_live_view.js)
      assert build_conn() |> get("/assets/phoenix_html.js") |> response(200) =~ "data-confirm"
    end
  end

  describe "BucketLive bulk delete (tame #90)" do
    setup do
      root = Application.fetch_env!(:kafun, :root)

      for key <- ~w(a.txt b.txt c.txt dir/inside.txt) do
        src = Path.join(root, "src")
        File.write!(src, key)
        {:ok, size, etag} = Kafun.Storage.import_file(root, "upbucket", key, src)
        :ok = Index.put("upbucket", key, size, etag, "text/plain", 0)
      end

      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      %{lv: lv, root: root}
    end

    defp pick(lv, keys), do: lv |> form("#objects-form") |> render_change(%{"keys" => keys})
    defp pick_all(lv, params), do: lv |> element("#select-all") |> render_change(params)
    defp delete_selected(lv), do: lv |> element("button", "Delete selected") |> render_click()
    defp stored, do: Index.list("upbucket", max_keys: 1000) |> elem(0) |> Enum.map(& &1.key)
    defp blob?(root, key), do: File.exists?(Kafun.Storage.blob_path(root, "upbucket", key))

    test "deletes the ticked rows, bytes included, and nothing else", %{lv: lv, root: root} do
      assert has_element?(lv, "button[disabled]", "Delete selected")

      html = pick(lv, ["a.txt", "c.txt"])
      assert html =~ "2 of 3 objects on this page selected"
      assert html =~ "Delete 2 selected object(s) from upbucket?"

      assert delete_selected(lv) =~ "deleted 2 objects"
      assert stored() == ["b.txt", "dir/inside.txt"]
      refute blob?(root, "a.txt") or blob?(root, "c.txt")
      assert blob?(root, "b.txt")
      assert has_element?(lv, "button[disabled]", "Delete selected")
    end

    test "select all takes the page's objects, never what is inside its folders", %{lv: lv} do
      assert pick_all(lv, %{"all" => "on"}) =~ "3 of 3"
      assert has_element?(lv, "#select-all[checked]")

      # Unticking one row unticks the header; unticking the header clears.
      pick(lv, ["a.txt", "b.txt"])
      refute has_element?(lv, "#select-all[checked]")
      assert pick_all(lv, %{}) =~ "0 of 3"

      pick_all(lv, %{"all" => "on"})
      delete_selected(lv)
      assert stored() == ["dir/inside.txt"]
    end

    test "a key that is not on the page can't be selected", %{lv: lv} do
      assert render_change(lv, "select", %{"keys" => ["dir/inside.txt"]}) =~ "0 of 3"
      assert render_click(lv, "delete-selected", %{}) =~ "nothing selected"
      assert length(stored()) == 4
    end

    test "changing folder drops the selection, coming back does not restore it", %{lv: lv} do
      pick(lv, ["a.txt"])
      assert render_patch(lv, "/buckets/upbucket?prefix=dir%2F") =~ "0 of 1"
      assert render_patch(lv, "/buckets/upbucket") =~ "0 of 3"
    end

    test "clearing a full page brings the next rows up, and clearing the last steps back" do
      for i <- 100..249, do: :ok = Index.put("upbucket", "p/k#{i}", 1, "e", nil, 0)
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?prefix=p%2F")

      lv |> element("a", "Next →") |> render_click()
      pick_all(lv, %{"all" => "on"})
      delete_selected(lv)
      html = render(lv)
      assert html =~ "deleted 50 objects" and html =~ "0 of 100"
      refute html =~ "← Previous"

      pick_all(lv, %{"all" => "on"})
      assert delete_selected(lv) =~ "No objects under this prefix"
      assert Enum.filter(stored(), &String.starts_with?(&1, "p/")) == []
    end
  end

  describe "BucketLive search (tame #93)" do
    setup do
      for i <- 100..249, do: :ok = Index.put("upbucket", "p/sub/cat#{i}", 1, "e", nil, 0)
      for k <- ~w(Cat.png dog.png p/dog.txt), do: :ok = Index.put("upbucket", k, 1, "e", nil, 0)
      :ok
    end

    defp search(lv, q), do: lv |> form("#search-form", q: q) |> render_change()
    defp rows(html), do: Regex.scan(~r|name="keys\[\]" value="([^"]+)"|, html, capture: :all_but_first) |> List.flatten()

    test "finds keys in every folder, and clearing brings the folders back" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      search(lv, "DOG")
      assert_patch(lv, "/buckets/upbucket?q=DOG")
      html = render(lv)
      assert rows(html) == ~w(dog.png p/dog.txt)
      refute html =~ "📁"

      html = lv |> element("a", "Clear") |> render_click()
      assert rows(html) == ~w(Cat.png dog.png) and html =~ "📁"
    end

    test "inside a folder it searches that folder and says so" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket?prefix=p%2F")
      assert html =~ "Search keys under p/"
      search(lv, "dog")
      assert rows(render(lv)) == ["p/dog.txt"]

      search(lv, "<zebra>")
      assert render(lv) =~ "No keys here contain “&lt;zebra&gt;”."
    end

    test "results page, and a replayed or unchanged term does not lose the page" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?q=cat")
      html = next(lv)
      page2 = assert_patch(lv)
      assert page2 =~ "q=cat" and page2 =~ "after="
      assert html =~ "Page 2" and "p/sub/cat249" in rows(html)

      assert search(lv, "cat") =~ "Page 2"

      # A new term starts again at page 1.
      search(lv, "cat24")
      html = render(lv)
      assert length(rows(html)) == 10
      refute html =~ "Previous"

      {:ok, _, html} = live(build_conn(), page2)
      assert "p/sub/cat249" in rows(html) and html =~ "First page"
      assert html =~ ~s(value="cat")
    end

    test "bulk delete on results removes the matches shown and keeps the search" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?q=cat")
      next(lv)
      lv |> element("#select-all") |> render_change(%{"all" => "on"})
      lv |> element("button", "Delete selected") |> render_click()

      # 151 matches, 51 of them on page 2: gone, and we step back a page.
      html = render(lv)
      assert html =~ "deleted 51 objects"
      assert length(rows(html)) == 100 and html =~ ~s(value="cat")
      {left, _, _} = Index.search("upbucket", "dog")
      assert length(left) == 2
    end

    test "searching keeps an upload destination typed by hand; changing folder resets it" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket")
      lv |> element("input[name=upload_prefix]") |> render_change(%{"upload_prefix" => "mine/"})
      search(lv, "dog")
      assert has_element?(lv, ~s(input[name=upload_prefix][value="mine/"]))
      render_patch(lv, "/buckets/upbucket?prefix=p%2F")
      assert has_element?(lv, ~s(input[name=upload_prefix][value="p/"]))
    end
  end

  describe "BucketLive sorting (tame #92)" do
    setup do
      for i <- 100..249, do: :ok = Index.put("upbucket", "k#{i}", i, "e", nil, i)
      :ok = Index.put("upbucket", "big/a", 5000, "e", nil, 7)
      :ok = Index.put("upbucket", "big/deep/b", 6000, "e", nil, 9)
      :ok
    end

    defp header(lv, text), do: lv |> element("th a", text) |> render_click()
    # Every row's first link text, folders included, in order.
    defp listed(html), do: Regex.scan(~r|<td>\s*(?:📁 )?<a[^>]*>([^<]+)</a>|u, html, capture: :all_but_first) |> List.flatten()

    test "clicking a header sorts the whole folder, clicking again flips it" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket")
      assert Enum.take(listed(html), 2) == ["big/", "k100"]
      assert html =~ ~s(aria-sort="ascending")

      html = header(lv, "Size")
      assert_patch(lv, "/buckets/upbucket?sort=size-desc")
      # The folder ranks by its total; k249 is from what was page 2.
      assert Enum.take(listed(html), 2) == ["big/", "k249"]
      assert html =~ "10.7 KiB" and html =~ "Size ▼"

      html = header(lv, "Size")
      assert Enum.take(listed(html), 2) == ["k100", "k101"]

      html = header(lv, "Modified")
      assert hd(listed(html)) == "k249"
      html = header(lv, "Key")
      assert hd(listed(html)) == "big/"
      html = header(lv, "Key")
      assert Enum.take(listed(html), 2) == ["k249", "k248"]
    end

    test "sorted pages follow on, and Previous, reload and a new order behave" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?sort=size-desc")
      html = next(lv)
      page2 = assert_patch(lv)
      assert page2 =~ "sort=size-desc" and page2 =~ "after="
      assert hd(listed(html)) == "k150" and List.last(listed(html)) == "k100"
      assert html =~ "Page 2"
      assert hd(listed(prev(lv))) == "big/"

      {:ok, lv, html} = live(build_conn(), page2)
      assert hd(listed(html)) == "k150" and html =~ "First page"
      html = header(lv, "Modified")
      assert hd(listed(html)) == "k249" and html =~ "Page 1"
    end

    test "the order carries into folders and searches, and bulk delete works in it" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?sort=size-desc")
      html = lv |> element("td a", "big/") |> render_click()
      assert listed(html) == ["deep/", "a"] and html =~ "Size ▼"
      html = lv |> element(".breadcrumbs a", "upbucket") |> render_click()
      assert Enum.take(listed(html), 2) == ["big/", "k249"]

      search(lv, "k1")
      assert hd(listed(render(lv))) == "k199"
      lv |> form("#objects-form") |> render_change(%{"keys" => ["k199", "k198"]})
      html = lv |> element("button", "Delete selected") |> render_click()
      assert html =~ "deleted 2 objects" and hd(listed(html)) == "k197"
    end

    test "an unknown order in the URL is ignored" do
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?sort=evil")
      assert Enum.take(listed(html), 2) == ["big/", "k100"]
    end
  end

  describe "BucketLive folder operations (tame #94)" do
    setup do
      start_supervised!(Kafun.FolderJob)
      root = Application.fetch_env!(:kafun, :root)

      for k <- ~w(top.txt old/1.txt old/sub/2.txt taken/1.txt) do
        File.write!(Path.join(root, "src"), k)
        {:ok, size, etag} = Kafun.Storage.import_file(root, "upbucket", k, Path.join(root, "src"))
        :ok = Index.put("upbucket", k, size, etag, "text/plain", 0)
      end

      Kafun.FolderJob.subscribe()
      :ok
    end

    defp all_keys, do: Index.list("upbucket", []) |> elem(0) |> Enum.map(& &1.key)
    defp click(lv, text), do: lv |> element("button", text) |> render_click()
    defp check(lv, to), do: lv |> form("#folder-move-form", to: to) |> render_submit()

    defp job_done(lv) do
      assert_receive {:folder_job, %{state: s}} when s != :running, 5000
      render(lv)
    end

    test "rename: check, then move" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket?prefix=old%2F")
      refute html =~ "folder-panel"
      click(lv, "Rename or move folder")
      html = check(lv, "new/name")
      assert html =~ "2 files, 22 B" and html =~ "new/name/"
      assert all_keys() == ~w(old/1.txt old/sub/2.txt taken/1.txt top.txt)

      click(lv, "Move 2 files")
      html = job_done(lv)
      assert html =~ "Moved 2 files: old/ to new/name/" and html =~ "No objects under this prefix"
      assert all_keys() == ~w(new/name/1.txt new/name/sub/2.txt taken/1.txt top.txt)

      html = lv |> element("#folder-job a", "Open new/name/") |> render_click()
      assert html =~ "1.txt" and html =~ "sub/"
      refute click(lv, "Dismiss") =~ "folder-job"
    end

    test "clashes are listed, with nothing to click; editing the path drops the plan" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?prefix=old%2F")
      click(lv, "Rename or move folder")
      html = check(lv, "taken")
      assert html =~ "Nothing was moved" and html =~ "taken/1.txt"
      refute has_element?(lv, "button[phx-click=folder-move]")
      # Not even by hand.
      render_click(lv, "folder-move", %{})
      assert all_keys() == ~w(old/1.txt old/sub/2.txt taken/1.txt top.txt)

      check(lv, "fine")
      assert has_element?(lv, "button[phx-click=folder-move]")
      lv |> form("#folder-move-form", to: "finer") |> render_change()
      refute has_element?(lv, "button[phx-click=folder-move]")
      assert check(lv, "old/deeper") =~ "moved into itself"
    end

    test "delete needs the folder's name" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?prefix=old%2F")
      assert click(lv, "Delete folder") =~ "2 files, 22 B"

      for wrong <- ["", "Old", "taken"] do
        assert lv |> form("#folder-delete-form", name: wrong) |> render_submit() =~ "nothing was deleted"
      end

      assert length(all_keys()) == 4
      lv |> form("#folder-delete-form", name: "old") |> render_submit()
      assert job_done(lv) =~ "Deleted 2 files: old/"
      assert all_keys() == ~w(taken/1.txt top.txt)
    end

    test "the bucket itself has no such buttons, and the panel closes on leaving the folder" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket")
      refute html =~ "Delete folder" or html =~ "Rename or move folder"

      render_patch(lv, "/buckets/upbucket?prefix=old%2F")
      click(lv, "Delete folder")
      refute render_patch(lv, "/buckets/upbucket?prefix=taken%2F") =~ "folder-panel"
      assert length(all_keys()) == 4
    end
  end

  describe "BucketLive grid view (tame #97, #98)" do
    setup do
      for k <- ["cat.PNG", "a b+c.webp", "notes.txt", "clip.mp4", "sub/deep.jpg"],
          do: :ok = Index.put("upbucket", k, 10, "e", nil, 0)

      previous = Application.get_env(:kafun, :auth_disabled?)
      on_exit(fn -> Application.put_env(:kafun, :auth_disabled?, previous) end)
      :ok
    end

    defp sources(html), do: Regex.scan(~r|<img data-lazy="([^"]+)"|, html, capture: :all_but_first) |> List.flatten()

    test "images are shown, folders and other files get an icon, and the switch keeps the view" do
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket")
      assert sources(html) == []

      html = lv |> element(".view-switch a", "Grid") |> render_click()
      assert_patch(lv, "/buckets/upbucket?view=grid")
      assert [one, two] = sources(html)
      assert one =~ "/upbucket/a%20b%2Bc.webp" and two =~ "/upbucket/cat.PNG"
      assert has_element?(lv, "#lightbox")
      assert has_element?(lv, ".tile .thumb-icon", "🎬")
      assert has_element?(lv, ".tile .thumb-icon", "📄")

      # Into a folder, still a grid.
      html = lv |> element("a.tile-folder", "sub/") |> render_click()
      assert [deep] = sources(html)
      assert deep =~ "/upbucket/sub/deep.jpg"
      html = lv |> element(".view-switch a", "List") |> render_click()
      assert sources(html) == []
    end

    test "selecting, deleting and sorting work as in the list" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?view=grid")
      assert lv |> element("#select-all") |> render_change(%{"all" => "on"}) =~ "4 of 4"
      lv |> form("#objects-form") |> render_change(%{"keys" => ["cat.PNG"]})
      assert has_element?(lv, ".tile-selected", "cat.PNG")
      assert lv |> element("button", "Delete selected") |> render_click() =~ "deleted cat.PNG"

      lv |> element(".grid-sort a", "Size") |> render_click()
      assert_patch(lv, "/buckets/upbucket?sort=size-desc&view=grid")
    end

    test "switching to the grid on page 2 stays on page 2, with Previous intact" do
      for i <- 100..299, do: :ok = Index.put("upbucket", "p/#{i}.png", 1, "e", nil, 0)
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?prefix=p%2F")
      next(lv)
      html = lv |> element(".view-switch a", "Grid") |> render_click()
      assert html =~ "Page 2" and html =~ "p/200.png"
      assert prev(lv) =~ "p/100.png"
    end

    test "a private bucket gets signed links that work and don't change between loads" do
      Application.put_env(:kafun, :auth_disabled?, false)
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?view=grid")
      assert sources(html) == [] and html =~ "No access key can sign"

      :ok = Index.create_access_key("VIEWER", "viewer-secret", "")
      :ok = Index.upsert_grant("VIEWER", "upbucket", :read)
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?view=grid")
      assert [url | _] = urls = sources(html)
      refute html =~ "No access key can sign"

      uri = url |> String.replace("&amp;", "&") |> URI.parse()
      conn = Plug.Test.conn(:get, uri.path <> "?" <> uri.query)
      host = if uri.port in [80, 443], do: uri.host, else: "#{uri.host}:#{uri.port}"
      conn = %{conn | req_headers: [{"host", host}]}
      assert Kafun.Auth.authorize(conn, action: :read, bucket: "upbucket") == :ok

      # Unless the hour turned over in between.
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?view=grid")
      if System.system_time(:second) |> rem(3600) > 5, do: assert(sources(html) == urls)
    end
  end

  describe "BucketLive smaller copies (tame #101)" do
    setup do
      for b <- ["thumbs", "previews"], do: :ok = Index.ensure_bucket(b)
      for k <- ["a.png", "d/b c+.png", "old.png", "none.png"], do: :ok = Index.put("upbucket", k, 10, "e", nil, 100)
      # `old.png` was replaced after its copy was made.
      for {k, t} <- [{"a.jpg", 100}, {"d/b c+.jpg", 200}, {"old.jpg", 99}],
          do: :ok = Index.put("thumbs", k, 1, "e", nil, t)

      :ok = Index.put("previews", "a/1600.jpg", 1, "e", nil, 100)
      :ok
    end

    defp save_copies(lv, thumb, preview),
      do: lv |> form("#copies-form", %{thumb: thumb, preview: preview}) |> render_submit()

    test "the grid uses them, except where missing or older than the image" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?view=grid&q=.png")
      html = save_copies(lv, " thumbs/{name}.jpg ", "previews/{name}/1600.jpg")
      assert html =~ "2 of 4 for the grid, 1 of 4 for the viewer"

      assert [a, deep, none, old] = sources(html)
      assert a =~ "/thumbs/a.jpg"
      assert deep =~ "/thumbs/d/b%20c%2B.jpg"
      assert none =~ "/upbucket/none.png"
      assert old =~ "/upbucket/old.png"

      # The viewer shows the preview and can still get at the original.
      viewer = fn key ->
        [src, full] =
          for attr <- ["data-src", "data-full"],
              do: lv |> element(~s|button[aria-label="View #{key}"]|) |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute(attr) |> List.first()

        {src, full}
      end

      assert {src, full} = viewer.("a.png")
      assert src =~ "/previews/a/1600.jpg" and full =~ "/upbucket/a.png"
      assert {src, nil} = viewer.("old.png")
      assert src =~ "/upbucket/old.png"

      # Saved, and turned off again.
      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket?view=grid&q=.png")
      assert hd(sources(html)) =~ "/thumbs/a.jpg"
      html = save_copies(lv, "", "")
      assert html =~ "originals are shown"
      assert Enum.all?(sources(html), &(&1 =~ "/upbucket/"))
    end

    test "a pattern that can't work is refused and changes nothing" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?view=grid")
      save_copies(lv, "thumbs/{name}.jpg", "")

      for {bad, why} <- [{"thumbs", "should look like"}, {"thumbs/x.jpg", "needs {name}"},
                         {"nope/{name}.jpg", "no bucket called nope"}, {"thumbs/../{key}", "not a valid key"}] do
        html = save_copies(lv, "thumbs/{name}.jpg", bad)
        assert html =~ "Viewer:" and html =~ why
      end

      assert Index.bucket_copy_patterns("upbucket") == %{thumb: "thumbs/{name}.jpg", preview: "", make: false}
    end

    test "making them is refused with a reason, or shown for every image" do
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?view=grid&q=.png")
      make = &(lv |> form("#copies-form", %{thumb: &1, preview: "", make: "on"}) |> render_submit())
      Application.put_env(:kafun, :thumbnailer, "sh")
      on_exit(fn -> Application.delete_env(:kafun, :thumbnailer) end)

      assert make.("upbucket/{name}.jpg") =~ "a bucket of their own"
      assert %{make: false, thumb: ""} = Index.bucket_copy_patterns("upbucket")

      :ok = Index.ensure_bucket("fresh")
      html = make.("fresh/{key}.jpg")
      assert html =~ "made when first asked for"
      # Not there yet, but they will be once the browser asks.
      assert Enum.all?(sources(html), &(&1 =~ "/fresh/"))
      assert {:ok, _, html} = live(build_conn(), "/buckets/upbucket/a.png")
      refute html =~ "A smaller copy"
      :ok = Index.set_bucket_copy_patterns("upbucket", "", "previews/{name}/1600.jpg", false)
      assert {:ok, _, html} = live(build_conn(), "/buckets/upbucket/a.png")
      assert html =~ "A smaller copy" and html =~ "/previews/a/1600.jpg"
    end

    test "a copies bucket nobody can sign for falls back to the originals" do
      previous = Application.get_env(:kafun, :auth_disabled?)
      on_exit(fn -> Application.put_env(:kafun, :auth_disabled?, previous) end)
      Application.put_env(:kafun, :auth_disabled?, false)
      :ok = Index.create_access_key("VIEWER", "viewer-secret", "")
      :ok = Index.upsert_grant("VIEWER", "upbucket", :read)
      :ok = Index.set_bucket_copy_patterns("upbucket", "thumbs/{name}.jpg", "")

      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?view=grid")
      assert hd(sources(html)) =~ "/upbucket/a.png"
      :ok = Index.upsert_grant("VIEWER", "thumbs", :read)
      {:ok, _, html} = live(build_conn(), "/buckets/upbucket?view=grid")
      assert hd(sources(html)) =~ "/thumbs/a.jpg"
    end
  end

  describe "BucketLive row labels" do
    test "a folder with a non-ASCII name does not eat the start of its keys" do
      :ok = Index.put("upbucket", "écran/été/photo.png", 1, "e", nil, 0)
      :ok = Index.put("upbucket", "écran/été/sub/x", 1, "e", nil, 0)

      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket?" <> URI.encode_query(prefix: "écran/été/"))
      assert has_element?(lv, "td a", ~r/^\s*photo\.png\s*$/)
      assert has_element?(lv, "td a", ~r/^\s*sub\/\s*$/)
    end
  end

  describe "admin login" do
    alias Kafun.Admin.Accounts

    defp sign_in(conn, username, password) do
      conn
      |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/login", %{
        "username" => username,
        "password" => password,
        "return_to" => "/buckets"
      })
    end

    test "with no credentials configured the dashboard is reachable" do
      conn = get(build_conn(), "/buckets")
      assert html_response(conn, 200) =~ "Buckets"
    end

    test "creating a user locks the dashboard" do
      :ok = Accounts.put_user("colin", "a-good-password")

      conn = get(build_conn(), "/buckets")
      assert redirected_to(conn) == "/login?return_to=%2Fbuckets"
    end

    test "an unauthenticated LiveView request never mounts" do
      :ok = Accounts.put_user("colin", "a-good-password")

      assert {:error, {:redirect, %{to: "/login?return_to=%2Fbuckets"}}} =
               live(build_conn(), "/buckets")
    end

    test "signing in with the right password reaches the dashboard and stays signed in" do
      :ok = Accounts.put_user("colin", "a-good-password")

      conn = sign_in(build_conn(), "colin", "a-good-password")
      assert redirected_to(conn) == "/buckets"

      # The session cookie carries across to the next request.
      signed_in = conn |> recycle() |> get("/buckets")
      assert html_response(signed_in, 200) =~ "Buckets"

      # …and the LiveView socket mounts on the same session.
      assert {:ok, _lv, html} = live(conn |> recycle(), "/buckets")
      assert html =~ "colin"
    end

    test "the wrong password re-renders the form with 401 and no session" do
      :ok = Accounts.put_user("colin", "a-good-password")

      conn = sign_in(build_conn(), "colin", "wrong-password")
      body = html_response(conn, 401)
      assert body =~ "were not accepted"

      assert conn |> recycle() |> get("/buckets") |> redirected_to() =~ "/login"
    end

    test "an admin_ui access key signs in at the same form" do
      :ok = Index.create_access_key("ADMKEY", "adm-secret", "")
      :ok = Index.set_access_key_admin_ui("ADMKEY", true)

      conn = sign_in(build_conn(), "ADMKEY", "adm-secret")
      assert redirected_to(conn) == "/buckets"
      assert conn |> recycle() |> get("/buckets") |> html_response(200) =~ "Buckets"
    end

    test "signing out ends the session" do
      :ok = Accounts.put_user("colin", "a-good-password")
      conn = sign_in(build_conn(), "colin", "a-good-password")

      out =
        conn
        |> recycle()
        |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/logout", %{})

      assert redirected_to(out) == "/login?signed_out=1"
      assert out |> recycle() |> get("/buckets") |> redirected_to() =~ "/login"
    end

    test "return_to brings you back to the page you asked for" do
      :ok = Accounts.put_user("colin", "a-good-password")

      conn = get(build_conn(), "/keys")
      assert redirected_to(conn) == "/login?return_to=%2Fkeys"

      resumed =
        build_conn()
        |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/login", %{
          "username" => "colin",
          "password" => "a-good-password",
          "return_to" => "/keys"
        })

      assert redirected_to(resumed) == "/keys"
    end

    test "return_to cannot be pointed off-site" do
      :ok = Accounts.put_user("colin", "a-good-password")

      for hostile <- ["https://evil.example/steal", "//evil.example", "javascript:alert(1)"] do
        conn =
          build_conn()
          |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/login", %{
            "username" => "colin",
            "password" => "a-good-password",
            "return_to" => hostile
          })

        assert redirected_to(conn) == "/", "expected #{hostile} to be refused"
      end
    end

    test "the login page renders without the app nav" do
      :ok = Accounts.put_user("colin", "a-good-password")

      body = build_conn() |> get("/login") |> html_response(200)
      assert body =~ "Sign in"
      refute body =~ ~s|class="brand"|
    end
  end

  describe "UsersLive" do
    alias Kafun.Admin.Accounts

    test "creating the first user through the UI locks the dashboard" do
      {:ok, lv, html} = live(build_conn(), "/users")
      assert html =~ "currently <strong>open</strong>" or html =~ "currently"

      lv
      |> form("form[phx-submit=create]", %{username: "colin", password: "a-good-password"})
      |> render_submit()

      assert Accounts.auth_configured?()
      assert {:ok, %{kind: :user}} = Accounts.authenticate("colin", "a-good-password")
    end

    test "a short password is refused with an explanation" do
      {:ok, lv, _} = live(build_conn(), "/users")

      html =
        lv
        |> form("form[phx-submit=create]", %{username: "colin", password: "short"})
        |> render_submit()

      assert html =~ "at least 8 characters"
      assert Accounts.list_users() == []
    end

    test "the last user cannot be deleted from the UI" do
      :ok = Accounts.put_user("colin", "a-good-password")

      conn =
        build_conn()
        |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/login", %{
          "username" => "colin",
          "password" => "a-good-password",
          "return_to" => "/users"
        })

      {:ok, lv, _} = live(recycle(conn), "/users")

      html = lv |> element("button[phx-value-username=colin]", "Delete") |> render_click()
      assert html =~ "only admin user"
      assert length(Accounts.list_users()) == 1
    end
  end


  describe "StatusLive GC section" do
    test "renders before anything ran, and after a sweep that ran first" do
      root = Application.fetch_env!(:kafun, :root)
      start_supervised!({Kafun.GC, root: root, interval_ms: 3_600_000, sweep_at: {4, 0}, abandon_after_seconds: 60, blob_grace_seconds: 0})
      {:ok, _lv, html} = live(build_conn(), "/status")
      assert html =~ "daily, next in"
      refute html =~ "Files checked"

      send(Kafun.GC, :sweep)
      wait_for_sweep()
      {:ok, lv, html} = live(build_conn(), "/status")
      assert html =~ "Files checked"
      refute html =~ "Abandoned uploads"

      lv |> element("button", "Run GC now") |> render_click()
      wait_for_sweep()
      {:ok, _lv, html} = live(build_conn(), "/status")
      assert html =~ "Abandoned uploads"
    end

    defp wait_for_sweep do
      if Kafun.GC.status().sweeping?, do: (Process.sleep(5); wait_for_sweep()), else: :ok
    end
  end

  describe "ObjectLive share links and image details" do
    setup do
      previous = Application.get_env(:kafun, :auth_disabled?)
      Application.put_env(:kafun, :auth_disabled?, false)

      on_exit(fn ->
        Application.put_env(:kafun, :auth_disabled?, previous)
        Application.delete_env(:kafun, :image_inspector)
      end)

      :ok = Index.put("upbucket", "d/cat.png", 10, "e", "image/png", 0)
    end

    defp shared(lv), do: lv |> element("#share-link-input") |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("value") |> hd()

    test "a link can save the file under a chosen name" do
      :ok = Index.create_access_key("SIGNER", "signer-secret", "")
      :ok = Index.upsert_grant("SIGNER", "upbucket", :read)
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket/d/cat.png")
      lv |> element("button", "Share link") |> render_click()
      lv |> element("button", "24 hours") |> render_click()
      refute shared(lv) =~ "response-content-disposition"

      lv |> form("#share-download", %{download: "on", name: " my cat.png "}) |> render_change()
      query = shared(lv) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query["response-content-disposition"] =~ ~s(attachment; filename="my cat.png")
      assert query["X-Amz-Expires"] == "86400"

      # An emptied box means the file's own name; unticked, a plain link again.
      lv |> form("#share-download", %{download: "on", name: ""}) |> render_change()
      assert shared(lv) =~ "cat.png%22"
      # What a browser sends for an unticked box: nothing.
      render_change(lv, "share_download", %{"name" => "x"})
      refute shared(lv) =~ "response-content-disposition"
    end

    test "an unsigned link does not offer it" do
      :ok = Index.set_bucket_public_read("upbucket", true)
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket/d/cat.png")
      lv |> element("button", "Share link") |> render_click()
      lv |> element("button", "1 hour") |> render_click()
      refute has_element?(lv, "#share-download")
    end

    test "image details appear once read, and the page works without them" do
      root = Application.fetch_env!(:kafun, :root)
      path = Kafun.Storage.blob_path(root, "upbucket", "d/cat.png")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>)
      fake = Path.join(root, "inspect")
      File.write!(fake, "#!/bin/sh\necho 'width: 640'; echo 'height: 480'; echo 'png-comment-0-<b>x: y'\n")
      File.chmod!(fake, 0o755)
      Application.put_env(:kafun, :image_inspector, fake)

      {:ok, lv, html} = live(build_conn(), "/buckets/upbucket/d/cat.png")
      refute html =~ "image-info"
      html = render_async(lv, 2000)
      assert html =~ "640 × 480" and html =~ "&lt;b&gt;x"

      Application.put_env(:kafun, :image_inspector, "no-such-program")
      {:ok, lv, _} = live(build_conn(), "/buckets/upbucket/d/cat.png")
      refute render_async(lv, 2000) =~ "image-info"
    end
  end
end
