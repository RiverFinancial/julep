defmodule Julep.WaitersTest do
  use ExUnit.Case, async: true

  alias Julep.Waiters

  describe "await/3" do
    test "queues a caller until the connection attempt resolves" do
      {from, tag} = caller()

      assert {:noreply, waiters} = Waiters.await(Waiters.new(), from, :upgrading)
      refute_received {^tag, _reply}

      Waiters.resolve(waiters, :ok)
      assert_received {^tag, :ok}
    end

    test "answers at once when already connected" do
      {from, _tag} = caller()

      assert {:reply, :ok, _waiters} = Waiters.await(Waiters.new(), from, :connected)
    end

    test "answers with an error outside a connection attempt" do
      {from, _tag} = caller()

      assert {:reply, {:error, {:not_connecting, :reconnecting}}, _waiters} =
               Waiters.await(Waiters.new(), from, :reconnecting)
    end
  end

  describe "resolve/2" do
    test "fails every queued caller with the error" do
      {first, first_tag} = caller()
      {second, second_tag} = caller()
      {:noreply, waiters} = Waiters.await(Waiters.new(), first, :connecting)
      {:noreply, waiters} = Waiters.await(waiters, second, :connecting)

      assert %Waiters{froms: []} = Waiters.resolve(waiters, {:error, :connect_timeout})
      assert_received {^first_tag, {:error, :connect_timeout}}
      assert_received {^second_tag, {:error, :connect_timeout}}
    end
  end

  describe "stop/3" do
    test "fails queued callers and stops normally so a linked caller survives" do
      {from, tag} = caller()
      {:noreply, waiters} = Waiters.await(Waiters.new(), from, :connecting)

      assert {:stop, :normal, _waiters} = Waiters.stop(waiters, :boom, :connect_timeout)
      assert_received {^tag, {:error, :connect_timeout}}
    end

    test "holds a failure for a starter whose call has not arrived, then delivers it" do
      assert {:hold, waiters} = Waiters.stop(Waiters.new(self()), :boom, :connect_timeout)

      {from, _tag} = caller()

      assert {:stop, :normal, {:error, :connect_timeout}, _waiters} =
               Waiters.await(waiters, from, :closed)
    end

    test "stops with the given reason when nobody is waiting" do
      assert {:stop, :boom, _waiters} = Waiters.stop(Waiters.new(), :boom, :connect_timeout)
    end

    test "does not hold for a starter that already has its answer" do
      {from, _tag} = caller()
      {:reply, _reply, waiters} = Waiters.await(Waiters.new(self()), from, :reconnecting)

      assert {:stop, :boom, _waiters} = Waiters.stop(waiters, :boom, :connect_timeout)
    end

    test "does not hold once the first connection has succeeded" do
      waiters = Waiters.resolve(Waiters.new(self()), :ok)

      assert {:stop, :boom, _waiters} = Waiters.stop(waiters, :boom, :connect_timeout)
    end
  end

  defp caller do
    tag = make_ref()
    {{self(), tag}, tag}
  end
end
