defmodule Julep.HandlerTest do
  use ExUnit.Case, async: true

  alias Julep.Handler

  defmodule Scripted do
    # Every callback returns the result held as its state.
    def init(result), do: {:ok, result}
    def handle_upgrade(_response, result), do: result
    def handle_connect(result), do: result
    def handle_frame(_frame, result), do: result
    def handle_cast(_request, result), do: result
    def handle_info(_message, result), do: result
    def handle_call(_request, _from, result), do: result
    def handle_disconnect(_reason, result), do: result
  end

  describe "init/2" do
    test "keeps the module and the state it returns" do
      assert %Handler{module: Scripted, state: :state} = Handler.init(Scripted, :state)
    end
  end

  describe "handle_call/3" do
    test "replies" do
      assert {%Handler{state: :next}, {:reply, :pong}, :none} = call({:reply, :pong, :next})
    end

    test "replies and sends" do
      assert {%Handler{state: :next}, {:reply, :pong}, {:send, [:ping]}} =
               call({:reply, :pong, :next, {:send, :ping}})
    end

    test "leaves the reply to the callback" do
      assert {%Handler{state: :next}, :noreply, :none} = call({:noreply, :next})
    end

    test "leaves the reply to the callback and sends" do
      assert {%Handler{state: :next}, :noreply, {:send, [{:text, "a"}, {:text, "b"}]}} =
               call({:noreply, :next, {:send, [{:text, "a"}, {:text, "b"}]}})
    end

    test "replies and stops" do
      assert {%Handler{state: :next}, {:reply, :bye}, {:stop, :normal}} =
               call({:stop, :normal, :bye, :next})
    end

    test "stops without a reply" do
      assert {%Handler{state: :next}, :noreply, {:stop, :shutdown}} =
               call({:stop, :shutdown, :next})
    end
  end

  describe "handle_upgrade/2, handle_connect/1, handle_frame/2, handle_cast/2 and handle_info/2" do
    test "do nothing for {:noreply, state}" do
      for result <- results({:noreply, :next}) do
        assert {%Handler{state: :next}, :none} = result
      end
    end

    test "send for {:noreply, state, {:send, frame_or_frames}}" do
      for result <- results({:noreply, :next, {:send, [{:text, "a"}, :ping]}}) do
        assert {%Handler{state: :next}, {:send, [{:text, "a"}, :ping]}} = result
      end
    end

    test "wrap a single frame in a list" do
      for result <- results({:noreply, :next, {:send, {:text, "a"}}}) do
        assert {%Handler{state: :next}, {:send, [{:text, "a"}]}} = result
      end
    end

    test "stop for {:stop, reason, state}" do
      for result <- results({:stop, :normal, :next}) do
        assert {%Handler{state: :next}, {:stop, :normal}} = result
      end
    end
  end

  describe "handle_disconnect/2" do
    test "reconnects" do
      assert {%Handler{state: :next}, :reconnect} =
               Handler.handle_disconnect(handler({:reconnect, :next}), :remote_close)
    end

    test "stops with the handler's reason" do
      assert {%Handler{state: :next}, {:stop, :shutdown}} =
               Handler.handle_disconnect(handler({:stop, :shutdown, :next}), :remote_close)
    end
  end

  test "raises for a result outside the documented shapes" do
    handler = handler({:ok, :next})

    assert_raise FunctionClauseError, fn -> Handler.handle_connect(handler) end
    assert_raise CaseClauseError, fn -> Handler.handle_call(handler, :request, from()) end
    assert_raise CaseClauseError, fn -> Handler.handle_disconnect(handler, :remote_close) end
  end

  defp handler(result), do: Handler.init(Scripted, result)

  defp call(result), do: Handler.handle_call(handler(result), :request, from())

  defp from, do: {self(), make_ref()}

  defp results(result) do
    handler = handler(result)

    [
      Handler.handle_upgrade(handler, %Julep.Response{}),
      Handler.handle_connect(handler),
      Handler.handle_frame(handler, {:text, "hi"}),
      Handler.handle_cast(handler, :request),
      Handler.handle_info(handler, :message)
    ]
  end
end
