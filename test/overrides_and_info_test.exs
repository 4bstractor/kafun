defmodule Kafun.OverridesAndInfoTest do
  @moduledoc "`response-*` overrides on GET and HEAD, and image details (tame #100)."
  use ExUnit.Case, async: false
  import Plug.Test

  alias Kafun.Auth.SigV4
  alias Kafun.{ImageInfo, Index, ObjectHeaders, Router, Storage}

  setup do
    root = Path.join(System.tmp_dir!(), "kafun-over-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = {Application.get_env(:kafun, :root), Application.get_env(:kafun, :auth_disabled?)}
    Application.put_env(:kafun, :root, root)
    Application.put_env(:kafun, :auth_disabled?, false)
    start_supervised!({Index, db_path: Path.join(root, "index.db")})
    :ok = Index.ensure_bucket("box")
    :ok = Index.create_access_key("KEY", "secret", "")
    :ok = Index.upsert_grant("KEY", "box", :read)
    src = Path.join(root, "src")
    File.write!(src, "body")
    {:ok, n, etag} = Storage.import_file(root, "box", "a.txt", src)
    :ok = Index.put("box", "a.txt", n, etag, "text/plain", 0, %{}, %{"cache-control" => "no-store"})

    on_exit(fn ->
      {r, a} = previous
      Application.put_env(:kafun, :root, r)
      Application.put_env(:kafun, :auth_disabled?, a)
      Application.delete_env(:kafun, :image_inspector)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp call(method, url) do
    uri = URI.parse(url)
    conn = conn(method, uri.path <> "?" <> (uri.query || ""))
    Router.call(%{conn | host: "s3.test", port: 80, req_headers: [{"host", "s3.test"}]}, Router.init([]))
  end

  defp signed(method, query) do
    atom = if method == :head, do: :head, else: :get
    SigV4.presign(atom, "http://s3.test/box/a.txt?" <> URI.encode_query(query, :rfc3986), access_key: "KEY", secret_key: "secret")
  end

  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()

  test "a signed link can change how the file is presented, and only what it names" do
    name = ~s|naïve "2026" 日本;.txt|
    query = %{"response-content-disposition" => ObjectHeaders.attachment(name), "response-content-type" => "text/x-other"}

    for method <- [:get, :head] do
      conn = call(method, signed(method, query))
      assert conn.status == 200
      assert header(conn, "content-type") == "text/x-other"
      assert header(conn, "cache-control") == "no-store"
      disposition = header(conn, "content-disposition")
      assert disposition =~ ~r/\Aattachment; filename="na_ve _2026_ ___?\.txt"; filename\*=UTF-8''/
      assert disposition |> String.split("UTF-8''") |> List.last() |> URI.decode() == name
    end

    # Nothing was stored.
    conn = call(:get, signed(:get, %{}))
    assert {header(conn, "content-type"), header(conn, "content-disposition")} == {"text/plain", nil}
  end

  test "changing the name in a signed link breaks it" do
    url = signed(:get, %{"response-content-disposition" => "attachment"})
    assert call(:get, String.replace(url, "attachment", "inline")).status == 403
  end

  test "a public file can't be made to answer as something else by whoever writes the link" do
    :ok = Index.set_bucket_public_read("box", true)
    assert call(:get, "http://s3.test/box/a.txt").status == 200

    for extra <- ["", "&X-Amz-Signature=junk", "&X-Amz-Signature=junk&X-Amz-Algorithm=AWS4-HMAC-SHA256"] do
      conn = call(:get, "http://s3.test/box/a.txt?response-content-type=text/html" <> extra)
      assert conn.status == 400
      assert conn.resp_body =~ "signed request"
    end

    assert call(:get, signed(:get, %{"response-content-type" => "text/x-ok"})) |> header("content-type") == "text/x-ok"
  end

  test "values that can't be a header are refused" do
    for bad <- ["a\r\nx-evil: 1", <<0>>, String.duplicate("a", 1025)] do
      assert call(:get, signed(:get, %{"response-cache-control" => bad})).status == 400
    end

    assert call(:get, signed(:get, %{"response-cache-control" => ""})) |> header("cache-control") == "no-store"
  end

  test "image details are read, turned the right way, and can't be faked by embedded text" do
    out = """
    in: 4000x3000 uchar, 3 bands, srgb, jpegload
    width: 4000
    height: 3000
    orientation: 6
    exif-ifd0-Make: Canon (Canon, ASCII, 6 components, 6 bytes)
    exif-ifd0-Model:  (, ASCII, 1 components, 1 bytes)
    exif-ifd2-FNumber: 28/10 (f/2.8, Rational, 1 components, 8 bytes)
    exif-ifd3-GPSLatitude: 1/1 2/1 3/1 (1,  2,  3, Rational, 3 components, 24 bytes)
    png-comment-0-workflow: {"a": 1}
    png-comment-1-prompt: x
    width: 5
    """

    assert ImageInfo.parse(out) ==
             {:ok,
              [
                {"Dimensions", "3000 × 4000 (12.0 MP)"},
                {"Camera make", "Canon"},
                {"Aperture", "f/2.8"},
                {"Location", "GPS position is stored in this file"},
                {"Embedded text", "prompt, workflow"}
              ]}

    assert ImageInfo.parse("nonsense" <> <<0xFF>>) == {:error, :unreadable}
  end

  test "the inspector only sees image files, and may be absent", %{root: root} do
    fake = Path.join(root, "inspect")
    File.write!(fake, "#!/bin/sh\necho 'width: 10'; echo 'height: 20'\n")
    File.chmod!(fake, 0o755)
    Application.put_env(:kafun, :image_inspector, fake)
    assert {:error, {:bad_image, _}} = ImageInfo.read("box", "a.txt")

    File.write!(Storage.blob_path(root, "box", "a.txt"), <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>)
    assert ImageInfo.read("box", "a.txt") == {:ok, [{"Dimensions", "10 × 20"}]}
    Application.put_env(:kafun, :image_inspector, "no-such-program")
    assert ImageInfo.read("box", "a.txt") == {:error, :unavailable}
  end
end
