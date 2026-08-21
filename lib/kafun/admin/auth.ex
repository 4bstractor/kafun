defmodule Kafun.Admin.Auth do
  @moduledoc """
  Session gate for the admin UI.

  A browser authenticates once at `/login` (see `Kafun.Admin.Accounts` for
  what counts as a valid credential) and is then carried by a signed session
  cookie. This replaced HTTP Basic auth, which browsers keep no durable
  handle on: there is no sign-out, no "stay signed in", and the credential
  has to be re-supplied often enough that operators end up keeping it in a
  text file to paste from — which is worse than the password itself.

  Two entry points, and both must exist:

  * `call/2` — the plug in the router's `:browser` pipeline. Gates the HTTP
    request that renders a page.
  * `on_mount/4` — the LiveView hook. Gates the *socket*, which is a
    separate connection that would otherwise be reachable without ever
    passing through the plug.

  ## Expiry

  The cookie is signed for a long window, but the session itself carries an
  `expires_at` that this module checks on every request. That is the real
  deadline and it is server-side: shortening `KAFUN_ADMIN_SESSION_DAYS`
  takes effect for every login after the change, and a cookie cannot outlive
  the timestamp sealed inside it. "Remember me" picks between the configured
  window and a single working day.

  ## Open mode

  When `Kafun.Admin.Accounts.auth_configured?/0` is false — no admin users,
  no `admin_ui` keys, no env password — the UI is open, which is the
  original trusted-LAN default and what a bare `docker run` gives you.
  Configuring any credential closes it. The `/users` page says so plainly
  when it applies.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  alias Kafun.Admin.Accounts

  @session_key :admin_session
  @short_session_seconds 12 * 60 * 60

  ## Plug

  def init(opts), do: opts

  def call(conn, _opts) do
    case current_session(get_session(conn, @session_key)) do
      {:ok, identity} ->
        assign(conn, :current_identity, identity)

      :none ->
        if Accounts.auth_configured?() do
          conn
          |> clear_admin_session()
          |> redirect(to: login_path(conn))
          |> halt()
        else
          # Open mode — no credential is configured, so there is nobody to be.
          assign(conn, :current_identity, nil)
        end
    end
  end

  ## LiveView

  @doc """
  `on_mount` hook for every LiveView behind the gate. Assigns
  `:current_identity` on success; redirects to `/login` otherwise.
  """
  def on_mount(:default, _params, session, socket) do
    case current_session(session[Atom.to_string(@session_key)] || session[@session_key]) do
      {:ok, identity} ->
        {:cont, Phoenix.Component.assign(socket, :current_identity, identity)}

      :none ->
        if Accounts.auth_configured?() do
          {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
        else
          {:cont, Phoenix.Component.assign(socket, :current_identity, nil)}
        end
    end
  end

  ## Session lifecycle

  @doc """
  Install a freshly authenticated identity. Renews the session id so a
  session fixed before login can't be reused after it.
  """
  @spec sign_in(Plug.Conn.t(), Accounts.identity(), keyword()) :: Plug.Conn.t()
  def sign_in(conn, identity, opts \\ []) do
    ttl =
      if Keyword.get(opts, :remember_me, false) do
        session_seconds()
      else
        min(@short_session_seconds, session_seconds())
      end

    conn
    |> configure_session(renew: true)
    |> put_session(@session_key, %{
      identity: identity,
      expires_at: System.system_time(:second) + ttl
    })
  end

  @spec sign_out(Plug.Conn.t()) :: Plug.Conn.t()
  def sign_out(conn), do: clear_admin_session(conn)

  defp clear_admin_session(conn) do
    conn
    |> delete_session(@session_key)
    |> configure_session(drop: true)
  end

  defp current_session(%{identity: identity, expires_at: expires_at})
       when is_map(identity) and is_integer(expires_at) do
    if System.system_time(:second) < expires_at, do: {:ok, identity}, else: :none
  end

  defp current_session(_), do: :none

  # Where to come back to after signing in. Only a local path is ever stored
  # — never anything the caller supplied as a full URL — so the login page
  # cannot be turned into an open redirect.
  defp login_path(%Plug.Conn{method: "GET"} = conn) do
    case conn.request_path <> query_suffix(conn) do
      target when target in ["/", "/login"] -> "/login"
      target -> "/login?" <> URI.encode_query(%{"return_to" => target})
    end
  end

  defp login_path(_conn), do: "/login"

  defp query_suffix(%Plug.Conn{query_string: q}) when q not in [nil, ""], do: "?" <> q
  defp query_suffix(_), do: ""

  defp session_seconds do
    days = Application.get_env(:kafun, :admin_session_days, 30)
    days * 24 * 60 * 60
  end
end
