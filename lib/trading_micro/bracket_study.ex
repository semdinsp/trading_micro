defmodule TradingMicro.BracketStudy do
  @vol_lookback_s 20 * 60
  @sigma_horizon_s 5 * 60
  @min_returns 100
  @max_hold_s 3600
  @brackets [
    {0.5, 1.0},
    {1.0, 1.0},
    {1.0, 2.0},
    {1.0, 3.0},
    {2.0, 2.0},
    {2.0, 4.0},
    {:hold, 1800}
  ]
  @etfs ~w(SPY QQQ IWM)
  @first_look_end ~D[2026-11-09]
  @preregistered %{symbols: ~w(SPY QQQ), regime: "normal", bracket: {2.0, 4.0}}

  @moduledoc """
  Research: do 20-minute Donchian breakouts pay with an OCO bracket exit
  scaled to recent volatility, and does that depend on the vol regime?
  Read-only; nothing here trades. `mix micro.bracket` runs it.

  ## Trades

  Breakouts and entries are `TradingMicro.BreakoutStudy`'s: the same
  signal, warm-up, repeat rule and entry at the first quoted second at
  least 1s after the signal. At entry, `sigma` is the trailing realized
  volatility of log mid returns over the previous #{div(@vol_lookback_s, 60)} minutes, per
  elapsed second (a return across seconds with no quote counts all of
  them) and scaled to #{div(@sigma_horizon_s, 60)} minutes, in bps. A breakout with fewer than
  #{@min_returns} returns in that window, or a zero sigma, is skipped.

  Each bracket `{stop, target}` (in multiples of `sigma`) exits on the
  first quoted second whose signed mid-to-mid return is at or below
  `-stop × sigma` or at or above `target × sigma`, or at the mid after
  #{div(@max_hold_s, 60)} minutes or the last quote, whichever comes first. A stop is booked
  at that second's mid, so a gap through it costs the gap, as a stop
  order would. A target is booked at the target, as a resting limit
  would fill. `{:hold, s}` is a plain fixed hold, for comparison with
  `BreakoutStudy`.

  `net` subtracts one taker round trip (`SignatureStudy.round_trip_cost/3`)
  and, for stop exits, `:stop_slip` bps more, as a stand-in for a stop
  order filling worse than the mid in a fast market. The round trip uses
  the median spread over the whole range, not the spread at the breakout.

  ## Splits

  - **Regime:** the previous session's `vol_state` from trading_signal
    (`TradingMicro.Regimes`), so no split uses the day's own close. A
    session with no label is in the `"?"` column.
  - **Lévy area:** the 300s (cumulative OFI, mid) area from
    `BreakoutStudy`, agreeing (`:confirm`) or not (`:against`) with the
    breakout's direction; `:na` when it is missing or exactly 0.

  ## Significance

  Trades on one day overlap and share the day's tape, so the test is
  across days: `t` is the mean of the daily mean net returns over its
  standard error. With under 10 days it means little.

  ## The pre-registered cell

  The first look (#{@first_look_end}, sessions 2026-10-14 to #{@first_look_end}) tried
  about 40 cells. The best was stop 2σ / target 4σ on breakouts after a
  `normal` session. That cell, for SPY and QQQ together, was named then as
  the one to re-test, in a Claude session rather than a commit; it was
  first committed here on 2026-11-27. `@preregistered` holds it, and the
  report scores it separately before and after `@first_look_end`. Only
  the sessions after that date are out of sample.
  """

  alias TradingMicro.BreakoutStudy

  @doc "Brackets, in report order."
  def brackets, do: @brackets

  @doc """
  One symbol's trades for ET `date` from its `TradingMicro.Quotes.rth_series/3`
  `points`. Each is `%{day:, t:, dir:, sigma:, levy:, exits: %{bracket => {bps, :stop | :target | :time}}}`,
  with `levy` one of `:confirm`, `:against` or `:na`.
  """
  @spec day_trades(Date.t(), [map()]) :: [map()]
  def day_trades(date, points) do
    track = for(%{t: t, mid: m} when is_float(m) <- points, do: {t, m}) |> List.to_tuple()
    index = track |> Tuple.to_list() |> Enum.with_index() |> Map.new(fn {{t, _}, i} -> {t, i} end)

    for b <- BreakoutStudy.day_breakouts(date, points),
        i = index[b.t],
        e = entry(track, i, b.t + 1),
        e != nil,
        sigma = sigma(track, i),
        sigma != nil do
      %{
        day: date,
        t: b.t,
        dir: b.dir,
        sigma: sigma,
        levy: levy(b.dir, b.areas[300]),
        exits: Map.new(@brackets, &{&1, exit(track, e, b.dir, sigma, &1)})
      }
    end
  end

  defp entry(track, i, at),
    do: Enum.find((i + 1)..(tuple_size(track) - 1)//1, &(elem(elem(track, &1), 0) >= at))

  # Trailing realized vol per elapsed second, scaled to @sigma_horizon_s, in
  # bps. Seconds without a quote are folded into the next return, so they
  # add to the elapsed time instead of being read as 1s returns.
  defp sigma(track, i) do
    {t, _} = elem(track, i)

    {n, sq, elapsed} =
      Enum.reduce_while(i..1//-1, {0, 0.0, 0}, fn j, {n, sq, el} ->
        {tj, mj} = elem(track, j)
        {tp, mp} = elem(track, j - 1)

        if tj > t - @vol_lookback_s,
          do: {:cont, {n + 1, sq + :math.log(mj / mp) ** 2, el + tj - tp}},
          else: {:halt, {n, sq, el}}
      end)

    if n >= @min_returns and sq > 0,
      do: :math.sqrt(sq / elapsed * @sigma_horizon_s) * 10_000
  end

  defp levy(dir, a) when is_float(a) do
    cond do
      dir * a > 0 -> :confirm
      dir * a < 0 -> :against
      true -> :na
    end
  end

  defp levy(_, _), do: :na

  @doc """
  The exit of a trade entered at `track` index `e` in direction `dir`:
  `{signed bps, reason}`. `track` is a tuple of `{t, mid}`. A stop is
  booked at the mid that crossed it, a target at the target.
  """
  def exit(track, e, dir, _sigma, {:hold, secs}) do
    {te, me} = elem(track, e)
    last = tuple_size(track) - 1
    x = Enum.find(e..last//1, last, &(elem(elem(track, &1), 0) >= te + secs))
    {dir * (elem(elem(track, x), 1) / me - 1) * 10_000, :time}
  end

  def exit(track, e, dir, sigma, {stop, target}) do
    {te, me} = elem(track, e)
    last = tuple_size(track) - 1

    Enum.reduce_while(e..last//1, nil, fn j, _ ->
      {t, m} = elem(track, j)
      r = dir * (m / me - 1) * 10_000

      cond do
        r <= -stop * sigma -> {:halt, {r, :stop}}
        r >= target * sigma -> {:halt, {target * sigma, :target}}
        t - te >= @max_hold_s or j == last -> {:halt, {r, :time}}
        true -> {:cont, nil}
      end
    end)
  end

  ## Scoring

  @doc """
  Summary of `trades` (each with `:symbol`) under `bracket`, net of
  `costs` (`%{symbol => round trip bps}`) and `stop_slip` bps on stop
  exits: `n`, `mean`, `win`, `stop_rate`, `days`, `days_up`, `t`. `nil`
  when there are fewer than 10 trades.
  """
  @spec summarize([map()], term(), map(), number()) :: map() | nil
  def summarize(trades, bracket, costs, stop_slip \\ 0.0) do
    vals =
      for tr <- trades do
        {r, why} = tr.exits[bracket]
        {tr.day, r - costs[tr.symbol] - if(why == :stop, do: stop_slip, else: 0.0), why}
      end

    n = length(vals)

    if n >= 10 do
      daily =
        vals
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(fn {_, v} -> Enum.sum(v) / length(v) end)

      d = length(daily)
      dm = Enum.sum(daily) / d
      sd = :math.sqrt(Enum.sum(Enum.map(daily, &((&1 - dm) ** 2))) / max(d - 1, 1))

      %{
        n: n,
        mean: Enum.sum(Enum.map(vals, &elem(&1, 1))) / n,
        win: Enum.count(vals, &(elem(&1, 1) > 0)) / n,
        stop_rate: Enum.count(vals, &(elem(&1, 2) == :stop)) / n,
        days: d,
        days_up: Enum.count(daily, &(&1 > 0)),
        t: if(d > 1 and sd > 0, do: dm / (sd / :math.sqrt(d)))
      }
    end
  end

  @doc """
  Scores `trades` (each with `:symbol`). `regimes` maps a date to
  `%{vol: state}`; an unlabelled day is regime `"?"`. Returns:

  - `regimes`: the regime columns, `"all"` first.
  - `groups`: `%{key: name, rows: [%{bracket:, cells: %{regime => summary}}]}`
    per group (SPY+QQQ+IWM, then each symbol).
  - `levy`: `%{regime:, filter: :confirm | :against, cells: %{bracket => summary}}`
    for SPY+QQQ+IWM.
  - `prereg`: `%{label:, summary:}` for the pre-registered cell, before and
    after `@first_look_end`.

  A summary is `summarize/4`'s, or `nil`.
  """
  @spec evaluate([map()], map(), map(), keyword()) :: map()
  def evaluate(trades, regimes, costs, opts \\ []) do
    slip = Keyword.get(opts, :stop_slip, 0.0)
    trades = Enum.map(trades, &Map.put(&1, :regime, get_in(regimes, [&1.day, :vol]) || "?"))
    regime_cols = ["all" | trades |> Enum.map(& &1.regime) |> Enum.uniq() |> Enum.sort()]

    in_regime = fn
      ts, "all" -> ts
      ts, r -> Enum.filter(ts, &(&1.regime == r))
    end

    groups =
      for {name, syms} <- [{"SPY+QQQ+IWM", @etfs} | symbol_groups(trades)],
          ts = Enum.filter(trades, &(&1.symbol in syms)),
          ts != [] do
        %{
          key: name,
          rows:
            for b <- @brackets do
              %{
                bracket: b,
                cells: Map.new(regime_cols, &{&1, summarize(in_regime.(ts, &1), b, costs, slip)})
              }
            end
        }
      end

    etf = Enum.filter(trades, &(&1.symbol in @etfs))

    levy =
      for r <- regime_cols, f <- [:confirm, :against] do
        ts = etf |> in_regime.(r) |> Enum.filter(&(&1.levy == f))
        %{regime: r, filter: f, cells: Map.new(@brackets, &{&1, summarize(ts, &1, costs, slip)})}
      end

    pr = @preregistered

    cell =
      Enum.filter(trades, &(&1.symbol in pr.symbols and &1.regime == pr.regime))

    {before, later} = Enum.split_with(cell, &(Date.compare(&1.day, @first_look_end) != :gt))

    prereg =
      for {label, ts} <- [
            {"to #{@first_look_end} (in sample)", before},
            {"after (out of sample)", later}
          ] do
        %{label: label, summary: summarize(ts, pr.bracket, costs, slip)}
      end

    %{regimes: regime_cols, groups: groups, levy: levy, prereg: prereg}
  end

  defp symbol_groups(trades),
    do: trades |> Enum.map(& &1.symbol) |> Enum.uniq() |> Enum.sort() |> Enum.map(&{&1, [&1]})

  ## Output

  @doc "The report for `evaluate/4`'s result."
  @spec format(map(), Date.t(), Date.t(), map(), [String.t()]) :: String.t()
  def format(result, from, to, costs, notes \\ []) do
    cols = result.regimes

    groups =
      Enum.map_join(result.groups, "\n", fn g ->
        cost = costs[g.key]
        head = if cost, do: "#{g.key} (round trip #{f(cost, 2)} bps)", else: g.key

        head <>
          "\n" <>
          table_header("bracket", cols) <>
          Enum.map_join(g.rows, "", fn r ->
            row(label(r.bracket), Enum.map(cols, &r.cells[&1]))
          end)
      end)

    levy =
      table_header("regime / area", Enum.map(@brackets, &label/1)) <>
        Enum.map_join(result.levy, "", fn r ->
          row("#{r.regime} #{r.filter}", Enum.map(@brackets, &r.cells[&1]))
        end)

    pr = @preregistered

    prereg =
      Enum.map_join(result.prereg, "\n", fn %{label: l, summary: s} ->
        String.pad_trailing(l, 28) <> long_cell(s)
      end)

    """
    Donchian 20m breakouts with volatility-scaled bracket exits, #{from} to #{to}, RTH only

    ## Pre-registered: #{Enum.join(pr.symbols, "+")}, previous session #{pr.regime}, #{label(pr.bracket)}
    #{prereg}

    ## By symbol and previous session's vol regime (net bps / day t / days up)
    #{groups}
    ## SPY+QQQ+IWM by 300s Lévy area (net bps / day t / days up)
    #{levy}
    S a / T b: stop at a × sigma, target at b × sigma, else exit at #{div(@max_hold_s, 60)}m. sigma: trailing
    #{div(@vol_lookback_s, 60)}m realized vol of mid returns per elapsed second, scaled to #{div(@sigma_horizon_s, 60)}m. Stops
    exit at the mid that crossed them, targets at the target. net: after one taker
    round trip at the range's median spread (and --stop-slip on stops).
    t: mean of daily means over its standard error, across days; days up: days whose
    mean net trade was above 0. Many cells are shown, so expect a few |t| > 2 by chance;
    only the pre-registered cell after #{@first_look_end} is a clean test.
    #{Enum.join(notes, "\n")}
    """
  end

  defp table_header(first, cols),
    do:
      String.pad_trailing(first, 18) <>
        Enum.map_join(cols, &String.pad_leading(to_string(&1), 21)) <> "\n"

  defp row(first, cells),
    do: String.pad_trailing(first, 18) <> Enum.map_join(cells, &short_cell/1) <> "\n"

  defp short_cell(nil), do: String.pad_leading("-", 21)

  defp short_cell(s),
    do:
      String.pad_leading(
        "#{f(s.mean, 2)} #{if s.t, do: f(s.t, 1), else: "n/a"} #{s.days_up}/#{s.days}",
        21
      )

  defp long_cell(nil), do: "fewer than 10 trades"

  defp long_cell(s) do
    "n #{s.n}, net #{f(s.mean, 2)} bps, win #{round(s.win * 100)}%, stopped #{round(s.stop_rate * 100)}%, " <>
      "days up #{s.days_up}/#{s.days}, t #{if s.t, do: f(s.t, 2), else: "n/a"}"
  end

  defp label({:hold, s}), do: "hold #{div(s, 60)}m"
  defp label({a, b}), do: "S #{a} / T #{b}"

  defp f(x, d), do: :erlang.float_to_binary(x * 1.0, decimals: d)
end
