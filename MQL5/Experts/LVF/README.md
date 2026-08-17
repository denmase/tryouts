# LVF — Liquidity / Value / Flow

A self-contained MQL5 expert advisor for EURUSD, GBPUSD and XAUUSD.

Every indicator is computed inside `LiquidityValueFlow.mq5` from raw rates and
raw ticks. No `iCustom`, no indicator handles, no external `.mqh` beyond
`Trade.mqh`. Drop it in `MQL5/Experts/`, compile, attach to one chart — it
trades all three symbols from that single instance.

---

## The model

Price is an auction. Four questions decide a trade, and the EA answers each
with its own engine:

| | Question | Engine |
|---|---|---|
| **WHERE** | Is this a location that pays? | Volume Profile — POC, value area, LVNs, naked POCs |
| **WHAT** | Did something just break? | Liquidity sweep detector over a pool map |
| **WHO** | Is the other side actually there? | Tick-rule delta, CVD divergence, absorption |
| **FAIR** | What did the crowd pay? | Anchored VWAP lattice with volume-weighted σ |

The setup it hunts is one trade: **a stop-run beyond a liquidity pool that
fails, at a location outside value, with flow showing the aggressors got
absorbed.** Stop beyond the sweep extreme, scale at the POC, run to a thin
node or an untested POC.

### What makes it not a signal-stack

**Evidence combines as log odds, not as an AND chain.** Each engine emits a
signed score in `[-1,+1]`. They are accumulated as weighted log odds on a base
rate and squashed into a probability `p`. Independent confirmations compound;
one weak component degrades conviction instead of vetoing the trade outright,
and one strongly contrary component can veto on its own.

**Size is fractional Kelly on the setup's own geometry.** `p` and the setup's
reward:risk feed a Kelly stake, scaled down hard and then capped. A 0.72
setup gets meaningfully more size than a 0.57 one. The Kelly fraction default
is deliberately tiny (0.02) because `p` is an *estimate*, not a known
probability — full Kelly on an estimated edge is how accounts die.

**Trades are managed against a VWAP anchored at the sweep bar.** While price
holds the volume-weighted average of everyone who transacted since the stop
run, the reversal thesis is alive. Acceptance below it is a structural exit
regardless of where the stop sits. Evaluated on bar close only — an intrabar
wick through it is noise.

**Currency exposure is netted, not correlation-tabled.** Long EURUSD, long
GBPUSD and long XAUUSD are one large short-USD position wearing three
tickers. Every trade is decomposed into base/quote legs and net exposure per
currency is capped, weighted by risk actually staked. No correlation matrix to
go stale.

**The playbook is regime-conditional.** Value migration (developing POC vs
prior session POC, in ATR units, confirmed by session-VWAP drift) splits
balance from trend. In balance the EA fades sweeps back toward the POC and
*vetoes* sweeps that reverse away from it. In a migrating market it only takes
sweeps in the direction value is moving.

---

## Indicator internals

**Volume Profile** — built from M1 bars over the session anchor. Each bar's
volume is spread across the bins its range covers and split buy/sell by close
location, so every shelf remembers whether it was accumulated or distributed
(`ProfileImbalance` reads that back at the entry price). Value area expands
from the POC taking the fatter neighbouring pair. LVNs are local minima below
a fraction of mean bin volume — the air pockets price traverses fast, used as
targets. Prior-session POCs are tracked and marked tested/untested; untested
ones are unfinished auctions and make the best second targets.

**Order flow** — two reconstructions, deliberately never mixed:
1. *Per-bar delta series* from M1 close-location weighting, one `CopyRates`
   for the whole window. Always available, consistent scale, used for CVD and
   price/delta divergence.
2. *Tick-rule micro delta* on the last closed bar from real bid/ask ticks via
   `CopyTicksRange`. Mid-price direction classifies each tick as aggressive
   buy or sell (Lee-Ready style — the honest approach in FX, where there is no
   traded volume). Absorption is one-sidedness of aggression divided by the
   efficiency ratio (net range ÷ total tick path): one side pounding the tape
   while price churns is passive size absorbing them.

The panel shows `ticks` or `proxy` so you always know which is live.

**Liquidity map** — fractal pivots, prior day H/L, Asian range extremes.
Pivots within an ATR-scaled tolerance merge into clusters; a cluster of equal
highs is *engineered* liquidity and carries the heaviest weight. Pools are
stamped with their **confirmation** time, not the pivot bar's own time — a
fractal is not knowable until `w` bars later, and stamping the pivot bar would
smuggle lookahead into every backtest.

