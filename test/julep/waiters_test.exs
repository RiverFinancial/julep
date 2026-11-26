defmodule Julep.WaitersTest do
  use ExUnit.Case, async: true

  alias Julep.Waiters

  describe "await/3" do
    test "queues a caller until the connection attempt resolves" do
      {from, tag} = caller()

      assert {:noreply, waiters} = Waiters.await([], from, :upgrading)
      refute_received {^tag, _reply}

      Waiters.resolve(waiters, :ok)
      assert_received {^tag, :ok}
    end

    test "queues a caller before the first attempt has started" do
      {from, tag} = caller()

      assert {:noreply, waiters} = Waiters.await([], from, :initial)

      Waiters.resolve(waiters, {:error, :connect_timeout})
      assert_received {^tag, {:error, :connect_timeout}}
    end

    test "answers at once when already connected" do
      {from, _tag} = caller()

      assert {:reply, :ok, []} = Waiters.await([], from, :connected)
    end

    test "answers with an error outside a connection attempt" do
      {from, _tag} = caller()

      assert {:reply, {:error, {:not_connecting, :reconnecting}}, []} =
               Waiters.await([], from, :reconnecting)
    end
  end

  describe "resolve/2" do
    test "fails every queued caller with the error" do
      {first, first_tag} = caller()
      {second, second_tag} = caller()
      {:noreply, waiters} = Waiters.await([], first, :connecting)
      {:noreply, waiters} = Waiters.await(waiters, second, :connecting)

      assert [] == Waiters.resolve(waiters, {:error, :connect_timeout})
      assert_received {^first_tag, {:error, :connect_timeout}}
      assert_received {^second_tag, {:error, :connect_timeout}}
    end
  end

  describe "stop/3" do
    test "fails queued callers and stops normally so a linked caller survives" do
      {from, tag} = caller()
      {:noreply, waiters} = Waiters.await([], from, :connecting)

      assert {:normal, []} = Waiters.stop(waiters, :boom, :connect_timeout)
      assert_received {^tag, {:error, :connect_timeout}}
    end

    test "stops with the given reason when nobody is waiting" do
      assert {:boom, []} = Waiters.stop([], :boom, :connect_timeout)
    end
  end

  defp caller do
    tag = make_ref()
    {{self(), tag}, tag}
  end
end
