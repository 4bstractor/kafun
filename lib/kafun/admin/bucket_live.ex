defmodule Kafun.Admin.BucketLive do
  @moduledoc "Per-bucket browser. Paginated, prefix-aware via the listing scanner. Drag-and-drop upload."

  use Phoenix.LiveView

  use Phoenix.VerifiedRoutes,
    endpoint: Kafun.Admin.Endpoint,
    router: Kafun.Admin.Router,
    statics: ~w(assets favicon.ico favicon.png)

  alias Kafun.{Copies, FolderJob, Index, S3XML, Storage}
  alias Kafun.Admin.Signing

  @page_size 100

  # `?sort=` values. No param is the key order S3 lists in, which is the only
  # one the index can page through without reading the whole folder.
  @sorts %{
    "" => {:name, :asc},
    "name-desc" => {:name, :desc},
    "size-desc" => {:size, :desc},
    "size-asc" => {:size, :asc},
    "modified-desc" => {:mtime, :desc},
    "modified-asc" => {:mtime, :asc}
  }

  # What a browser can show in an <img>. By name, because listings don't carry
  # the content type, and a wrong guess only costs a broken tile.
  @image_exts ~w(.png .jpg .jpeg .gif .webp .avif .svg .bmp .ico)

  @impl true
  def mount(%{"bucket" => bucket}, _session, socket) do
    if Index.bucket_exists?(bucket) do
      if connected?(socket), do: FolderJob.subscribe()
      max_mb = Application.get_env(:kafun, :admin_max_upload_mb, 256)
      max_files = Application.get_env(:kafun, :admin_max_upload_files, 50)

      socket =
        socket
        |> assign(
          bucket: bucket,
          prefix: "",
          q: "",
          sort: "",
          mode: "",
          images: %{},
          images_error: false,
          upload_prefix: "",
          notice: nil,
          page_size_label: @page_size,
          max_upload_mb: max_mb,
          max_upload_files: max_files,
          upload_report: nil,
          wave_pending: nil,
          cursor: nil,
          next_cursor: nil,
          back: [],
          rows: [],
          entries: [],
          truncated: false,
          selected: MapSet.new(),
          folder: nil,
          job: FolderJob.status()
        )
        |> allow_upload(:files,
          accept: :any,
          max_entries: max_files,
          max_file_size: max_mb * 1024 * 1024,
          auto_upload: true,
          progress: &handle_progress/3
        )
        |> load_perms()

      {:ok, socket}
    else
      {:ok, push_navigate(socket, to: ~p"/buckets")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    prefix = Map.get(params, "prefix", "")
    q = Map.get(params, "q", "")
    q = if is_binary(q), do: q, else: ""
    sort = if is_map_key(@sorts, params["sort"]), do: params["sort"], else: ""
    mode = if params["view"] == "grid", do: "grid", else: ""

    # `after` is the same opaque token the S3 listing uses as its
    # continuation-token: the inclusive lower bound of this page. Living in
    # the URL makes pages linkable and lets the browser's back/forward work.
    cursor =
      case S3XML.token_decode(Map.get(params, "after")) do
        "" -> nil
        c -> c
      end

    socket =
      socket
      |> assign(back: back_stack(socket.assigns, {prefix, q, sort}, cursor))
      |> then(fn s ->
        # Searching or paging must not reset a destination typed by hand.
        if prefix == s.assigns.prefix, do: s, else: assign(s, upload_prefix: prefix, folder: nil)
      end)
      |> assign(prefix: prefix, q: q, sort: sort, mode: mode, cursor: cursor)
      # What links are built from, on its own so that an upload's progress
      # ticks don't re-send every one of them.
      |> assign(view: %{bucket: socket.assigns.bucket, prefix: prefix, q: q, sort: sort, mode: mode})
      |> load_page(prefix)

    {:noreply, socket}
  end

  # Cursors of the pages before this one, oldest first (`nil` = page 1), so
  # "Previous" is a plain link. Kept in step with every kind of move:
  #   * new folder, search or order, or page 1 → empty
  #   * the page we are on              → no move (switching list/grid): keep
  #   * a cursor already in the list    → a step back (button or browser): truncate
  #   * the page we said came next      → a step forward: append where we were
  #   * anything else — a pasted link, a reload, or arriving in a folder,
  #     search or order already past its page 1 — → :unknown; offer "First page" instead
  #
  # A fresh mount has listed nothing yet (mount leaves that to handle_params,
  # which knows the URL's prefix), so a reload of any later page is :unknown.
  # Listing the bucket root in mount used to make a reload of page 3 inside
  # a folder look like a new folder visit, i.e. page 1.
  defp back_stack(assigns, view, cursor) do
    cond do
      cursor == nil -> []
      view != {assigns.prefix, assigns.q, assigns.sort} -> :unknown
      cursor == assigns.cursor -> assigns.back
      is_list(assigns.back) and cursor in assigns.back ->
        Enum.take_while(assigns.back, &(&1 != cursor))

      cursor == assigns.next_cursor and is_list(assigns.back) ->
        assigns.back ++ [assigns.cursor]

      true ->
        :unknown
    end
  end

  @impl true
  def handle_event("delete", %{"key" => key}, socket) do
    delete_object(socket.assigns.bucket, key)

    {:noreply, socket |> assign(notice: {:info, "deleted #{key}"}) |> reload_after_delete()}
  end

  # The term lives in the URL like the page does. An unchanged term is a
  # no-op: LiveView replays this form after a reconnect, and that must not
  # throw the operator back to page 1. Refining a search replaces the history
  # entry, so Back leaves the search instead of replaying each keystroke.
  def handle_event("search", %{"q" => q}, socket) do
    current = socket.assigns.q

    if q == current do
      {:noreply, socket}
    else
      {:noreply, push_patch(socket, to: view_path(socket.assigns, q: q), replace: current != "")}
    end
  end

  # The row checkboxes are one form, so every change carries the whole
  # selection: nothing to drift if clicks arrive in a burst, and LiveView
  # replays it by itself after a reconnect.
  def handle_event("select", params, socket) do
    {:noreply, select(socket, Map.get(params, "keys", []))}
  end

  def handle_event("select-all", params, socket) do
    keys = if params["all"], do: Enum.map(socket.assigns.entries, & &1.key), else: []
    {:noreply, select(socket, keys)}
  end

  def handle_event("delete-selected", _params, socket) do
    keys = MapSet.to_list(socket.assigns.selected)
    Enum.each(keys, &delete_object(socket.assigns.bucket, &1))

    notice =
      case keys do
        [] -> {:error, "nothing selected"}
        [key] -> {:info, "deleted #{key}"}
        _ -> {:info, "deleted #{length(keys)} objects"}
      end

    {:noreply, socket |> assign(notice: notice) |> reload_after_delete()}
  end

  def handle_event("set-upload-prefix", %{"upload_prefix" => p}, socket) do
    {:noreply, assign(socket, upload_prefix: p)}
  end

  # The BatchedUpload hook announces the full selection size before feeding
  # the first wave; from here on skips/conflicts accumulate in the report
  # panel instead of flash churn.
  def handle_event("upload-batch-start", %{"total" => total}, socket) when is_integer(total) do
    {:noreply,
     assign(socket,
       upload_report: %{total: total, done: 0, failed: []},
       wave_pending: nil,
       notice: nil
     )}
  end

  # The hook announces each wave's size right before dispatching it. Wave
  # completion is detected by counting consumes/cancels down from this —
  # NOT by inspecting uploads.files.entries, whose consumed entries are
  # dropped via deferred channel messages and can linger there well past
  # their consume when many entries finish quickly.
  def handle_event("upload-wave", %{"size" => size}, socket) when is_integer(size) and size > 0 do
    {:noreply, assign(socket, wave_pending: size)}
  end

  def handle_event("validate", _params, socket) do
    conf = socket.assigns.uploads.files

    # Two kinds of entry never make progress and would sit at 0% forever if
    # left alone: entries with per-entry errors (too_large, not_accepted) in
    # auto_upload mode, and the surplus beyond max_entries — those carry
    # :too_many_files as a *config-level* error keyed to the upload ref, not
    # to any entry, so they get no token and no visible error row. Cancel
    # both kinds and record why.
    errored =
      for entry <- conf.entries, upload_errors(conf, entry) != [] do
        {entry, conf |> upload_errors(entry) |> Enum.map_join(", ", &upload_error_text/1)}
      end

    surplus =
      if :too_many_files in upload_errors(conf) do
        skipped = Enum.drop(conf.entries, conf.max_entries) -- Enum.map(errored, &elem(&1, 0))
        for entry <- skipped, do: {entry, "over the per-wave cap"}
      else
        []
      end

    case errored ++ surplus do
      [] ->
        {:noreply, socket}

      cancels ->
        socket =
          Enum.reduce(cancels, socket, fn {entry, _}, s -> safe_cancel(s, entry.ref) end)

        socket =
          case socket.assigns.upload_report do
            nil ->
              assign(socket,
                notice:
                  {:error,
                   "#{length(cancels)} file(s) skipped — max #{conf.max_entries} per batch. " <>
                     "Re-drop the skipped files once this batch finishes."}
              )

            report ->
              failed = report.failed ++ Enum.map(cancels, fn {e, why} -> {e.client_name, why} end)
              assign(socket, upload_report: %{report | failed: failed})
          end

        {:noreply, socket |> dec_wave(length(cancels)) |> maybe_wave_done()}
    end
  end

  def handle_event("cancel-upload", %{"ref" => ref}, socket) do
    # Manual ✕ counts against the wave too, so cancelling a stuck row can
    # never wedge the batch.
    {:noreply, socket |> safe_cancel(ref) |> dec_wave(1) |> maybe_wave_done()}
  end

  ## Folder panel: rename/move or delete everything under the prefix.
  ## Nothing starts without a plan the operator has seen (`Kafun.FolderJob`).

  def handle_event("folder-open", %{"op" => "move"}, socket) do
    to = String.trim_trailing(socket.assigns.prefix, "/")
    {:noreply, assign(socket, folder: %{op: :move, to: to, plan: nil, error: nil})}
  end

  def handle_event("folder-open", %{"op" => "delete"}, %{assigns: %{prefix: prefix}} = socket)
      when prefix != "" do
    {:ok, plan} = FolderJob.plan_delete(socket.assigns.bucket, prefix)
    {:noreply, assign(socket, folder: %{op: :delete, plan: plan, error: nil})}
  end

  def handle_event("folder-close", _params, socket), do: {:noreply, assign(socket, folder: nil)}

  def handle_event("folder-check", %{"to" => to}, %{assigns: %{prefix: prefix}} = socket)
      when prefix != "" do
    folder =
      case FolderJob.plan_move(socket.assigns.bucket, prefix, to) do
        {:ok, plan} -> %{op: :move, to: to, plan: plan, error: nil}
        {:error, why} -> %{op: :move, to: to, plan: nil, error: why}
      end

    {:noreply, assign(socket, folder: folder)}
  end

  # Editing the path after a check drops the plan: the button must never run
  # something other than what is typed above it.
  def handle_event("folder-edit", %{"to" => to}, socket) do
    case socket.assigns.folder do
      %{op: :move, to: old} = folder when old != to ->
        {:noreply, assign(socket, folder: %{folder | to: to, plan: nil, error: nil})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("folder-move", _params, %{assigns: %{folder: %{op: :move, plan: %{} = plan}}} = socket),
    do: {:noreply, start_folder_job(socket, plan)}

  def handle_event("folder-delete", %{"name" => typed}, %{assigns: %{folder: %{op: :delete, plan: plan}}} = socket) do
    if String.trim(typed) == folder_name(plan.from) do
      {:noreply, start_folder_job(socket, plan)}
    else
      error = "that doesn't match the folder's name, so nothing was deleted"
      {:noreply, assign(socket, folder: %{socket.assigns.folder | error: error})}
    end
  end

  def handle_event("folder-stop", _params, socket) do
    FolderJob.stop()
    {:noreply, socket}
  end

  def handle_event("folder-dismiss", _params, socket) do
    FolderJob.dismiss()
    {:noreply, assign(socket, job: nil)}
  end

  ## Permissions panel

  def handle_event("toggle_public_read", _params, socket) do
    new_state = not socket.assigns.public_read
    :ok = Index.set_bucket_public_read(socket.assigns.bucket, new_state)

    notice =
      if new_state,
        do: {:info, "anonymous read access enabled"},
        else: {:info, "anonymous read access disabled"}

    {:noreply, socket |> load_perms() |> assign(notice: notice)}
  end

  def handle_event("set_cache_control", %{"value" => value}, socket) do
    value = String.trim(value)

    notice =
      case Index.set_bucket_default_cache_control(socket.assigns.bucket, value) do
        :ok when value == "" -> {:info, "default Cache-Control cleared"}
        :ok -> {:info, "default Cache-Control set to #{value}"}
        {:error, :invalid} -> {:error, "#{inspect(value)} is not a valid Cache-Control value; nothing changed"}
      end

    # The field shows what was typed even when refused, so it can be corrected.
    {:noreply, assign(socket, notice: notice, cache_control_field: value)}
  end

  def handle_event("set_copies", %{"thumb" => thumb, "preview" => preview} = params, socket) do
    patterns = %{thumb: String.trim(thumb), preview: String.trim(preview), make: params["make"] == "on"}
    bucket = socket.assigns.bucket

    with {:grid, :ok} <- {:grid, Copies.validate(patterns.thumb)},
         {:viewer, :ok} <- {:viewer, Copies.validate(patterns.preview)},
         {:make, :ok} <-
           {:make, if(patterns.make, do: Copies.check_making(bucket, patterns.thumb, patterns.preview), else: :ok)} do
      :ok = Index.set_bucket_copy_patterns(bucket, patterns.thumb, patterns.preview, patterns.make)

      {:noreply,
       socket
       |> load_images()
       |> assign(copies_form: patterns, notice: {:info, copies_saved(patterns, socket.assigns.entries)})}
    else
      {field, {:error, why}} ->
        label = %{grid: "Grid", viewer: "Viewer", make: "Can't make copies"}[field]
        # The form shows what was typed even when refused, so it can be corrected.
        {:noreply, assign(socket, copies_form: patterns, notice: {:error, "#{label}: #{why}. Nothing changed."})}
    end
  end

  def handle_event("add_grant", %{"access_key_id" => key_id, "permission" => perm}, socket) do
    cond do
      key_id == "" ->
        {:noreply, assign(socket, notice: {:error, "pick an access key first"})}

      # No default permission: a submit that only touched the key field used
      # to grant `read` and look like success (tame #1405).
      perm == "" ->
        {:noreply, assign(socket, notice: {:error, "pick a permission"})}

      perm not in ~w(read write admin) ->
        {:noreply, assign(socket, notice: {:error, "invalid permission"})}

      true ->
        bucket = socket.assigns.bucket
        previous = current_grant(socket.assigns.grants, key_id)
        :ok = Index.upsert_grant(key_id, bucket, String.to_atom(perm))

        # upsert_grant replaces: say so when it changed an existing grant,
        # so a mistaken pick can't silently downgrade a key.
        message =
          case previous do
            nil -> "granted #{perm} on #{bucket} to #{key_id}"
            ^perm -> "#{key_id} already had #{perm} on #{bucket}"
            old -> "changed #{key_id} on #{bucket} from #{old} to #{perm}"
          end

        {:noreply, socket |> load_perms() |> assign(notice: {:info, message})}
    end
  end

  def handle_event("delete_grant", %{"access_key_id" => key_id}, socket) do
    :ok = Index.delete_grant(key_id, socket.assigns.bucket)

    {:noreply,
     socket
     |> load_perms()
     |> assign(notice: {:info, "revoked grant for #{mask_id(key_id)}"})}
  end

  defp start_folder_job(socket, plan) do
    case FolderJob.start(plan) do
      :ok ->
        assign(socket, folder: nil, notice: nil)

      {:error, :busy} ->
        assign(socket,
          folder: %{socket.assigns.folder | error: "another folder job is running; try again when it ends"}
        )

      {:error, :clashes} ->
        socket
    end
  end

  @impl true
  def handle_info({:folder_job, job}, socket) do
    socket = assign(socket, job: job)

    if job.state != :running and job.bucket == socket.assigns.bucket do
      {:noreply, load_page(socket, socket.assigns.prefix)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:finish_wave, socket) do
    conf = socket.assigns.uploads.files
    {consumed_pending, stuck} = Enum.split_with(conf.entries, & &1.done?)

    # A non-done entry with the wave count at zero is a true zombie (its
    # channel died without completing or erroring) — cancel and record it.
    socket =
      Enum.reduce(stuck, socket, fn entry, s ->
        s = safe_cancel(s, entry.ref)

        case s.assigns.upload_report do
          nil ->
            s

          report ->
            assign(s,
              upload_report: %{report | failed: report.failed ++ [{entry.client_name, "upload stalled"}]}
            )
        end
      end)

    if consumed_pending == [] do
      {:noreply, finish_wave(socket)}
    else
      # Consumed entries are removed from entries by messages coming from
      # their upload-channel processes — cross-process, so they can arrive
      # after this one. Never cancel them (their channel pid is already
      # dead — cancel_entry would crash the LV) and never invite the next
      # wave while they linger, or its registration overflows max_entries.
      # Re-check shortly; the drops are already in flight.
      Process.send_after(self(), :finish_wave, 25)
      {:noreply, socket}
    end
  end

  # cancel_upload GenServer.calls the entry's upload channel; for entries
  # whose channel already exited that call would crash the LiveView. Treat
  # "already gone" as cancelled.
  defp safe_cancel(socket, ref) do
    try do
      cancel_upload(socket, :files, ref)
    catch
      :exit, _ -> socket
    end
  end

  ## Phoenix LiveView upload progress callback. Fires on every progress
  ## tick; `entry.done?` is the signal to consume + import.
  defp handle_progress(:files, entry, socket) do
    if entry.done? do
      result =
        consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
          {:ok, import_one(socket, entry, tmp)}
        end)

      socket =
        case socket.assigns.upload_report do
          # No batch announced (JS hook absent) — legacy per-file flash.
          nil -> flash_result(socket, result)
          report -> assign(socket, upload_report: record_result(report, result))
        end

      {:noreply, socket |> dec_wave(1) |> maybe_wave_done(entry.ref)}
    else
      # Belt for entries that error mid-upload (chunk failure etc.) — they
      # never reach done? and would wedge the wave count.
      case upload_errors(socket.assigns.uploads.files, entry) do
        [] ->
          {:noreply, socket}

        errs ->
          reason = Enum.map_join(errs, ", ", &upload_error_text/1)
          socket = safe_cancel(socket, entry.ref)

          socket =
            case socket.assigns.upload_report do
              nil ->
                assign(socket, notice: {:error, "#{entry.client_name}: #{reason}"})

              report ->
                assign(socket,
                  upload_report: %{report | failed: report.failed ++ [{entry.client_name, reason}]}
                )
            end

          {:noreply, socket |> dec_wave(1) |> maybe_wave_done()}
      end
    end
  end

  defp flash_result(socket, result) do
    notice =
      case result do
        {:ok, key, _size} ->
          {:info, "uploaded #{key}"}

        {:conflict, key} ->
          {:error, "#{key} already exists — delete or rename first"}

        {:invalid, key} ->
          {:error, "invalid key #{inspect(key)} — keys can't start with /, contain control bytes, or use ./.. segments"}
      end

    assign(socket, notice: notice)
  end

  defp record_result(report, result) do
    case result do
      {:ok, _key, _size} -> %{report | done: report.done + 1}
      {:conflict, key} -> %{report | failed: report.failed ++ [{key, "already exists"}]}
      {:invalid, key} -> %{report | failed: report.failed ++ [{key, "invalid key"}]}
    end
  end

  defp dec_wave(socket, n) do
    case socket.assigns.wave_pending do
      nil -> socket
      pending -> assign(socket, wave_pending: max(pending - n, 0))
    end
  end

  # A wave is drained when its announced count is fully consumed/cancelled
  # (hook flow), or — legacy no-hook flow — when no entries are pending.
  defp maybe_wave_done(socket, consumed_ref \\ nil) do
    case socket.assigns.wave_pending do
      nil ->
        # No wave announced (no-JS / test drops). consume_uploaded_entry
        # drops its entry only after the callback returns, so exclude it.
        if Enum.all?(socket.assigns.uploads.files.entries, &(&1.ref == consumed_ref)) do
          finish_wave(socket)
        else
          socket
        end

      0 ->
        # Every announced file is consumed or cancelled — but consumed
        # entries leave uploads.files.entries via *deferred* self-sent
        # channel messages that may still sit in the mailbox (progress
        # messages from N concurrent upload channels queue ahead of them).
        # Self-sending :finish_wave here enqueues it AFTER those drops, so
        # when it processes the entries list is provably clean and the
        # client can feed the next wave without tripping max_entries.
        send(self(), :finish_wave)
        assign(socket, wave_pending: nil)

      _ ->
        socket
    end
  end

  defp finish_wave(socket) do
    socket = load_page(socket, socket.assigns.prefix)

    socket =
      case socket.assigns.upload_report do
        %{total: total, done: done, failed: failed} when done + length(failed) >= total ->
          notice =
            if failed == [] do
              {:info, "uploaded #{done} file(s)"}
            else
              {:error, "uploaded #{done} file(s), skipped #{length(failed)} — details below"}
            end

          assign(socket, notice: notice)

        _ ->
          socket
      end

    push_event(socket, "upload-wave-done", %{})
  end

  defp import_one(socket, entry, tmp_path) do
    bucket = socket.assigns.bucket
    upload_prefix = normalize_prefix(socket.assigns.upload_prefix)
    filename = entry.client_name
    key = Path.join(upload_prefix, filename) |> String.trim_leading("/")

    cond do
      not Storage.valid_key?(key) ->
        {:invalid, key}

      match?({:ok, _}, Index.get_after_writes(bucket, key)) ->
        {:conflict, key}

      true ->
        {:ok, size, etag} = Storage.import_file(root(), bucket, key, tmp_path)
        ct = entry.client_type || MIME.from_path(filename)
        :ok = Index.put(bucket, key, size, etag, ct, System.system_time(:second), %{})
        {:ok, key, size}
    end
  end

  defp normalize_prefix(""), do: ""
  defp normalize_prefix(nil), do: ""

  defp normalize_prefix(p) do
    p
    |> String.trim()
    |> String.trim_leading("/")
    |> then(fn s -> if s == "" or String.ends_with?(s, "/"), do: s, else: s <> "/" end)
  end

  defp load_perms(socket) do
    bucket = socket.assigns.bucket

    assign(socket,
      public_read: Index.bucket_public_read?(bucket),
      cache_control_field: Index.bucket_default_cache_control(bucket),
      copies_form: Index.bucket_copy_patterns(bucket),
      grants: Index.list_bucket_grants(bucket),
      available_keys:
        Index.list_access_keys() |> Enum.filter(&(&1.status == :active))
    )
  end

  defp current_grant(grants, key_id) do
    Enum.find_value(grants, fn g ->
      if g.access_key_id == key_id, do: to_string(g.permission)
    end)
  end

  # Full id, description, and any grant the key already holds here. Ids are
  # not secrets, and the masked `OSKV…P6RG` form is what made two keys
  # easy to confuse in this menu (tame #1405).
  defp key_option_label(k, grants) do
    [
      k.id,
      if(k.description != "", do: " · " <> k.description),
      case current_grant(grants, k.id) do
        nil -> nil
        perm -> " (has #{perm})"
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  defp mask_id(id) when byte_size(id) >= 8 do
    String.slice(id, 0..3) <> "…" <> String.slice(id, -4..-1//1)
  end

  defp mask_id(id), do: id

  # Reloads the *current* page — after a delete or an upload wave too — so
  # acting on page 3 leaves you on page 3. `prefix` changes only through
  # handle_params, which resets the cursor first.
  defp load_page(socket, prefix) do
    %{bucket: bucket, q: q, sort: sort, cursor: cursor} = socket.assigns
    opts = [prefix: prefix, max_keys: @page_size]
    opts = if cursor, do: [{:continuation, cursor} | opts], else: opts

    # Search results are flat: a match three folders down is a row, not a folder.
    {rows, truncated?, next} =
      cond do
        sort != "" ->
          {by, dir} = Map.fetch!(@sorts, sort)
          Index.list_sorted(bucket, by, dir, [{:search, q} | opts])

        q != "" ->
          Index.search(bucket, q, opts)

        true ->
          {entries, common_prefixes, truncated?, next} =
            Index.list(bucket, [{:delimiter, "/"} | opts])

          folders = for p <- common_prefixes, do: %{key: p, folder?: true, size: nil, mtime: nil}
          {folders ++ entries, truncated?, next}
      end

    socket
    |> assign(
      rows: rows,
      # The rows that are objects: what can be selected and deleted.
      entries: Enum.reject(rows, &folder?/1),
      truncated: truncated?,
      next_cursor: if(truncated?, do: next)
    )
    |> load_images()
    |> select(socket.assigns.selected)
  end

  # Made once per page load, not per render: ticking a box must not hand the
  # browser a page of new URLs.
  defp load_images(%{assigns: %{mode: "grid"} = assigns} = socket) do
    images = Enum.filter(assigns.entries, &image?(&1.key))
    opts = [identity: assigns[:current_identity]]

    case Signing.image_urls(assigns.bucket, Enum.map(images, & &1.key), opts) do
      {:ok, full} ->
        patterns = Index.bucket_copy_patterns(assigns.bucket)
        thumbs = Signing.copy_urls(patterns, :thumb, images, opts)
        previews = Signing.copy_urls(patterns, :preview, images, opts)

        urls =
          Map.new(full, fn {key, url} ->
            {key, %{full: url, thumb: thumbs[key] || url, view: previews[key] || url}}
          end)

        assign(socket, images: urls, images_error: false)

      {:error, :no_signing_key} ->
        assign(socket, images: %{}, images_error: images != [])
    end
  end

  defp load_images(socket), do: assign(socket, images: %{}, images_error: false)

  # A pattern with a typo still saves fine, so say how it did on this page.
  defp copies_saved(%{thumb: "", preview: ""}, _), do: "Smaller copies are off; originals are shown"
  defp copies_saved(%{make: true}, _), do: "Saved. Copies that are missing are made when first asked for"

  defp copies_saved(patterns, entries) do
    images = Enum.filter(entries, &image?(&1.key))

    found =
      for {kind, label} <- [thumb: "grid", preview: "viewer"], patterns[kind] != "" do
        "#{map_size(Copies.find(patterns, kind, images))} of #{length(images)} for the #{label}"
      end

    "Saved. Smaller copies found for the images on this page: #{Enum.join(found, ", ")}"
  end

  defp image?(key), do: String.downcase(Path.extname(key)) in @image_exts

  defp folder?(row), do: Map.get(row, :folder?, false)

  # Only rows on the page can be selected, so "Delete selected" never
  # removes something the operator can't see. Every reload goes through
  # here, which is also what clears the selection on a page or folder change.
  defp select(socket, keys) do
    on_page = MapSet.new(socket.assigns.entries, & &1.key)
    assign(socket, selected: MapSet.intersection(on_page, MapSet.new(keys)))
  end

  # Index first, as DeleteObjects does: a crash in between leaves an orphan
  # blob for the GC, never a row whose bytes are gone.
  defp delete_object(bucket, key) do
    :ok = Index.delete(bucket, key)
    :ok = Storage.delete(root(), bucket, key)
    :ok = Copies.cleanup(bucket, [key])
  end

  defp select_id(key), do: "select-" <> Base.url_encode64(key, padding: false)

  # Deleting the last rows of the last page would strand the operator on an
  # empty one: step back a page, or to the first if we don't know the way.
  defp reload_after_delete(socket) do
    socket = load_page(socket, socket.assigns.prefix)
    %{rows: rows, cursor: cursor, back: back} = socket.assigns

    if cursor != nil and rows == [] do
      previous = if is_list(back), do: List.last(back)
      push_patch(socket, to: view_path(socket.assigns, cursor: previous))
    else
      socket
    end
  end

  # A link to this view with some of it changed. The page is the one thing
  # not carried over: a cursor means nothing in another folder or order.
  defp view_path(assigns, changes) do
    view = assigns |> Map.take([:prefix, :q, :sort, :mode]) |> Map.put(:cursor, nil) |> Map.merge(Map.new(changes))

    params =
      for {k, v} <- [
            prefix: view.prefix,
            q: view.q,
            sort: view.sort,
            view: view.mode,
            after: view.cursor && S3XML.token_encode(view.cursor)
          ],
          v not in [nil, ""],
          do: {k, v}

    ~p"/buckets/#{assigns.bucket}?#{params}"
  end

  # Clicking the column in use flips it. Otherwise sizes and dates start from
  # the end people look for: largest, newest.
  defp next_sort(sort, column) do
    {first, second} =
      case column do
        :name -> {"", "name-desc"}
        :size -> {"size-desc", "size-asc"}
        :mtime -> {"modified-desc", "modified-asc"}
      end

    if sort == first, do: second, else: first
  end

  defp sort_direction(sort, column) do
    case Map.fetch!(@sorts, sort) do
      {^column, dir} -> dir
      _ -> nil
    end
  end

  attr :column, :atom, required: true
  attr :view, :map, required: true
  slot :inner_block, required: true

  defp sort_link(assigns) do
    assigns = assign(assigns, dir: sort_direction(assigns.view.sort, assigns.column))

    ~H"""
    <.link patch={view_path(@view, sort: next_sort(@view.sort, @column))}
           class={["sort-link", @dir && "active"]}>{render_slot(@inner_block)}{%{asc: " ▲", desc: " ▼"}[@dir]}</.link>
    """
  end

  attr :column, :atom, required: true
  attr :view, :map, required: true
  attr :class, :string, default: nil
  slot :inner_block, required: true

  defp sort_header(assigns) do
    assigns = assign(assigns, dir: sort_direction(assigns.view.sort, assigns.column))

    ~H"""
    <th class={["sortable", @class]}
        aria-sort={%{asc: "ascending", desc: "descending"}[@dir]}>
      <.sort_link column={@column} view={@view}>{render_slot(@inner_block)}</.sort_link>
    </th>
    """
  end

  # "a/b/" → "b"
  defp folder_name(prefix), do: prefix |> String.trim_trailing("/") |> String.split("/") |> List.last()

  defp files(1), do: "1 file"
  defp files(n), do: "#{n} files"

  attr :entries, :list, required: true
  attr :selected, :any, required: true

  defp select_all(assigns) do
    ~H"""
    <input type="checkbox" id="select-all" name="all" phx-change="select-all"
           checked={@entries != [] and MapSet.size(@selected) == length(@entries)}
           aria-label="Select every object on this page" />
    """
  end

  defp file_icon(key) do
    if String.downcase(Path.extname(key)) in ~w(.mp4 .webm .mkv .mov), do: "🎬", else: "📄"
  end

  attr :job, :map, required: true
  attr :view, :map, required: true

  defp folder_job(assigns) do
    ~H"""
    <div class={["folder-job", @job.state != :running && (@job.state != :done or @job.failed > 0) && "folder-job-warn"]}
         id="folder-job" role="status">
      <div class="row">
        <strong>{folder_job_title(@job)}</strong>
        <progress :if={@job.state == :running} max={@job.total} value={@job.done + @job.failed} class="folder-bar" />
        <button :if={@job.state == :running} type="button" class="btn" phx-click="folder-stop">Stop</button>
        <.link :if={@job.op == :move and @job.state != :running and @job.done > 0} class="btn"
               patch={view_path(@view, prefix: @job.to, q: "")}>Open {@job.to}</.link>
        <button :if={@job.state != :running} type="button" class="btn" phx-click="folder-dismiss">Dismiss</button>
      </div>
      <p :if={@job.state == :running}>You can leave this page; it carries on.</p>
      <p :if={@job.state in [:stopped, :crashed]}>
        {if @job.op == :move,
          do: "Nothing is lost: every file is in either its old place or its new one.",
          else: "The files it hadn't reached are untouched."}
        Do the same again to finish.
      </p>
      <p :if={@job.state == :done and @job.left?}>
        Some files are still in {@job.from}: ones listed here, or uploaded after you checked.
      </p>
      <details :if={@job.failed > 0} open>
        <summary>{files(@job.failed)} left alone</summary>
        <ul>
          <li :for={{key, why} <- @job.failures}><code>{key}</code>: {why}</li>
          <li :if={@job.failed > length(@job.failures)}>… and {@job.failed - length(@job.failures)} more</li>
        </ul>
      </details>
    </div>
    """
  end

  defp folder_job_title(%{op: op, state: state} = j) do
    {doing, did} = if op == :move, do: {"Moving", "Moved"}, else: {"Deleting", "Deleted"}
    where = if op == :move, do: "#{j.from} to #{j.to}", else: j.from

    case state do
      :running -> "#{doing} #{where}: #{j.done + j.failed} of #{files(j.total)}"
      :done -> "#{did} #{files(j.done)}: #{where}"
      :stopped -> "Stopped. #{did} #{j.done} of #{files(j.total)}: #{where}"
      :crashed -> "Failed partway. #{did} at least #{j.done} of #{files(j.total)}: #{where}"
    end
  end

  defp root, do: Application.fetch_env!(:kafun, :root)

  defp humanize_bytes(n) when n < 1024, do: "#{n} B"
  defp humanize_bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KiB"
  defp humanize_bytes(n) when n < 1024 * 1024 * 1024, do: "#{Float.round(n / (1024 * 1024), 1)} MiB"
  defp humanize_bytes(n), do: "#{Float.round(n / (1024 * 1024 * 1024), 2)} GiB"

  defp format_date(unix), do: unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M")

  defp parent_prefix(""), do: nil

  defp parent_prefix(prefix) do
    case prefix |> String.trim_trailing("/") |> Path.dirname() do
      "." -> ""
      "/" -> ""
      p -> p <> "/"
    end
  end

  defp upload_error_text(:too_large), do: "exceeds size cap"
  defp upload_error_text(:not_accepted), do: "rejected file type"
  defp upload_error_text(:too_many_files), do: "too many files in this batch"
  defp upload_error_text(other), do: to_string(other)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="breadcrumbs">
      <.link navigate={~p"/buckets"}>buckets</.link>
      <.link patch={view_path(@view, prefix: "", q: "")}>{@bucket}</.link>
      <%= for seg <- prefix_segments(@prefix) do %>
        <.link patch={view_path(@view, prefix: seg.path, q: "")}>{seg.label}</.link>
      <% end %>
    </div>

    <%= if @notice do %>
      <div class={"flash flash-#{elem(@notice, 0)}"}>{elem(@notice, 1)}</div>
    <% end %>

    <h1>{@bucket}{if @prefix != "", do: " · " <> @prefix}</h1>

    <%= if parent = parent_prefix(@prefix) do %>
      <p>
        <.link patch={view_path(@view, prefix: parent, q: "")}>↰ up one level</.link>
      </p>
    <% end %>

    <.folder_job :if={@job && @job.bucket == @bucket} job={@job} view={@view} />

    <div :if={@prefix != "" and @q == "" and @folder == nil and @rows != []} class="row" style="margin-bottom: 1rem;">
      <button type="button" class="btn" phx-click="folder-open" phx-value-op="move">Rename or move folder…</button>
      <button type="button" class="btn btn-danger" phx-click="folder-open" phx-value-op="delete">Delete folder…</button>
    </div>

    <div :if={@folder} class="perms-block" id="folder-panel" style="margin-bottom: 1rem;">
      <%= if @folder.op == :move do %>
        <form id="folder-move-form" class="row" phx-change="folder-edit" phx-submit="folder-check">
          <label for="folder-to">Move <code>{@prefix}</code> to</label>
          <input type="text" id="folder-to" name="to" value={@folder.to} autocomplete="off" style="max-width: 420px;" />
          <button type="submit" class="btn">Check</button>
          <button type="button" class="btn" phx-click="folder-close">Cancel</button>
        </form>
        <%= if plan = @folder.plan do %>
          <p>
            <strong>{files(plan.count)}, {humanize_bytes(plan.bytes)}</strong>:
            <code>{plan.from}</code> → <code>{plan.to}</code>, subfolders included.
            <%= if plan.existing > 0 and plan.clashes == [] do %>
              {plan.to} already has {files(plan.existing)}; these go in beside them, with no name in common.
            <% end %>
          </p>
          <%= if plan.clashes == [] do %>
            <button type="button" class="btn btn-primary" phx-click="folder-move">Move {files(plan.count)}</button>
            <p class="folder-note">
              Links and apps that use the old names will stop working. Sizes, dates and metadata are kept.
            </p>
          <% else %>
            <div class="folder-error">
              Nothing was moved: {files(length(plan.clashes))} already there with the same name. Rename or delete
              them first, or pick another path.
              <ul>
                <li :for={k <- Enum.take(plan.clashes, 20)}><code>{k}</code></li>
                <li :if={length(plan.clashes) > 20}>… and {length(plan.clashes) - 20} more</li>
              </ul>
            </div>
          <% end %>
        <% end %>
      <% else %>
        <p style="margin-top: 0;">
          This deletes <strong>{files(@folder.plan.count)}, {humanize_bytes(@folder.plan.bytes)}</strong>:
          everything in <code>{@prefix}</code>, subfolders included. It can't be undone.
        </p>
        <form id="folder-delete-form" class="row" phx-submit="folder-delete">
          <label for="folder-name">Type <code>{folder_name(@prefix)}</code> to confirm</label>
          <input type="text" id="folder-name" name="name" autocomplete="off" style="max-width: 260px;" />
          <button type="submit" class="btn btn-danger">Delete {files(@folder.plan.count)}</button>
          <button type="button" class="btn" phx-click="folder-close">Cancel</button>
        </form>
      <% end %>
      <div :if={@folder.error} class="folder-error">{@folder.error}</div>
    </div>

    <form id="upload-form" phx-change="validate" phx-submit="validate" class="upload-block">
      <div class="upload-prefix-row">
        <label for="upload_prefix">Upload to prefix:</label>
        <input type="text" name="upload_prefix" value={@upload_prefix}
               placeholder="(bucket root — type a path like 'void-mate/profile-3/' to nest)"
               phx-change="set-upload-prefix"
               phx-debounce="200" />
      </div>

      <label id="upload-dropzone" class="dropzone" phx-hook="BatchedUpload"
             data-wave-size={@max_upload_files}>
        <div class="dropzone-headline">Drop files here, or click to choose.</div>
        <div class="dropzone-sub">
          Any number of files, uploaded {@max_upload_files} at a time; max {@max_upload_mb} MiB per file.
          Filename becomes the key, prepended with the prefix above.
          Conflicts on existing keys are skipped and listed — delete the old object first to replace it.
        </div>
        <input type="file" id="upload-picker" multiple phx-update="ignore" />
        <.live_file_input upload={@uploads.files} style="display: none;" />
      </label>

      <%= if @upload_report do %>
        <div class="upload-report">
          <%= if @upload_report.done + length(@upload_report.failed) < @upload_report.total do %>
            <div class="upload-report-progress">
              Uploading… {@upload_report.done + length(@upload_report.failed)} / {@upload_report.total}
              <%= if @upload_report.failed != [] do %>
                ({length(@upload_report.failed)} skipped so far)
              <% end %>
            </div>
          <% end %>
          <%= if @upload_report.failed != [] do %>
            <details class="upload-failed" open={@upload_report.done + length(@upload_report.failed) >= @upload_report.total}>
              <summary>{length(@upload_report.failed)} skipped file(s)</summary>
              <ul>
                <%= for {name, reason} <- @upload_report.failed do %>
                  <li><code>{name}</code> — {reason}</li>
                <% end %>
              </ul>
            </details>
          <% end %>
        </div>
      <% end %>

      <%= for err <- upload_errors(@uploads.files) do %>
        <div class="upload-err">{upload_error_text(err)}</div>
      <% end %>

      <%= if @uploads.files.entries != [] do %>
        <div class="upload-list">
          <%= for entry <- @uploads.files.entries do %>
            <div class="upload-row">
              <span class="upload-name">{entry.client_name}</span>
              <progress max="100" value={entry.progress} class="upload-bar" />
              <span class="upload-pct">{entry.progress}%</span>
              <button type="button"
                      class="btn upload-cancel"
                      phx-click="cancel-upload"
                      phx-value-ref={entry.ref}>
                ✕
              </button>
              <%= for err <- upload_errors(@uploads.files, entry) do %>
                <span class="upload-err">{upload_error_text(err)}</span>
              <% end %>
            </div>
          <% end %>
        </div>
      <% end %>
    </form>

    <form id="search-form" class="row search-row" phx-change="search" phx-submit="search">
      <input type="search" name="q" value={@q} phx-debounce="300" autocomplete="off" maxlength="1024"
             aria-label="Search keys"
             placeholder={if @prefix == "", do: "Search keys in this bucket", else: "Search keys under #{@prefix}"} />
      <.link :if={@q != ""} class="btn" patch={view_path(@view, q: "")}>Clear</.link>
      <span class="view-switch">
        <.link class={["btn", @mode == "" && "active"]} patch={view_path(@view, mode: "", cursor: @cursor)}>List</.link>
        <.link class={["btn", @mode == "grid" && "active"]} patch={view_path(@view, mode: "grid", cursor: @cursor)}>Grid</.link>
      </span>
    </form>

    <%= if @rows == [] and @cursor == nil do %>
      <div class="empty">
        {if @q == "", do: "No objects under this prefix.", else: "No keys here contain “#{@q}”."}
      </div>
    <% else %>
      <form id="objects-form" phx-change="select" phx-submit="select">
        <div :if={@entries != []} class="select-bar">
          <.select_all :if={@mode == "grid"} entries={@entries} selected={@selected} />
          <button type="button" class="btn btn-danger" phx-click="delete-selected"
                  disabled={MapSet.size(@selected) == 0}
                  data-confirm={"Delete #{MapSet.size(@selected)} selected object(s) from #{@bucket}? This can't be undone."}>
            Delete selected
          </button>
          <span>{MapSet.size(@selected)} of {length(@entries)} objects on this page selected</span>
        </div>
        <div :if={@mode == "grid"} class="grid-sort">
          Sort by
          <.sort_link column={:name} view={@view}>Key</.sort_link>
          <.sort_link column={:mtime} view={@view}>Modified</.sort_link>
          <.sort_link column={:size} view={@view}>Size</.sort_link>
        </div>
        <p :if={@images_error} class="folder-error">
          No access key can sign links for this bucket, so its images can't be shown. Give an active key
          read access under Permissions.
        </p>
        <div :if={@mode == "grid"} id="gallery" class="grid" phx-hook="Gallery">
          <%= for e <- @rows do %>
            <.link :if={folder?(e)} class="tile tile-folder" patch={view_path(@view, prefix: e.key, q: "")}>
              <span class="thumb thumb-icon">📁</span>
              <span class="tile-name">{relative_label(e.key, @prefix)}</span>
              <span class="tile-size">{if e.size, do: humanize_bytes(e.size)}</span>
            </.link>
            <div :if={not folder?(e)} class={["tile", MapSet.member?(@selected, e.key) && "tile-selected"]}>
              <input type="checkbox" id={select_id(e.key)} name="keys[]" value={e.key}
                     checked={MapSet.member?(@selected, e.key)} aria-label={"Select #{e.key}"} />
              <%= if image = @images[e.key] do %>
                <button type="button" class="thumb" id={"view-" <> select_id(e.key)} data-lightbox
                        data-src={image.view} data-full={image.view != image.full && image.full} data-name={relative_label(e.key, @prefix)}
                        data-size={humanize_bytes(e.size)} data-href={~p"/buckets/#{@bucket}/#{e.key}"}
                        aria-label={"View #{e.key}"}>
                  <img data-lazy={image.thumb} data-full={image.thumb != image.full && image.full} alt="" decoding="async"
                       onerror="if (this.dataset.full) { this.src = this.dataset.full; this.removeAttribute('data-full') }" />
                </button>
              <% else %>
                <.link class="thumb thumb-icon" navigate={~p"/buckets/#{@bucket}/#{e.key}"}>{file_icon(e.key)}</.link>
              <% end %>
              <.link class="tile-name" navigate={~p"/buckets/#{@bucket}/#{e.key}"} title={e.key}>{relative_label(e.key, @prefix)}</.link>
              <span class="tile-size">{humanize_bytes(e.size)}</span>
            </div>
          <% end %>
        </div>
        <table :if={@mode == ""}>
          <thead>
            <tr>
              <th class="select">
                <.select_all :if={@entries != []} entries={@entries} selected={@selected} />
              </th>
              <.sort_header column={:name} view={@view}>Key</.sort_header>
              <.sort_header column={:mtime} view={@view}>Modified</.sort_header>
              <.sort_header column={:size} view={@view} class="num">Size</.sort_header>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <%= for e <- @rows do %>
              <tr :if={folder?(e)}>
                <td></td>
                <td>
                  📁 <.link patch={view_path(@view, prefix: e.key, q: "")}>{relative_label(e.key, @prefix)}</.link>
                </td>
                <td>{if e.mtime, do: format_date(e.mtime), else: "—"}</td>
                <td class="num">{if e.size, do: humanize_bytes(e.size), else: "—"}</td>
                <td></td>
              </tr>
              <tr :if={not folder?(e)}>
                <td class="select">
                  <input type="checkbox" id={select_id(e.key)} name="keys[]" value={e.key}
                         checked={MapSet.member?(@selected, e.key)}
                         aria-label={"Select #{e.key}"} />
                </td>
                <td>
                  <.link navigate={~p"/buckets/#{@bucket}/#{e.key}"}>{relative_label(e.key, @prefix)}</.link>
                </td>
                <td>{format_date(e.mtime)}</td>
                <td class="num">{humanize_bytes(e.size)}</td>
                <td>
                  <button type="button" class="btn btn-danger" phx-click="delete"
                          phx-value-key={e.key}
                          data-confirm={"Delete #{e.key}?"}>
                    Delete
                  </button>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </form>
      <%!-- Filled in by the Gallery hook, which owns it: LiveView leaves it alone. --%>
      <dialog :if={@mode == "grid"} id="lightbox" phx-update="ignore" aria-label="Image viewer">
        <div class="lb-stage"><img alt="" /><p class="lb-error" hidden>This image couldn't be loaded. If the page has been open a while, reload it.</p></div>
        <button type="button" class="lb-nav lb-prev" aria-label="Previous image">‹</button>
        <button type="button" class="lb-nav lb-next" aria-label="Next image">›</button>
        <div class="lb-bar">
          <span class="lb-name"></span>
          <span class="lb-info"></span>
          <button type="button" class="btn lb-select" aria-pressed="false">Select (S)</button>
          <button type="button" class="btn lb-full" hidden>Original (O)</button>
          <a class="btn lb-details">Details</a>
          <button type="button" class="btn lb-close">Close (Esc)</button>
        </div>
      </dialog>
      <%= if @truncated or @cursor != nil do %>
        <nav class="row pager" style="margin-top: 0.75rem; gap: 0.75rem; align-items: center;">
          <%= cond do %>
            <% @cursor == nil -> %>
            <% is_list(@back) -> %>
              <.link class="btn" id="page-prev" patch={view_path(@view, cursor: List.last(@back))}>← Previous</.link>
            <% true -> %>
              <.link class="btn" patch={view_path(@view, [])}>⇤ First page</.link>
          <% end %>
          <span style="color: #8b949e;">
            <%= if is_list(@back) do %>Page {length(@back) + 1} · <% end %>{@page_size_label} per page
          </span>
          <%= if @truncated do %>
            <.link class="btn" id="page-next" patch={view_path(@view, cursor: @next_cursor)}>Next →</.link>
          <% end %>
        </nav>
      <% end %>
    <% end %>

    <h2>Caching</h2>

    <div class="perms-block">
      <form id="cache-form" class="row" phx-submit="set_cache_control">
        <label for="cache-control">Default <code>Cache-Control</code></label>
        <input type="text" id="cache-control" name="value" value={@cache_control_field}
               list="cache-control-presets" autocomplete="off" maxlength="256" style="max-width: 420px;"
               placeholder="(none: browsers check back every time)" />
        <datalist id="cache-control-presets">
          <option value="public, max-age=3600">An hour</option>
          <option value="public, max-age=86400">A day</option>
          <option value="public, max-age=31536000, immutable">For good: names are never reused</option>
        </datalist>
        <button type="submit" class="btn btn-primary">Save</button>
      </form>
      <p style="color: #8b949e; font-size: 0.85rem; margin-bottom: 0;">
        Sent with every object here that was uploaded without its own caching headers, including
        ones already stored. Browsers keep their copy until it runs out, so if this bucket replaces
        objects under the same name, keep it short: shortening it later doesn't reach copies
        already cached.
      </p>
    </div>

    <h2>Smaller copies</h2>

    <div class="perms-block">
      <form id="copies-form" phx-submit="set_copies">
        <div class="row">
          <label for="copies-thumb" style="min-width: 4rem;">Grid</label>
          <input type="text" id="copies-thumb" name="thumb" value={@copies_form.thumb} autocomplete="off"
                 maxlength="1024" style="max-width: 420px;" placeholder="my-thumbnails/{name}.jpg" />
        </div>
        <div class="row" style="margin-top: 0.5rem;">
          <label for="copies-preview" style="min-width: 4rem;">Viewer</label>
          <input type="text" id="copies-preview" name="preview" value={@copies_form.preview} autocomplete="off"
                 maxlength="1024" style="max-width: 420px;" placeholder="my-previews/{name}/1600.jpg" />
          <button type="submit" class="btn btn-primary">Save</button>
        </div>
        <label class="row" style="margin-top: 0.75rem;">
          <input type="checkbox" name="make" checked={@copies_form.make} />
          Make the ones that are missing, and delete copies along with their image
        </label>
      </form>
      <p style="color: #8b949e; font-size: 0.85rem; margin-bottom: 0;">
        If an application already stores smaller versions of these images, say where, bucket first, and the
        grid and viewer load those. <code>{"{name}"}</code> is the image's key without its extension,
        <code>{"{key}"}</code> the whole key. An image with no copy, or one older than itself, shows the original.
        When kafun makes them, it does so the first time a copy is asked for, here or over S3: a 240 px square
        for the grid, up to 1600 px for the viewer. They need a bucket that holds nothing else, and anyone who
        can read that bucket can see them.
      </p>
    </div>

    <h2>Permissions</h2>

    <div class="perms-block">
      <div class="perms-public">
        <label class="perms-public-label">
          <input type="checkbox"
                 phx-click="toggle_public_read"
                 checked={@public_read} />
          <strong>Public read access</strong> —
          allows anonymous (unauthenticated) GET / HEAD / list on this bucket.
          Writes always require an authenticated key with a grant.
        </label>
      </div>

      <h3>Grants</h3>
      <%= if @grants == [] do %>
        <div class="empty" style="padding: 1rem;">No per-key grants on this bucket.</div>
      <% else %>
        <table>
          <thead>
            <tr>
              <th>Access key</th>
              <th>Permission</th>
              <th>Granted</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <%= for g <- @grants do %>
              <tr>
                <td><code>{mask_id(g.access_key_id)}</code> <span class="key-full">({g.access_key_id})</span></td>
                <td><span class="pill">{g.permission}</span></td>
                <td>{format_date(g.granted_at)}</td>
                <td>
                  <button class="btn btn-danger" phx-click="delete_grant"
                          phx-value-access_key_id={g.access_key_id}
                          data-confirm={"Remove the #{g.permission} grant from #{mask_id(g.access_key_id)} on #{@bucket}?"}>
                    Remove
                  </button>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% end %>

      <h3>Add grant</h3>
      <%= if @available_keys == [] do %>
        <p style="color: #8b949e;">
          No active access keys to grant. Generate one on the
          <.link navigate={~p"/keys"}>Keys page</.link> first.
        </p>
      <% else %>
        <form phx-submit="add_grant" class="row" style="margin-bottom: 1rem; gap: 0.5rem;">
          <select name="access_key_id" style="max-width: 360px;">
            <option value="">— select an access key —</option>
            <%= for k <- @available_keys do %>
              <option value={k.id}>{key_option_label(k, @grants)}</option>
            <% end %>
          </select>
          <select name="permission">
            <option value="">— permission —</option>
            <option value="read">read</option>
            <option value="write">write</option>
            <option value="admin">admin</option>
          </select>
          <button type="submit" class="btn btn-primary">Grant</button>
        </form>
        <p style="color: #8b949e; font-size: 0.85rem;">
          Tip: a global grant on bucket <code>*</code> applies to every bucket and
          is best edited via <code>kafun rpc</code> for now (Index.upsert_grant/3).
        </p>
      <% end %>
    </div>
    """
  end

  defp relative_label(full, ""), do: full

  defp relative_label(full, prefix), do: String.replace_prefix(full, prefix, "")

  defp prefix_segments(""), do: []

  defp prefix_segments(prefix) do
    parts = String.split(String.trim_trailing(prefix, "/"), "/")

    parts
    |> Enum.with_index()
    |> Enum.map(fn {label, i} ->
      path = Enum.take(parts, i + 1) |> Enum.join("/") |> Kernel.<>("/")
      %{label: label, path: path}
    end)
  end
end
