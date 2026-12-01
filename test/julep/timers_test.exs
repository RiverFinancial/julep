defmodule Julep.TimersTest do
  use ExUnit.Case, async: true

  alias Julep.Timers

  @far :timer.minutes(10)

  describe "arm/3" do
    test "delivers the timer's reference and its name tagged with the module" do
      %{idle: ref} = Timers.arm(%{}, :idle, 0)

      assert_receive {:timeout, ^ref, {Julep.Timers, :idle}}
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

  describe "expire/3" do
    test "takes the timer that is armed out of the timers" do
      timers = %{} |> Timers.arm(:idle, @far) |> Timers.arm(:close, @far)

      assert {:ok, remaining} = Timers.expire(timers, :idle, timers.idle)
      assert Map.keys(remaining) == [:close]

      Timers.disarm(timers)
    end

    test "is stale for a timer that has been armed again since" do
      first = Timers.arm(%{}, :idle, @far)
      second = Timers.arm(first, :idle, @far)

      assert :stale == Timers.expire(second, :idle, first.idle)

      Timers.disarm(second)
    end

    test "is stale for a timer that has been disarmed" do
      timers = Timers.arm(%{}, :idle, @far)

      assert :stale == Timers.expire(Timers.disarm(timers, :idle), :idle, timers.idle)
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
