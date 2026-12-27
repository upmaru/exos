defmodule ExOS.Provider.ObserverTest do
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture
  alias ExOS.Provider.{Outcomes, Server}

  test "a receipt is sent at each change" do
    provider = provider()
    observer = observe(provider.socket)
    submit(provider, admitted(provider))

    assert {%{"type" => "receipt", "receipt" => %{"stage" => "claimed"}}, observer} =
             read_frame(observer)

    assert {%{"type" => "receipt", "receipt" => %{"stage" => "completed"}}, _} =
             read_frame(observer)
  end

  test "an outcome is kept across restarts until ExOS acknowledges it" do
    provider = provider()
    :ok = Outcomes.report(Server.outcomes(provider.name), 4211, 201, "container-1")
    :ok = stop_supervised(provider.name)
    provider = provider([], state_directory: provider.directory)
    outcomes = Server.outcomes(provider.name)

    {frame, observer} = read_frame(observe(provider.socket))

    assert %{
             "type" => "outcome",
             "sequence" => 4211,
             "status" => 201,
             "resource" => "container-1"
           } = frame

    # Sent, but not acknowledged: the next connection gets it again.
    :gen_tcp.close(elem(observer, 0))
    {^frame, observer} = read_frame(observe(provider.socket))

    # One that ended meanwhile follows the acknowledgement.
    :ok = Outcomes.report(outcomes, 4212, nil)
    assert silent?(observer)
    send_frame(observer, %{"type" => "acknowledge", "id" => frame["id"]})
    {next, observer} = read_frame(observer)
    assert %{"sequence" => 4212, "status" => nil, "resource" => nil} = next
    send_frame(observer, %{"type" => "acknowledge", "id" => next["id"]})
    assert silent?(observer)
    assert Outcomes.pending(outcomes) == []

    :ok = Outcomes.report(outcomes, 4213, 200)
    assert {%{"sequence" => 4213}, _} = read_frame(observer)
  end

  test "outcomes beyond the limit become one gap with its range and count" do
    provider = provider([], outcome_limit: 2)
    outcomes = Server.outcomes(provider.name)
    for sequence <- [10, 11, 14, 12, 13], do: :ok = Outcomes.report(outcomes, sequence, 200)

    assert [%{"sequence" => 10}, %{"sequence" => 11}, gap] = Outcomes.pending(outcomes)
    assert %{"type" => "gap", "first_sequence" => 12, "last_sequence" => 14, "count" => 3} = gap

    # That gap was handed out, so a later one is separate and nothing counts twice.
    :ok = Outcomes.report(outcomes, 15, 200)

    assert [_, _, ^gap, %{"type" => "gap", "first_sequence" => 15, "count" => 1}] =
             Outcomes.pending(outcomes)
  end

  test "an unknown frame closes the connection" do
    provider = provider()
    {socket, ""} = observer = observe(provider.socket)
    send_frame(observer, %{"type" => "other"})
    assert <<0x88, _, 1008::16, _::binary>> = read_to_end(socket)
  end
end
