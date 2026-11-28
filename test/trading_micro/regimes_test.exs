defmodule TradingMicro.RegimesTest do
  use ExUnit.Case, async: true

  alias TradingMicro.Regimes

  defp row(date, vol), do: %{session_date: date, vol_state: vol, trend_state: "down"}

  test "labels each trading day from the previous trading day, across weekends and holidays" do
    rows = [
      row(~D[2026-11-20], "calm"),
      row(~D[2026-11-23], "normal"),
      row(~D[2026-11-25], "stressed")
    ]

    # Mon 11-23 takes Fri 11-20; Thanksgiving 11-26 is skipped, so Fri 11-27
    # takes Wed 11-25; Wed 11-25 has no Tue 11-24 row, so it is unlabelled
    # rather than taking Monday's.
    {labels, missing} = Regimes.label(rows, ~D[2026-11-21], ~D[2026-11-27])

    assert labels == %{
             ~D[2026-11-23] => %{vol: "calm", trend: "down"},
             ~D[2026-11-24] => %{vol: "normal", trend: "down"},
             ~D[2026-11-27] => %{vol: "stressed", trend: "down"}
           }

    assert missing == [~D[2026-11-25]]
  end

  test "labels today before trading_signal has written today's row" do
    {labels, []} = Regimes.label([row(~D[2026-11-25], "normal")], ~D[2026-11-27], ~D[2026-11-27])
    assert labels[~D[2026-11-27]].vol == "normal"
  end

  test "falls back to an empty map when trading_signal is unreachable" do
    assert {%{}, note} =
             Regimes.previous_session(:nope@nohost, ~D[2026-11-02], ~D[2026-11-03])

    assert note =~ "unavailable"
  end
end
