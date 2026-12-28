defmodule Kafun.ImageInfo do
  @moduledoc """
  What an image file says about itself, for the object page (tame #100): size in
  pixels, camera settings, and which texts are embedded in it. Read from the
  file each time; nothing is stored on the object.
  """

  alias Kafun.Vips

  # EXIF names, in the order they are shown.
  @exif [
    {"DateTimeOriginal", "Taken"},
    {"Make", "Camera make"},
    {"Model", "Camera"},
    {"LensModel", "Lens"},
    {"ExposureTime", "Exposure"},
    {"FNumber", "Aperture"},
    {"ISOSpeedRatings", "ISO"},
    {"FocalLength", "Focal length"},
    {"Software", "Software"}
  ]

  @doc """
  `[{label, value}]`, or an error for a file that can't be read. Values are
  text from the file, so untrusted.
  """
  @spec read(String.t(), String.t()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def read(bucket, key) do
    if Vips.available?(:header) do
      with {:ok, out} <- Vips.with_image(bucket, key, &Vips.run(:header, &1, "-a in")), do: parse(out)
    else
      {:error, :unavailable}
    end
  end

  @doc false
  # Lines of `name: value`. An embedded text can hold line breaks, and so fake
  # a line, but the real width and height come first and the first one counts.
  def parse(out) do
    fields =
      out
      |> String.replace_invalid()
      |> String.split("\n")
      |> Enum.reduce(%{}, fn line, acc ->
        case String.split(line, ": ", parts: 2) do
          [name, value] -> Map.put_new(acc, name, value)
          _ -> acc
        end
      end)

    with {w, ""} <- Integer.parse(fields["width"] || ""), {h, ""} <- Integer.parse(fields["height"] || "") do
      # Cameras store a turned picture sideways; show it as it is seen.
      {w, h} = if fields["orientation"] in ~w(5 6 7 8), do: {h, w}, else: {w, h}
      megapixels = Float.round(w * h / 1_000_000, 1)

      texts =
        for {"png-comment-" <> rest, _} <- fields, [_, name] <- [String.split(rest, "-", parts: 2)], do: clip(name)

      {:ok,
       [{"Dimensions", "#{w} × #{h}" <> if(megapixels >= 0.1, do: " (#{megapixels} MP)", else: "")}] ++
         for({tag, label} <- @exif, value = exif(fields, tag), do: {label, value}) ++
         if(Enum.any?(fields, fn {name, _} -> name =~ ~r/\Aexif-ifd3-GPSL(at|ong)itude\z/ end),
           do: [{"Location", "GPS position is stored in this file"}],
           else: []
         ) ++
         if(texts == [], do: [], else: [{"Embedded text", texts |> Enum.uniq() |> Enum.sort() |> Enum.take(20) |> Enum.join(", ")}])}
    else
      _ -> {:error, :unreadable}
    end
  end

  # `28/10 (f/2.8, Rational, 1 components, 8 bytes)`: the readable part.
  defp exif(fields, tag) do
    with raw when is_binary(raw) <- fields["exif-ifd0-" <> tag] || fields["exif-ifd2-" <> tag],
         [_, value] <- Regex.run(~r/\((.*), [A-Za-z ]+, \d+ components?, \d+ bytes\)\z/s, raw),
         value when value != "" <- value |> String.trim() |> clip() do
      value
    else
      _ -> nil
    end
  end

  defp clip(text), do: if(String.length(text) > 100, do: String.slice(text, 0, 100) <> "…", else: text)
end
