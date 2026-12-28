defmodule Kafun.Admin.ObjectLive do
  @moduledoc "Per-object detail page. Inline preview for images, metadata view + edit, rename, delete."

  use Phoenix.LiveView

  use Phoenix.VerifiedRoutes,
    endpoint: Kafun.Admin.Endpoint,
    router: Kafun.Admin.Router,
    statics: ~w(assets favicon.ico favicon.png)

  alias Kafun.Admin.Signing
  alias Kafun.{Copies, Index, Storage}

  @impl true
  def mount(%{"bucket" => bucket, "key_parts" => parts}, _session, socket) do
    key = Enum.join(parts, "/")

    case Index.get(bucket, key) do
      {:ok, meta} ->
        {:ok,
         socket
         |> load_image_info(bucket, key, meta)
         |> assign(
           bucket: bucket,
           key: key,
           meta: meta,
           image_info: [],
           edit_mode: nil,
           form_content_type: meta.content_type || "",
           form_meta_text: meta_to_text(Map.get(meta, :meta, %{})),
           form_new_key: key,
           share_link: nil,
           share_menu_open: false,
           notice: nil
         )}

      :not_found ->
        {:ok, push_navigate(socket, to: ~p"/buckets/#{bucket}")}
    end
  end

  # Runs a program, so not while the page waits.
  defp load_image_info(socket, bucket, key, meta) do
    if connected?(socket) and image?(meta, key),
      do: start_async(socket, :image_info, fn -> Kafun.ImageInfo.read(bucket, key) end),
      else: socket
  end

  @impl true
  def handle_event("delete", _params, socket) do
    :ok = Storage.delete(root(), socket.assigns.bucket, socket.assigns.key)
    :ok = Index.delete(socket.assigns.bucket, socket.assigns.key)
    :ok = Copies.cleanup(socket.assigns.bucket, [socket.assigns.key])

    parent = parent_prefix(socket.assigns.key)

    {:noreply,
     push_navigate(socket,
       to: ~p"/buckets/#{socket.assigns.bucket}?prefix=#{parent}"
     )}
  end

  def handle_event("toggle_share_menu", _params, socket) do
    {:noreply, assign(socket, share_menu_open: not socket.assigns.share_menu_open)}
  end

  def handle_event("close_share_menu", _params, socket) do
    {:noreply, assign(socket, share_menu_open: false)}
  end

  def handle_event("share_link", %{"expires" => expires}, socket),
    do: {:noreply, share(socket, String.to_integer(expires), nil)}

  # The box under a link: save the file under a name rather than open it.
  def handle_event("share_download", params, socket) do
    name = params |> Map.get("name", "") |> String.trim()
    name = if name == "", do: Path.basename(socket.assigns.key), else: name
    {:noreply, share(socket, socket.assigns.share_link.seconds, if(params["download"] == "on", do: name))}
  end

  def handle_event("edit", %{"mode" => mode}, socket) do
    {:noreply, assign(socket, edit_mode: mode, notice: nil)}
  end

  def handle_event("cancel", _params, socket) do
    meta = socket.assigns.meta

    {:noreply,
     assign(socket,
       edit_mode: nil,
       form_content_type: meta.content_type || "",
       form_meta_text: meta_to_text(Map.get(meta, :meta, %{})),
       form_new_key: socket.assigns.key,
       notice: nil
     )}
  end

  def handle_event("save_meta", %{"content_type" => ct, "meta_text" => txt}, socket) do
    case parse_meta_text(txt) do
      {:ok, new_meta} ->
        cur = socket.assigns.meta
        new_ct = if ct == "", do: nil, else: ct

        :ok =
          Index.put(
            socket.assigns.bucket,
            socket.assigns.key,
            cur.size,
            cur.etag,
            new_ct,
            System.system_time(:second),
            new_meta,
            # Only content-type and user meta are editable here; the stored
            # standard headers (Cache-Control & co.) must survive the rewrite.
            Map.get(cur, :headers, %{})
          )

        {:ok, refreshed} = Index.get(socket.assigns.bucket, socket.assigns.key)

        {:noreply,
         assign(socket,
           meta: refreshed,
           edit_mode: nil,
           form_content_type: new_ct || "",
           form_meta_text: meta_to_text(new_meta),
           notice: {:info, "metadata updated"}
         )}

      {:error, line_num, line} ->
        {:noreply,
         assign(socket,
           notice: {:error, "line #{line_num}: malformed (#{line}) — expected `name: value`"}
         )}
    end
  end

  def handle_event("save_rename", %{"new_key" => new_key}, socket) do
    new_key = String.trim(new_key)
    bucket = socket.assigns.bucket
    old_key = socket.assigns.key

    cond do
      new_key == old_key ->
        {:noreply, assign(socket, edit_mode: nil)}

      not Storage.valid_key?(new_key) ->
        {:noreply, assign(socket, notice: {:error, "invalid destination key"})}

      match?({:ok, _}, Index.get_after_writes(bucket, new_key)) ->
        {:noreply, assign(socket, notice: {:error, "destination key already exists"})}

      true ->
        cur = socket.assigns.meta

        case Storage.copy_blob(root(), bucket, old_key, bucket, new_key) do
          {:ok, _} ->
            :ok =
              Index.put(
                bucket,
                new_key,
                cur.size,
                cur.etag,
                cur.content_type,
                System.system_time(:second),
                Map.get(cur, :meta, %{}),
                Map.get(cur, :headers, %{})
              )

            :ok = Storage.delete(root(), bucket, old_key)
            :ok = Index.delete(bucket, old_key)
            :ok = Copies.cleanup(bucket, [old_key])

            {:noreply, push_navigate(socket, to: ~p"/buckets/#{bucket}/#{new_key}")}

          {:error, :not_found} ->
            {:noreply, assign(socket, notice: {:error, "source blob is missing"})}
        end
    end
  end

  @impl true
  def handle_async(:image_info, {:ok, {:ok, info}}, socket), do: {:noreply, assign(socket, image_info: info)}
  # A file that can't be read, or no vipsheader here: the page does without.
  def handle_async(:image_info, _, socket), do: {:noreply, socket}

  ## Helpers

  defp share(socket, seconds, download_as) do
    %{bucket: bucket, key: key, current_identity: identity} = socket.assigns

    case Signing.object_url(bucket, key, expires_in: seconds, identity: identity, download_as: download_as) do
      {:ok, url} ->
        assign(socket,
          share_menu_open: false,
          notice: nil,
          share_link: %{
            url: url,
            label: expiry_label(seconds),
            seconds: seconds,
            signed_by: signed_by(url),
            signed?: url =~ "X-Amz-Signature=",
            download_as: download_as
          }
        )

      {:error, :no_signing_key} ->
        assign(socket,
          share_menu_open: false,
          share_link: nil,
          notice:
            {:error,
             "No access key can sign a link for this bucket. Generate one on the Keys page and grant it read on #{bucket}, or make the bucket public-read."}
        )
    end
  end

  defp root, do: Application.fetch_env!(:kafun, :root)

  defp parent_prefix(key) do
    case Path.dirname(key) do
      "." -> ""
      "/" -> ""
      d -> d <> "/"
    end
  end

  defp humanize_bytes(n) when n < 1024, do: "#{n} B"
  defp humanize_bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KiB"
  defp humanize_bytes(n) when n < 1024 * 1024 * 1024, do: "#{Float.round(n / (1024 * 1024), 1)} MiB"
  defp humanize_bytes(n), do: "#{Float.round(n / (1024 * 1024 * 1024), 2)} GiB"

  defp format_date(unix), do: unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

  # Stored standard headers in display case, in the order S3 documents them.
  defp stored_headers(meta) do
    headers = Map.get(meta, :headers, %{})

    for name <- Kafun.ObjectHeaders.names(), value = Map.get(headers, name), value != nil do
      {name |> String.split("-") |> Enum.map_join("-", &String.capitalize/1), value}
    end
  end

  # Shown apart from the stored headers: it isn't the object's, and editing
  # or renaming the object doesn't save it there.
  defp bucket_cache_control(meta) do
    effective = Kafun.ObjectHeaders.effective(meta)
    if effective != Map.get(meta, :headers, %{}), do: effective["cache-control"]
  end

  defp image?(%{content_type: "image/" <> _}, _), do: true

  defp image?(%{content_type: ct}, key) when ct in [nil, ""] do
    String.starts_with?(MIME.from_path(key), "image/")
  end

  defp image?(_, _), do: false

  defp copy_url(bucket, key, meta, identity) do
    bucket
    |> Index.bucket_copy_patterns()
    |> Signing.copy_urls(:preview, [%{key: key, etag: meta.etag, mtime: meta.mtime}], identity: identity)
    |> Map.get(key)
  end

  # Image previews and the download link are fetched by the *browser*, which
  # has no session on the S3 port — so both go out as presigned URLs. See
  # `Kafun.Admin.Signing` for which key ends up signing them.
  #
  # The preview window is short on purpose: the URL is only needed for as
  # long as this page is open, and it lands in browser history and any
  # proxy log in between.
  @preview_expires_in 900

  defp preview_url(bucket, key, identity) do
    Signing.preview_url(bucket, key, expires_in: @preview_expires_in, identity: identity)
  end

  defp expiry_label(seconds) do
    case Enum.find(Signing.expiry_options(), fn {_, s} -> s == seconds end) do
      {label, _} -> "in #{label}"
      nil -> "in #{seconds}s"
    end
  end

  # Which key ended up signing, pulled back out of the URL so the page can
  # name it — the operator needs to know what to rotate to kill the link.
  defp signed_by(url) do
    with %URI{query: q} when is_binary(q) <- URI.parse(url),
         %{"X-Amz-Credential" => credential} <- URI.decode_query(q),
         [id | _] <- String.split(credential, "/") do
      id
    else
      _ -> "the bucket's public-read setting"
    end
  end

  defp meta_to_text(%{} = m) when map_size(m) == 0, do: ""

  defp meta_to_text(%{} = m) do
    m |> Enum.sort() |> Enum.map_join("\n", fn {k, v} -> "#{k}: #{v}" end)
  end

  # Parse `key: value` per line. Empty lines ignored. Returns
  # `{:ok, map}` or `{:error, line_num, raw_line}`.
  defp parse_meta_text(txt) do
    txt
    |> String.split(["\n", "\r\n"])
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {raw, idx}, {:ok, acc} ->
      line = String.trim(raw)

      cond do
        line == "" ->
          {:cont, {:ok, acc}}

        not String.contains?(line, ":") ->
          {:halt, {:error, idx, raw}}

        true ->
          [k, v] = String.split(line, ":", parts: 2)
          k = String.trim(k)
          v = String.trim(v)

          if k == "" do
            {:halt, {:error, idx, raw}}
          else
            {:cont, {:ok, Map.put(acc, k, v)}}
          end
      end
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="breadcrumbs">
      <.link navigate={~p"/buckets"}>buckets</.link>
      <.link navigate={~p"/buckets/#{@bucket}"}>{@bucket}</.link>
      <span>{@key}</span>
    </div>

    <h1>{Path.basename(@key)}</h1>

    <%= if @notice do %>
      <div class={"flash flash-#{elem(@notice, 0)}"}>{elem(@notice, 1)}</div>
    <% end %>

    <%= if image?(@meta, @key) do %>
      <% full = preview_url(@bucket, @key, @current_identity) %>
      <% copy = copy_url(@bucket, @key, @meta, @current_identity) %>
      <div class="preview" style="margin-bottom: 1.25rem;">
        <img src={copy || full} data-full={copy && full} alt={@key}
             onerror="if (this.dataset.full) { this.src = this.dataset.full; this.removeAttribute('data-full') }" />
        <p :if={copy} style="margin: 0.5rem 0 0;">
          A smaller copy. <a href={full} target="_blank" rel="noopener">Open the original</a> ({humanize_bytes(@meta.size)})
        </p>
      </div>
    <% end %>

    <%= if @image_info != [] do %>
      <h2>Image</h2>
      <dl class="meta-grid" id="image-info">
        <%= for {label, value} <- @image_info do %>
          <dt>{label}</dt><dd>{value}</dd>
        <% end %>
      </dl>
    <% end %>

    <h2>Metadata</h2>
    <dl class="meta-grid">
      <dt>Size</dt><dd>{humanize_bytes(@meta.size)} <span class="pill">{@meta.size} bytes</span></dd>
      <dt>ETag</dt><dd>{@meta.etag}</dd>
      <dt>Content-Type</dt><dd>{@meta.content_type || "—"}</dd>
      <dt>Last modified</dt><dd>{format_date(@meta.mtime)}</dd>
      <dt>Full key</dt><dd>{@key}</dd>
      <%= for {name, value} <- stored_headers(@meta) do %>
        <dt>{name}</dt><dd>{value}</dd>
      <% end %>
      <%= if cc = bucket_cache_control(@meta) do %>
        <dt>Cache-Control</dt><dd>{cc} <span class="pill">bucket default</span></dd>
      <% end %>
    </dl>

    <%= if Map.get(@meta, :meta, %{}) != %{} do %>
      <h2>User metadata (x-amz-meta-*)</h2>
      <dl class="meta-grid">
        <%= for {k, v} <- Enum.sort(@meta.meta) do %>
          <dt>{k}</dt>
          <dd>{v}</dd>
        <% end %>
      </dl>
    <% end %>

    <h2>Actions</h2>
    <div class="row">
      <a class="btn" href={preview_url(@bucket, @key, @current_identity)} target="_blank" rel="noopener">
        Open / download
      </a>
      <div class="copy-menu">
        <button class="btn" phx-click="toggle_share_menu">Share link ▾</button>
        <div :if={@share_menu_open} class="copy-menu-items" phx-click-away="close_share_menu">
          <button :for={{label, seconds} <- Signing.expiry_options()}
                  phx-click="share_link" phx-value-expires={seconds}>
            {label}
          </button>
        </div>
      </div>
      <button class="btn" phx-click="edit" phx-value-mode="meta">Edit metadata</button>
      <button class="btn" phx-click="edit" phx-value-mode="rename">Rename / move</button>
      <button class="btn btn-danger" phx-click="delete"
              data-confirm={"Delete #{@key}? This cannot be undone."}>
        Delete object
      </button>
    </div>

    <div :if={@share_link} class="copy-link-row">
      <input type="text" readonly value={@share_link.url} id="share-link-input"
             onclick="this.select()" />
      <span class="pill">expires {@share_link.label}</span>
    </div>
    <form :if={@share_link && @share_link.signed?} id="share-download" class="row" style="margin-top: 0.5rem;"
          phx-change="share_download" phx-submit="share_download">
      <label><input type="checkbox" name="download" checked={@share_link.download_as != nil} /> Save it as</label>
      <input type="text" name="name" value={@share_link.download_as || Path.basename(@key)} maxlength="200"
             aria-label="File name" autocomplete="off" phx-debounce="400" style="max-width: 320px;" />
      <span style="color: #8b949e; font-size: 0.8rem;">instead of opening it in the browser</span>
    </form>
    <p :if={@share_link} style="color: #8b949e; font-size: 0.8rem; margin-top: 0.4rem;">
      Anyone with this link can download the object until it expires. It
      cannot be revoked short of rotating <code>{@share_link.signed_by}</code>.
    </p>

    <%= case @edit_mode do %>
      <% "meta" -> %>
        <h2>Edit metadata</h2>
        <form phx-submit="save_meta" class="stack" style="max-width: 640px;">
          <div>
            <label>Content-Type</label>
            <input type="text" name="content_type" value={@form_content_type}
                   placeholder="image/png · text/plain · application/json" />
          </div>
          <div>
            <label>User metadata (one <code>name: value</code> per line, names land as <code>x-amz-meta-&lt;name&gt;</code>)</label>
            <textarea name="meta_text" rows="6" style="font-family: ui-monospace, monospace;">{@form_meta_text}</textarea>
          </div>
          <div class="row">
            <button class="btn btn-primary" type="submit">Save</button>
            <button class="btn" type="button" phx-click="cancel">Cancel</button>
          </div>
        </form>

      <% "rename" -> %>
        <h2>Rename / move</h2>
        <form phx-submit="save_rename" class="stack" style="max-width: 640px;">
          <div>
            <label>New key (within the same bucket)</label>
            <input type="text" name="new_key" value={@form_new_key} />
          </div>
          <div class="row">
            <button class="btn btn-primary" type="submit">Rename</button>
            <button class="btn" type="button" phx-click="cancel">Cancel</button>
          </div>
        </form>

      <% _ -> %>
    <% end %>
    """
  end
end
