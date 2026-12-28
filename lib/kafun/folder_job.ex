defmodule Kafun.FolderJob do
  @moduledoc """
  Rename, move or delete a whole folder (every key under a prefix) in the
  background, one job at a time. Backs the admin UI; S3 has no such call.

  Plan first (`plan_move/3`, `plan_delete/2`), show the operator what it
  covers, then `start/1` that same plan. The job touches exactly the files in
  the plan, and only while each is still what the plan saw. Anything uploaded
  or replaced since stays where it is.

  ## How a file moves

  No bytes are copied. For each batch:

    1. Hard-link the blob to its new path. `link(2)` fails if the path is
       taken, so nothing is ever overwritten.
    2. Re-key the rows in one transaction, fsynced (`Index.rekey/2`). A row
       that changed, or whose new key appeared meanwhile, is skipped.
    3. Unlink the old path of every row that moved, or the new path of every
       row that did not.

  A crash between any two steps leaves the row pointing at a path that exists.
  The worst leftover is a second name for the same bytes, and running the same
  move again picks up where it stopped.

  Three races need care, because a PUT renames its blob into place *before* it
  commits its row:

    * **A blob newer than its row.** A blob written in the last few seconds
      may belong to a PUT about to commit, so we wait until it has settled.
    * **A PUT landing on the old path after we linked it.** The unlink checks
      the inode, and puts back what it finds if it isn't ours
      (`Storage.unlink_if/2`).
    * **GC.** Between steps 1 and 2 the new path has no row, which is what GC
      deletes. Both take the `Kafun.GC` lock. Removing empty folders takes it
      too, or the folder we just made could go before we link into it.
  """

  use GenServer
  require Logger
  alias Kafun.{Copies, GC, Index, Storage}

  @name __MODULE__
  @topic "folder_job"
  @batch 100
  @kept_failures 50

  @type file :: %{key: String.t(), etag: String.t(), size: non_neg_integer(), mtime: integer()}
  @type plan :: %{
          op: :move | :delete,
          bucket: String.t(),
          from: String.t(),
          to: String.t() | nil,
          files: [file()],
          count: non_neg_integer(),
          bytes: non_neg_integer(),
          clashes: [String.t()],
          existing: non_neg_integer()
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: @name)

  ## Planning. Reads the index in pages, so S3 requests get in between.

  @spec plan_move(String.t(), String.t(), String.t()) :: {:ok, plan()} | {:error, String.t()}
  def plan_move(bucket, from, to) do
    to = normalize(to)

    cond do
      to == "" -> {:error, "type the folder's new path"}
      to == from -> {:error, "that is where the folder already is"}
      String.starts_with?(to, from) -> {:error, "a folder can't be moved into itself"}
      true -> plan_move_files(bucket, from, to, files_under(bucket, from))
    end
  end

  defp plan_move_files(bucket, from, to, files) do
    case Enum.find(files, &(not Storage.valid_key?(new_key(&1.key, from, to)))) do
      nil ->
        taken = bucket |> files_under(to) |> MapSet.new(& &1.key)

        clashes =
          files |> Enum.map(&new_key(&1.key, from, to)) |> Enum.filter(&MapSet.member?(taken, &1))

        {:ok,
         :move
         |> plan(bucket, from, files)
         |> Map.merge(%{to: to, clashes: clashes, existing: MapSet.size(taken)})}

      bad ->
        {:error, "#{inspect(new_key(bad.key, from, to))} would not be a valid key"}
    end
  end

  @spec plan_delete(String.t(), String.t()) :: {:ok, plan()}
  def plan_delete(bucket, from), do: {:ok, plan(:delete, bucket, from, files_under(bucket, from))}

  defp plan(op, bucket, from, files) do
    %{
      op: op,
      bucket: bucket,
      from: from,
      to: nil,
      files: files,
      count: length(files),
      bytes: files |> Enum.map(& &1.size) |> Enum.sum(),
      clashes: [],
      existing: 0
    }
  end

  # An empty prefix is the whole bucket. Nothing here should ever mean that.
  defp files_under(bucket, prefix, cursor \\ nil) when prefix != "" do
    opts = [prefix: prefix] ++ if(cursor, do: [continuation: cursor], else: [])
    {entries, [], more?, next} = Index.list(bucket, opts)
    if more?, do: entries ++ files_under(bucket, prefix, next), else: entries
  end

  defp normalize(path) do
    case path |> String.trim() |> String.trim("/") do
      "" -> ""
      p -> p <> "/"
    end
  end

  defp new_key(key, from, to), do: to <> String.replace_prefix(key, from, "")

  ## Running.

  @doc "Run a plan. Refuses a plan with clashes, and a second job while one runs."
  @spec start(plan()) :: :ok | {:error, :busy | :clashes}
  def start(%{clashes: [_ | _]}), do: {:error, :clashes}
  def start(plan), do: GenServer.call(@name, {:start, plan})

  @doc """
  The current or last job, or nil: `:op`, `:bucket`, `:from`, `:to`, `:total`,
  `:done`, `:failed`, `:failures` (the first #{@kept_failures}), `:left?` (files
  are still in the old folder) and `:state` — `:running`, `:done`, `:stopped`
  or `:crashed`.
  """
  def status, do: if(Process.whereis(@name), do: GenServer.call(@name, :status))

  @doc "Ask the running job to stop after the batch it is on."
  def stop, do: GenServer.call(@name, :stop)

  @doc "Forget a finished job."
  def dismiss, do: GenServer.call(@name, :dismiss)

  @doc "Receive `{:folder_job, status}` as the job progresses."
  def subscribe, do: Phoenix.PubSub.subscribe(Kafun.PubSub, @topic)

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{job: nil, worker: nil, stop: nil}}
  end

  @impl true
  def handle_call({:start, _plan}, _from, %{worker: pid} = state) when is_pid(pid),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:start, plan}, _from, _state) do
    server = self()
    stop = :atomics.new(1, [])
    root = Application.fetch_env!(:kafun, :root)

    # Linked: if we go down, so does the work, at a point that is safe.
    worker = spawn_link(fn -> work(plan, root, server, stop) end)

    job =
      plan
      |> Map.take([:op, :bucket, :from, :to])
      |> Map.merge(%{state: :running, total: plan.count, done: 0, failed: 0, failures: [], left?: false})

    Logger.info("kafun folder job: #{describe(job)} started, #{plan.count} file(s), #{plan.bytes} bytes")
    broadcast(job)
    {:reply, :ok, %{job: job, worker: worker, stop: stop}}
  end

  def handle_call(:status, _from, state), do: {:reply, state.job, state}

  def handle_call(:stop, _from, state) do
    if state.worker, do: :atomics.put(state.stop, 1, 1)
    {:reply, :ok, state}
  end

  def handle_call(:dismiss, _from, %{worker: nil} = state) do
    {:reply, :ok, %{state | job: nil}}
  end

  def handle_call(:dismiss, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info({:batch, pid, done, failures}, %{worker: pid} = state) do
    job = state.job

    job = %{
      job
      | done: job.done + done,
        failed: job.failed + length(failures),
        failures: Enum.take(job.failures ++ failures, @kept_failures)
    }

    broadcast(job)
    {:noreply, %{state | job: job}}
  end

  def handle_info({:finished, pid, outcome}, %{worker: pid} = state),
    do: {:noreply, finish(state, outcome)}

  def handle_info({:EXIT, pid, reason}, %{worker: pid} = state) do
    Logger.error("kafun folder job: #{describe(state.job)} crashed: #{inspect(reason)}")
    {:noreply, finish(state, :crashed)}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp finish(%{job: job}, outcome) do
    {left, _, _, _} = Index.list(job.bucket, prefix: job.from, max_keys: 1)
    job = %{job | state: outcome, left?: left != []}

    Logger.info(
      "kafun folder job: #{describe(job)} #{outcome}, #{job.done}/#{job.total} done, #{job.failed} skipped"
    )

    broadcast(job)
    %{job: job, worker: nil, stop: nil}
  end

  defp describe(%{op: :move} = j), do: "move #{j.bucket}/#{j.from} -> #{j.to}"
  defp describe(%{op: :delete} = j), do: "delete #{j.bucket}/#{j.from}"

  defp broadcast(job), do: Phoenix.PubSub.broadcast(Kafun.PubSub, @topic, {:folder_job, job})

  ## The worker.

  defp work(plan, root, server, stop) do
    outcome =
      GC.exclusively(fn ->
        plan.files
        |> Enum.chunk_every(@batch)
        |> Enum.reduce_while(:done, fn files, _ ->
          if :atomics.get(stop, 1) == 1 do
            {:halt, :stopped}
          else
            {done, failures} = batch(plan, root, files)
            send(server, {:batch, self(), done, failures})
            {:cont, :done}
          end
        end)
      end)

    send(server, {:finished, self(), outcome})
  end

  defp batch(%{op: :move, bucket: bucket} = plan, root, files) do
    {linked, failures} =
      split(files, fn file ->
        to = new_key(file.key, plan.from, plan.to)
        src = Storage.blob_path(root, bucket, file.key)
        dst = Storage.blob_path(root, bucket, to)

        with {:ok, stat} <- settled(src),
             :ok <- same_size(stat, file),
             :ok <- link(src, dst, stat.inode) do
          {:ok, %{file: file, to: to, src: src, dst: dst, inode: stat.inode}}
        end
      end)

    moved = Index.rekey(bucket, Enum.map(linked, &{&1.file, &1.to}))

    skipped =
      for {l, moved?} <- Enum.zip(linked, moved), reduce: [] do
        acc ->
          Storage.unlink_if(if(moved?, do: l.src, else: l.dst), l.inode)
          if moved?, do: acc, else: [{l.file.key, "changed while this ran, so it was left in place"} | acc]
      end

    # Copies are found by key, so the old ones are of no use to the moved image.
    Copies.cleanup(bucket, for({l, true} <- Enum.zip(linked, moved), do: l.file.key))
    {Enum.count(moved, & &1), failures ++ Enum.reverse(skipped)}
  end

  defp batch(%{op: :delete, bucket: bucket}, root, files) do
    {found, failures} =
      split(files, fn file ->
        path = Storage.blob_path(root, bucket, file.key)

        case settled(path) do
          {:ok, stat} -> {:ok, %{file: file, path: path, inode: stat.inode}}
          # A row with no bytes behind it: deleting it is still what was asked.
          {:error, :enoent} -> {:ok, %{file: file, path: path, inode: nil}}
          {:error, reason} -> {:error, reason}
        end
      end)

    deleted = Index.delete_unchanged(bucket, Enum.map(found, & &1.file))

    skipped =
      for {f, deleted?} <- Enum.zip(found, deleted), reduce: [] do
        acc ->
          if deleted? and f.inode, do: Storage.unlink_if(f.path, f.inode)
          if deleted?, do: acc, else: [{f.file.key, "changed while this ran, so it was kept"} | acc]
      end

    Copies.cleanup(bucket, for({f, true} <- Enum.zip(found, deleted), do: f.file.key))
    {Enum.count(deleted, & &1), failures ++ Enum.reverse(skipped)}
  end

  defp split(files, fun) do
    {ok, failed} =
      Enum.reduce(files, {[], []}, fn file, {ok, failed} ->
        case fun.(file) do
          {:ok, x} -> {[x | ok], failed}
          {:error, reason} -> {ok, [{file.key, reason_text(reason)} | failed]}
        end
      end)

    {Enum.reverse(ok), Enum.reverse(failed)}
  end

  # The blob, once it is old enough that no PUT can still be about to commit
  # a row for it. If its mtime is in the future, watching it stay the same
  # file for that long is as good.
  defp settled(path) do
    wait = Application.get_env(:kafun, :folder_settle_seconds, 10)

    with {:ok, stat} <- File.stat(path, time: :posix) do
      age = System.system_time(:second) - stat.mtime

      if age >= wait do
        {:ok, stat}
      else
        Process.sleep(min(wait, wait - age) * 1000)

        case File.stat(path, time: :posix) do
          {:ok, %{inode: inode} = again} when inode == stat.inode -> {:ok, again}
          {:ok, _replaced} -> settled(path)
          error -> error
        end
      end
    end
  end

  defp same_size(%{size: size}, %{size: size}), do: :ok
  defp same_size(_, _), do: {:error, :size_mismatch}

  defp link(src, dst, inode) do
    with :ok <- File.mkdir_p(Path.dirname(dst)),
         :ok <- link_or_reuse(src, dst, inode),
         {:ok, %{inode: ^inode}} <- File.stat(dst) do
      :ok
    else
      # Not the blob we meant to link. Either the old path was replaced just
      # before we linked it, so this is a spare name for that newer blob and
      # can go, or a PUT has just taken the new path, and its blob must not be
      # touched. They are told apart by whether the old path still has it.
      {:ok, %{inode: other}} ->
        if match?({:ok, %{inode: ^other}}, File.stat(src)), do: Storage.unlink_if(dst, other)
        {:error, :changed}

      error ->
        error
    end
  end

  # A job that died after linking leaves exactly this behind: our own blob.
  defp link_or_reuse(src, dst, inode) do
    case :file.make_link(src, dst) do
      {:error, :eexist} -> if match?({:ok, %{inode: ^inode}}, File.stat(dst)), do: :ok, else: {:error, :eexist}
      other -> other
    end
  end

  defp reason_text(:enoent), do: "its data is missing from disk"
  defp reason_text(:size_mismatch), do: "its size on disk doesn't match the index, so it was left alone"
  defp reason_text(:changed), do: "changed while this ran, so it was left in place"
  defp reason_text(:eexist), do: "something is already stored at the new path"
  defp reason_text(r) when r in [:exdev, :enotsup, :eperm], do: "this filesystem doesn't allow hard links (#{r})"
  defp reason_text(reason), do: "could not be moved: #{inspect(reason)}"
end
