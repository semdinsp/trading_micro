defmodule TradingMicro.Regimes do
  @moduledoc """
  Session regime labels from trading_signal's `regime_sessions`, read over
  `:erpc` (`TradingSignal.Regime.sessions_between/2`). The caller must
  already be a distributed node.

  Each trading day is labelled with the *previous trading day's* vol and
  trend state (by `TradingMicro.Session`'s calendar), so a split by regime
  never uses the day's own close, and today is labelled before
  trading_signal writes today's row. A day whose previous trading day has
  no row is left unlabelled and named in the note, rather than taking an
  older label.

  The labels are read live, so a trading_signal backfill or a change to its
  VIX bands relabels past sessions.
  """

  alias TradingMicro.Session

  @doc """
  `{%{date => %{vol: state, trend: state}}, note}` for the trading days in
  `[from, to]`. When trading_signal can't be reached the map is empty and
  the note says why.
  """
  @spec previous_session(node(), Date.t(), Date.t()) :: {map(), String.t()}
  def previous_session(signal, from, to) do
    rows =
      :erpc.call(
        signal,
        TradingSignal.Regime,
        :sessions_between,
        [Date.add(from, -10), to],
        :timer.seconds(30)
      )

    {map, missing} = label(rows, from, to)

    gaps =
      if missing == [],
        do: "",
        else: " Unlabelled (no row for the previous session): #{Enum.join(missing, ", ")}."

    {map,
     "Regimes: #{map_size(map)} sessions labelled from trading_signal's regime_sessions (previous session's label).#{gaps}"}
  catch
    kind, reason -> {%{}, "Regimes: unavailable (#{inspect({kind, reason})}); no regime split."}
  end

  @doc """
  Labels each trading day in `[from, to]` from the `rows` entry (maps with
  `:session_date`, `:vol_state`, `:trend_state`) for its previous trading
  day. Returns `{labels, unlabelled_dates}`.
  """
  @spec label([map()], Date.t(), Date.t()) :: {map(), [Date.t()]}
  def label(rows, from, to) do
    by_date = Map.new(rows, &{&1.session_date, &1})

    {labels, missing} =
      for d <- Date.range(from, to, 1), trading_day?(d), reduce: {%{}, []} do
        {labels, missing} ->
          case by_date[previous_trading_day(d)] do
            nil -> {labels, [d | missing]}
            row -> {Map.put(labels, d, %{vol: row.vol_state, trend: row.trend_state}), missing}
          end
      end

    {labels, Enum.reverse(missing)}
  end

  defp trading_day?(date), do: Session.day(date).rth != nil

  defp previous_trading_day(date) do
    date |> Date.add(-1) |> Stream.iterate(&Date.add(&1, -1)) |> Enum.find(&trading_day?/1)
  end
end
