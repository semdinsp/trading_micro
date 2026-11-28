defmodule Mix.Tasks.Micro.Bracket do
  @shortdoc "Scores Donchian breakouts with volatility-scaled bracket exits, by vol regime"

  @moduledoc """
  Research over recorded RTH seconds: do 20-minute Donchian breakouts pay
  with a stop and target scaled to trailing realized volatility, and does
  that change with the vol regime? See `TradingMicro.BracketStudy`.

      mix micro.bracket                          # 2026-10-14 to today (ET)
      mix micro.bracket 2026-10-14 2026-11-26
      mix micro.bracket --stop-slip 0.5

  Options: `--stop-slip` extra bps charged on stop exits (default 0),
  `--notional` order size in dollars for the cost (default 100000).

  The regime split reads trading_signal's `regime_sessions` over `:erpc`
  (`TradingMicro.Regimes`); without trading_signal it runs without it.

  Read-only. It starts the Repo and a uniquely named distributed node,
  not the recorder, so it is safe to run next to a live server. Run it
  after the close: a session still in progress is scored as far as it has
  got.
  """

  use Mix.Task

  alias TradingMicro.BracketStudy
  alias TradingMicro.Quotes
  alias TradingMicro.Session
  alias TradingMicro.SignatureStudy

  @switches [stop_slip: :float, notional: :integer]
  @default_from ~D[2026-10-14]
  @table "live_second_quotes"

  @impl true
  def run(args) do
    {opts, dates} = OptionParser.parse!(args, strict: @switches)

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started([:postgrex, :ecto_sql, :tzdata])
    {:ok, _} = TradingMicro.Repo.start_link(pool_size: 2)

    {from, to} =
      case dates do
        [] -> {@default_from, Session.et_date(DateTime.utc_now())}
        [d] -> Date.from_iso8601!(d) |> then(&{&1, &1})
        [a, b] -> {Date.from_iso8601!(a), Date.from_iso8601!(b)}
      end

    symbols = Application.get_env(:trading_micro, :symbols, [])

    # Only the mean mid per symbol is needed for the cost, so keep a running
    # {sum, count} rather than every mid of every session.
    {trades, price_sums} =
      for date <- Date.range(from, to),
          symbol <- symbols,
          points = Quotes.rth_series(symbol, date, @table),
          points != [],
          reduce: {[], %{}} do
        {acc, sums} ->
          {sum, count} =
            for %{mid: mid} when is_float(mid) <- points, reduce: {0.0, 0} do
              {s, c} -> {s + mid, c + 1}
            end

          found =
            date |> BracketStudy.day_trades(points) |> Enum.map(&Map.put(&1, :symbol, symbol))

          {found ++ acc,
           Map.update(sums, symbol, {sum, count}, fn {s, c} -> {s + sum, c + count} end)}
      end

    mean_mids = for {s, {sum, n}} <- price_sums, n > 0, into: %{}, do: {s, [sum / n]}

    costs =
      symbols
      |> SignatureStudy.costs(from, to, mean_mids, Keyword.get(opts, :notional, 100_000), @table)
      |> Map.new(fn {s, c} -> {s, c.round_trip_bps} end)

    {trades, uncosted} = Enum.split_with(trades, &Map.has_key?(costs, &1.symbol))
    dropped = uncosted |> Enum.map(& &1.symbol) |> Enum.uniq()
    {regimes, regime_note} = regimes(from, to)
    slip = Keyword.get(opts, :stop_slip, 0.0)

    result = BracketStudy.evaluate(trades, regimes, costs, stop_slip: slip)
    days = trades |> Enum.map(& &1.day) |> Enum.uniq() |> length()

    Mix.shell().info(
      BracketStudy.format(result, from, to, costs, [
        "Source: #{@table}, #{length(trades)} trades over #{days} session(s); stop slip #{slip} bps.",
        regime_note
        | if(dropped == [],
            do: [],
            else: ["Dropped (no spread or price for a cost): #{Enum.join(dropped, ", ")}."]
          )
      ])
    )
  end

  # trading_signal runs on the hub's host.
  defp regimes(from, to) do
    with hub when is_atom(hub) and hub != nil <- Application.get_env(:trading_micro, :hub_node),
         [_, host] <- hub |> Atom.to_string() |> String.split("@"),
         :ok <- distribute(host) do
      TradingMicro.Regimes.previous_session(:"trading_signal@#{host}", from, to)
    else
      {:error, reason} ->
        {%{}, "Regimes: no distributed node (#{inspect(reason)}); no regime split."}

      _ ->
        {%{}, "Regimes: no :hub_node configured to find trading_signal's host; no regime split."}
    end
  end

  defp distribute(host) do
    cond do
      Node.alive?() ->
        :ok

      match?(
        {:ok, _},
        Node.start(:"micro_bracket_#{System.unique_integer([:positive])}@#{host}", :longnames)
      ) ->
        :ok

      true ->
        {:error, :node_start_failed}
    end
  end
end
