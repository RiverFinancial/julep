defmodule Julep.PolicyTest do
  use ExUnit.Case, async: true

  alias Julep.Policy

  describe "reconnect_delay/2" do
    test "doubles from one second up to a thirty second cap by default" do
      policy = Policy.new([])

      assert Enum.map(1..8, &Policy.reconnect_delay(policy, &1)) ==
               [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000]
    end
  end
end
