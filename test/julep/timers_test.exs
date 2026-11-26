defmodule Julep.TimersTest do
  use ExUnit.Case, async: true

  alias Julep.Timers

  @far :timer.minutes(10)

  describe "arm/3" do
    test "delivers the timer's name tagged with the module" do
      Timers.arm(%{}, :idle, 0)

      assert_receive {Julep.Timers, :idle}
    end

    test "arms nothing without an interval" do
      assert Timers.arm(%{}, :idle, nil) == %{}
    end

    test "replaces a pending timer of the same name" do
      first = Timers.arm(%{}, :idle, @far)
      second = Timers.arm(first, :idle, @far)

      assert Process.read_timer(first.idle) == false
      assert is_integer(Process.read_timer(second.idle))
    end
  end

  describe "disarm/2" do
    test "cancels only the named timer" do
      timers = %{} |> Timers.arm(:idle, @far) |> Timers.arm(:close, @far)

      assert %{close: close} = remaining = Timers.disarm(timers, :idle)
      refute Map.has_key?(remaining, :idle)
      assert Process.read_timer(timers.idle) == false
      assert is_integer(Process.read_timer(close))

      Timers.disarm(remaining)
    end
  end

  describe "disarm/1" do
    test "cancels every timer" do
      timers = %{} |> Timers.arm(:idle, @far) |> Timers.arm(:close, @far)

      assert Timers.disarm(timers) == %{}
      assert Process.read_timer(timers.idle) == false
      assert Process.read_timer(timers.close) == false
    end
  end
end
