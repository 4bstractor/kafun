defmodule Kafun.Admin.SessionHTML do
  @moduledoc "Templates for `Kafun.Admin.SessionController`."

  use Phoenix.Component

  import Phoenix.Controller, only: [get_csrf_token: 0]

  embed_templates "session_html/*"
end
