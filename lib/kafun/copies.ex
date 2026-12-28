defmodule Kafun.Copies do
  @moduledoc """
  Smaller versions of the images in a bucket (tame #101).

  A bucket has two optional patterns, `thumb` for the grid and `preview` for the
  viewer, saying where the smaller copy of a key is stored:

      imouto-thumbnails/{name}.jpg
      imouto-previews/{name}/1600.jpg

  The first segment is the bucket. `{name}` is the image's key without its
  extension, `{key}` the whole key.

  With the patterns alone, kafun only looks for copies some application made.
  With `make` on as well, kafun looks after them:

    * a GET or HEAD for a copy that is missing or out of date makes it first
      (`ensure/3`, `Kafun.Copies.Maker`);
    * deleting an image deletes its copies (`cleanup/2`).

  ## Keeping originals safe

  This is the one place kafun writes and deletes objects nobody asked it to, so
  a wrong pattern must not be able to reach an original. `check_making/3`
  refuses to turn it on unless the copies' bucket is a different one that holds
  nothing but copies of this bucket. A copy is only deleted once no image is
  left that it could belong to.

  ## Which copies are current

  One we made records its image's ETag, and is current while that matches. One
  an application made is current if it is no older than its image. The rest are
  not shown: people choose what to delete by these pictures, so a slow original
  beats the wrong one.
  """

  alias Kafun.{Index, Storage}
  alias Kafun.Copies.Maker

  @source_meta "kafun-source"
  @exts ~w(.png .jpg .jpeg .webp .gif)
  @all_exts @exts ++ Enum.map(@exts, &String.upcase/1)

  @type pattern :: String.t()
  @type patterns :: %{thumb: pattern(), preview: pattern(), make: boolean()}

  @doc "Whether we can make a smaller copy of this key."
  def makeable?(key), do: String.downcase(Path.extname(key)) in @exts

  ## Checking what the operator typed.

  @doc "Check a pattern as typed. `\"\"` is valid and means none."
  @spec validate(pattern()) :: :ok | {:error, String.t()}
  def validate(""), do: :ok

  def validate(pattern) do
    with {bucket, template} <- split(pattern),
         true <- template =~ ~r/\{(name|key)\}/ || {:error, "it needs {name} or {key} in it"},
         true <- Storage.valid_key?(fill(template, "a.b")) || {:error, "that is not a valid key"},
         true <- Index.bucket_exists?(bucket) || {:error, "there is no bucket called #{bucket}"} do
      :ok
    else
      nil -> {:error, "it should look like bucket/{name}.jpg"}
      {:error, _} = error -> error
    end
  end

  @doc "Whether kafun may make and delete the copies of `bucket` with these (valid) patterns."
  @spec check_making(String.t(), pattern(), pattern()) :: :ok | {:error, String.t()}
  def check_making(bucket, thumb, preview) do
    used = for p <- [thumb, preview], p != "", do: p
    others = Enum.reject(Index.making_buckets(), &(&1.bucket == bucket))
    into = fn list -> for p <- list, p != "", do: p |> split() |> elem(0) end
    targets = used |> into.() |> Enum.uniq()

    cond do
      used == [] ->
        {:error, "say where the copies go first"}

      not Maker.available?() ->
        {:error, "this server doesn't have the vipsthumbnail program"}

      thumb == preview ->
        {:error, "the grid and viewer copies need different places"}

      Enum.any?(used, &(&1 =~ "{name}" and &1 =~ "{key}")) ->
        {:error, "use {name} or {key}, not both"}

      bucket in targets ->
        {:error, "the copies need a bucket of their own, not this one"}

      name = Enum.find(targets, fn t -> Enum.any?(others, &(&1.bucket == t)) end) ->
        {:error, "#{name} has copies made of its own images, so it can't hold copies itself"}

      Enum.any?(others, &(bucket in into.([&1.thumb, &1.preview]))) ->
        {:error, "this bucket holds the copies of another one"}

      name = Enum.find(targets, &exposed?(bucket, &1)) ->
        {:error, "anyone can read #{name}, but not this bucket, so its images would become public"}

      true ->
        Enum.find_value(targets, :ok, &foreign(&1, bucket, used))
    end
  end

  defp exposed?(source, target),
    do: Index.bucket_public_read?(target) and not Index.bucket_public_read?(source)

  # What is in the copies' bucket must be copies of this one. A sample: the
  # mistake this catches is naming a bucket of originals.
  defp foreign(target, bucket, patterns) do
    {entries, _, _, _} = Index.list(target, max_keys: 1000)

    odd = Enum.find_value(entries, fn %{key: key} -> if not Enum.any?(patterns, &capture(&1, target, key)), do: key end)
    lost = Enum.count(entries, fn %{key: key} -> Enum.all?(patterns, &(sources(&1, bucket, target, key) == [])) end)

    cond do
      odd -> {:error, "#{target} already holds files that aren't copies, such as #{odd}"}
      lost * 10 > length(entries) -> {:error, "#{target} holds copies of something else: most have no image here"}
      true -> nil
    end
  end

  ## From an image to its copies.

  @doc """
  `%{key => {bucket, key}}` for those of `entries` (rows with `:key`, `:etag`
  and `:mtime`) that have a current copy, or will once it is asked for.
  """
  @spec find(patterns(), :thumb | :preview, [map()]) :: %{String.t() => {String.t(), String.t()}}
  def find(patterns, kind, entries) do
    case Map.fetch!(patterns, kind) do
      "" ->
        %{}

      pattern ->
        {bucket, template} = split(pattern)

        for %{key: key} = entry <- entries,
            copy = fill(template, key),
            (patterns.make and makeable?(key)) or current?(Index.get(bucket, copy), entry),
            into: %{},
            do: {key, {bucket, copy}}
    end
  end

  defp current?({:ok, copy}, image) do
    case copy.meta do
      %{@source_meta => etag} -> etag == image.etag
      _ -> copy.mtime >= image.mtime
    end
  end

  defp current?(:not_found, _image), do: false

  @doc """
  The images in `bucket` called `keys` are gone: delete the copies kafun looks
  after, unless another image shares them (`a.png` and `a.jpg` with `{name}`).
  """
  @spec cleanup(String.t(), [String.t()]) :: :ok
  def cleanup(bucket, keys) do
    case Index.bucket_copy_patterns(bucket) do
      %{make: true} = patterns ->
        for pattern <- [patterns.thumb, patterns.preview], pattern != "",
            {target, template} = split(pattern), target != bucket,
            key <- keys, makeable?(key),
            copy = fill(template, key),
            {:ok, meta} <- [Index.get(target, copy)],
            replaceable?(meta),
            sources(pattern, bucket, target, copy) == [] do
          :ok = Index.delete(target, copy)
          :ok = Storage.delete(Application.fetch_env!(:kafun, :root), target, copy)
        end

        :ok

      _ ->
        :ok
    end
  end

  @doc "Whether an object where a copy belongs may be overwritten or deleted."
  def replaceable?(%{meta: %{@source_meta => _}}), do: true
  def replaceable?(%{content_type: type}), do: type == "image/jpeg"

  @doc false
  def source_meta(etag), do: %{@source_meta => etag}

  ## From a copy back to its image.

  @doc """
  Given what `Index.get/2` said about an object that was asked for, make it if
  it is a copy we look after and it is missing or out of date. Everything else
  comes back unchanged.
  """
  @spec ensure(String.t(), String.t(), {:ok, map()} | :not_found) ::
          {:ok, map()} | :not_found | {:error, :busy}
  def ensure(bucket, key, found) do
    jobs =
      for rule <- Index.making_buckets(), rule.bucket != bucket,
          kind <- [:thumb, :preview], pattern = Map.fetch!(rule, kind), pattern != "",
          image <- sources(pattern, rule.bucket, bucket, key),
          do: {rule.bucket, image, kind}

    case jobs do
      [{source, image, kind}] ->
        cond do
          current?(found, image) -> found
          exposed?(source, bucket) -> :not_found
          true -> make({source, image, kind}, {bucket, key})
        end

      # Not a copy, or it could be of more than one image.
      _ ->
        found
    end
  end

  # An out-of-date copy that can't be remade is not served: it is the wrong
  # picture.
  defp make(job, {bucket, key} = target) do
    case Maker.make(job, target) do
      :ok -> Index.get(bucket, key)
      {:error, :busy} -> {:error, :busy}
      {:error, _} -> :not_found
    end
  end

  # The images whose copy under `pattern` would be exactly `target/key`.
  defp sources(pattern, bucket, target, key) do
    case capture(pattern, target, key) do
      nil -> []
      {"key", image} -> if makeable?(image), do: Index.get_any(bucket, [image]), else: []
      {"name", name} -> Index.get_any(bucket, Enum.map(@all_exts, &(name <> &1)))
    end
  end

  defp capture(pattern, target, key) do
    with {^target, template} <- split(pattern),
         [_, var] <- Regex.run(~r/\{(name|key)\}/, template),
         {:ok, regex} <- template |> matcher() |> Regex.compile("s"),
         [_, value] <- Regex.run(regex, key) do
      {var, value}
    else
      _ -> nil
    end
  end

  # The template as a regex: the first placeholder captures, later ones must
  # repeat it.
  defp matcher(template) do
    [first | rest] = template |> String.split(~r/\{(name|key)\}/) |> Enum.map(&Regex.escape/1)
    [second | more] = rest
    "\\A" <> first <> "(.+)" <> second <> Enum.map_join(more, &("\\1" <> &1)) <> "\\z"
  end

  defp split(pattern) do
    case String.split(pattern, "/", parts: 2) do
      [bucket, template] when bucket != "" and template != "" -> {bucket, template}
      _ -> nil
    end
  end

  # One pass, so a key that itself contains "{key}" is not expanded again.
  defp fill(template, key) do
    Regex.replace(~r/\{(name|key)\}/, template, fn
      _, "name" -> String.replace_suffix(key, Path.extname(key), "")
      _, "key" -> key
    end)
  end
end
