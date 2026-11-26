defmodule Julep.PhaseTest do
  use ExUnit.Case, async: true

  alias Julep.Phase

  describe "transition/2" do
    test "returns the new phase for a legal transition" do
      assert :connecting == Phase.transition(:initial, :connecting)
      assert :closing == Phase.transition(:connected, :closing)
    end

    test "raises for an illegal transition" do
      for {from, to} <- [closed: :connecting, connecting: :connected, initial: :closing] do
        assert_raise FunctionClauseError, fn -> Phase.transition(from, to) end
      end
    end
  end
end
