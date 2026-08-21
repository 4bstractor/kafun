defmodule Mix.Tasks.Kafun.AdminUser do
  @moduledoc """
  Manage admin-UI login accounts from the command line.

  Useful for the first account on a fresh deployment, and as the way back in
  when you have locked yourself out of the UI — it talks to the index
  directly and needs no session.

  ## Usage

      mix kafun.admin_user list
      mix kafun.admin_user create <username>
      mix kafun.admin_user passwd <username>
      mix kafun.admin_user delete <username>

  `create` and `passwd` prompt for the password twice without echoing it.
  Pass `--password` to supply it non-interactively — note that this puts the
  password in your shell history and in the process list, so prefer the
  prompt unless you are scripting.

  ## In a release

  There is no Mix in a release. Use the `rpc` command instead, which reaches
  the same functions in the running node:

      kafun rpc 'Kafun.Admin.Accounts.put_user("colin", "the-password")'
      kafun rpc 'Kafun.Admin.Accounts.list_users() |> Enum.map(& &1.username)'

  Or, on a *stopped* deployment, set `KAFUN_ADMIN_BOOTSTRAP_USER` and
  `KAFUN_ADMIN_BOOTSTRAP_PASSWORD` and start it — they seed the first
  account and are ignored once one exists.
  """

  use Mix.Task

  alias Kafun.Admin.Accounts

  @shortdoc "Create and manage admin UI login accounts"

  @flags [password: :string]

  @impl Mix.Task
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: @flags)

    Mix.Task.run("app.start")

    case args do
      ["list"] -> list()
      ["create", username] -> put(username, opts, "Created")
      ["passwd", username] -> put(username, opts, "Password changed for")
      ["delete", username] -> delete(username)
      _ -> Mix.raise(usage())
    end
  end

  defp list do
    case Accounts.list_users() do
      [] ->
        Mix.shell().info("No admin users. `mix kafun.admin_user create <username>` makes one.")

      users ->
        Mix.shell().info("username             last signed in")

        Enum.each(users, fn u ->
          Mix.shell().info(
            String.pad_trailing(u.username, 21) <> format_date(u.last_login_at)
          )
        end)
    end
  end

  defp put(username, opts, verb) do
    password = opts[:password] || prompt_password()

    case Accounts.put_user(username, password) do
      :ok ->
        Mix.shell().info("#{verb} #{username}.")

      {:error, {:password_too_short, n}} ->
        Mix.raise("Password must be at least #{n} characters.")

      {:error, :password_too_long} ->
        Mix.raise("Password is too long.")

      {:error, :invalid_username} ->
        Mix.raise(
          "Username must be 1–64 characters of letters, digits, dot, dash, underscore or @."
        )
    end
  end

  defp delete(username) do
    case Accounts.delete_user(username) do
      :ok ->
        Mix.shell().info("Deleted #{username}.")

      :not_found ->
        Mix.raise("No such user: #{username}")

      :last_user ->
        Mix.raise(
          "#{username} is the only admin user — deleting it would lock you out of the UI. " <>
            "Create another account first."
        )
    end
  end

  defp prompt_password do
    first = Mix.shell().prompt("Password: ") |> String.trim_trailing("\n")
    again = Mix.shell().prompt("Password (again): ") |> String.trim_trailing("\n")

    if first == again do
      first
    else
      Mix.raise("Passwords did not match.")
    end
  end

  defp format_date(nil), do: "never"

  defp format_date(unix) do
    unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")
  end

  defp usage do
    """
    Usage:
      mix kafun.admin_user list
      mix kafun.admin_user create <username> [--password PASSWORD]
      mix kafun.admin_user passwd <username> [--password PASSWORD]
      mix kafun.admin_user delete <username>
    """
  end
end
