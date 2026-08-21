defmodule Kafun.Admin.Router do
  use Phoenix.Router, helpers: false

  import Phoenix.Controller
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_root_layout, html: {Kafun.Admin.Layouts, :root}
  end

  # Everything past the login form. `Kafun.Admin.Auth` gates the HTTP
  # request; the matching `on_mount` in the `live_session` below gates the
  # websocket, which is a separate connection and would otherwise never see
  # this plug.
  pipeline :authenticated do
    plug Kafun.Admin.Auth
  end

  scope "/", Kafun.Admin do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    post "/logout", SessionController, :delete
  end

  scope "/", Kafun.Admin do
    pipe_through [:browser, :authenticated]

    live_session :admin, on_mount: {Kafun.Admin.Auth, :default} do
      live "/", BucketsLive, :index
      live "/buckets", BucketsLive, :index
      live "/uploads", UploadsLive, :index
      live "/status", StatusLive, :index
      live "/keys", KeysLive, :index
      live "/users", UsersLive, :index
      live "/buckets/:bucket", BucketLive, :index
      live "/buckets/:bucket/*key_parts", ObjectLive, :show
    end
  end
end
