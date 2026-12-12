defmodule Kafun.ObjectHeaders do
  @moduledoc """
  The standard HTTP headers S3 stores with an object and returns on GET and
  HEAD: `Cache-Control`, `Content-Disposition`, `Content-Encoding`,
  `Content-Language`, `Expires`.

  They are system metadata, kept apart from `x-amz-meta-*` user metadata
  (as S3 keeps them) in their own `headers` column. `Content-Type` is the
  other member of the family; it predates this and has its own column.

  Without this, every GET answered with Plug's default
  `cache-control: max-age=0, private, must-revalidate` whatever the
  uploader asked for (tame #1405).
  """

  @names ~w(cache-control content-disposition content-encoding content-language expires)

  @type t :: %{optional(String.t()) => String.t()}

  @doc "The lower-case header names stored with an object."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc """
  Pick the stored headers out of a request's header list (lower-case names,
  as Plug gives them). First occurrence wins; empty values are dropped.

  `Content-Encoding` loses its `aws-chunked` token: that names the *wire*
  framing kafun unwraps on the way in, not anything true of the stored
  bytes. S3 strips it the same way. `aws-chunked` alone stores nothing.
  """
  @spec collect([{String.t(), String.t()}]) :: t()
  def collect(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      name = String.downcase(k)

      if name in @names and not Map.has_key?(acc, name) do
        case normalise(name, v) do
          "" -> acc
          value -> Map.put(acc, name, value)
        end
      else
        acc
      end
    end)
  end

  defp normalise("content-encoding", v) do
    v
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.downcase(&1) == "aws-chunked"))
    |> Enum.join(", ")
  end

  defp normalise(_name, v), do: String.trim(v)
end
