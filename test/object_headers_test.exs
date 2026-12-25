defmodule Kafun.ObjectHeadersTest do
  use ExUnit.Case, async: true

  alias Kafun.ObjectHeaders

  test "collects only the stored set, case-insensitively, first occurrence wins" do
    assert ObjectHeaders.collect([
             {"cache-control", "public, max-age=60"},
             {"Content-Disposition", "attachment; filename=\"a b.txt\""},
             {"cache-control", "no-store"},
             {"content-type", "text/plain"},
             {"x-amz-meta-foo", "bar"},
             {"expires", "Thu, 01 Dec 2027 16:00:00 GMT"},
             {"content-language", "ja"}
           ]) == %{
             "cache-control" => "public, max-age=60",
             "content-disposition" => "attachment; filename=\"a b.txt\"",
             "expires" => "Thu, 01 Dec 2027 16:00:00 GMT",
             "content-language" => "ja"
           }
  end

  test "content-encoding drops the aws-chunked wire framing" do
    assert ObjectHeaders.collect([{"content-encoding", "aws-chunked"}]) == %{}
    assert ObjectHeaders.collect([{"content-encoding", "aws-chunked,gzip"}]) ==
             %{"content-encoding" => "gzip"}

    assert ObjectHeaders.collect([{"content-encoding", "gzip, AWS-Chunked"}]) ==
             %{"content-encoding" => "gzip"}

    assert ObjectHeaders.collect([{"content-encoding", "gzip"}]) ==
             %{"content-encoding" => "gzip"}
  end

  test "the bucket default fills in only when the object has no lifetime of its own" do
    effective = fn headers, default ->
      ObjectHeaders.effective(%{headers: headers, default_cache_control: default})
    end

    assert effective.(%{}, "max-age=60") == %{"cache-control" => "max-age=60"}
    assert effective.(%{}, "") == %{}
    assert effective.(%{"cache-control" => "no-store"}, "max-age=60") == %{"cache-control" => "no-store"}

    expires = %{"expires" => "Thu, 01 Dec 2027 16:00:00 GMT"}
    assert effective.(expires, "max-age=60") == expires
  end

  test "Cache-Control syntax" do
    for ok <- ["no-store", "public, max-age=31536000, immutable", ~s(private="set-cookie",max-age=5)],
        do: assert(ObjectHeaders.valid_cache_control?(ok), ok)

    for bad <- ["", "max-age: 60", "max-age=60;public", "public,", "a b", "x\r\nset-cookie: a=b",
                "no-store\n", "é", String.duplicate("a", 257)],
        do: refute(ObjectHeaders.valid_cache_control?(bad), inspect(bad))
  end

  test "empty values are not stored" do
    assert ObjectHeaders.collect([{"cache-control", "  "}]) == %{}
  end
end
