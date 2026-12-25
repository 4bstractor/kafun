import Config

config :logger, level: :warning
config :kafun, start_children?: false, auth_disabled?: true, folder_settle_seconds: 0