**Sweep detection** — pierce a pool by between `MinPen` and `MaxPen` ATR
(beyond that it is a breakout, not a sweep), reject with a wick, close back
through the pool within `ReclaimBars`, and never re-break it since. Quality is
a weighted blend of pool strength, wick sharpness, reclaim speed, volume
z-score, penetration depth and freshness.

**Anchored VWAP lattice** — session, week, last swing high, last swing low,
and the sweep bar. σ from the volume-weighted second moment, not a stdev of
closes. When two or more anchors stack inside a tight band that is a
high-energy node: leaning on it scores positive, trading through it scores
negative.

---

## Risk

- Per-trade risk: fractional Kelly, capped by `InpRiskCapPct` (0.90% default)
- Damped when ATR percentile > 0.80 (high vol costs more in slippage/gaps)
- Net exposure cap per currency, risk-weighted
- Daily loss kill switch; optional peak-equity trail
- Structural stop beyond the sweep extreme + ATR buffer + spread, with a
  directional sanity check (rejects if price slipped back through the extreme)
- Broker minimum-stop distance respected, with spread as a floor
- Scale at T1 (price, not R multiple), break-even, ATR chandelier trail
- Time stop for trades that go nowhere
- Spread filter as a fraction of ATR; session and Friday-cutoff windows
- Positions are re-adopted into the book after a restart or recompile

## Key inputs

| Input | Default | Note |
|---|---|---|
| `InpSymbols` | `EURUSD,GBPUSD,XAUUSD` | one instance trades all |
| `InpSignalTF` | M15 | profiles come from M1, VWAPs from M5 |
| `InpAutoGMTOffset` | true | detects the broker offset live; see below |
| `InpGMTOffsetWinter` | 2 | fallback **standard-time** offset (FBS/EET = 2) |
| `InpBrokerDST` | DST_EU | fallback DST rule, used in the tester |
| `InpMinProbability` | 0.56 | raise to trade less and better |
| `InpRiskCapPct` | 0.90 | hard ceiling per trade |
| `InpKellyFraction` | 0.020 | see note above; raising this is not free |
| `InpMaxCurrencyR` | 1.60 | net per-currency exposure cap |
| `InpMinRR` | 1.45 | on the blended scale-out plan |

---

## Honest limitations

Read these before risking money.

- **The broker GMT offset is detected live but declared in the tester.**
  Live it comes from `TimeTradeServer() − TimeGMT()`, re-checked hourly, so
  DST switchovers on either side are picked up without a restart. In the
  Strategy Tester those clocks are modelled rather than real, so the tester
  falls back to `InpGMTOffsetWinter` plus `InpBrokerDST`. Set the winter
  value to your server's **standard-time** offset (EET brokers, FBS included:
  `2`) and leave the rule on `DST_EU` unless your server says otherwise. The
  panel prints the resolved offset and the GMT clock — if that clock is
  wrong, every session anchor is wrong with it, and it will look like bad
  signals rather than a bad clock.
- **Live detection depends on the host machine's timezone being right.**
  `TimeGMT()` is derived from the OS clock and its timezone setting, not from
  the network. A VPS left on the wrong timezone yields a wrong offset. For a
  UK host this hides all winter, because London and GMT coincide until the
  last Sunday in March.
- **The weights are hand-set priors, not fitted.** `p` is a well-behaved
  ranking score; it is *not* a calibrated probability until you have measured
  hit rate by `p` bucket on your own broker's data. Until then treat Kelly
  sizing as "more conviction, more size", not as a literal edge estimate.
- **FX has no traded volume.** Tick volume and tick-rule classification are
  proxies. They are reasonable and widely used, but a volume profile on FX
  tick counts is not a CME footprint.
- **Tick-level backtests need real tick history.** In "Open prices" or "1
  minute OHLC" modes the tick-rule engine silently falls back to the bar
  proxy — the panel will read `proxy`. Results will differ from live.
- **Untested against live spreads and slippage.** No walk-forward has been
  run. Test on your own broker's data and demo it before it sees size.
- Naked POC tracking spans `MAX_NPOC` (10) sessions and resets on restart.

## License / status

Reference implementation. Trade it at your own risk, after your own testing.
