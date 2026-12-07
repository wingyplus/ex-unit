defmodule SampleTest do
  use ExUnit.Case, async: true

  test "encodes a map" do
    assert Sample.encode(%{a: 1}) == ~s({"a":1})
  end

  test "encodes a list" do
    assert Sample.encode([1, 2]) == "[1,2]"
  end
end
