defmodule TradingMicro.Regimes do
  @moduledoc """
  Session regime labels from trading_signal's `regime_sessions`, read over
  `:erpc` (`TradingSignal.Regime.sessions_between/2`). The caller must
  already be a distributed node.

  Each session is labelled with the *previous* session's vol and trend
  state, so a split by regime never uses the day's own close.
  """

  @doc """
  `{%{date => %{vol: state, trend: state}}, note}` for sessions in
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

    map =
      rows
      |> Enum.chunk_every(2, 1, :discard)
      |> Map.new(fn [prev, cur] ->
        {cur.session_date, %{vol: prev.vol_state, trend: prev.trend_state}}
      end)

    {map,
     "Regimes: #{map_size(map)} sessions labelled from trading_signal's regime_sessions (previous session's label)."}
  catch
    kind, reason -> {%{}, "Regimes: unavailable (#{inspect({kind, reason})}); no regime split."}
  end
end
