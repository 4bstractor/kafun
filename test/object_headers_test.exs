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

  test "empty values are not stored" do
    assert ObjectHeaders.collect([{"cache-control", "  "}]) == %{}
  end
end
