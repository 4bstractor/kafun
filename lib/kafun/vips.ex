defmodule Kafun.Vips do
  @moduledoc """
  Runs libvips' command-line tools on a stored image, for thumbnails
  (`Kafun.Copies.Maker`) and image details (`Kafun.ImageInfo`).

  Separate programs rather than a NIF: image decoders are where crashes and
  worse live, and this way a bad file costs one failed run, not the server. They
  get a time and memory limit, only see formats we recognise by their first
  bytes, and libvips' untrusted loaders are off.
  """

  alias Kafun.Storage

  @seconds 30
  @memory_kb 2_097_152

  def available?(tool), do: System.find_executable(program(tool)) != nil

  defp program(:thumbnail), do: Application.get_env(:kafun, :thumbnailer, "vipsthumbnail")
  defp program(:header), do: Application.get_env(:kafun, :image_inspector, "vipsheader")

  # Beside the blobs so that the image can be hard-linked in; the leading dot
  # keeps it out of GC's walk and off the bucket names.
  defp workdir, do: Path.join(root(), ".renders")
  defp root, do: Application.fetch_env!(:kafun, :root)

  @doc "Remove what a crash left behind."
  def clean_up, do: File.rm_rf(workdir())

  @doc """
  Call `fun` with a private folder holding the image as `in`. A hard link pins
  its bytes whatever happens to the object meanwhile, and keeps its key, which
  can hold anything, off a command line.
  """
  @spec with_image(String.t(), String.t(), (Path.t() -> result)) :: result | {:error, term()} when result: var
  def with_image(bucket, key, fun) do
    dir = Path.join(workdir(), Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
    input = Path.join(dir, "in")

    try do
      with :ok <- File.mkdir_p(dir),
           :ok <- :file.make_link(Storage.blob_path(root(), bucket, key), input),
           :ok <- recognised(input),
           do: fun.(dir)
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

  @doc "Run `tool` in `dir`. `args` go through a shell: never put anything from outside in them."
  @spec run(:thumbnail | :header, Path.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def run(tool, dir, args) do
    script = "ulimit -v #{@memory_kb}; exec nice -n 10 timeout #{@seconds} '#{program(tool)}' #{args}"
    env = [{"VIPS_BLOCK_UNTRUSTED", "1"}, {"VIPS_CONCURRENCY", "1"}]

    case System.cmd("sh", ["-c", script], cd: dir, env: env, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      # Killed, by the time limit or otherwise: says nothing about the image.
      {_, code} when code in [124, 126, 127] or (code >= 128 and code != 255) -> {:error, {:exit, code}}
      {output, _} -> {:error, {:bad_image, binary_part(output, 0, min(300, byte_size(output)))}}
    end
  end
end
