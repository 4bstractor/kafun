defmodule Kafun.Application do
  @moduledoc false
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    children =
      if Application.get_env(:kafun, :start_children?, true) do
        root = Application.fetch_env!(:kafun, :root)
        db_path = Application.fetch_env!(:kafun, :db_path)
        host = Application.fetch_env!(:kafun, :host)
        port = Application.fetch_env!(:kafun, :port)

        gc_interval_ms = Application.fetch_env!(:kafun, :gc_interval_ms)
        gc_abandon_after = Application.fetch_env!(:kafun, :gc_abandon_after_seconds)
        gc_blob_grace = Application.fetch_env!(:kafun, :gc_blob_grace_seconds)

        File.mkdir_p!(root)
        Logger.info("kafun starting: root=#{root} db=#{db_path} bind=#{host}:#{port}")

        [
          {Phoenix.PubSub, name: Kafun.PubSub},
          {Kafun.Index, db_path: db_path},
          {Kafun.GC,
           root: root,
           interval_ms: gc_interval_ms,
           sweep_at: Kafun.GC.parse_sweep_at(Application.fetch_env!(:kafun, :gc_sweep_at)),
           abandon_after_seconds: gc_abandon_after,
           blob_grace_seconds: gc_blob_grace},
          Kafun.FolderJob,
          Kafun.Copies.Maker,
          {Bandit, plug: Kafun.Router, port: port, ip: parse_ip(host)},
          Kafun.Admin.Endpoint
        ]
      else
        []
      end

    result = Supervisor.start_link(children, strategy: :one_for_one, name: Kafun.Supervisor)

    if Application.get_env(:kafun, :start_children?, true) do
      warn_if_auth_disabled()
      bootstrap_buckets()
      bootstrap_env_keys()
      Kafun.Admin.Accounts.bootstrap_from_env()
      encrypt_secrets_at_rest()
    end

    result
  end

  # `KAFUN_AUTH_DISABLED=true` makes the S3 surface accept every request
  # without checking anything. It is a recovery valve — locked out of the
  # admin UI, a rotation gone wrong — and the failure mode is leaving it on
  # afterwards, because nothing about a working deployment looks different.
  # So say so on every boot, in the log the operator actually reads.
  defp warn_if_auth_disabled do
    if Kafun.Auth.auth_disabled?() do
      Logger.warning(
        "kafun: KAFUN_AUTH_DISABLED is set — the S3 surface is accepting EVERY request " <>
          "unauthenticated, ignoring access keys, grants and public-read settings. " <>
          "This is a recovery switch; unset it when you are done."
      )
    end
  end

  # When KAFUN_MASTER_KEY is set, sweep any plaintext secrets into the
  # encrypted-at-rest format. Idempotent; no-op when the vault is disabled.
  # Always log vault status when enabled — keys created post-vault encrypt
  # silently, so without this line a healthy vault boot looks like nothing
  # happened (empty env-bootstrap secrets are deliberately never encrypted).
  defp encrypt_secrets_at_rest do
    if Kafun.Vault.enabled?() do
      case Kafun.Index.encrypt_plaintext_secrets() do
        0 -> :ok
        n -> Logger.info("kafun vault: encrypted #{n} plaintext access-key secret(s) at rest")
      end

      Logger.info("kafun vault: enabled — access-key secrets are encrypted at rest")
    else
      :ok
    end
  end

  # Seed access keys from `KAFUN_KEYS` on first boot, so a fresh deployment
  # has a working S3 credential without anyone opening the admin UI.
  # Idempotent: an id already in the table is left completely alone, because
  # the operator may since have rotated its secret or narrowed its grants.
  #
  # Entries are `id:secret`. A bare id is refused — it used to create a key
  # with an empty secret, which skipped signature verification entirely and
  # therefore made the id itself the credential. That bypass is gone (see
  # `Kafun.Auth`), so a bare id would now produce a key that cannot
  # authenticate at all; failing loudly at boot beats handing the operator a
  # credential that silently 403s.
  @doc false
  # Public only so it can be exercised directly in tests; `start/2` is the
  # sole production caller.
  def bootstrap_env_keys do
    entries = Application.get_env(:kafun, :bootstrap_keys, [])

    {valid, invalid} =
      entries
      |> Enum.map(&String.trim/1)
      # Blank entries come from a trailing comma, which is a typo rather than
      # a malformed credential. Nothing to report.
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&parse_bootstrap_key/1)
      |> Enum.split_with(&match?({:ok, _, _}, &1))

    Enum.each(invalid, fn {:error, entry} ->
      Logger.error(
        "kafun bootstrap: ignoring malformed KAFUN_KEYS entry #{inspect(entry)} — " <>
          "expected `id:secret`. A bare access key id is no longer accepted; " <>
          "it would create a key with no secret, which cannot authenticate."
      )
    end)

    if valid != [] do
      Logger.info("kafun bootstrap: ensuring #{length(valid)} env-key access record(s)")

      Enum.each(valid, fn {:ok, id, secret} ->
        case Kafun.Index.get_access_key(id) do
          :not_found ->
            :ok = Kafun.Index.create_access_key(id, secret, "env-bootstrap (KAFUN_KEYS)")
            :ok = Kafun.Index.upsert_grant(id, "*", :admin)

          {:ok, _} ->
            :ok
        end
      end)
    end

    :ok
  end

  defp parse_bootstrap_key(entry) do
    case String.split(entry, ":", parts: 2) do
      [id, secret] when id != "" and secret != "" -> {:ok, id, secret}
      _ -> {:error, entry}
    end
  end

  # Pre-create the buckets listed in `KAFUN_BOOTSTRAP_BUCKETS` so a fresh
  # deployment doesn't have to PUT each one with curl before clients can
  # push. Idempotent — `ensure_bucket/1` is `INSERT OR IGNORE`, and
  # `mkdir_p` is happy with an existing dir. Invalid bucket names are
  # logged and skipped rather than crashing the boot.
  defp bootstrap_buckets do
    root = Application.fetch_env!(:kafun, :root)

    case Application.get_env(:kafun, :bootstrap_buckets, []) do
      [] ->
        :ok

      names ->
        Logger.info("kafun bootstrap: ensuring #{length(names)} bucket(s)")

        Enum.each(names, fn name ->
          if Kafun.Storage.valid_bucket?(name) do
            :ok = Kafun.Index.ensure_bucket(name)
            File.mkdir_p!(Path.join(root, name))
          else
            Logger.warning("kafun bootstrap: skipping invalid bucket name #{inspect(name)}")
          end
        end)
    end
  end

  defp parse_ip("0.0.0.0"), do: {0, 0, 0, 0}
  defp parse_ip("127.0.0.1"), do: {127, 0, 0, 1}
  defp parse_ip("::"), do: {0, 0, 0, 0, 0, 0, 0, 0}

  defp parse_ip(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> ip
      {:error, _} -> raise "invalid KAFUN_HOST: #{host}"
    end
  end
end
