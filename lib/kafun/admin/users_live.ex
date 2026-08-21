defmodule Kafun.Admin.UsersLive do
  @moduledoc """
  Admin-UI user administration: create accounts, change passwords, remove
  accounts.

  These are login accounts for this dashboard and nothing else. They carry
  no grants and cannot sign an S3 request — for that you want an access key
  on the Keys page. The two are kept apart on purpose: a person's password
  should not double as a machine credential that ends up in a config file.

  The last remaining account cannot be deleted; that is how an operator
  locks themselves out. `Kafun.Index.delete_admin_user/1` enforces it.
  """

  use Phoenix.LiveView

  use Phoenix.VerifiedRoutes,
    endpoint: Kafun.Admin.Endpoint,
    router: Kafun.Admin.Router,
    statics: ~w(assets favicon.ico favicon.png)

  alias Kafun.Admin.Accounts
  alias Kafun.Index

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, users: load_users(), changing_password: nil, notice: nil) |> load_state()}
  end

  @impl true
  def handle_event("create", %{"username" => username, "password" => password}, socket) do
    case Accounts.put_user(username, password) do
      :ok ->
        {:noreply,
         socket
         |> assign(users: load_users(), notice: {:info, "created #{String.trim(username)}"})
         |> load_state()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: {:error, describe(reason)})}
    end
  end

  def handle_event("change_password", %{"username" => username}, socket) do
    {:noreply, assign(socket, changing_password: username, notice: nil)}
  end

  def handle_event("cancel_change", _params, socket) do
    {:noreply, assign(socket, changing_password: nil)}
  end

  def handle_event("save_password", %{"username" => username, "password" => password}, socket) do
    case Accounts.put_user(username, password) do
      :ok ->
        {:noreply,
         assign(socket,
           users: load_users(),
           changing_password: nil,
           notice:
             {:info,
              "password changed for #{username} — existing sessions stay signed in until they expire"}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, notice: {:error, describe(reason)})}
    end
  end

  def handle_event("delete", %{"username" => username}, socket) do
    case Accounts.delete_user(username) do
      :ok ->
        {:noreply,
         socket
         |> assign(users: load_users(), notice: {:info, "deleted #{username}"})
         |> load_state()}

      :last_user ->
        {:noreply,
         assign(socket,
           notice:
             {:error,
              "#{username} is the only admin user — deleting it would lock you out. Create another first."}
         )}

      :not_found ->
        {:noreply, assign(socket, notice: {:error, "no such user"})}
    end
  end

  defp load_users, do: Accounts.list_users()

  defp load_state(socket) do
    assign(socket,
      auth_configured?: Accounts.auth_configured?(),
      admin_ui_keys?: Index.admin_ui_keys?(),
      env_password?: Application.get_env(:kafun, :admin_password) not in [nil, ""],
      min_password_length: Accounts.min_password_length()
    )
  end

  defp describe({:password_too_short, n}), do: "password must be at least #{n} characters"
  defp describe(:password_too_long), do: "password is too long"

  defp describe(:invalid_username),
    do: "username must be 1–64 characters of letters, digits, dot, dash, underscore or @"

  defp describe(other), do: inspect(other)

  defp format_date(nil), do: "—"

  defp format_date(unix) do
    unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <h1>Admin users</h1>

    <%= if @notice do %>
      <div class={"flash flash-#{elem(@notice, 0)}"}>{elem(@notice, 1)}</div>
    <% end %>

    <%= if not @auth_configured? do %>
      <div class="flash flash-error">
        The admin UI is currently <strong>open</strong> — anyone who can reach
        this port can use it. Create a user below to require a login.
      </div>
    <% end %>

    <h2>Add a user</h2>
    <form phx-submit="create" class="row" style="margin-bottom: 1.5rem;">
      <input type="text" name="username" placeholder="username" autocomplete="off"
             style="max-width: 220px;" required />
      <input type="password" name="password" placeholder={"password (#{@min_password_length}+ characters)"}
             autocomplete="new-password" style="max-width: 280px;" required />
      <button type="submit" class="btn btn-primary">Create user</button>
    </form>

    <%= if @users == [] do %>
      <div class="empty">No admin users yet.</div>
    <% else %>
      <table>
        <thead>
          <tr>
            <th>Username</th>
            <th>Created</th>
            <th>Last signed in</th>
            <th></th>
          </tr>
        </thead>
        <tbody>
          <%= for user <- @users do %>
            <tr>
              <td>
                <code>{user.username}</code>
                <span :if={@current_identity && @current_identity.kind == :user &&
                           @current_identity.name == user.username} class="pill">you</span>
              </td>
              <td>{format_date(user.created_at)}</td>
              <td>{format_date(user.last_login_at)}</td>
              <td>
                <%= if @changing_password == user.username do %>
                  <form phx-submit="save_password" class="row">
                    <input type="hidden" name="username" value={user.username} />
                    <input type="password" name="password" placeholder="new password"
                           autocomplete="new-password" autofocus style="max-width: 260px;" required />
                    <button type="submit" class="btn btn-primary">Save</button>
                    <button type="button" class="btn" phx-click="cancel_change">Cancel</button>
                  </form>
                <% else %>
                  <button class="btn" phx-click="change_password" phx-value-username={user.username}>
                    Change password
                  </button>
                  <button class="btn btn-danger" phx-click="delete" phx-value-username={user.username}
                          data-confirm={"Delete #{user.username}? Any browser signed in as this user keeps its session until it expires."}>
                    Delete
                  </button>
                <% end %>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    <% end %>

    <h2>Other ways in</h2>
    <p style="color: #8b949e; font-size: 0.9rem; max-width: 62ch;">
      Two older credential paths still work at the same login form, and both
      count as "configured" for the purpose of locking the UI:
    </p>
    <ul style="color: #8b949e; font-size: 0.9rem; max-width: 62ch;">
      <li>
        <strong>Access keys flagged for admin use</strong> — sign in with the
        key id as the username and its secret as the password.
        {if @admin_ui_keys?,
          do: "At least one key is flagged right now.",
          else: "No key is flagged right now."}
        Manage the flag on the <.link navigate={~p"/keys"}>Keys</.link> page.
      </li>
      <li>
        <strong><code>KAFUN_ADMIN_USER</code> / <code>KAFUN_ADMIN_PASSWORD</code></strong> —
        the environment bootstrap pair.
        {if @env_password?,
          do: "Set in this deployment's environment.",
          else: "Not set in this deployment's environment."}
      </li>
    </ul>
    <p style="color: #8b949e; font-size: 0.9rem; max-width: 62ch;">
      Once you have a user here, both are safe to retire — unflag the key and
      drop the env pair, and this page becomes the only way in.
    </p>
    """
  end
end
