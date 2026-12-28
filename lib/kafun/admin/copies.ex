defmodule Kafun.Admin.Copies do
  @moduledoc """
  Finds the smaller versions of an image that some other application already
  made, so the grid and viewer needn't load originals (tame #101).

  A bucket has two optional patterns, `thumb` for the grid and `preview` for the
  viewer, saying where the smaller copy of a key is stored:

      imouto-thumbnails/{name}.jpg
      imouto-previews/{name}/1600.jpg

  The first segment is the bucket. `{name}` is the image's key without its
  extension, `{key}` the whole key. kafun only reads these; it never makes,
  moves or deletes a copy.

  A copy older than its image is ignored. The grid is where people choose what
  to delete, so a slow picture beats the wrong one.
  """

  alias Kafun.{Index, Storage}

  @doc "Check a pattern as typed. `\"\"` is valid and means none."
  @spec validate(String.t()) :: :ok | {:error, String.t()}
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

  @doc """
  `%{key => {bucket, key}}` for those of `entries` (rows with `:key` and
  `:mtime`) that have an up-to-date copy.
  """
  @spec find(String.t(), [map()]) :: %{String.t() => {String.t(), String.t()}}
  def find("", _entries), do: %{}

  def find(pattern, entries) do
    {bucket, template} = split(pattern)

    for %{key: key, mtime: mtime} <- entries,
        copy = fill(template, key),
        {:ok, %{mtime: made}} when made >= mtime <- [Index.get(bucket, copy)],
        into: %{},
        do: {key, {bucket, copy}}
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
