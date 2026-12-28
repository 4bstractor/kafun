defmodule Kafun.Copies.Maker do
  @moduledoc """
  Makes smaller copies of images with libvips' `vipsthumbnail`, for
  `Kafun.Copies`.

  A separate program rather than a NIF: image decoders are where crashes and
  worse live, and this way a bad file costs one failed copy, not the server. It
  gets a time and memory limit, only formats we recognise by their first bytes,
  and libvips' untrusted loaders are off.

  The sizes are imouto's, so that its existing copies and ours match: a 240 px
  centre crop at quality 85, and at most 1600 px, never enlarged, at quality 88.

  A few run at once; the rest queue. Asking twice for the same copy makes it
  once.
  """

  use GenServer
  require Logger
  alias Kafun.{Copies, Index, Storage}

  @name __MODULE__
  @running 4
  @queue 500
  @seconds 30
  @memory_kb 2_097_152
  @retry_bad_after 600

  @args %{
    thumb: "--size 240x240 --smartcrop centre --output 'out.jpg[Q=85,strip]'",
    preview: "--size '1600x1600>' --output 'out.jpg[Q=88,strip]'"
  }

  @type job :: {String.t(), map(), :thumb | :preview}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: @name)

  def available?, do: System.find_executable(program()) != nil

  @doc "Make `{bucket, key}` from the image in `job`, and wait for it."
  @spec make(job(), {String.t(), String.t()}) :: :ok | {:error, term()}
  def make(job, target) do
    if Process.whereis(@name),
      do: GenServer.call(@name, {:make, job, target}, :infinity),
      else: {:error, :off}
  end

  defp program, do: Application.get_env(:kafun, :thumbnailer, "vipsthumbnail")
  defp root, do: Application.fetch_env!(:kafun, :root)
  # Beside the blobs so that the image can be hard-linked in; the leading dot
  # keeps it out of GC's walk and off the bucket names.
  defp workdir, do: Path.join(root(), ".renders")

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    File.rm_rf(workdir())
    {:ok, %{waiting: %{}, queue: :queue.new(), running: %{}, bad: %{}}}
  end

  @impl true
  def handle_call({:make, {_, image, _} = job, target}, from, state) do
    # Not a default of 0: monotonic time is usually negative.
    bad_until = state.bad[{target, image.etag}]

    cond do
      bad_until && bad_until > now() ->
        {:reply, {:error, :bad_image}, state}

      Map.has_key?(state.waiting, target) ->
        {:noreply, update_in(state.waiting[target], &[from | &1])}

      map_size(state.waiting) >= @queue ->
        {:reply, {:error, :busy}, state}

      true ->
        state = put_in(state.waiting[target], [from])
        {:noreply, run(%{state | queue: :queue.in({job, target}, state.queue)})}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{running: running} = state) when is_map_key(running, pid) do
    {{{_, image, kind}, {bucket, key} = target}, running} = Map.pop(running, pid)

    result =
      case reason do
        {:made, result} -> result
        other -> {:error, other}
      end

    if result != :ok,
      do: Logger.warning("kafun copies: no #{kind} for #{bucket}/#{key}: #{inspect(result, limit: 20, printable_limit: 300)}")

    {callers, waiting} = Map.pop(state.waiting, target)
    Enum.each(callers, &GenServer.reply(&1, result))

    # Don't grind on a broken image for every viewer. A stalled disk or a full
    # queue is not the image's fault, so only this error counts.
    bad =
      if match?({:error, {:bad_image, _}}, result),
        do: state.bad |> Map.reject(fn {_, t} -> t < now() end) |> Map.put({target, image.etag}, now() + @retry_bad_after),
        else: state.bad

    {:noreply, run(%{state | waiting: waiting, running: running, bad: bad})}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp run(state) do
    with true <- map_size(state.running) < @running,
         {{:value, {job, target} = work}, queue} <- :queue.out(state.queue) do
      pid = spawn_link(fn -> exit({:made, render(job, target)}) end)
      run(%{state | queue: queue, running: Map.put(state.running, pid, work)})
    else
      _ -> state
    end
  end

  defp now, do: System.monotonic_time(:second)

  ## One copy.

  defp render({source, image, kind}, {bucket, key}) do
    started = System.monotonic_time(:microsecond)
    dir = Path.join(workdir(), Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
    input = Path.join(dir, "in")

    try do
      # A hard link pins these bytes whatever happens to the image meanwhile,
      # and keeps its name, which can hold anything, off a command line.
      with :ok <- File.mkdir_p(dir),
           :ok <- :file.make_link(Storage.blob_path(root(), source, image.key), input),
           :ok <- recognised(input),
           :ok <- shrink(dir, kind),
           :ok <- unchanged(source, image),
           :ok <- free(bucket, key) do
        {:ok, size, etag} = Storage.import_file(root(), bucket, key, Path.join(dir, "out.jpg"))

        :ok =
          Index.put(bucket, key, size, etag, "image/jpeg", System.system_time(:second), Copies.source_meta(image.etag))

        duration = System.monotonic_time(:microsecond) - started
        :telemetry.execute([:kafun, :copy_made, :stop], %{size: size, duration: duration}, %{bucket: bucket, key: key, kind: kind})
        :ok
      end
    after
      File.rm_rf(dir)
    end
  end

  # By content: a file called .png can be anything, and libvips would guess.
  defp recognised(path) do
    {:ok, head} = File.open(path, [:read, :binary], &IO.binread(&1, 12))

    case head do
      <<0x89, "PNG\r\n", 0x1A, "\n", _::binary>> -> :ok
      <<0xFF, 0xD8, 0xFF, _::binary>> -> :ok
      <<"GIF8", _::binary>> -> :ok
      <<"RIFF", _::binary-size(4), "WEBP">> -> :ok
      _ -> {:error, {:bad_image, "not a PNG, JPEG, GIF or WebP file"}}
    end
  end

  # Every part of this command line is ours.
  defp shrink(dir, kind) do
    script =
      "ulimit -v #{@memory_kb}; exec nice -n 10 timeout #{@seconds} '#{program()}' in #{Map.fetch!(@args, kind)}"

    env = [{"VIPS_BLOCK_UNTRUSTED", "1"}, {"VIPS_CONCURRENCY", "1"}]

    case System.cmd("sh", ["-c", script], cd: dir, env: env, stderr_to_stdout: true) do
      {_, 0} -> if File.exists?(Path.join(dir, "out.jpg")), do: :ok, else: {:error, :no_output}
      # Killed, by the time limit or otherwise: says nothing about the image.
      {_, code} when code in [124, 126, 127] or code >= 128 and code != 255 -> {:error, {:exit, code}}
      {output, _} -> {:error, {:bad_image, String.slice(output, 0, 300)}}
    end
  end

  # Deleted or replaced while we worked: this copy would be of the old one.
  defp unchanged(source, %{key: key, etag: etag}) do
    case Index.get_after_writes(source, key) do
      {:ok, %{etag: ^etag}} -> :ok
      _ -> {:error, :changed}
    end
  end

  defp free(bucket, key) do
    case Index.get_after_writes(bucket, key) do
      :not_found -> :ok
      {:ok, there} -> if Copies.replaceable?(there), do: :ok, else: {:error, :occupied}
    end
  end
end
