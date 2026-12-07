defmodule ParameterizedTest do
  use ExUnit.Case, async: true, parameterize: [%{input: [1, 2]}, %{input: %{a: 1}}]

  test "round-trips through JSON", %{input: input} do
    assert input |> Sample.encode() |> Jason.decode!(keys: :atoms) == input
  end
end
