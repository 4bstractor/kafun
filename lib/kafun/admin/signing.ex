defmodule Kafun.Admin.Signing do
  @moduledoc """
  Mints presigned object URLs for the admin UI.

  The admin UI renders `<img src=…>` previews and hands out shareable
  download links. Both are fetched by the *browser*, which has no session on
  the S3 port and no way to attach an `Authorization` header to an `<img>`
  tag — so the credential has to travel in the URL, and a presigned URL is
  the only form of that which is time-limited and scoped to one object.

  ## Which key signs

  In order:

  1. The signed-in identity, when it is an access key with a usable secret
     and a grant on this bucket.
  2. Any active key with a real secret and a grant on this bucket, preferring
     one with a global `*` grant. An operator who has reached the admin UI can
     already read and delete every object in it, so borrowing a key that can
     read this one bucket grants nothing they did not already have — it just
     lets the browser do what the server would otherwise do on their behalf.
  3. No signature at all, when the bucket is public-read (or the S3 auth
     gate is disabled) and the plain URL already works.

  When none of those apply the caller gets `{:error, :no_signing_key}` and
  should say so rather than emit a link that will 403 — a broken preview
  with no explanation is the failure mode this avoids.

  ## Host

  The signature covers the `Host` header, so the URL must be minted against
  the hostname the browser will actually use. That is `KAFUN_PUBLIC_S3_URL`
  when set; without it the admin falls back to `KAFUN_HOST:KAFUN_PORT`,
  which is only correct when the browser and the service share a host.
  Behind a reverse proxy that does not pass the original `Host` through,
  set `KAFUN_PUBLIC_S3_URL` to whatever the proxy forwards.
  """

  alias Kafun.Auth.SigV4
  alias Kafun.{Index, ObjectHeaders}

  @default_expires_in 900

  @doc """
  Expiry choices offered in the UI, as `{label, seconds}`. Ordered
  shortest-first; the first entry is the default.
  """
  @spec expiry_options() :: [{String.t(), pos_integer()}]
  def expiry_options do
    [{"15 minutes", 900}, {"1 hour", 3600}, {"24 hours", 86_400}, {"7 days", 604_800}]
  end

  @doc """
  A URL the browser can GET for this object.

  `opts`:
    * `:expires_in` — seconds, default 900
    * `:identity` — the signed-in `Kafun.Admin.Accounts.identity()`, if any
    * `:download_as` — a filename: the link saves the file under that name
      instead of opening it. Needs a signature, so an unsigned link ignores it
  """
  @spec object_url(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :no_signing_key}
  def object_url(bucket, key, opts \\ []) do
    base = "#{public_base()}/#{bucket}/#{encode_key(key)}"
    expires_in = Keyword.get(opts, :expires_in, @default_expires_in)

    case signing_key(bucket, Keyword.get(opts, :identity)) do
      {:ok, id, secret} ->
        base =
          case opts[:download_as] do
            nil -> base
            name -> base <> "?" <> URI.encode_query(%{"response-content-disposition" => ObjectHeaders.attachment(name)}, :rfc3986)
          end

        {:ok,
         SigV4.presign(:get, base, access_key: id, secret_key: secret, expires_in: expires_in)}

      :unsigned ->
        {:ok, base}

      :error ->
        {:error, :no_signing_key}
    end
  end

  @thumb_window 3600

  @doc """
  URLs for a page of images: `%{key => url}`. The signing key is looked up
  once, not per object.

  Signed as of the start of the hour, so that reloading the page gives the
  same URLs and the browser can use what it has cached. Each stays valid for
  at least an hour.
  """
  @spec image_urls(String.t(), [String.t()], keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :no_signing_key}
  def image_urls(bucket, keys, opts \\ []) do
    now = System.system_time(:second)
    since = DateTime.from_unix!(now - rem(now, @thumb_window))

    sign =
      case signing_key(bucket, Keyword.get(opts, :identity)) do
        {:ok, id, secret} ->
          &SigV4.presign(:get, &1, access_key: id, secret_key: secret, expires_in: 2 * @thumb_window, now: since)

        :unsigned ->
          & &1

        :error ->
          nil
      end

    if sign,
      do: {:ok, Map.new(keys, &{&1, sign.("#{public_base()}/#{bucket}/#{encode_key(&1)}")})},
      else: {:error, :no_signing_key}
  end

  @doc """
  Links to the smaller copies of `entries` (index rows of one bucket), by the
  image's own key: `Kafun.Copies.find/3`, signed like `image_urls/3`. None for
  copies in a bucket no key can sign for, so the originals show.
  """
  @spec copy_urls(Kafun.Copies.patterns(), :thumb | :preview, [map()], keyword()) :: %{String.t() => String.t()}
  def copy_urls(patterns, kind, entries, opts \\ []) do
    copies = Kafun.Copies.find(patterns, kind, entries)

    copies
    |> Enum.group_by(fn {_, {bucket, _}} -> bucket end, fn {_, {_, copy}} -> copy end)
    |> Enum.flat_map(fn {bucket, keys} ->
      case image_urls(bucket, keys, opts) do
        {:ok, urls} -> for {key, {_, copy}} <- copies, do: {key, urls[copy]}
        {:error, :no_signing_key} -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  Same as `object_url/3` but returns the bare URL on failure instead of an
  error, for the `<img src>` case where there is nothing useful to render
  in place of an address. The image simply fails to load, which the object
  page already handles.
  """
  @spec preview_url(String.t(), String.t(), keyword()) :: String.t()
  def preview_url(bucket, key, opts \\ []) do
    case object_url(bucket, key, opts) do
      {:ok, url} -> url
      {:error, _} -> "#{public_base()}/#{bucket}/#{encode_key(key)}"
    end
  end

  ## Key selection

  defp signing_key(bucket, identity) do
    cond do
      match = identity_key(bucket, identity) -> match
      match = borrowed_key(bucket) -> match
      unsigned_ok?(bucket) -> :unsigned
      true -> :error
    end
  end

  defp identity_key(bucket, %{kind: :access_key, name: id}) do
    case Index.get_access_key(id) do
      {:ok, %{status: :active, secret: secret}} when secret != "" ->
        if readable?(id, bucket), do: {:ok, id, secret}

      _ ->
        nil
    end
  end

  defp identity_key(_bucket, _identity), do: nil

  defp borrowed_key(bucket) do
    Index.list_access_keys()
    |> Enum.filter(fn k -> k.status == :active and k.secret != "" and readable?(k.id, bucket) end)
    # Prefer a key with a global grant: it is the one least likely to be
    # narrowed or revoked out from under a link that is still in flight.
    |> Enum.sort_by(fn k -> if Index.effective_grant(k.id, "*") != :none, do: 0, else: 1 end)
    |> case do
      [key | _] -> {:ok, key.id, key.secret}
      [] -> nil
    end
  end

  defp readable?(key_id, bucket) do
    Index.effective_grant(key_id, bucket) in [:read, :write, :admin]
  end

  defp unsigned_ok?(bucket) do
    Kafun.Auth.auth_disabled?() or Index.bucket_public_read?(bucket)
  end

  ## URL shape

  # Each path segment is encoded individually — a key may legitimately
  # contain `/`, which is a separator here and must survive as one.
  defp encode_key(key) do
    key
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
  end

  @doc "The externally reachable base URL of the S3 surface, without a trailing slash."
  @spec public_base() :: String.t()
  def public_base do
    case Application.get_env(:kafun, :public_s3_url) do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        host = Application.get_env(:kafun, :host, "0.0.0.0")
        host = if host in ["0.0.0.0", "::"], do: "localhost", else: host
        port = Application.get_env(:kafun, :port, 8333)
        "http://#{host}:#{port}"
    end
  end
end
