defmodule TradingMicro.BracketStudyTest do
  use ExUnit.Case, async: true

  alias TradingMicro.BracketStudy

  @date ~D[2026-10-15]
  @open 1_792_071_000

  # A slow slide for 25 minutes, then a climb that clears the 20-minute
  # high, with a one-tick wiggle so realized volatility isn't zero.
  defp mid(i) do
    base = if i < 1500, do: 100.0 - 0.0001 * i, else: 99.85 + (i - 1500) * 0.001
    base + if(rem(i, 2) == 0, do: 0.0005, else: 0.0)
  end

  defp points(n, f),
    do: for(i <- 0..(n - 1), do: %{t: @open + i, mid: f.(i), ofi: 0.0, net_volume: 0.0})

  defp track(mids), do: mids |> Enum.with_index(fn m, i -> {@open + i, m} end) |> List.to_tuple()

  describe "exit/5" do
    test "stops out when the signed return reaches -stop × sigma" do
      # Long from 100; sigma 10 bps; stop 1σ = 99.90.
      t = track([100.0, 99.95, 99.89, 100.5])
      assert {r, :stop} = BracketStudy.exit(t, 0, 1, 10.0, {1.0, 2.0})
      assert_in_delta r, -11.0, 0.01
    end

    test "takes profit at target × sigma, and short trades are signed" do
      t = track([100.0, 99.9, 99.79, 101.0])
      assert {r, :target} = BracketStudy.exit(t, 0, -1, 10.0, {1.0, 2.0})
      assert_in_delta r, 21.0, 0.01
    end

    test "exits at the last quote when neither level is hit" do
      t = track([100.0, 100.01, 100.02])
      assert {r, :time} = BracketStudy.exit(t, 0, 1, 10.0, {1.0, 2.0})
      assert_in_delta r, 2.0, 0.01
    end

    test "a fixed hold exits at the first quote at or after the hold" do
      t = track(Enum.map(0..10, &(100.0 + &1 * 0.01)))
      assert {r, :time} = BracketStudy.exit(t, 0, 1, nil, {:hold, 5})
      assert_in_delta r, 5.0, 0.01
    end
  end

  test "day_trades/2 finds the upside breakout with a positive sigma and every bracket's exit" do
    trades = BracketStudy.day_trades(@date, points(5_000, &mid/1))
    tr = Enum.find(trades, &(&1.dir == 1 and &1.t - @open > 1500))

    assert tr
    assert tr.sigma > 0
    assert tr.levy in [:confirm, :against, :na]
    assert Map.keys(tr.exits) |> Enum.sort() == Enum.sort(BracketStudy.brackets())
  end

  test "day_trades/2 skips a breakout without 100 returns of history" do
    sparse = points(5_000, &mid/1) |> Enum.take_every(15)
    assert BracketStudy.day_trades(@date, sparse) == []
  end

  test "summarize/4 nets costs and stop slip and tests across days" do
    trades =
      for d <- 0..4, k <- 0..3 do
        why = if k == 0, do: :stop, else: :target
        %{symbol: "SPY", day: Date.add(@date, d), exits: %{{1.0, 2.0} => {2.0 + d, why}}}
      end

    s = BracketStudy.summarize(trades, {1.0, 2.0}, %{"SPY" => 1.0}, 0.5)
    assert s.n == 20
    assert s.days == 5 and s.days_up == 5
    assert_in_delta s.mean, 3.0 - 0.5 / 4, 1.0e-9
    assert_in_delta s.stop_rate, 0.25, 1.0e-9
    assert s.t > 2

    assert BracketStudy.summarize(Enum.take(trades, 9), {1.0, 2.0}, %{"SPY" => 1.0}) == nil
  end

  test "evaluate/4 and format/5 run end to end and split the pre-registered cell at the first look" do
    exits = fn r -> Map.new(BracketStudy.brackets(), &{&1, {r, :time}}) end

    trades =
      for d <- [~D[2026-11-02], ~D[2026-11-03], ~D[2026-11-16], ~D[2026-11-17]],
          sym <- ~w(SPY QQQ),
          k <- 0..5 do
        %{symbol: sym, day: d, t: k, dir: 1, sigma: 5.0, levy: :confirm, exits: exits.(k * 1.0)}
      end

    regimes = Map.new(trades, &{&1.day, %{vol: "normal"}})
    costs = %{"SPY" => 0.5, "QQQ" => 0.5}
    result = BracketStudy.evaluate(trades, regimes, costs)

    assert [%{summary: before}, %{summary: later}] = result.prereg
    assert before.n == 24 and before.days == 2
    assert later.n == 24 and later.days == 2

    report = BracketStudy.format(result, ~D[2026-11-02], ~D[2026-11-17], costs, ["note"])
    assert report =~ "Pre-registered: SPY+QQQ, previous session normal, S 2.0 / T 4.0"
    assert report =~ "after (out of sample)"
    assert report =~ "SPY (round trip 0.50 bps)"
    assert report =~ "note"
  end
end
