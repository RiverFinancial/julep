defmodule JulepTest do
  use ExUnit.Case
  doctest Julep

  test "greets the world" do
    assert Julep.hello() == :world
  end
end
