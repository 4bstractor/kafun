defmodule Kafun.Admin.SessionController do
  @moduledoc """
  Sign-in and sign-out for the admin UI.

  Every rejection renders the same message. Distinguishing "no such user"
  from "wrong password" would turn this form into a way to enumerate
  usernames and access-key ids, and the timing is equalised in
  `Kafun.Admin.Accounts` for the same reason.
  """

  use Phoenix.Controller, formats: [:html], layouts: [html: Kafun.Admin.Layouts]

  import Plug.Conn

  alias Kafun.Admin.Accounts
  alias Kafun.Admin.Auth

  plug :put_root_layout, html: {Kafun.Admin.Layouts, :root}
  plug :put_layout, false
  # The login page renders inside the root layout but without the app chrome
  # — a nav bar you can't use yet is just noise.
  plug :assign_hide_nav

  defp assign_hide_nav(conn, _opts), do: assign(conn, :hide_nav, true)

  def new(conn, params) do
    if signed_in?(conn) do
      redirect(conn, to: "/")
    else
      render(conn, :new,
        return_to: safe_return_to(params["return_to"]),
        username: "",
        error: nil,
        notice: if(params["signed_out"], do: "You have been signed out."),
        auth_configured?: Accounts.auth_configured?()
      )
    end
  end

  def create(conn, params) do
    username = params["username"] || ""
    password = params["password"] || ""
    return_to = safe_return_to(params["return_to"])
    remember? = params["remember_me"] in ["true", "on", true]

    case Accounts.authenticate(username, password) do
      {:ok, identity} ->
        conn
        |> Auth.sign_in(identity, remember_me: remember?)
        |> redirect(to: return_to)

      :error ->
        conn
        |> put_status(:unauthorized)
        |> render(:new,
          return_to: return_to,
          username: username,
          error: "Those credentials were not accepted.",
          notice: nil,
          auth_configured?: Accounts.auth_configured?()
        )
    end
  end

  def delete(conn, _params) do
    conn
    |> Auth.sign_out()
    |> redirect(to: "/login?signed_out=1")
  end

  defp signed_in?(conn), do: get_session(conn, :admin_session) != nil

  # Only ever return a local path. Anything else — a full URL, a
  # protocol-relative `//evil.example`, a missing value — falls back to the
  # root, so the `return_to` parameter can't be used as an open redirect.
  defp safe_return_to("/" <> rest = path) when not is_nil(rest) do
    if String.starts_with?(path, "//"), do: "/", else: path
  end

  defp safe_return_to(_), do: "/"
end
