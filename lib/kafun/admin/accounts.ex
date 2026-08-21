defmodule Kafun.Admin.Accounts do
  @moduledoc """
  Admin-UI accounts: password hashing, and the one place that decides
  whether a submitted `username` / `password` pair is allowed in.

  ## Three credential sources

  `authenticate/2` tries them in order and returns an *identity* describing
  which one matched:

  1. `:user` — a row in `admin_users`. The normal path. Created on the
     `/users` page, by `mix kafun.admin_user`, or from the environment on
     first boot.
  2. `:access_key` — an active access key with the `admin_ui` flag and a
     non-empty secret, submitted as `<key id>` / `<secret>`. The credential
     model that predates admin users. It still works so that a deployment
     locked to a flagged key survives the upgrade to password login; create
     a real user and unflag the key at your leisure.
  3. `:env` — the `KAFUN_ADMIN_USER` / `KAFUN_ADMIN_PASSWORD` pair. The
     bootstrap door: something has to let you in before the first user
     exists.

  ## Hashing

  PBKDF2-HMAC-SHA512, #{600_000} iterations, 16 random bytes of salt, 64-byte
  derived key — via OTP's `:crypto.pbkdf2_hmac/5`, so there is no NIF to
  compile and nothing here implements a primitive. Stored as a single
  self-describing string:

      pbkdf2-sha512$600000$<base64 salt>$<base64 hash>

  The iteration count travels with the hash, so raising `@iterations` later
  does not invalidate existing passwords — old hashes keep verifying at the
  count they were written with, and are rewritten at the new cost the next
  time that password is set.

  Comparisons go through `Plug.Crypto.secure_compare/2`. A login attempt for
  a username that doesn't exist still pays the full hashing cost, so response
  time doesn't reveal which usernames are real.
  """

  require Logger

  alias Kafun.Index

  @digest :sha512
  @iterations 600_000
  @salt_bytes 16
  @derived_bytes 64
  @prefix "pbkdf2-sha512"

  @min_password_length 8
  @max_password_length 1024

  @type identity :: %{kind: :user | :access_key | :env, name: String.t()}

  ## Hashing

  @doc "Hash a password for storage. Returns the encoded `pbkdf2-sha512$…` string."
  @spec hash_password(String.t()) :: String.t()
  def hash_password(password) when is_binary(password) do
    salt = :crypto.strong_rand_bytes(@salt_bytes)
    derived = :crypto.pbkdf2_hmac(@digest, password, salt, @iterations, @derived_bytes)

    Enum.join(
      [@prefix, @iterations, Base.encode64(salt), Base.encode64(derived)],
      "$"
    )
  end

  @doc """
  Check `password` against a stored hash. False for any malformed or
  unrecognised hash string rather than raising — a corrupt row must fail
  closed, not crash the login page.
  """
  @spec verify_password(String.t(), String.t()) :: boolean()
  def verify_password(password, stored) when is_binary(password) and is_binary(stored) do
    with [@prefix, iters, salt_b64, hash_b64] <- String.split(stored, "$"),
         {iterations, ""} when iterations > 0 <- Integer.parse(iters),
         {:ok, salt} <- Base.decode64(salt_b64),
         {:ok, expected} <- Base.decode64(hash_b64) do
      @digest
      |> :crypto.pbkdf2_hmac(password, salt, iterations, byte_size(expected))
      |> Plug.Crypto.secure_compare(expected)
    else
      _ -> false
    end
  end

  def verify_password(_, _), do: false

  ## Accounts

  @doc """
  Create a user, or replace an existing user's password.

  Returns `{:error, {:password_too_short, n}}` / `{:error, :password_too_long}`
  / `{:error, :invalid_username}` rather than storing something unusable.
  """
  @spec put_user(String.t(), String.t()) :: :ok | {:error, term()}
  def put_user(username, password) do
    with {:ok, username} <- validate_username(username),
         :ok <- validate_password(password) do
      Index.put_admin_user(username, hash_password(password))
    end
  end

  @spec delete_user(String.t()) :: :ok | :not_found | :last_user
  def delete_user(username), do: Index.delete_admin_user(username)

  @spec list_users() :: [Index.admin_user_record()]
  def list_users, do: Index.list_admin_users()

  @doc "Minimum password length this build enforces. Rendered on the /users form."
  @spec min_password_length() :: pos_integer()
  def min_password_length, do: @min_password_length

  defp validate_username(username) when is_binary(username) do
    trimmed = String.trim(username)

    if String.match?(trimmed, ~r/^[a-zA-Z0-9._@-]{1,64}$/) do
      {:ok, trimmed}
    else
      {:error, :invalid_username}
    end
  end

  defp validate_username(_), do: {:error, :invalid_username}

  defp validate_password(password) when is_binary(password) do
    cond do
      String.length(password) < @min_password_length ->
        {:error, {:password_too_short, @min_password_length}}

      byte_size(password) > @max_password_length ->
        {:error, :password_too_long}

      true ->
        :ok
    end
  end

  defp validate_password(_), do: {:error, {:password_too_short, @min_password_length}}

  ## Authentication

  @doc """
  Resolve a submitted credential pair to an identity, or `:error`.

  Never says *why* it failed — the login page shows one message for every
  rejection so it can't be used to enumerate usernames or key ids.
  """
  @spec authenticate(String.t(), String.t()) :: {:ok, identity()} | :error
  def authenticate(username, password)
      when is_binary(username) and is_binary(password) do
    cond do
      password == "" ->
        :error

      user = match_user(username, password) ->
        {:ok, user}

      identity = match_access_key(username, password) ->
        {:ok, identity}

      identity = match_env(username, password) ->
        {:ok, identity}

      true ->
        :error
    end
  end

  def authenticate(_, _), do: :error

  defp match_user(username, password) do
    if index_up?() do
      case Index.get_admin_user(username) do
        {:ok, %{password_hash: hash}} ->
          if verify_password(password, hash) do
            Index.touch_admin_user_login(username)
            %{kind: :user, name: username}
          end

        :not_found ->
          # Spend the same time we would have on a real hash, so a missing
          # username is indistinguishable from a wrong password.
          verify_password(password, decoy_hash())
          nil
      end
    end
  end

  # A fixed, valid hash of a value nobody can submit — exists purely to give
  # the not-found branch the same cost as the found one.
  defp decoy_hash do
    case :persistent_term.get({__MODULE__, :decoy}, nil) do
      nil ->
        hash = hash_password(Base.encode64(:crypto.strong_rand_bytes(32)))
        :persistent_term.put({__MODULE__, :decoy}, hash)
        hash

      hash ->
        hash
    end
  end

  defp match_access_key(id, secret) do
    if index_up?() do
      case Index.get_access_key(id) do
        {:ok, %{status: :active, admin_ui: true, secret: stored}} when stored != "" ->
          if Plug.Crypto.secure_compare(secret, stored) do
            Index.touch_access_key_last_used(id)
            %{kind: :access_key, name: id}
          end

        _ ->
          nil
      end
    end
  end

  defp match_env(username, password) do
    env_password = Application.get_env(:kafun, :admin_password)

    if env_password not in [nil, ""] do
      env_user = Application.get_env(:kafun, :admin_user, "admin")

      if Plug.Crypto.secure_compare(username, env_user) and
           Plug.Crypto.secure_compare(password, env_password) do
        %{kind: :env, name: env_user}
      end
    end
  end

  ## Configuration state

  @doc """
  True when *some* credential can get you in. When false the admin UI is
  open to anyone who can reach the port — the original trusted-LAN default,
  kept so a fresh `docker run` with no env still shows you something.

  Configuring any of the three sources closes it.
  """
  @spec auth_configured?() :: boolean()
  def auth_configured? do
    env_configured?() or (index_up?() and (Index.count_admin_users() > 0 or Index.admin_ui_keys?()))
  end

  defp env_configured? do
    Application.get_env(:kafun, :admin_password) not in [nil, ""]
  end

  # Bare-plug tests and the release's `rpc` shell run without the Index.
  defp index_up?, do: Process.whereis(Kafun.Index) != nil

  ## Boot-time bootstrap

  @doc """
  Seed the first admin user from `KAFUN_ADMIN_BOOTSTRAP_USER` /
  `KAFUN_ADMIN_BOOTSTRAP_PASSWORD` when no user exists yet. Called from
  `Kafun.Application.start/2`.

  Deliberately only runs when `admin_users` is empty: the env vars are a way
  to get the *first* account into a fresh deployment (a compose file, an
  ansible role), not a way to pin a password forever. Once the account
  exists, changing it is the `/users` page's job and the env vars are inert
  — so leaving them in your compose file does not silently reset the
  password you set in the UI.
  """
  @spec bootstrap_from_env() :: :ok
  def bootstrap_from_env do
    user = System.get_env("KAFUN_ADMIN_BOOTSTRAP_USER")
    password = System.get_env("KAFUN_ADMIN_BOOTSTRAP_PASSWORD")

    cond do
      user in [nil, ""] or password in [nil, ""] ->
        :ok

      Index.count_admin_users() > 0 ->
        Logger.debug("kafun admin: bootstrap user skipped, an admin user already exists")
        :ok

      true ->
        case put_user(user, password) do
          :ok ->
            Logger.info("kafun admin: bootstrapped admin user #{inspect(user)} from env")

          {:error, reason} ->
            Logger.error(
              "kafun admin: could not bootstrap admin user from env: #{inspect(reason)}"
            )
        end

        :ok
    end
  end
end
