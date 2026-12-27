defmodule Kafun.GC do
  @moduledoc """
  Janitor, on two schedules.

  Every `:interval_ms`, two cheap passes:

    1. **Abandoned uploads.** Any `uploads` row older than `:abandon_after`
       seconds is aborted (parts removed, rows deleted). Catches multipart
       uploads that the client never finished and never explicitly aborted.
    2. **Orphan part dirs.** Subdirs of `<root>/.uploads/` that have **no**
       matching `uploads` row, left by a crash.

  Once a day at `:sweep_at` (UTC), the full walk of the blob tree for files
  with no `objects` row and for empty folders: see `Kafun.GC.Sweep`. It reads
  every directory, so it runs in its own process and takes its time.

  `:blob_grace_seconds` keeps all of it away from uploads in progress.

  `KAFUN_GC_INTERVAL_SEC=0` turns both schedules off, `KAFUN_GC_SWEEP_AT=off`
  only the sweep. `run_now/1` works regardless.
  """

  use GenServer
  require Logger
  alias Kafun.{Index, Multipart}
  alias Kafun.GC.Sweep

  @name __MODULE__

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: @name)

  @doc """
  Run every pass now, wait, and return the counters. Joins a sweep already in
  progress. `force: true` overrides the sweep's refusal to delete suspiciously
  many files.
  """
  @spec run_now(keyword()) :: map()
  def run_now(opts \\ []), do: GenServer.call(@name, {:run_now, opts}, :infinity)

  @doc "Like `run_now/1`, without waiting."
  def start_now, do: GenServer.cast(@name, :start_now)

  @doc "What a sweep would delete, without deleting anything. Runs in the caller."
  @spec dry_run() :: Sweep.result()
  def dry_run do
    %{root: root, blob_grace: grace} = GenServer.call(@name, :config)
    Sweep.run(root, System.system_time(:second) - grace, dry_run: true)
  end

  @doc """
  For the admin UI's status page. `:last_result` holds the newest counters from
  each pass, and is nil until something has run this boot.
  """
  @spec status() :: %{
          interval_ms: non_neg_integer(),
          last_result: map() | nil,
          last_run_at: integer() | nil,
          next_tick_at: integer() | nil,
          last_sweep_at: integer() | nil,
          next_sweep_at: integer() | nil,
          sweeping?: boolean()
        }
  def status, do: GenServer.call(@name, :status)

  @doc """
  Run `fun` while GC deletes nothing from the blob tree, waiting for a deletion
  in progress to end. For work that briefly has blobs with no row
  (`Kafun.FolderJob`). What a sweep would have deleted meanwhile, it leaves for
  the next one. The lock dies with its holder.
  """
  @spec exclusively((-> result)) :: result when result: var
  def exclusively(fun), do: :global.trans({@name, self()}, fun, [node()])

  @doc false
  # `exclusively/1`, or `:aborted` at once if someone else holds the lock.
  def if_free(fun), do: :global.trans({@name, self()}, fun, [node()], 0)

  @impl true
  def init(opts) do
    # The sweep is linked, so that it stops when we do.
    Process.flag(:trap_exit, true)
    interval_ms = Keyword.fetch!(opts, :interval_ms)

    state = %{
      interval_ms: interval_ms,
      sweep_at: if(interval_ms > 0, do: Keyword.get(opts, :sweep_at)),
      abandon_after: Keyword.fetch!(opts, :abandon_after_seconds),
      blob_grace: Keyword.fetch!(opts, :blob_grace_seconds),
      root: Keyword.fetch!(opts, :root),
      last_result: nil,
      last_run_at: nil,
      next_tick_at: nil,
      last_sweep_at: nil,
      next_sweep_at: nil,
      sweep: nil,
      waiting: []
    }

    {:ok, state |> schedule_tick() |> schedule_sweep()}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, state |> quick_passes() |> schedule_tick()}

  def handle_info(:sweep, state), do: {:noreply, state |> start_sweep([]) |> schedule_sweep()}

  def handle_info({:swept, pid, result}, %{sweep: pid} = state) do
    state = %{
      state
      | sweep: nil,
        last_sweep_at: System.system_time(:second),
        last_result: Map.merge(state.last_result || %{}, result)
    }

    Enum.each(state.waiting, &GenServer.reply(&1, state.last_result))
    {:noreply, %{state | waiting: []}}
  end

  # Whoever is waiting gets the counters as they stand, not a crash.
  def handle_info({:EXIT, pid, reason}, %{sweep: pid} = state) do
    Logger.error("kafun gc: sweep crashed: #{inspect(reason)}")
    Enum.each(state.waiting, &GenServer.reply(&1, state.last_result))
    {:noreply, %{state | sweep: nil, waiting: []}}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def handle_call({:run_now, opts}, from, state) do
    state = state |> quick_passes() |> start_sweep(opts)
    {:noreply, %{state | waiting: [from | state.waiting]}}
  end

  def handle_call(:status, _from, state) do
    keys = [:interval_ms, :last_result, :last_run_at, :next_tick_at, :last_sweep_at, :next_sweep_at]
    {:reply, state |> Map.take(keys) |> Map.put(:sweeping?, state.sweep != nil), state}
  end

  def handle_call(:config, _from, state), do: {:reply, Map.take(state, [:root, :blob_grace]), state}

  @impl true
  def handle_cast(:start_now, state), do: {:noreply, state |> quick_passes() |> start_sweep([])}

  ## Schedules.

  defp schedule_tick(%{interval_ms: 0} = state), do: state

  defp schedule_tick(%{interval_ms: ms} = state) do
    Process.send_after(self(), :tick, ms)
    %{state | next_tick_at: System.system_time(:second) + div(ms, 1000)}
  end

  defp schedule_sweep(%{sweep_at: nil} = state), do: state

  defp schedule_sweep(state) do
    now = System.system_time(:second)
    at = next_sweep(now, state.sweep_at)
    Process.send_after(self(), :sweep, (at - now) * 1000)
    %{state | next_sweep_at: at}
  end

  @doc false
  # The next `{hour, minute}` UTC. Never within a minute, so that a timer firing
  # a moment early doesn't run it twice.
  def next_sweep(now, {hour, minute}) do
    today = now - Integer.mod(now, 86_400) + hour * 3600 + minute * 60
    if today > now + 60, do: today, else: today + 86_400
  end

  @doc "Parse `KAFUN_GC_SWEEP_AT`: `HH:MM`, or `off`."
  @spec parse_sweep_at(String.t()) :: {0..23, 0..59} | nil
  def parse_sweep_at("off"), do: nil

  def parse_sweep_at(text) do
    case Time.from_iso8601(text <> ":00") do
      {:ok, t} -> {t.hour, t.minute}
      _ -> raise ArgumentError, "KAFUN_GC_SWEEP_AT must be HH:MM (UTC) or off, got: #{inspect(text)}"
    end
  end

  ## The passes.

  defp start_sweep(%{sweep: pid} = state, _opts) when is_pid(pid), do: state

  defp start_sweep(state, opts) do
    server = self()
    cutoff = System.system_time(:second) - state.blob_grace

    pid =
      spawn_link(fn ->
        started = System.monotonic_time(:microsecond)
        result = Sweep.run(state.root, cutoff, opts)
        duration = System.monotonic_time(:microsecond) - started

        measurements =
          result
          |> Map.take([:files, :orphan_blobs, :empty_dirs, :unknown, :refused])
          |> Map.put(:duration, duration)

        :telemetry.execute([:kafun, :gc, :sweep], measurements, %{})

        Logger.info(
          "kafun gc sweep: files=#{result.files} orphan_blobs=#{result.orphan_blobs} " <>
            "empty_dirs=#{result.empty_dirs} unknown=#{result.unknown} " <>
            "refused=#{result.refused} duration_us=#{duration}"
        )

        send(server, {:swept, self(), measurements |> Map.delete(:duration) |> Map.put(:sweep_us, duration)})
      end)

    %{state | sweep: pid}
  end

  defp quick_passes(state) do
    started = System.monotonic_time(:microsecond)
    abandoned = sweep_abandoned_uploads(state.root, System.system_time(:second) - state.abandon_after)
    orphan_dirs = sweep_orphan_part_dirs(state.root)
    duration = System.monotonic_time(:microsecond) - started

    :telemetry.execute(
      [:kafun, :gc, :run],
      %{abandoned_uploads: abandoned, orphan_dirs: orphan_dirs, duration: duration},
      %{}
    )

    Logger.info("kafun gc: abandoned=#{abandoned} orphan_dirs=#{orphan_dirs} duration_us=#{duration}")

    result = %{abandoned: abandoned, orphans: orphan_dirs, duration_us: duration}

    %{
      state
      | last_result: Map.merge(state.last_result || %{}, result),
        last_run_at: System.system_time(:second)
    }
  end

  defp sweep_abandoned_uploads(root, cutoff) do
    cutoff
    |> Index.list_abandoned_uploads()
    |> Enum.reduce(0, fn id, n ->
      case Multipart.abort(root, id) do
        :ok -> n + 1
        {:error, _} -> n
      end
    end)
  end

  defp sweep_orphan_part_dirs(root) do
    dir = Path.join(root, ".uploads")

    case File.ls(dir) do
      {:ok, ids} ->
        Enum.reduce(ids, 0, fn id, n ->
          path = Path.join(dir, id)

          if File.dir?(path) and Index.get_upload_after_writes(id) == :not_found do
            _ = File.rm_rf(path)
            n + 1
          else
            n
          end
        end)

      {:error, _} ->
        0
    end
  end
end
