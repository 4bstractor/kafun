defmodule Kafun.Auth.SigV4 do
  @moduledoc """
  AWS SigV4 — sign outbound requests *and* verify inbound ones.

  Three consumers in this codebase:

  * `Kafun.Migrate` — outbound. Uses `sign/4` to attach an `Authorization`
    header to S3 client requests it makes against external endpoints.
  * `Kafun.Auth.authorize/2` — inbound. Uses `verify/2` to check the
    `Authorization` header (or the `X-Amz-*` querystring of a presigned
    URL) on incoming requests against secrets stored in the index.
  * `Kafun.Admin.Signing` — outbound. Uses `presign/3` to mint the
    time-limited object URLs the admin UI hands to the browser.

  Two payload modes for `sign/4`:

  * `:hash` — full hex SHA-256 of the body (used for GETs and small PUTs).
  * `:unsigned` — emits `x-amz-content-sha256: UNSIGNED-PAYLOAD`.

  ## Presigned URLs

  `presign/3` mints them and `verify/2` checks them. The querystring form
  is a different canonicalisation from the header form in three ways, all
  handled here: the credential material lives in `X-Amz-*` query params
  rather than `Authorization`, `X-Amz-Signature` is excluded from the
  canonical query string it is computed over, and the payload hash is the
  literal `UNSIGNED-PAYLOAD` instead of a body digest. On top of the
  signature check there is an `X-Amz-Expires` window (S3 caps it at 7
  days) measured against `X-Amz-Date`.

  Streaming-signed payloads (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and the
  `…-TRAILER` variant) are deliberately **not** verifiable here — verifying
  requires per-chunk signature checks during body read which complicates
  the streaming PUT path. `verify/2` returns
  `{:error, :stream_signed_payload}` if the client used one of those, and
  the gate translates that to a 403.
  """

  ## Outbound — sign a request.

  @doc """
  Returns request headers (an enriched copy of `headers`) with `Authorization`,
  `x-amz-date`, and `x-amz-content-sha256` populated.

  `opts`:
    * `:access_key` — required
    * `:secret_key` — required (may be `""` for unsigned-network endpoints
       that just need the access key parsed; the signature will be wrong
       but kafun-style services don't verify it)
    * `:region` — default `"us-east-1"`
    * `:service` — default `"s3"`
    * `:payload` — `{:hash, body :: binary}` or `:unsigned`
    * `:now` — `DateTime` override for tests; default `DateTime.utc_now/0`
  """
  @spec sign(atom(), URI.t() | String.t(), [{String.t(), String.t()}], keyword()) ::
          [{String.t(), String.t()}]
  def sign(method, url, headers, opts) do
    uri = URI.parse(to_string(url))
    region = Keyword.get(opts, :region, "us-east-1")
    service = Keyword.get(opts, :service, "s3")
    access = Keyword.fetch!(opts, :access_key)
    secret = Keyword.fetch!(opts, :secret_key)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    payload_hash =
      case Keyword.fetch!(opts, :payload) do
        :unsigned -> "UNSIGNED-PAYLOAD"
        {:hash, body} -> hex_sha256(body)
      end

    iso_time = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    iso_date = String.slice(iso_time, 0..7//1)

    base_headers =
      headers
      |> List.keystore("host", 0, {"host", host_header(uri)})
      |> List.keystore("x-amz-content-sha256", 0, {"x-amz-content-sha256", payload_hash})
      |> List.keystore("x-amz-date", 0, {"x-amz-date", iso_time})

    signed_names =
      base_headers
      |> Enum.map(fn {k, _} -> String.downcase(k) end)
      |> Enum.uniq()
      |> Enum.sort()

    canonical_headers = build_canonical_headers(base_headers, signed_names)
    signed_headers_str = Enum.join(signed_names, ";")

    canonical_request =
      build_canonical_request(
        method_string(method),
        canonical_uri(uri.path),
        canonical_query_string(uri.query),
        canonical_headers,
        signed_headers_str,
        payload_hash
      )

    scope = "#{iso_date}/#{region}/#{service}/aws4_request"

    signature =
      compute_signature(secret, iso_date, region, service, iso_time, scope, canonical_request)

    auth =
      "AWS4-HMAC-SHA256 Credential=#{access}/#{scope}," <>
        " SignedHeaders=#{signed_headers_str}," <>
        " Signature=#{signature}"

    base_headers ++ [{"authorization", auth}]
  end

  ## Outbound — presign a URL.

  @max_expires_seconds 604_800

  @doc """
  Returns `url` with the `X-Amz-*` presign parameters appended, signed so
  that `verify/2` on the receiving end accepts it without any credential
  in the request headers.

  The signature covers the `Host` header, so `url` must carry the hostname
  the *browser* will use — behind a reverse proxy that means the public
  hostname, not the bind address. Any query params already on `url` are
  signed along with the presign ones and must survive to the server intact.

  `opts`:
    * `:access_key` — required
    * `:secret_key` — required, must be non-empty
    * `:expires_in` — seconds, default 900, capped at 604800 (7 days, the
       S3 limit)
    * `:region` — default `"us-east-1"`
    * `:service` — default `"s3"`
    * `:now` — `DateTime` override for tests; default `DateTime.utc_now/0`
  """
  @spec presign(atom(), URI.t() | String.t(), keyword()) :: String.t()
  def presign(method, url, opts) do
    uri = URI.parse(to_string(url))
    region = Keyword.get(opts, :region, "us-east-1")
    service = Keyword.get(opts, :service, "s3")
    access = Keyword.fetch!(opts, :access_key)
    secret = Keyword.fetch!(opts, :secret_key)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    expires =
      opts
      |> Keyword.get(:expires_in, 900)
      |> min(@max_expires_seconds)
      |> max(1)

    iso_time = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    iso_date = String.slice(iso_time, 0..7//1)
    scope = "#{iso_date}/#{region}/#{service}/aws4_request"

    presign_params = %{
      "X-Amz-Algorithm" => "AWS4-HMAC-SHA256",
      "X-Amz-Credential" => "#{access}/#{scope}",
      "X-Amz-Date" => iso_time,
      "X-Amz-Expires" => Integer.to_string(expires),
      "X-Amz-SignedHeaders" => "host"
    }

    query_params = Map.merge(URI.decode_query(uri.query || ""), presign_params)

    canonical_request =
      build_canonical_request(
        method_string(method),
        canonical_uri(uri.path),
        canonical_query_params(query_params),
        build_canonical_headers([{"host", host_header(uri)}], ["host"]),
        "host",
        "UNSIGNED-PAYLOAD"
      )

    signature =
      compute_signature(secret, iso_date, region, service, iso_time, scope, canonical_request)

    signed = Map.put(query_params, "X-Amz-Signature", signature)

    %{uri | query: canonical_query_params(signed)} |> URI.to_string()
  end

  ## Inbound — verify a request.

  @typedoc """
  Result of `verify/2`:
    * `{:ok, key_id}` — signature checked and matches. There is no other
      success case: every accepted request has had its signature verified.
    * `{:error, reason}` — auth failure
  """
  @type verify_result ::
          {:ok, String.t()}
          | {:error,
             :no_credentials
             | :unknown_key
             | :revoked_key
             | :invalid_signature
             | :expired_signature
             | :stream_signed_payload}

  @typedoc """
  Caller-supplied lookup. Returns the secret for the given access-key id, or
  one of the sentinels: `:revoked` (key exists but is revoked) or
  `:not_found`. A key with no usable secret must report `:not_found` —
  there is no "accept without checking" outcome.
  """
  @type secret_lookup :: (String.t() -> {:ok, String.t()} | :revoked | :not_found)

  @spec verify(Plug.Conn.t(), secret_lookup()) :: verify_result()
  def verify(conn, secret_lookup) do
    case extract_credentials(conn) do
      :error ->
        {:error, :no_credentials}

      {:ok, %{source: :querystring} = creds} ->
        handle_querystring(conn, creds, secret_lookup)

      {:ok, %{source: :header} = creds} ->
        case secret_lookup.(creds.access_key) do
          :not_found -> {:error, :unknown_key}
          :revoked -> {:error, :revoked_key}
          {:ok, secret} -> verify_header_signature(conn, creds, secret)
        end
    end
  end

  defp handle_querystring(conn, creds, secret_lookup) do
    case secret_lookup.(creds.access_key) do
      :not_found ->
        {:error, :unknown_key}

      :revoked ->
        {:error, :revoked_key}

      {:ok, secret} ->
        if creds.complete? do
          verify_querystring_signature(conn, creds, secret)
        else
          # A key that *has* a secret presented a bare `X-Amz-Credential`
          # with no signature. That was accepted before presign verification
          # existed; now it is exactly the forgery the signature prevents.
          {:error, :invalid_signature}
        end
    end
  end

  defp verify_querystring_signature(conn, creds, secret) do
    cond do
      creds.algorithm != "AWS4-HMAC-SHA256" ->
        {:error, :invalid_signature}

      not within_expiry?(creds) ->
        {:error, :expired_signature}

      true ->
        canonical_request =
          build_canonical_request(
            String.upcase(conn.method),
            canonical_uri(conn.request_path),
            # X-Amz-Signature is the one param excluded from what it signs.
            canonical_query_string(conn.query_string, exclude: ["X-Amz-Signature"]),
            build_canonical_headers(conn.req_headers, creds.signed_headers),
            Enum.join(creds.signed_headers, ";"),
            presigned_payload_hash(conn, creds)
          )

        expected =
          compute_signature(
            secret,
            creds.date,
            creds.region,
            creds.service,
            creds.iso_time,
            creds.scope,
            canonical_request
          )

        if Plug.Crypto.secure_compare(expected, creds.signature) do
          {:ok, creds.access_key}
        else
          {:error, :invalid_signature}
        end
    end
  end

  # Presigned requests sign the literal `UNSIGNED-PAYLOAD` — the body isn't
  # known when the URL is minted. A client that opts into signing the digest
  # anyway has to list the header, so honour it when it's in SignedHeaders.
  defp presigned_payload_hash(conn, creds) do
    if "x-amz-content-sha256" in creds.signed_headers do
      first_req_header(conn, "x-amz-content-sha256") || "UNSIGNED-PAYLOAD"
    else
      "UNSIGNED-PAYLOAD"
    end
  end

  # The URL is valid for `X-Amz-Expires` seconds from `X-Amz-Date`. The
  # small backwards allowance absorbs clock skew between the machine that
  # minted the URL and this one; without it a freshly-minted link can be
  # rejected as "not yet valid".
  @clock_skew_seconds 300

  defp within_expiry?(creds) do
    with {:ok, signed_at} <- parse_amz_time(creds.iso_time),
         {expires, ""} when expires >= 1 and expires <= @max_expires_seconds <-
           Integer.parse(creds.expires || "") do
      elapsed = DateTime.diff(DateTime.utc_now(), signed_at)
      elapsed >= -@clock_skew_seconds and elapsed <= expires
    else
      _ -> false
    end
  end

  defp parse_amz_time(<<y::binary-4, m::binary-2, d::binary-2, "T", hh::binary-2, mm::binary-2,
                        ss::binary-2, "Z">>) do
    with {:ok, date} <- Date.from_iso8601("#{y}-#{m}-#{d}"),
         {:ok, time} <- Time.from_iso8601("#{hh}:#{mm}:#{ss}") do
      DateTime.new(date, time, "Etc/UTC")
    end
  end

  defp parse_amz_time(_), do: :error

  defp verify_header_signature(conn, creds, secret) do
    payload_hash = first_req_header(conn, "x-amz-content-sha256") || ""

    cond do
      streaming_signed?(payload_hash) ->
        {:error, :stream_signed_payload}

      true ->
        canonical_headers =
          build_canonical_headers(conn.req_headers, creds.signed_headers)

        canonical_query =
          canonical_query_string(conn.query_string)

        canonical_request =
          build_canonical_request(
            String.upcase(conn.method),
            canonical_uri(conn.request_path),
            canonical_query,
            canonical_headers,
            Enum.join(creds.signed_headers, ";"),
            payload_hash
          )

        expected =
          compute_signature(
            secret,
            creds.date,
            creds.region,
            creds.service,
            creds.iso_time,
            creds.scope,
            canonical_request
          )

        if Plug.Crypto.secure_compare(expected, creds.signature) do
          {:ok, creds.access_key}
        else
          {:error, :invalid_signature}
        end
    end
  end

  defp streaming_signed?(payload_hash) do
    payload_hash in [
      "STREAMING-AWS4-HMAC-SHA256-PAYLOAD",
      "STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER"
    ]
  end

  ## Credential extraction (shared between header and querystring forms).

  defp extract_credentials(conn) do
    case from_header(conn) do
      {:ok, _} = ok -> ok
      :error -> from_querystring(conn)
    end
  end

  defp from_header(conn) do
    case first_req_header(conn, "authorization") do
      "AWS4-HMAC-SHA256 " <> rest ->
        params = parse_auth_params(rest)

        with {:ok, credential} <- Map.fetch(params, "Credential"),
             {:ok, signed} <- Map.fetch(params, "SignedHeaders"),
             {:ok, signature} <- Map.fetch(params, "Signature"),
             {:ok, [access_key, date, region, service, "aws4_request"]} <-
               split_credential(credential),
             iso_time when is_binary(iso_time) <-
               first_req_header(conn, "x-amz-date") || nil_to_error() do
          {:ok,
           %{
             source: :header,
             access_key: access_key,
             date: date,
             region: region,
             service: service,
             scope: "#{date}/#{region}/#{service}/aws4_request",
             iso_time: iso_time,
             signed_headers: signed |> String.split(";") |> Enum.map(&String.downcase/1) |> Enum.sort(),
             signature: signature
           }}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  # A presigned URL carries everything the `Authorization` header would, split
  # across `X-Amz-*` query params. `complete?` records whether all of it is
  # actually present: a URL bearing only `X-Amz-Credential` is the pre-presign
  # form the admin UI used to emit, and stays extractable so empty-secret keys
  # keep working. `handle_querystring/3` decides what each form is worth.
  defp from_querystring(conn) do
    qs = URI.decode_query(conn.query_string || "")

    with %{"X-Amz-Credential" => credential} <- qs,
         {:ok, [access_key, date, region, service, "aws4_request"]} <-
           split_credential(credential) do
      base = %{
        source: :querystring,
        access_key: access_key,
        date: date,
        region: region,
        service: service,
        scope: "#{date}/#{region}/#{service}/aws4_request",
        complete?: false
      }

      case qs do
        %{
          "X-Amz-Signature" => signature,
          "X-Amz-Date" => iso_time,
          "X-Amz-SignedHeaders" => signed
        } ->
          {:ok,
           %{
             base
             | complete?: true
           }
           |> Map.merge(%{
             iso_time: iso_time,
             signature: signature,
             signed_headers:
               signed |> String.split(";") |> Enum.map(&String.downcase/1) |> Enum.sort(),
             expires: Map.get(qs, "X-Amz-Expires"),
             algorithm: Map.get(qs, "X-Amz-Algorithm")
           })}

        _ ->
          {:ok, base}
      end
    else
      _ -> :error
    end
  end

  defp parse_auth_params(s) do
    s
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Map.new(fn part ->
      case String.split(part, "=", parts: 2) do
        [k, v] -> {String.trim(k), String.trim(v)}
        [k] -> {String.trim(k), ""}
      end
    end)
  end

  defp split_credential(s) do
    case String.split(s, "/") do
      [_, _, _, _, _] = parts -> {:ok, parts}
      _ -> :error
    end
  end

  defp nil_to_error, do: :error

  defp first_req_header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [v | _] -> v
      [] -> nil
    end
  end

  ## Canonical-request building (shared).

  defp build_canonical_headers(headers, signed_names) do
    signed_names
    |> Enum.map(fn name ->
      lower = String.downcase(name)

      value =
        headers
        |> Enum.filter(fn {k, _} -> String.downcase(k) == lower end)
        |> Enum.map(fn {_, v} -> String.trim(to_string(v)) end)
        |> Enum.join(",")

      "#{lower}:#{value}\n"
    end)
    |> IO.iodata_to_binary()
  end

  defp build_canonical_request(method, path, query, headers, signed_str, payload_hash) do
    [method, "\n", path, "\n", query, "\n", headers, "\n", signed_str, "\n", payload_hash]
    |> IO.iodata_to_binary()
  end

  defp compute_signature(secret, date, region, service, iso_time, scope, canonical_request) do
    string_to_sign =
      "AWS4-HMAC-SHA256\n#{iso_time}\n#{scope}\n#{hex_sha256(canonical_request)}"

    signing_key = derive_signing_key(secret, date, region, service)

    :crypto.mac(:hmac, :sha256, signing_key, string_to_sign)
    |> Base.encode16(case: :lower)
  end

  defp method_string(:get), do: "GET"
  defp method_string(:put), do: "PUT"
  defp method_string(:post), do: "POST"
  defp method_string(:delete), do: "DELETE"
  defp method_string(:head), do: "HEAD"
  defp method_string(m) when is_atom(m), do: m |> Atom.to_string() |> String.upcase()
  defp method_string(m) when is_binary(m), do: String.upcase(m)

  defp host_header(%URI{host: h, port: nil}), do: h

  defp host_header(%URI{host: h, port: p, scheme: scheme}) do
    if (scheme == "https" and p == 443) or (scheme == "http" and p == 80) do
      h
    else
      "#{h}:#{p}"
    end
  end

  # AWS canonical URI (S3 flavour): the path, with each segment URL-encoded
  # *once*. Every path that reaches here is a wire path — `conn.request_path`
  # on verify, `URI.parse(url).path` on sign/presign — and so is already
  # percent-encoded. Decode each segment first, or a key `a b` arrives as
  # `a%20b` and canonicalises as `a%2520b`, which no real client signs
  # (tame #1789). `+` is a literal plus in a path, so this is `URI.decode`,
  # never the form-decoding that would turn it into a space.
  defp canonical_uri(nil), do: "/"
  defp canonical_uri(""), do: "/"

  defp canonical_uri(path) do
    path
    |> String.split("/", trim: false)
    |> Enum.map_join("/", &(&1 |> decode_segment() |> uri_encode_segment()))
  end

  # A malformed escape (`%zz`) cannot be a path any client signed; keep the
  # segment as-is and let the signature comparison fail.
  defp decode_segment(seg) do
    URI.decode(seg)
  rescue
    ArgumentError -> seg
  end

  defp canonical_query_string(q, opts \\ [])
  defp canonical_query_string(nil, _opts), do: ""
  defp canonical_query_string("", _opts), do: ""

  defp canonical_query_string(q, opts) do
    q
    |> URI.decode_query()
    |> Map.drop(Keyword.get(opts, :exclude, []))
    |> canonical_query_params()
  end

  # AWS canonical query: percent-encode each key and value with the same
  # rules as a path segment, then sort by the *encoded* key.
  defp canonical_query_params(params) when is_map(params) do
    params
    |> Enum.map(fn {k, v} -> {uri_encode_segment(k), uri_encode_segment(v)} end)
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> "#{k}=#{v}" end)
  end

  # Per AWS: do NOT encode A-Z a-z 0-9 - _ . ~ ; everything else gets %XX.
  defp uri_encode_segment(s) when is_binary(s) do
    for <<b <- s>>, into: "" do
      cond do
        b in ?A..?Z -> <<b>>
        b in ?a..?z -> <<b>>
        b in ?0..?9 -> <<b>>
        b in [?-, ?_, ?., ?~] -> <<b>>
        true -> "%" <> (b |> Integer.to_string(16) |> String.pad_leading(2, "0") |> String.upcase())
      end
    end
  end

  defp derive_signing_key(secret, date, region, service) do
    :crypto.mac(:hmac, :sha256, "AWS4" <> secret, date)
    |> then(&:crypto.mac(:hmac, :sha256, &1, region))
    |> then(&:crypto.mac(:hmac, :sha256, &1, service))
    |> then(&:crypto.mac(:hmac, :sha256, &1, "aws4_request"))
  end

  defp hex_sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
