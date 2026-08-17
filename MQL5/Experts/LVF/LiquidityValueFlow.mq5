//+------------------------------------------------------------------+
//|                                        LiquidityValueFlow.mq5    |
//|                                                                  |
//|  L V F   -   Liquidity / Value / Flow  auction engine            |
//|                                                                  |
//|  A self-contained multi-symbol expert advisor. Every indicator    |
//|  it uses is computed inside this file from raw rates and raw      |
//|  ticks. There is no iCustom, no external indicator handle, and    |
//|  no dependency beyond the standard CTrade wrapper.                |
//|                                                                  |
//|  ---------------------------------------------------------------  |
//|  THE MODEL                                                        |
//|  ---------------------------------------------------------------  |
//|  Price is an auction. Four questions decide a trade:              |
//|                                                                  |
//|    WHERE   Volume Profile      value area, POC, low volume nodes  |
//|    WHAT    Liquidity Sweep     a stop-run that failed             |
//|    WHO     Order Flow          tick-rule delta, absorption        |
//|    FAIR    Anchored VWAP       lattice of anchors + sigma bands   |
//|                                                                  |
//|  Evidence is not combined with an AND chain. Each component emits |
//|  a signed score in [-1,+1]; scores are accumulated as weighted    |
//|  LOG ODDS on top of a base rate, producing a calibrated-ish       |
//|  probability p. Position size is a capped fractional Kelly stake  |
//|  derived from p and the geometric reward:risk of the setup, so    |
//|  conviction maps continuously onto risk instead of stepwise.      |
//|                                                                  |
//|  Trades are managed against a VWAP anchored at the sweep bar --   |
//|  the reversal is alive while price holds the volume-weighted      |
//|  average of everyone who transacted since the stop-run.           |
//+------------------------------------------------------------------+
#property copyright "LVF Auction Engine"
#property link      ""
#property version   "1.00"

#include <Trade\Trade.mqh>

//==================================================================//
//  COMPILE TIME LIMITS                                              //
//==================================================================//
#define MAX_SYMBOLS      8
#define MAX_BINS       360     // volume profile resolution ceiling
#define MAX_POOLS       48     // tracked liquidity pools per symbol
#define MAX_LVN         12     // low volume nodes retained per profile
#define MAX_PIVOTS      64
#define MAX_NPOC        10     // naked (untested) point of control memory
#define FLOW_BARS      120     // cumulative delta ring length
#define MAX_M1        3000
#define MAX_M5        4200
#define MAX_SIG        600
#define MAX_POS         32
#define OBJ_PREFIX  "LVF_"

//==================================================================//
//  ENUMS                                                            //
//==================================================================//
enum ENUM_REGIME
  {
   REGIME_BALANCE = 0,        // rotational, value accepted
   REGIME_MIGRATE_UP,         // value migrating higher
   REGIME_MIGRATE_DOWN        // value migrating lower
  };

enum ENUM_POOLKIND
  {
   POOL_SWING = 0,            // single pivot
   POOL_EQUAL,                // clustered equal highs/lows = engineered liquidity
   POOL_PDHL,                 // prior day high / low
   POOL_ASIA                  // asian range extreme
  };

enum ENUM_FLOWMODE
  {
   FLOW_AUTO = 0,             // real ticks when available, proxy otherwise
   FLOW_TICKS,                // force real tick reconstruction
   FLOW_PROXY                 // force M1 close-location proxy
  };

enum ENUM_DSTRULE
  {
   DST_NONE = 0,              // server stays on one offset all year
   DST_EU,                    // EET/EEST -- last Sun Mar to last Sun Oct
   DST_US                     // 2nd Sun Mar to 1st Sun Nov
  };

//==================================================================//
//  INPUTS                                                           //
//==================================================================//
input group                 "=== Universe ==="
input string   InpSymbols            = "EURUSD,GBPUSD,XAUUSD";  // Symbols (comma separated)
input ENUM_TIMEFRAMES InpSignalTF    = PERIOD_M15;              // Signal timeframe
input long     InpMagic              = 20260817;                // Magic number
input bool     InpAutoGMTOffset      = true;                    // Auto-detect broker GMT offset (live)
input int      InpGMTOffsetWinter    = 2;                       // Fallback: broker STANDARD-time offset (hours)
input ENUM_DSTRULE InpBrokerDST      = DST_EU;                  // Fallback: broker DST rule (tester / detect fail)

input group                 "=== Volume Profile ==="
input int      InpVPBins             = 220;                     // Profile bins (resolution)
input double   InpValueAreaPct       = 0.70;                    // Value area coverage
input double   InpLVNFactor          = 0.42;                    // LVN threshold (x mean bin volume)
input int      InpSessionAnchorHour  = 0;                       // Session anchor hour (GMT)
input bool     InpUseRealVolume      = false;                   // Prefer real volume if broker supplies it

input group                 "=== Order Flow ==="
input ENUM_FLOWMODE InpFlowMode      = FLOW_AUTO;               // Delta reconstruction mode
input int      InpFlowLookback       = 60;                      // Bars of CVD history
input int      InpDivergenceLook     = 14;                      // Bars for delta/price divergence
input double   InpAbsorptionMin      = 1.35;                    // Absorption ratio to flag passive defence
input int      InpMinTicksForReal    = 250;                     // Ticks needed before trusting tick-rule

input group                 "=== Liquidity Map ==="
input int      InpPivotWidth         = 3;                       // Fractal half width for swings
input double   InpEqualTolATR        = 0.13;                    // Equal-high/low cluster tolerance (x ATR)
input double   InpSweepMinPenATR     = 0.08;                    // Minimum pool penetration (x ATR)
input double   InpSweepMaxPenATR     = 1.30;                    // Beyond this it is a breakout, not a sweep
input int      InpSweepReclaimBars   = 3;                       // Bars allowed to reclaim the pool
input double   InpWickRatioMin       = 0.45;                    // Rejection wick / total range
input int      InpSweepValidBars     = 12;                      // Sweep stays actionable for N bars

input group                 "=== Anchored VWAP ==="
input int      InpAVWAPMaxBars       = 4000;                    // Max M5 bars walked per anchor
input double   InpSigmaStretch       = 1.85;                    // Sigma extension considered stretched
input double   InpConfluenceATR      = 0.22;                    // Anchors within this are a confluence node

input group                 "=== Evidence Weights (log odds) ==="
input double   InpPrior              = 0.34;                    // Base rate before evidence
input double   InpW_Sweep            = 1.15;                    // Liquidity sweep quality
input double   InpW_Flow             = 0.95;                    // Order flow confirmation
input double   InpW_Location         = 0.90;                    // Volume profile location
input double   InpW_VWAP             = 0.70;                    // VWAP stretch / reversion
input double   InpW_Confluence       = 0.55;                    // Anchor confluence at the level
input double   InpW_Regime           = 0.80;                    // Regime alignment
input double   InpMinProbability     = 0.56;                    // Do not trade below this p

input group                 "=== Risk ==="
input double   InpRiskCapPct         = 0.90;                    // Hard cap risk per trade (% equity)
input double   InpKellyFraction      = 0.020;                   // Fraction of full Kelly (see note in KellyRiskPct)
input double   InpMinRR              = 1.45;                    // Minimum reward:risk to accept
input double   InpMaxCurrencyR       = 1.60;                    // Max net open risk per currency (R)
input double   InpDailyLossLimitPct  = 2.60;                    // Daily loss kill switch (% start equity)
input double   InpEquityTrailPct     = 0.0;                     // Peak-equity trail stop (% , 0=off)
input int      InpMaxPositions       = 4;                       // Max concurrent positions total
input int      InpMaxPerSymbol       = 1;                       // Max concurrent positions per symbol
input double   InpStopBufferATR      = 0.32;                    // Stop padding beyond sweep extreme (x ATR)
input double   InpVolRegimeDamp      = 0.55;                    // Size damping in high volatility regime

input group                 "=== Trade Management ==="
input double   InpT1MinR             = 1.00;                    // Min R to T1 for a partial to be worth taking
input double   InpPartialPct         = 0.45;                    // Fraction closed at T1 (0=never scale)
input bool     InpBreakEvenAfterT1   = true;                    // Move to BE after partial / T1 distance
input double   InpBEOffsetATR        = 0.06;                    // Break-even offset (x ATR)
input double   InpChandelierATR      = 2.10;                    // Chandelier trail distance (x ATR)
input bool     InpUseSweepVWAPExit   = true;                    // Structural exit on sweep-VWAP loss
input double   InpSweepVWAPTolATR    = 0.35;                    // Tolerance before VWAP loss counts
input int      InpTimeStopBars       = 22;                      // Flat-trade time stop (0=off)
input double   InpTimeStopMinR       = 0.30;                    // Progress needed to survive time stop

input group                 "=== Filters ==="
input int      InpSessionStartGMT    = 6;                       // Trading window start (GMT hour)
input int      InpSessionEndGMT      = 20;                      // Trading window end (GMT hour)
input bool     InpAvoidFriday        = true;                    // Skip late Friday
input int      InpFridayCutoffGMT    = 16;                      // Friday cutoff hour (GMT)
input double   InpMaxSpreadATR       = 0.075;                   // Max spread as fraction of ATR
input int      InpATRPeriod          = 14;                      // ATR period (signal TF)
input int      InpATRRegimeLook      = 100;                     // Bars for volatility percentile

input group                 "=== Display ==="
input bool     InpShowPanel          = true;                    // On-chart telemetry panel
input bool     InpDrawLevels         = true;                    // Draw POC / VA / sweep levels
input color    InpColPOC             = clrGold;
input color    InpColVA              = clrSteelBlue;
input color    InpColSweep           = clrOrangeRed;
input bool     InpVerboseLog         = false;                   // Verbose journal output

//==================================================================//
//  DATA STRUCTURES                                                  //
//==================================================================//

//--- volume profile -------------------------------------------------
struct Profile
  {
   bool              valid;
   double            lo, hi;              // profile price extremes
   double            binSize;
   int               bins;
   double            vol[MAX_BINS];       // total volume per bin
   double            bvol[MAX_BINS];      // buy-side estimate
   double            svol[MAX_BINS];      // sell-side estimate
   double            total;
   int               pocBin;
   double            poc, vah, val;
   double            lvn[MAX_LVN];        // low volume node prices
   int               lvnCount;
   double            skew;                // (vol above poc - below) / total  in [-1,1]
   double            pocLocation;         // where POC sits in range, 0=low 1=high
   datetime          anchor;
  };

//--- naked point of control ----------------------------------------
struct NakedPOC
  {
   double            price;
   datetime          born;
   bool              tested;
  };

//--- liquidity pool -------------------------------------------------
struct Pool
  {
   bool              active;
   double            price;
   bool              isHigh;              // true = resting buy stops above
   ENUM_POOLKIND     kind;
   int               touches;             // how many pivots formed the cluster
   datetime          formed;
   double            weight;              // 0..1 structural importance
  };

//--- sweep event ----------------------------------------------------
struct Sweep
  {
   bool              active;
   bool              isHigh;              // swept a high pool => bearish reversal bias
   double            poolPrice;
   double            extreme;             // wick extreme of the sweep bar
   datetime          barTime;
   int               barsAgo;
   double            penetrationATR;
   double            wickRatio;
   double            volZ;                // volume z-score of the sweep bar
   double            deltaAtSweep;        // normalized delta on the sweep bar
   double            quality;             // 0..1
   double            vwapPx;              // sweep-anchored VWAP value
   double            vwapSlope;
   int               poolIdx;
  };

//--- anchored vwap --------------------------------------------------
struct AVWAP
  {
   bool              valid;
   datetime          anchor;
   double            value;
   double            sigma;
   double            slope;               // per-bar drift normalized by sigma
   string            tag;
  };

//--- per symbol context ---------------------------------------------
struct SymCtx
  {
   string            symbol;
   bool              ready;
   int               digits;
   double            point, tickSize, tickValue;
   double            volMin, volMax, volStep;
   int               stopLevelPts;
   string            baseCcy, profitCcy;

   datetime          lastBarTime;
   double            atr;
   double            atrPct;              // volatility percentile 0..1
   double            spread;

   Profile           vpDev;               // developing session profile
   Profile           vpPrev;              // previous complete session
   NakedPOC          npoc[MAX_NPOC];
   int               npocCount;

   double            barDelta[FLOW_BARS]; // index 0 = most recent closed bar
   double            cvd[FLOW_BARS];
   int               flowCount;
   double            microDelta;          // tick-rule delta of last closed bar, normalized
   double            absorption;          // effort vs result
   bool              usedRealTicks;

   Pool              pools[MAX_POOLS];
   int               poolCount;
   Sweep             sweep;
   datetime          lastSweepTraded;     // dedup: one trade per sweep event

   AVWAP             avSession, avWeek, avSwingHi, avSwingLo, avSweep;
   int               confluenceCount;
   double            confluencePrice;

   ENUM_REGIME       regime;
   double            valueMigration;      // (devPOC - prevPOC)/ATR

   // last evaluated signal
   double            lastProb;
   int               lastDir;             // +1 long, -1 short, 0 none
   string            lastReason;
  };

//--- open position bookkeeping --------------------------------------
struct PosState
  {
   bool              used;
   ulong             ticket;
   string            symbol;
   int               dir;
   double            entry, initialSL, riskPts;
   double            lots0;
   double            riskPct;             // equity % staked at entry
   bool              partialDone;
   bool              beDone;
   datetime          opened;
   int               barsHeld;
   double            sweepAnchorPx;
   datetime          sweepAnchorTime;
   double            plannedR;
   double            t1;                  // scale-out price
   bool              doPartial;           // T1 far enough to be worth scaling
  };

//==================================================================//
//  GLOBALS                                                          //
//==================================================================//
CTrade         Trade;
SymCtx         Ctx[MAX_SYMBOLS];
int            SymCount = 0;
PosState       Book[MAX_POS];

datetime       DayStamp     = 0;
double         DayStartEq   = 0.0;
double         PeakEquity   = 0.0;
bool           TradingHalted = false;
string         HaltReason   = "";

//--- scratch buffers reused across symbols (avoid realloc churn) ----
MqlRates       R_M1[];
MqlRates       R_M5[];
MqlRates       R_SIG[];
MqlTick        T_BUF[];

//==================================================================//
//  SMALL UTILITIES                                                  //
//==================================================================//
double Clamp(const double v,const double lo,const double hi)
  {
   if(v<lo) return lo;
   if(v>hi) return hi;
   return v;
  }

//--- squashing helper: maps raw magnitude to a bounded score --------
double Squash(const double x,const double scale)
  {
   if(scale<=0.0) return 0.0;
   double z = x/scale;
   return z/(1.0+MathAbs(z));           // smooth, bounded in (-1,1)
  }

double LogOdds(const double p)
  {
   double q = Clamp(p,1e-6,1.0-1e-6);
   return MathLog(q/(1.0-q));
  }

double Sigmoid(const double lo)
  {
   if(lo> 40.0) return 1.0;
   if(lo<-40.0) return 0.0;
   return 1.0/(1.0+MathExp(-lo));
  }

//==================================================================//
//  BROKER GMT OFFSET                                                //
//                                                                   //
//  Every session anchor, the Asian range and the trading window are  //
//  derived from broker-server time minus this offset, so getting it  //
//  wrong quietly mis-anchors the entire engine.                      //
//                                                                   //
//  Live, the terminal already knows it: TimeTradeServer() is the     //
//  running server clock and TimeGMT() is real GMT from the machine's //
//  own timezone, so their difference IS the offset -- and because    //
//  both sides track their own daylight-saving rules independently,   //
//  the difference follows every switchover on its own. That matters  //
//  more than it sounds: broker DST and local DST do not change on    //
//  the same dates, so there are gap weeks each spring and autumn in  //
//  which ANY fixed constant is wrong by an hour.                     //
//                                                                   //
//  In the Strategy Tester those clocks are modelled rather than      //
//  real, so detection is not trusted there. The tester instead uses  //
//  the declared standard-time offset plus an explicit DST rule,      //
//  which keeps a multi-year backtest correctly anchored across the   //
//  switchovers rather than an hour out for half of every year.       //
//==================================================================//
int GmtOffsetSec = 0;                    // resolved at init, refreshed hourly

//--- nth Sunday of a month (n>=1), midnight ------------------------
datetime NthSundayOf(const int year,const int month,const int n)
  {
   MqlDateTime t;
   t.year=year; t.mon=month; t.day=1;
   t.hour=0; t.min=0; t.sec=0;
   datetime d=StructToTime(t);
   MqlDateTime x;
   TimeToStruct(d,x);
   int toFirst=(7-x.day_of_week)%7;                 // day_of_week 0 = Sunday
   return (datetime)((long)d + (long)(toFirst+7*(n-1))*86400);
  }

//--- last Sunday of a 31-day month, midnight ------------------------
datetime LastSundayOf31(const int year,const int month)
  {
   MqlDateTime t;
   t.year=year; t.mon=month; t.day=31;
   t.hour=0; t.min=0; t.sec=0;
   datetime d=StructToTime(t);
   MqlDateTime x;
   TimeToStruct(d,x);
   return (datetime)((long)d - (long)x.day_of_week*86400);
  }

bool InDST(const datetime approxGMT,const ENUM_DSTRULE rule)
  {
   if(rule==DST_NONE) return false;
   MqlDateTime x;
   TimeToStruct(approxGMT,x);

   if(rule==DST_EU)
     {
      datetime s=(datetime)((long)LastSundayOf31(x.year,3)  + 3600);   // 01:00 UTC
      datetime e=(datetime)((long)LastSundayOf31(x.year,10) + 3600);
      return (approxGMT>=s && approxGMT<e);
     }

   datetime s=(datetime)((long)NthSundayOf(x.year,3,2) + 2*3600);
   datetime e=(datetime)((long)NthSundayOf(x.year,11,1)+ 2*3600);
   return (approxGMT>=s && approxGMT<e);
  }

//--- declared offset for a moment in time, used as the fallback ----
int FallbackOffsetSec(const datetime serverTime)
  {
   int base=InpGMTOffsetWinter*3600;
   //  The DST test wants GMT but GMT is what we are solving for. Using
   //  server time as the stand-in is off by at most the offset itself,
   //  which only matters within a few hours of a switchover.
   if(InDST(serverTime,InpBrokerDST)) base+=3600;
   return base;
  }

void ResolveGMTOffset(const bool announce)
  {
   datetime srv=TimeTradeServer();
   if(srv<=0) srv=TimeCurrent();

   int resolved=FallbackOffsetSec(srv);
   string how="declared";

   if(InpAutoGMTOffset && !MQLInfoInteger(MQL_TESTER))
     {
      datetime gmt=TimeGMT();
      if(srv>0 && gmt>0)
        {
         long d=(long)srv-(long)gmt;
         //  Round to the nearest half hour -- a handful of servers sit
         //  on :30 -- and sanity-check the range. Over a weekend
         //  TimeCurrent() can be stale by days; the range guard is what
         //  catches that and falls back rather than anchoring to
         //  Friday's clock.
         long r=(long)MathRound((double)d/1800.0)*1800;
         if(r>=-12*3600 && r<=14*3600)
           {
            resolved=(int)r;
            how="detected";
           }
         else
            PrintFormat("[LVF] GMT offset detection out of range (%.1f h) - using declared value",
                        (double)d/3600.0);
        }
     }

   if(resolved!=GmtOffsetSec || announce)
     {
      if(GmtOffsetSec!=0 && resolved!=GmtOffsetSec)
         PrintFormat("[LVF] broker GMT offset changed %+.1f -> %+.1f h (%s) - DST switchover",
                     (double)GmtOffsetSec/3600.0,(double)resolved/3600.0,how);
      else
         PrintFormat("[LVF] broker GMT offset %+.1f h (%s)",
                     (double)resolved/3600.0,how);
     }
   GmtOffsetSec=resolved;
  }

//  Offsets are done in signed long space on purpose: a negative
//  broker offset cast straight to datetime wraps and produces
//  nonsense anchors.
datetime GMTNow()
  {
   return (datetime)((long)TimeCurrent() - (long)GmtOffsetSec);
  }

int GMTHour()
  {
   MqlDateTime t;
   TimeToStruct(GMTNow(),t);
   return t.hour;
  }

int GMTDayOfWeek()
  {
   MqlDateTime t;
   TimeToStruct(GMTNow(),t);
   return t.day_of_week;
  }

//--- server time of the most recent session anchor at or before now -
datetime SessionAnchorTime(const int backSessions)
  {
   datetime gmt = GMTNow();
   MqlDateTime t;
   TimeToStruct(gmt,t);
   t.hour = InpSessionAnchorHour;
   t.min  = 0;
   t.sec  = 0;
   long a = (long)StructToTime(t);
   if(a > (long)gmt) a -= 86400;
   a -= (long)backSessions*86400;
   return (datetime)(a + (long)GmtOffsetSec);   // back to server time
  }

datetime WeekAnchorTime()
  {
   datetime gmt = GMTNow();
   MqlDateTime t;
   TimeToStruct(gmt,t);
   int dow = t.day_of_week;               // 0 = sunday
   int back = (dow==0)?0:dow;             // rewind to sunday
   t.hour = InpSessionAnchorHour; t.min=0; t.sec=0;
   long a = (long)StructToTime(t) - (long)back*86400;
   if(a > (long)gmt) a -= 7*86400;
   return (datetime)(a + (long)GmtOffsetSec);
  }

//==================================================================//
//  SYMBOL CONTEXT                                                   //
//==================================================================//
bool InitSymbol(SymCtx &c,const string sym)
  {
   c.symbol = sym;
   c.ready  = false;

   if(!SymbolSelect(sym,true))
     {
      PrintFormat("[LVF] cannot select symbol %s",sym);
      return false;
     }

   c.digits     = (int)SymbolInfoInteger(sym,SYMBOL_DIGITS);
   c.point      = SymbolInfoDouble(sym,SYMBOL_POINT);
   c.tickSize   = SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_SIZE);
   c.tickValue  = SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_VALUE);
   c.volMin     = SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
   c.volMax     = SymbolInfoDouble(sym,SYMBOL_VOLUME_MAX);
   c.volStep    = SymbolInfoDouble(sym,SYMBOL_VOLUME_STEP);
   c.stopLevelPts = (int)SymbolInfoInteger(sym,SYMBOL_TRADE_STOPS_LEVEL);
   c.baseCcy    = SymbolInfoString(sym,SYMBOL_CURRENCY_BASE);
   c.profitCcy  = SymbolInfoString(sym,SYMBOL_CURRENCY_PROFIT);

   if(c.tickSize<=0.0)  c.tickSize = c.point;
   if(c.point<=0.0)     return false;

   c.lastBarTime = 0;
   c.poolCount   = 0;
   c.npocCount   = 0;
   c.flowCount   = 0;
   c.regime      = REGIME_BALANCE;
   c.lastProb    = 0.0;
   c.lastDir     = 0;
   c.lastReason  = "";
   c.sweep.active = false;
   c.lastSweepTraded = 0;
   c.vpDev.valid  = false;
   c.vpPrev.valid = false;
   c.usedRealTicks = false;

   ArrayInitialize(c.barDelta,0.0);
   ArrayInitialize(c.cvd,0.0);

   c.ready = true;
   return true;
  }

//==================================================================//
//  VOLUME PROFILE ENGINE                                            //
//                                                                   //
//  Built from M1 bars. Each bar's volume is spread uniformly across  //
//  the bins its range covers, and split into buy/sell using the      //
//  close-location value so the profile carries a directional         //
//  imprint, not just a histogram.                                    //
//==================================================================//
double BarVolume(const MqlRates &r)
  {
   if(InpUseRealVolume && r.real_volume>0) return (double)r.real_volume;
   return (double)r.tick_volume;
  }

//--- close location value in [-1,+1]; +1 = closed on the high -------
double CLV(const MqlRates &r)
  {
   double rng = r.high - r.low;
   if(rng<=0.0) return 0.0;
   return ((r.close-r.low)-(r.high-r.close))/rng;
  }

void ResetProfile(Profile &p)
  {
   p.valid = false;
   p.total = 0.0;
   p.bins  = 0;
   p.lvnCount = 0;
   p.pocBin = 0;
   p.poc = p.vah = p.val = 0.0;
   p.skew = 0.0;
   p.pocLocation = 0.5;
  }

bool BuildProfile(Profile &p,const MqlRates &rates[],const int from,const int to,
                  const double tickSize,const datetime anchor)
  {
   ResetProfile(p);
   if(to<from || from<0) return false;

   double lo=DBL_MAX, hi=-DBL_MAX;
   for(int i=from;i<=to;i++)
     {
      if(rates[i].low  < lo) lo = rates[i].low;
      if(rates[i].high > hi) hi = rates[i].high;
     }
   if(hi<=lo) return false;

   int bins = (int)MathMin((double)InpVPBins,(double)MAX_BINS);
   if(bins<20) bins=20;

   double binSize = (hi-lo)/bins;
   if(tickSize>0.0 && binSize<tickSize)
     {
      binSize = tickSize;
      bins    = (int)MathMin((double)MAX_BINS,MathMax(20.0,(hi-lo)/binSize));
      binSize = (hi-lo)/bins;
     }

   p.lo = lo; p.hi = hi; p.bins = bins; p.binSize = binSize; p.anchor = anchor;

   for(int b=0;b<bins;b++) { p.vol[b]=0.0; p.bvol[b]=0.0; p.svol[b]=0.0; }

   for(int i=from;i<=to;i++)
     {
      double v = BarVolume(rates[i]);
      if(v<=0.0) continue;

      int b0 = (int)MathFloor((rates[i].low  - lo)/binSize);
      int b1 = (int)MathFloor((rates[i].high - lo)/binSize);
      b0 = (int)Clamp(b0,0,bins-1);
      b1 = (int)Clamp(b1,0,bins-1);
      if(b1<b0) { int tmp=b0; b0=b1; b1=tmp; }

      int span = b1-b0+1;
      double per = v/span;

      double clv  = CLV(rates[i]);
      double bFrac = Clamp(0.5+0.5*clv,0.0,1.0);

      for(int b=b0;b<=b1;b++)
        {
         p.vol[b]  += per;
         p.bvol[b] += per*bFrac;
         p.svol[b] += per*(1.0-bFrac);
        }
      p.total += v;
     }

   if(p.total<=0.0) return false;

   //--- point of control --------------------------------------------
   int poc=0; double best=-1.0;
   for(int b=0;b<bins;b++)
      if(p.vol[b]>best) { best=p.vol[b]; poc=b; }
   p.pocBin = poc;
   p.poc    = lo + (poc+0.5)*binSize;
   p.pocLocation = (bins>1)?((double)poc/(double)(bins-1)):0.5;

   //--- value area: expand from POC taking the fatter neighbouring
   //    pair until the coverage target is met ------------------------
   double target = p.total*Clamp(InpValueAreaPct,0.50,0.95);
   double acc    = p.vol[poc];
   int up = poc+1, dn = poc-1;
   int guard = 0;
   while(acc<target && guard++ < bins*2)
     {
      double vu=-1.0, vd=-1.0;
      if(up<bins)  { vu = p.vol[up];  if(up+1<bins)  vu += p.vol[up+1]; }
      if(dn>=0)    { vd = p.vol[dn];  if(dn-1>=0)    vd += p.vol[dn-1]; }
      if(vu<0.0 && vd<0.0) break;

      if(vu>=vd)
        {
         acc += vu;
         up  += (up+1<bins)?2:1;
        }
      else
        {
         acc += vd;
         dn  -= (dn-1>=0)?2:1;
        }
     }
   int vahBin = (int)Clamp(up-1,0,bins-1);
   int valBin = (int)Clamp(dn+1,0,bins-1);
   p.vah = lo + (vahBin+0.5)*binSize;
   p.val = lo + (valBin+0.5)*binSize;
   if(p.vah<p.val) { double t=p.vah; p.vah=p.val; p.val=t; }

   //--- skew: distribution of volume above vs below the POC ----------
   double above=0.0, below=0.0;
   for(int b=0;b<bins;b++)
     {
      if(b>poc)      above += p.vol[b];
      else if(b<poc) below += p.vol[b];
     }
   double denom = above+below;
   p.skew = (denom>0.0)?((above-below)/denom):0.0;

   //--- low volume nodes: local minima thin enough to be traversed ---
   double mean = p.total/bins;
   double thr  = mean*Clamp(InpLVNFactor,0.10,0.90);
   p.lvnCount  = 0;
   for(int b=2;b<bins-2 && p.lvnCount<MAX_LVN;b++)
     {
      if(p.vol[b]>=thr) continue;
      if(p.vol[b]<=p.vol[b-1] && p.vol[b]<=p.vol[b+1] &&
         p.vol[b]< p.vol[b-2] && p.vol[b]< p.vol[b+2])
        {
         p.lvn[p.lvnCount++] = lo + (b+0.5)*binSize;
        }
     }

   p.valid = true;
   return true;
  }

//--- Directional imprint of the profile around a price.
//
//  The profile is not just a histogram here: every bar's volume was
//  split by its close location before being binned, so each shelf
//  remembers whether it was built by accumulation or distribution.
//  Buying into a shelf that was itself accumulated is leaning on
//  real inventory; buying into one that was distributed is buying
//  from someone still trying to get out.
//  Returns (buy-sell)/total over a window of bins, in [-1,+1].
double ProfileImbalance(const Profile &p,const double price,const int halfWin)
  {
   if(!p.valid || p.bins<=0 || p.binSize<=0.0) return 0.0;
   int b  = (int)MathFloor((price-p.lo)/p.binSize);
   b      = (int)Clamp(b,0,p.bins-1);
   int b0 = (int)MathMax(0.0,(double)(b-halfWin));
   int b1 = (int)MathMin((double)(p.bins-1),(double)(b+halfWin));

   double bv=0.0, sv=0.0;
   for(int i=b0;i<=b1;i++) { bv+=p.bvol[i]; sv+=p.svol[i]; }
   double tot=bv+sv;
   return (tot>0.0)?((bv-sv)/tot):0.0;
  }

//--- nearest LVN strictly beyond a reference price in a direction ---
double NearestLVN(const Profile &p,const double from,const int dir)
  {
   if(!p.valid) return 0.0;
   double best = 0.0;
   double bestDist = DBL_MAX;
   for(int i=0;i<p.lvnCount;i++)
     {
      double d = (p.lvn[i]-from)*dir;
      if(d<=0.0) continue;
      if(d<bestDist) { bestDist=d; best=p.lvn[i]; }
     }
   return best;
  }

//==================================================================//
//  ORDER FLOW ENGINE                                                //
//                                                                   //
//  Two independent reconstructions:                                 //
//                                                                   //
//   1) Per-bar delta series from M1 close-location weighting. This   //
//      is always available and gives a consistent CVD scale for      //
//      divergence work.                                             //
//                                                                   //
//   2) Tick-rule micro delta on the just-closed signal bar using     //
//      real bid/ask ticks. Consecutive mid-price direction classes   //
//      each tick as aggressive buy or sell (Lee-Ready style, which   //
//      is the honest way to do this in FX where there is no traded   //
//      volume). Used for absorption, not for the CVD series, so the  //
//      two scales are never mixed.                                   //
//==================================================================//

//--- tick-rule reconstruction over an interval ----------------------
bool TickRuleDelta(const string sym,const datetime t0,const datetime t1,
                   double &delta,double &totalTicks,double &travel)
  {
   delta=0.0; totalTicks=0.0; travel=0.0;
   ulong from = (ulong)t0*1000;
   ulong to   = (ulong)t1*1000;
   int n = CopyTicksRange(sym,T_BUF,COPY_TICKS_INFO,from,to);
   if(n<InpMinTicksForReal) return false;

   double prevMid = 0.0;
   int    sign    = 0;
   for(int i=0;i<n;i++)
     {
      double bid = T_BUF[i].bid;
      double ask = T_BUF[i].ask;
      if(bid<=0.0 || ask<=0.0) continue;
      double mid = 0.5*(bid+ask);

      if(prevMid>0.0)
        {
         if(mid>prevMid)      sign =  1;
         else if(mid<prevMid) sign = -1;
         // equal mid keeps the previous classification (tick rule)
         travel += MathAbs(mid-prevMid);
         delta  += sign;
         totalTicks += 1.0;
        }
      prevMid = mid;
     }
   return (totalTicks>=InpMinTicksForReal*0.5);
  }

void UpdateFlow(SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   c.flowCount = 0;

   int look = (int)MathMin((double)InpFlowLookback,(double)FLOW_BARS);
   look = (int)MathMin((double)look,(double)(sigCount-2));
   if(look<8) return;

   int period = PeriodSeconds(InpSignalTF);

   //--- 1. per-bar delta series, one M1 fetch for the whole window ---
   //    sig[] is series-ordered: index 1 is the last closed bar, so
   //    sig[look] is the oldest bar we care about.
   datetime winStart = sig[look].time;
   datetime winEnd   = sig[1].time + (datetime)period;

   for(int i=0;i<look;i++) c.barDelta[i]=0.0;

   ArraySetAsSeries(R_M1,false);
   int n1 = CopyRates(c.symbol,PERIOD_M1,winStart,winEnd-1,R_M1);
   if(n1>0)
     {
      for(int k=0;k<n1;k++)
        {
         long off = (long)(R_M1[k].time - winStart);
         if(off<0) continue;
         int bucket = (int)(off/period);      // 0 = oldest signal bar
         int idx    = look-1-bucket;          // back to series indexing
         if(idx<0 || idx>=look) continue;
         c.barDelta[idx] += BarVolume(R_M1[k])*CLV(R_M1[k]);
        }
     }
   else
     {
      // no intraday history available: degrade to signal-bar closes
      for(int i=0;i<look;i++)
         c.barDelta[i] = BarVolume(sig[i+1])*CLV(sig[i+1]);
     }
   c.flowCount = look;

   double run=0.0;
   for(int i=look-1;i>=0;i--)
     {
      run += c.barDelta[i];
      c.cvd[i] = run;
     }

   //--- 2. micro delta on the last closed bar ------------------------
   c.usedRealTicks = false;
   c.microDelta    = 0.0;
   c.absorption    = 0.0;

   datetime b0 = sig[1].time;
   datetime b1 = b0 + (datetime)period;
   double rng  = sig[1].high - sig[1].low;

   bool wantTicks = (InpFlowMode!=FLOW_PROXY);

   double d=0.0,n=0.0,travel=0.0;
   if(wantTicks && TickRuleDelta(c.symbol,b0,b1,d,n,travel) && n>0.0)
     {
      c.usedRealTicks = true;
      c.microDelta = d/n;                                  // in [-1,1]

      //  Effort versus result, measured properly. "Effort" is the
      //  one-sidedness of aggression. "Result" is how much of the
      //  total tick path actually became net displacement -- the
      //  efficiency ratio. One side pounding the tape while price
      //  churns in place is passive size absorbing them, and that
      //  is the tell that a sweep has found its counterparty.
      double effort     = MathAbs(d)/n;
      double efficiency = (travel>1e-12)?Clamp(rng/travel,1e-4,1.0):1.0;
      c.absorption      = effort/efficiency;
     }
   else
     {
      //  Bar-level fallback: close location as the aggression proxy,
      //  range against ATR as the result term.
      c.microDelta = CLV(sig[1]);
      double effort = MathAbs(c.microDelta);
      double result = (c.atr>0.0)?Clamp(rng/c.atr,1e-4,4.0):1.0;
      c.absorption  = effort/result;
     }
  }

//--- signed divergence between price extremes and CVD ---------------
//    +1 : bullish divergence (lower price low, higher CVD low)
//    -1 : bearish divergence (higher price high, lower CVD high)
double FlowDivergence(const SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   int look = (int)MathMin((double)InpDivergenceLook,(double)(c.flowCount-1));
   if(look<6 || sigCount<look+2) return 0.0;

   int half = look/2;

   double pLowRecent=DBL_MAX,pLowOld=DBL_MAX;
   double pHiRecent=-DBL_MAX,pHiOld=-DBL_MAX;
   double cLowRecent=DBL_MAX,cLowOld=DBL_MAX;
   double cHiRecent=-DBL_MAX,cHiOld=-DBL_MAX;

   for(int i=0;i<half;i++)
     {
      double lo=sig[i+1].low, hi=sig[i+1].high, cv=c.cvd[i];
      if(lo<pLowRecent) pLowRecent=lo;
      if(hi>pHiRecent)  pHiRecent=hi;
      if(cv<cLowRecent) cLowRecent=cv;
      if(cv>cHiRecent)  cHiRecent=cv;
     }
   for(int i=half;i<look;i++)
     {
      double lo=sig[i+1].low, hi=sig[i+1].high, cv=c.cvd[i];
      if(lo<pLowOld) pLowOld=lo;
      if(hi>pHiOld)  pHiOld=hi;
      if(cv<cLowOld) cLowOld=cv;
      if(cv>cHiOld)  cHiOld=cv;
     }

   double score=0.0;
   if(pLowRecent<pLowOld && cLowRecent>cLowOld) score += 1.0;   // bullish
   if(pHiRecent >pHiOld  && cHiRecent <cHiOld ) score -= 1.0;   // bearish
   return Clamp(score,-1.0,1.0);
  }

//==================================================================//
//  LIQUIDITY MAP                                                    //
//                                                                   //
//  Pools are where stops rest. Single swings matter; clusters of     //
//  near-equal swings matter far more, because they advertise         //
//  themselves and get engineered.                                    //
//==================================================================//
void AddPool(SymCtx &c,const double price,const bool isHigh,const ENUM_POOLKIND kind,
             const datetime formed,const int touches)
  {
   if(c.poolCount>=MAX_POOLS) return;

   //--- merge into an existing pool if within tolerance -------------
   double tol = c.atr*InpEqualTolATR;
   for(int i=0;i<c.poolCount;i++)
     {
      if(!c.pools[i].active) continue;
      if(c.pools[i].isHigh!=isHigh) continue;
      if(MathAbs(c.pools[i].price-price)<=tol)
        {
         c.pools[i].touches++;
         //  Only ever upgrade the classification. A prior-day high
         //  that happens to sit on a cluster of equal highs is still
         //  a cluster of equal highs, and that is the better label.
         if(c.pools[i].kind==POOL_SWING)
           {
            if(kind==POOL_PDHL || kind==POOL_ASIA) c.pools[i].kind = kind;
            else if(c.pools[i].touches>=2)         c.pools[i].kind = POOL_EQUAL;
           }
         // keep the more extreme edge -- stops sit beyond the furthest
         if(isHigh) c.pools[i].price = MathMax(c.pools[i].price,price);
         else       c.pools[i].price = MathMin(c.pools[i].price,price);
         if(formed>c.pools[i].formed) c.pools[i].formed = formed;
         return;
        }
     }

   Pool p;
   p.active  = true;
   p.price   = price;
   p.isHigh  = isHigh;
   p.kind    = kind;
   p.touches = touches;
   p.formed  = formed;
   p.weight  = 0.35;
   c.pools[c.poolCount++] = p;
  }

void ScorePools(SymCtx &c,const datetime now)
  {
   for(int i=0;i<c.poolCount;i++)
     {
      if(!c.pools[i].active) continue;
      double w = 0.30;
      switch(c.pools[i].kind)
        {
         case POOL_EQUAL: w = 0.85; break;   // engineered, best fuel
         case POOL_PDHL:  w = 0.75; break;
         case POOL_ASIA:  w = 0.60; break;
         case POOL_SWING: w = 0.40; break;
        }
      w += 0.06*MathMin((double)c.pools[i].touches-1.0,3.0);

      // maturity: liquidity accumulates behind a level that has stood
      double ageBars = (double)(now-c.pools[i].formed)/(double)PeriodSeconds(InpSignalTF);
      w += Clamp(ageBars/120.0,0.0,0.18);

      c.pools[i].weight = Clamp(w,0.0,1.0);
     }
  }

void BuildLiquidityMap(SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   c.poolCount = 0;
   if(sigCount < InpPivotWidth*2+6) return;

   int w = (int)MathMax(2.0,(double)InpPivotWidth);
   int scan = (int)MathMin((double)(sigCount-w-2),(double)MAX_SIG-2);

   //--- fractal pivots on the signal timeframe -----------------------
   for(int i=w+1;i<scan;i++)
     {
      bool isHi=true,isLo=true;
      for(int k=1;k<=w;k++)
        {
         if(sig[i].high<=sig[i-k].high || sig[i].high<=sig[i+k].high) isHi=false;
         if(sig[i].low >=sig[i-k].low  || sig[i].low >=sig[i+k].low ) isLo=false;
         if(!isHi && !isLo) break;
        }
      //  The pool is stamped with its CONFIRMATION time, not the
      //  pivot bar's own time. A fractal is not knowable until w
      //  bars have printed after it, and the sweep detector rejects
      //  pools that did not predate the sweep bar -- stamping the
      //  pivot bar itself would smuggle lookahead into every test.
      if(isHi) AddPool(c,sig[i].high,true ,POOL_SWING,sig[i-w].time,1);
      if(isLo) AddPool(c,sig[i].low ,false,POOL_SWING,sig[i-w].time,1);
     }

   //--- prior day high / low ----------------------------------------
   datetime pdStart = SessionAnchorTime(1);
   datetime pdEnd   = SessionAnchorTime(0);
   double pdh=-DBL_MAX,pdl=DBL_MAX;
   for(int i=1;i<sigCount;i++)
     {
      if(sig[i].time< pdStart) break;
      if(sig[i].time>=pdEnd) continue;
      if(sig[i].high>pdh) pdh=sig[i].high;
      if(sig[i].low <pdl) pdl=sig[i].low;
     }
   if(pdh>-DBL_MAX) AddPool(c,pdh,true ,POOL_PDHL,pdEnd,2);
   if(pdl< DBL_MAX) AddPool(c,pdl,false,POOL_PDHL,pdEnd,2);

   //--- asian range (00:00-07:00 GMT) extremes ----------------------
   datetime asiaStart = SessionAnchorTime(0);
   datetime asiaEnd   = asiaStart + 7*3600;
   double ah=-DBL_MAX,al=DBL_MAX;
   for(int i=1;i<sigCount;i++)
     {
      if(sig[i].time<asiaStart) break;
      if(sig[i].time>=asiaEnd) continue;
      if(sig[i].high>ah) ah=sig[i].high;
      if(sig[i].low <al) al=sig[i].low;
     }
   if(ah>-DBL_MAX) AddPool(c,ah,true ,POOL_ASIA,asiaEnd,2);
   if(al< DBL_MAX) AddPool(c,al,false,POOL_ASIA,asiaEnd,2);

   ScorePools(c,sig[1].time);
  }

//--- volume z-score of a bar against its neighbours -----------------
double VolumeZ(const MqlRates &sig[],const int sigCount,const int idx,const int look)
  {
   int last = (int)MathMin((double)(idx+look),(double)(sigCount-1));
   double sum=0.0,sum2=0.0; int n=0;
   for(int i=idx+1;i<=last;i++)
     {
      double v=BarVolume(sig[i]);
      sum+=v; sum2+=v*v; n++;
     }
   if(n<5) return 0.0;
   double mean=sum/n;
   double var =MathMax(sum2/n-mean*mean,1e-9);
   double sd  =MathSqrt(var);
   return (BarVolume(sig[idx])-mean)/sd;
  }

//==================================================================//
//  SWEEP DETECTOR                                                   //
//                                                                   //
//  A sweep is: pierce a pool, fail, and close back on the origin     //
//  side within a few bars. A pierce that keeps going is a breakout   //
//  and is explicitly rejected by the max-penetration guard.          //
//==================================================================//
void DetectSweep(SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   c.sweep.active = false;
   if(c.atr<=0.0 || sigCount<InpSweepValidBars+40) return;

   double bestQ = 0.0;
   Sweep  best;
   best.active=false;

   int maxBack = (int)MathMin((double)InpSweepValidBars,(double)(sigCount-8));

   for(int i=1;i<=maxBack;i++)                       // i = candidate sweep bar
     {
      for(int pi=0;pi<c.poolCount;pi++)
        {
         if(!c.pools[pi].active) continue;
         // the pool must predate the sweep bar
         if(c.pools[pi].formed>=sig[i].time) continue;

         double lvl  = c.pools[pi].price;
         double pen  = 0.0;
         double wick = 0.0;
         double rng  = sig[i].high-sig[i].low;
         if(rng<=0.0) continue;

         bool isHigh = c.pools[pi].isHigh;
         if(isHigh)
           {
            if(sig[i].high<=lvl) continue;
            pen  = (sig[i].high-lvl)/c.atr;
            wick = (sig[i].high-MathMax(sig[i].close,sig[i].open))/rng;
           }
         else
           {
            if(sig[i].low>=lvl) continue;
            pen  = (lvl-sig[i].low)/c.atr;
            wick = (MathMin(sig[i].close,sig[i].open)-sig[i].low)/rng;
           }

         if(pen<InpSweepMinPenATR || pen>InpSweepMaxPenATR) continue;
         if(wick<InpWickRatioMin) continue;

         //--- reclaim: price must return inside the pool -------------
         bool reclaimed=false;
         int  reclaimBars=0;
         for(int k=0;k<InpSweepReclaimBars && (i-k)>=1;k++)
           {
            int idx=i-k;
            if(isHigh && sig[idx].close<lvl) { reclaimed=true; reclaimBars=k; break; }
            if(!isHigh && sig[idx].close>lvl){ reclaimed=true; reclaimBars=k; break; }
           }
         if(!reclaimed) continue;

         //--- price must not have re-broken the pool since -----------
         bool invalidated=false;
         for(int k=1;k<i;k++)
           {
            if(isHigh  && sig[k].close>lvl) { invalidated=true; break; }
            if(!isHigh && sig[k].close<lvl) { invalidated=true; break; }
           }
         if(invalidated) continue;

         double vz = VolumeZ(sig,sigCount,i,30);

         //--- quality blend -----------------------------------------
         //  a good sweep: strong pool, sharp rejection wick, quick
         //  reclaim, above-average participation, moderate depth.
         double qPool  = c.pools[pi].weight;
         double qWick  = Clamp((wick-InpWickRatioMin)/(1.0-InpWickRatioMin),0.0,1.0);
         double qFast  = 1.0-(double)reclaimBars/(double)MathMax(InpSweepReclaimBars,1);
         double qVol   = Clamp((vz+0.5)/2.5,0.0,1.0);
         double qDepth = 1.0-Clamp(MathAbs(pen-0.35)/0.95,0.0,1.0);
         double qFresh = 1.0-Clamp((double)(i-1)/(double)MathMax(maxBack,1),0.0,1.0);

         double q = 0.26*qPool + 0.22*qWick + 0.16*qFast +
                    0.14*qVol  + 0.12*qDepth + 0.10*qFresh;

         if(q>bestQ)
           {
            bestQ = q;
            best.active         = true;
            best.isHigh         = isHigh;
            best.poolPrice      = lvl;
            best.extreme        = isHigh?sig[i].high:sig[i].low;
            best.barTime        = sig[i].time;
            best.barsAgo        = i;
            best.penetrationATR = pen;
            best.wickRatio      = wick;
            best.volZ           = vz;
            best.deltaAtSweep   = CLV(sig[i]);
            best.quality        = q;
            best.poolIdx        = pi;
            best.vwapPx         = 0.0;
            best.vwapSlope      = 0.0;
           }
        }
     }

   if(best.active) c.sweep = best;
  }

//==================================================================//
//  ANCHORED VWAP LATTICE                                            //
//                                                                   //
//  Volume weighted mean and volume weighted standard deviation from  //
//  an arbitrary anchor, walked over M5 bars. Sigma is computed from  //
//  the volume-weighted second moment, not a plain stdev of closes.   //
//==================================================================//
bool ComputeAVWAP(AVWAP &a,const string sym,const datetime anchor,const string tag)
  {
   a.valid = false;
   a.anchor= anchor;
   a.tag   = tag;
   a.value = 0.0; a.sigma=0.0; a.slope=0.0;
   if(anchor<=0) return false;

   ArraySetAsSeries(R_M5,false);
   int n = CopyRates(sym,PERIOD_M5,anchor,TimeCurrent(),R_M5);
   if(n<3) return false;
   if(n>InpAVWAPMaxBars) n=InpAVWAPMaxBars;

   double sv=0.0, spv=0.0, sp2v=0.0;
   double firstHalf=0.0, firstV=0.0;
   int half = n/2;

   for(int i=0;i<n;i++)
     {
      double v  = BarVolume(R_M5[i]);
      if(v<=0.0) v=1.0;
      double tp = (R_M5[i].high+R_M5[i].low+R_M5[i].close)/3.0;
      sv   += v;
      spv  += tp*v;
      sp2v += tp*tp*v;
      if(i<half) { firstHalf += tp*v; firstV += v; }
     }
   if(sv<=0.0) return false;

   a.value = spv/sv;
   double var = MathMax(sp2v/sv - a.value*a.value,0.0);
   a.sigma = MathSqrt(var);

   if(firstV>0.0 && a.sigma>0.0)
     {
      double early = firstHalf/firstV;
      a.slope = (a.value-early)/a.sigma;
     }

   a.valid = true;
   return true;
  }

void UpdateAVWAPLattice(SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   ComputeAVWAP(c.avSession,c.symbol,SessionAnchorTime(0),"SES");
   ComputeAVWAP(c.avWeek   ,c.symbol,WeekAnchorTime()    ,"WK");

   //--- most recent major swing high / low as anchors ----------------
   datetime hiT=0, loT=0;
   double   hiP=-DBL_MAX, loP=DBL_MAX;
   int w = (int)MathMax(2.0,(double)InpPivotWidth);
   int scan = (int)MathMin((double)(sigCount-w-2),240.0);
   for(int i=w+1;i<scan;i++)
     {
      bool isHi=true,isLo=true;
      for(int k=1;k<=w;k++)
        {
         if(sig[i].high<=sig[i-k].high || sig[i].high<=sig[i+k].high) isHi=false;
         if(sig[i].low >=sig[i-k].low  || sig[i].low >=sig[i+k].low ) isLo=false;
        }
      if(isHi && sig[i].high>hiP) { hiP=sig[i].high; hiT=sig[i].time; }
      if(isLo && sig[i].low <loP) { loP=sig[i].low ; loT=sig[i].time; }
     }
   if(hiT>0) ComputeAVWAP(c.avSwingHi,c.symbol,hiT,"SWH"); else c.avSwingHi.valid=false;
   if(loT>0) ComputeAVWAP(c.avSwingLo,c.symbol,loT,"SWL"); else c.avSwingLo.valid=false;

   //--- the important one: VWAP anchored at the sweep ----------------
   if(c.sweep.active)
     {
      if(ComputeAVWAP(c.avSweep,c.symbol,c.sweep.barTime,"SWP"))
        {
         c.sweep.vwapPx    = c.avSweep.value;
         c.sweep.vwapSlope = c.avSweep.slope;
        }
     }
   else c.avSweep.valid=false;

   //--- confluence: anchors stacking within a tight band ------------
   double vals[5]; int nv=0;
   if(c.avSession.valid) vals[nv++]=c.avSession.value;
   if(c.avWeek.valid)    vals[nv++]=c.avWeek.value;
   if(c.avSwingHi.valid) vals[nv++]=c.avSwingHi.value;
   if(c.avSwingLo.valid) vals[nv++]=c.avSwingLo.value;
   if(c.avSweep.valid)   vals[nv++]=c.avSweep.value;

   c.confluenceCount = 0;
   c.confluencePrice = 0.0;
   double tol = c.atr*InpConfluenceATR;
   for(int i=0;i<nv;i++)
     {
      int cnt=1; double sum=vals[i];
      for(int j=0;j<nv;j++)
        {
         if(i==j) continue;
         if(MathAbs(vals[i]-vals[j])<=tol) { cnt++; sum+=vals[j]; }
        }
      if(cnt>c.confluenceCount) { c.confluenceCount=cnt; c.confluencePrice=sum/cnt; }
     }
  }

//==================================================================//
//  NAKED POC TRACKING                                               //
//                                                                   //
//  A POC left untested by later trade is an unfinished auction and   //
//  acts as a magnet. These make the best second targets.             //
//==================================================================//
void UpdateNakedPOCs(SymCtx &c,const MqlRates &sig[],const int sigCount)
  {
   //--- register yesterday's POC once it is complete -----------------
   if(c.vpPrev.valid)
     {
      bool known=false;
      for(int i=0;i<c.npocCount;i++)
         if(MathAbs(c.npoc[i].price-c.vpPrev.poc)<c.atr*0.05 &&
            c.npoc[i].born==c.vpPrev.anchor) { known=true; break; }
      if(!known)
        {
         if(c.npocCount>=MAX_NPOC)
           {
            for(int i=1;i<MAX_NPOC;i++) c.npoc[i-1]=c.npoc[i];
            c.npocCount = MAX_NPOC-1;
           }
         NakedPOC np;
         np.price  = c.vpPrev.poc;
         np.born   = c.vpPrev.anchor;
         np.tested = false;
         c.npoc[c.npocCount++] = np;
        }
     }

   //--- mark tested ---------------------------------------------------
   for(int i=0;i<c.npocCount;i++)
     {
      if(c.npoc[i].tested) continue;
      for(int b=1;b<sigCount && b<200;b++)
        {
         if(sig[b].time<=c.npoc[i].born) break;
         if(sig[b].low<=c.npoc[i].price && sig[b].high>=c.npoc[i].price)
           { c.npoc[i].tested=true; break; }
        }
     }
  }

double NearestNakedPOC(const SymCtx &c,const double from,const int dir)
  {
   double best=0.0, bd=DBL_MAX;
   for(int i=0;i<c.npocCount;i++)
     {
      if(c.npoc[i].tested) continue;
      double d=(c.npoc[i].price-from)*dir;
      if(d<=0.0) continue;
      if(d<bd) { bd=d; best=c.npoc[i].price; }
     }
   return best;
  }

//==================================================================//
//  ATR AND VOLATILITY REGIME (computed inline, no handles)          //
//==================================================================//
double ComputeATR(const MqlRates &sig[],const int sigCount,const int period,const int shift)
  {
   if(sigCount<period+shift+2) return 0.0;
   double sum=0.0;
   for(int i=shift;i<shift+period;i++)
     {
      double tr = MathMax(sig[i].high-sig[i].low,
                  MathMax(MathAbs(sig[i].high-sig[i+1].close),
                          MathAbs(sig[i].low -sig[i+1].close)));
      sum+=tr;
     }
   return sum/period;
  }

double ATRPercentile(const MqlRates &sig[],const int sigCount,const double current)
  {
   int look=(int)MathMin((double)InpATRRegimeLook,(double)(sigCount-InpATRPeriod-3));
   if(look<20 || current<=0.0) return 0.5;
   int below=0;
   for(int i=1;i<=look;i++)
     {
      double a=ComputeATR(sig,sigCount,InpATRPeriod,i);
      if(a>0.0 && a<current) below++;
     }
   return (double)below/(double)look;
  }

//==================================================================//
//  REGIME CLASSIFIER                                                //
//                                                                   //
//  Auction theory in one number: where did value go? A developing    //
//  POC that has migrated away from yesterday's POC by more than a    //
//  fraction of ATR means value is being repriced -- trend. Otherwise //
//  the market is rotating and sweeps get faded back to the mean.     //
//==================================================================//
void ClassifyRegime(SymCtx &c)
  {
   c.valueMigration = 0.0;
   c.regime = REGIME_BALANCE;
   if(!c.vpDev.valid || !c.vpPrev.valid || c.atr<=0.0) return;

   double mig = (c.vpDev.poc - c.vpPrev.poc)/c.atr;
   c.valueMigration = mig;

   double vwapBias = 0.0;
   if(c.avSession.valid) vwapBias = c.avSession.slope;

   // require both value migration and a same-signed VWAP drift.
   double thr = 0.85;
   if(mig>thr && vwapBias>0.10)       c.regime = REGIME_MIGRATE_UP;
   else if(mig<-thr && vwapBias<-0.10) c.regime = REGIME_MIGRATE_DOWN;
   else                                c.regime = REGIME_BALANCE;
  }

//==================================================================//
//  EVIDENCE -> PROBABILITY                                          //
//                                                                   //
//  Each block returns a signed score in roughly [-1,+1] from the     //
//  perspective of the candidate direction. They are combined as      //
//  weighted log odds so that independent confirmations compound      //
//  multiplicatively rather than additively.                          //
//==================================================================//

//--- WHERE: is the entry located somewhere that pays? ---------------
double ScoreLocation(const SymCtx &c,const double px,const int dir)
  {
   if(!c.vpDev.valid || c.atr<=0.0) return 0.0;

   double poc=c.vpDev.poc, vah=c.vpDev.vah, val=c.vpDev.val;
   double s=0.0;

   //  Reversion setups want price OUTSIDE or at the extreme edge of
   //  value, pointing back in. Being mid-value is worthless.
   if(dir>0)
     {
      if(px < val)      s += 0.85;                         // below value, buying
      else if(px < poc) s += 0.35*(poc-px)/MathMax(poc-val,1e-9);
      else              s -= 0.55;                         // chasing above POC
     }
   else
     {
      if(px > vah)      s += 0.85;
      else if(px > poc) s += 0.35*(px-poc)/MathMax(vah-poc,1e-9);
      else              s -= 0.55;
     }

   //  A thin shelf immediately in the trade direction is free travel.
   double lvn = NearestLVN(c.vpDev,px,dir);
   if(lvn>0.0)
     {
      double dist=MathAbs(lvn-px)/c.atr;
      if(dist<1.6) s += 0.30*(1.0-dist/1.6);
     }

   //  Profile shape. A POC riding high in the range (p-shape) leaves
   //  thin volume beneath it and tends to resolve downward; a POC
   //  pinned low (b-shape) leaves the air above. The volume skew
   //  about the POC says the same thing from the other direction.
   double shape = (c.vpDev.pocLocation-0.5)*2.0;           // -1..+1
   s += -0.25*shape*dir;
   s += -0.20*c.vpDev.skew*dir;

   //  Was the shelf we are entering on built by accumulation or by
   //  distribution? Typical magnitudes are small, hence the gain.
   double imb = ProfileImbalance(c.vpDev,px,3);
   s += 0.30*Clamp(imb*3.0,-1.0,1.0)*dir;

   return Clamp(s,-1.0,1.0);
  }

//--- WHO: does flow agree with the reversal? ------------------------
double ScoreFlow(const SymCtx &c,const MqlRates &sig[],const int sigCount,const int dir)
  {
   double s=0.0;

   //  Delta on the sweep bar itself: the stop-run should already have
   //  been met by the other side on the bar that ran it.
   s += 0.25*Clamp(c.sweep.deltaAtSweep*dir*2.0,-1.0,1.0);

   //  Micro delta on the most recent closed bar should agree.
   s += 0.30*Clamp(c.microDelta*dir*2.0,-1.0,1.0);

   //  Absorption: aggression that could not move price means the
   //  other side is defending with passive size.
   if(c.absorption>InpAbsorptionMin)
     {
      double a = Clamp((c.absorption-InpAbsorptionMin)/InpAbsorptionMin,0.0,1.0);
      // absorption of the sweep direction favours the reversal
      double sweepSide = c.sweep.active?(c.sweep.isHigh?1.0:-1.0):0.0;
      s += 0.35*a*((sweepSide*dir<0.0)?1.0:-0.5);
     }

   //  CVD divergence over the recent window.
   double div = FlowDivergence(c,sig,sigCount);
   s += 0.40*div*dir;

   //  CVD slope: short-run cumulative delta should be turning.
   if(c.flowCount>8)
     {
      double d = c.cvd[0]-c.cvd[5];
      double scale = 0.0;
      for(int i=0;i<c.flowCount;i++) scale += MathAbs(c.barDelta[i]);
      scale = MathMax(scale/c.flowCount*5.0,1e-9);
      s += 0.30*Squash(d*dir,scale);
     }

   return Clamp(s,-1.0,1.0);
  }

//--- FAIR: stretch from the volume-weighted mean --------------------
double ScoreVWAP(const SymCtx &c,const double px,const int dir)
  {
   if(!c.avSession.valid || c.avSession.sigma<=0.0) return 0.0;

   double z = (px-c.avSession.value)/c.avSession.sigma;
   double s = 0.0;

   //  Mean reversion pays when stretched against the trade direction.
   if(dir>0 && z<-InpSigmaStretch) s += Clamp((-z-InpSigmaStretch)/1.5,0.0,1.0);
   if(dir<0 && z> InpSigmaStretch) s += Clamp(( z-InpSigmaStretch)/1.5,0.0,1.0);

   //  Trading into an anchor from the wrong side is a headwind.
   if(dir>0 && z>1.0) s -= Clamp((z-1.0)/2.0,0.0,0.7);
   if(dir<0 && z<-1.0) s -= Clamp((-z-1.0)/2.0,0.0,0.7);

   //  Weekly anchor as the slower reference.
   if(c.avWeek.valid && c.avWeek.sigma>0.0)
     {
      double zw=(px-c.avWeek.value)/c.avWeek.sigma;
      if(dir>0 && zw<-1.0) s += 0.25;
      if(dir<0 && zw> 1.0) s += 0.25;
     }

   return Clamp(s,-1.0,1.0);
  }

//--- Regime alignment ------------------------------------------------
double ScoreRegime(const SymCtx &c,const double px,const int dir)
  {
   switch(c.regime)
     {
      case REGIME_BALANCE:
        {
         //  Rotation. The play is the sweep that turns back toward
         //  value -- and the direction matters, not just the regime.
         //  A sweep that reverses AWAY from the POC in a balanced
         //  market is fighting the rotation it is supposed to be
         //  trading, however pretty the wick looks. That case is the
         //  one this branch exists to veto.
         if(!c.vpDev.valid) return 0.30;
         double towardValue = (c.vpDev.poc-px)*dir;
         return (towardValue>0.0)? 0.70 : -0.60;
        }

      case REGIME_MIGRATE_UP:
         // only long sweeps of lows; shorting into migrating value is
         // fighting the auction
         return (dir>0)? 0.85 : -0.85;

      case REGIME_MIGRATE_DOWN:
         return (dir<0)? 0.85 : -0.85;
     }
   return 0.0;
  }

//--- Confluence ------------------------------------------------------
double ScoreConfluence(const SymCtx &c,const double px,const double stop,const int dir)
  {
   if(c.confluenceCount<2 || c.atr<=0.0) return 0.0;

   //  A stack of anchors sitting between entry and stop is a wall the
   //  trade is leaning on: good. A stack between entry and target is
   //  an obstacle: bad.
   double lvl = c.confluencePrice;
   double s = 0.0;
   double strength = Clamp((double)(c.confluenceCount-1)/3.0,0.0,1.0);

   if(dir>0)
     {
      if(lvl<px && lvl>stop) s += strength;
      else if(lvl>px)        s -= 0.5*strength;
     }
   else
     {
      if(lvl>px && lvl<stop) s += strength;
      else if(lvl<px)        s -= 0.5*strength;
     }
   return Clamp(s,-1.0,1.0);
  }

//==================================================================//
//  TARGET SELECTION                                                 //
//                                                                   //
//  T1 is the nearest honest magnet -- POC or session VWAP. T2 walks  //
//  further to a naked POC, the far value edge, or an LVN.           //
//==================================================================//
void SelectTargets(const SymCtx &c,const double px,const int dir,double &t1,double &t2)
  {
   t1=0.0; t2=0.0;
   if(!c.vpDev.valid) return;

   double cand[6]; int n=0;
   if(c.vpDev.poc>0.0)                     cand[n++]=c.vpDev.poc;
   if(c.avSession.valid)                   cand[n++]=c.avSession.value;
   if(dir>0 && c.vpDev.val>0.0)            cand[n++]=c.vpDev.val;
   if(dir<0 && c.vpDev.vah>0.0)            cand[n++]=c.vpDev.vah;

   //--- T1: nearest candidate in the trade direction ----------------
   double bd=DBL_MAX;
   for(int i=0;i<n;i++)
     {
      double d=(cand[i]-px)*dir;
      if(d<=0.0) continue;
      if(d<bd) { bd=d; t1=cand[i]; }
     }

   //--- T2: the furthest structural magnet still reachable ----------
   double far[4]; int m=0;
   if(dir>0) { if(c.vpDev.vah>px) far[m++]=c.vpDev.vah; }
   else      { if(c.vpDev.val<px) far[m++]=c.vpDev.val; }

   double np = NearestNakedPOC(c,px,dir);
   if(np>0.0) far[m++]=np;

   double lv = NearestLVN(c.vpDev,(t1>0.0?t1:px),dir);
   if(lv>0.0) far[m++]=lv;

   double fd=0.0;
   for(int i=0;i<m;i++)
     {
      double d=(far[i]-px)*dir;
      if(d>fd) { fd=d; t2=far[i]; }
     }

   if(t1<=0.0 && t2>0.0) t1=t2;
   if(t2<=0.0 && t1>0.0) t2=px+(t1-px)*1.8;
  }

//==================================================================//
//  RISK ENGINE                                                      //
//==================================================================//

//--- monetary value of one point of price for one lot ---------------
double PointValuePerLot(const SymCtx &c)
  {
   double tv = c.tickValue;
   double ts = c.tickSize;
   if(tv<=0.0 || ts<=0.0) return 0.0;
   return tv*(c.point/ts);
  }

double NormalizeLots(const SymCtx &c,double lots)
  {
   if(c.volStep>0.0)
      lots = MathFloor(lots/c.volStep+1e-9)*c.volStep;
   lots = MathMax(lots,0.0);
   if(lots<c.volMin) return 0.0;
   if(lots>c.volMax) lots=c.volMax;
   return NormalizeDouble(lots,4);
  }

//--- Currency exposure netting.
//
//  This is the piece that matters for a EURUSD / GBPUSD / XAUUSD
//  book. Three "independent" long setups can be one enormous short
//  USD position wearing three different tickers, and a dollar bid
//  takes all of them out together. Rather than hardcode a
//  correlation matrix that goes stale, decompose every open trade
//  into its two legs and cap the net exposure per currency. Long
//  EURUSD is +EUR/-USD, long XAUUSD is +XAU/-USD; the shared USD
//  leg accumulates and hits the cap on its own.
//
//  Exposure is weighted by the risk actually staked, so a
//  quarter-size trade only consumes a quarter of the budget.
double CurrencyExposureR(const string ccy)
  {
   double cap = MathMax(InpRiskCapPct,1e-6);
   double net=0.0;
   for(int i=0;i<MAX_POS;i++)
     {
      if(!Book[i].used) continue;
      string s = Book[i].symbol;
      string b = SymbolInfoString(s,SYMBOL_CURRENCY_BASE);
      string q = SymbolInfoString(s,SYMBOL_CURRENCY_PROFIT);
      double r = (Book[i].riskPct>0.0)?(Book[i].riskPct/cap):1.0;
      if(b==ccy) net += r*Book[i].dir;
      if(q==ccy) net -= r*Book[i].dir;
     }
   return net;
  }

bool CurrencyCapOK(const SymCtx &c,const int dir,const double riskPct)
  {
   double capR  = MathMax(InpMaxCurrencyR,1.0);
   double share = riskPct/MathMax(InpRiskCapPct,1e-6);
   double nb = CurrencyExposureR(c.baseCcy)   + dir*share;
   double nq = CurrencyExposureR(c.profitCcy) - dir*share;
   return (MathAbs(nb)<=capR+1e-9 && MathAbs(nq)<=capR+1e-9);
  }

//--- fractional Kelly on the setup's own geometry -------------------
//
//  Full Kelly assumes p is KNOWN. Here p is an estimate produced by a
//  hand-weighted evidence model, so full Kelly would be reckless --
//  a p of 0.60 at 2R says stake 40% of the account. The default
//  fraction is therefore tiny (0.02), chosen so that the realistic
//  band of setups lands between roughly 0.3% and the hard cap. The
//  point is not the absolute stake, which the cap governs anyway;
//  it is that a 0.72 probability setup gets meaningfully more size
//  than a 0.57 one instead of both getting a flat 1%.
double KellyRiskPct(const double p,const double rr)
  {
   if(rr<=0.0) return 0.0;
   double f = (p*(rr+1.0)-1.0)/rr;             // classic Kelly stake
   if(f<=0.0) return 0.0;
   return f*Clamp(InpKellyFraction,0.001,1.0)*100.0;
  }

//==================================================================//
//  POSITION BOOK                                                    //
//==================================================================//
int BookFind(const ulong ticket)
  {
   for(int i=0;i<MAX_POS;i++)
      if(Book[i].used && Book[i].ticket==ticket) return i;
   return -1;
  }

int BookAlloc()
  {
   for(int i=0;i<MAX_POS;i++)
      if(!Book[i].used) return i;
   return -1;
  }

void BookSync()
  {
   for(int i=0;i<MAX_POS;i++)
     {
      if(!Book[i].used) continue;
      if(!PositionSelectByTicket(Book[i].ticket))
         Book[i].used=false;
     }
  }

//  Terminal restarts, chart reloads and recompiles all wipe the book
//  while the positions carry on living. Anything wearing our magic
//  that we do not recognise gets adopted, with its risk reconstructed
//  from the stop that is actually on the server. An adopted trade is
//  marked as having already taken its partial: we cannot know whether
//  it did, and skipping a scale-out is a far cheaper mistake than
//  taking a second one.
void AdoptOrphans()
  {
   int adopted=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong t=PositionGetTicket(i);
      if(t==0) continue;
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      if(BookFind(t)>=0) continue;

      string sym = PositionGetString(POSITION_SYMBOL);
      double pt  = SymbolInfoDouble(sym,SYMBOL_POINT);
      if(pt<=0.0) continue;

      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      int    dir   = (PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY)?1:-1;

      int slot=BookAlloc();
      if(slot<0) break;

      Book[slot].used            = true;
      Book[slot].ticket          = t;
      Book[slot].symbol          = sym;
      Book[slot].dir             = dir;
      Book[slot].entry           = entry;
      Book[slot].initialSL       = sl;
      Book[slot].riskPts         = (sl>0.0)?(MathAbs(entry-sl)/pt):0.0;
      Book[slot].lots0           = PositionGetDouble(POSITION_VOLUME);
      Book[slot].riskPct         = InpRiskCapPct;   // assume full size
      Book[slot].partialDone     = true;
      Book[slot].beDone          = true;
      Book[slot].opened          = (datetime)PositionGetInteger(POSITION_TIME);
      Book[slot].barsHeld        = 0;
      Book[slot].sweepAnchorPx   = 0.0;
      Book[slot].sweepAnchorTime = 0;   // no anchor -> no structural exit
      Book[slot].plannedR        = 0.0;
      Book[slot].t1              = 0.0;
      Book[slot].doPartial       = false;
      adopted++;
     }
   if(adopted>0)
      PrintFormat("[LVF] adopted %d pre-existing position(s) into the book",adopted);
  }

int CountPositions(const string sym="")
  {
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong t=PositionGetTicket(i);
      if(t==0) continue;
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      if(sym!="" && PositionGetString(POSITION_SYMBOL)!=sym) continue;
      n++;
     }
   return n;
  }

//==================================================================//
//  GUARDS                                                           //
//==================================================================//
void RollDailyState()
  {
   //  Re-resolve the broker offset hourly. Switchovers happen at the
   //  weekend, but an hourly check costs two clock reads and means a
   //  restart is never needed to pick one up.
   static datetime lastOffsetCheck=0;
   if(TimeCurrent()-lastOffsetCheck>=3600)
     {
      lastOffsetCheck=TimeCurrent();
      ResolveGMTOffset(false);
     }

   MqlDateTime t;
   TimeToStruct(TimeCurrent(),t);
   datetime today = StringToTime(StringFormat("%04d.%02d.%02d",t.year,t.mon,t.day));
   if(today!=DayStamp)
     {
      DayStamp   = today;
      DayStartEq = AccountInfoDouble(ACCOUNT_EQUITY);
      if(TradingHalted && HaltReason=="daily loss")
        { TradingHalted=false; HaltReason=""; }
     }
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq>PeakEquity) PeakEquity=eq;
  }

bool RiskGuardsOK()
  {
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);

   if(DayStartEq>0.0 && InpDailyLossLimitPct>0.0)
     {
      double ddPct = (DayStartEq-eq)/DayStartEq*100.0;
      if(ddPct>=InpDailyLossLimitPct)
        {
         if(!TradingHalted)
            PrintFormat("[LVF] daily loss limit hit (%.2f%%) - trading halted for the day",ddPct);
         TradingHalted=true; HaltReason="daily loss";
         return false;
        }
     }

   if(InpEquityTrailPct>0.0 && PeakEquity>0.0)
     {
      double trailPct=(PeakEquity-eq)/PeakEquity*100.0;
      if(trailPct>=InpEquityTrailPct)
        {
         if(!TradingHalted)
            PrintFormat("[LVF] equity trail breached (%.2f%% off peak) - halted",trailPct);
         TradingHalted=true; HaltReason="equity trail";
         return false;
        }
     }

   return !TradingHalted;
  }

bool SessionOK()
  {
   int h  = GMTHour();
   int dw = GMTDayOfWeek();
   if(dw==0 || dw==6) return false;
   if(InpAvoidFriday && dw==5 && h>=InpFridayCutoffGMT) return false;

   if(InpSessionStartGMT<=InpSessionEndGMT)
      return (h>=InpSessionStartGMT && h<InpSessionEndGMT);
   return (h>=InpSessionStartGMT || h<InpSessionEndGMT);
  }

bool SpreadOK(SymCtx &c)
  {
   double ask=SymbolInfoDouble(c.symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(c.symbol,SYMBOL_BID);
   c.spread = ask-bid;
   if(c.atr<=0.0) return false;
   return (c.spread <= c.atr*InpMaxSpreadATR);
  }

//==================================================================//
//  SIGNAL EVALUATION                                                //
//==================================================================//
struct Setup
  {
   bool     valid;
   int      dir;
   double   entry, stop, t1, t2;
   double   prob, rr, riskPct, lots;
   bool     doPartial;
   string   note;
  };

void EvaluateSetup(SymCtx &c,const MqlRates &sig[],const int sigCount,Setup &S)
  {
   S.valid=false; S.dir=0; S.prob=0.0; S.rr=0.0; S.lots=0.0; S.note="";

   if(!c.sweep.active) { c.lastReason="no sweep"; return; }
   if(c.atr<=0.0)      { c.lastReason="no atr";   return; }

   //  A sweep stays visible for several bars, but it is one event and
   //  deserves one trade. The liquidity map is rebuilt from scratch
   //  each bar, so the dedup has to live on the symbol context.
   if(c.sweep.barTime==c.lastSweepTraded)
     { c.lastReason="sweep already traded"; return; }

   //  A swept HIGH means buy stops were run and failed -> short.
   int dir = c.sweep.isHigh ? -1 : +1;

   double ask=SymbolInfoDouble(c.symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(c.symbol,SYMBOL_BID);
   double px = (dir>0)?ask:bid;

   //--- structural stop: beyond the sweep extreme + buffer + spread --
   double buf = c.atr*InpStopBufferATR + c.spread;
   double stop = (dir>0)?(c.sweep.extreme-buf):(c.sweep.extreme+buf);

   //  The stop must actually sit on the losing side of the market.
   //  A sweep stays "active" for several bars, and in that window
   //  price can slip back through the sweep extreme without ever
   //  closing back through the pool. Entering there would put the
   //  stop on the wrong side of price.
   double signedRisk = (px-stop)*dir;
   if(signedRisk<=0.0) { c.lastReason="price back through sweep extreme"; return; }

   double riskDist = signedRisk;

   //  Late entries pay the full stop for a fraction of the move.
   if(riskDist > c.atr*3.2) { c.lastReason="stop too wide"; return; }

   //  Respect the broker's minimum stop distance, with the spread as
   //  a floor for the brokers that report zero.
   double minStop = MathMax((double)c.stopLevelPts*c.point,c.spread*2.0);
   if(minStop>0.0 && riskDist < minStop*1.15)
     {
      stop = (dir>0)?(px-minStop*1.2):(px+minStop*1.2);
      riskDist = MathAbs(px-stop);
     }

   //--- targets ------------------------------------------------------
   double t1=0.0,t2=0.0;
   SelectTargets(c,px,dir,t1,t2);
   if(t1<=0.0) { c.lastReason="no target"; return; }

   //  Reward is expressed as the R the PLAN actually earns, not the R
   //  of whichever target reads best. If T1 is nearer than InpT1MinR
   //  it is not worth scaling into, so the whole position simply runs
   //  to T2 and the expected R is T2's R. Otherwise the plan is a
   //  weighted blend of the scale-out and the runner.
   double rrT1 = MathAbs(t1-px)/riskDist;
   double rrT2 = (t2>0.0)?(MathAbs(t2-px)/riskDist):0.0;

   bool   doPartial = (InpPartialPct>0.0 && rrT1>=InpT1MinR && rrT2>rrT1);
   double rr;
   if(doPartial)
      rr = InpPartialPct*rrT1 + (1.0-InpPartialPct)*rrT2;
   else
      rr = MathMax(rrT1,rrT2);

   if(rr<InpMinRR) { c.lastReason=StringFormat("rr %.2f < min",rr); return; }

   //--- evidence -> log odds ----------------------------------------
   double sSweep = 2.0*c.sweep.quality-1.0;                 // map 0..1 to -1..1
   double sFlow  = ScoreFlow(c,sig,sigCount,dir);
   double sLoc   = ScoreLocation(c,px,dir);
   double sVwap  = ScoreVWAP(c,px,dir);
   double sConf  = ScoreConfluence(c,px,stop,dir);
   double sReg   = ScoreRegime(c,px,dir);

   double lo = LogOdds(Clamp(InpPrior,0.05,0.75));
   lo += InpW_Sweep      * sSweep;
   lo += InpW_Flow       * sFlow;
   lo += InpW_Location   * sLoc;
   lo += InpW_VWAP       * sVwap;
   lo += InpW_Confluence * sConf;
   lo += InpW_Regime     * sReg;

   double p = Sigmoid(lo);
   c.lastProb = p;
   c.lastDir  = dir;

   if(p<InpMinProbability)
     {
      c.lastReason=StringFormat("p %.2f < %.2f",p,InpMinProbability);
      return;
     }

   //--- fractional Kelly stake, then hard caps -----------------------
   double riskPct = KellyRiskPct(p,rr);
   if(riskPct<=0.0) { c.lastReason="kelly<=0"; return; }

   //  Volatility regime damping: a high ATR percentile means the same
   //  R costs more in slippage and gap risk.
   if(c.atrPct>0.80)
      riskPct *= Clamp(InpVolRegimeDamp,0.10,1.0);
   else if(c.atrPct<0.20)
      riskPct *= 0.85;                    // dead tape, sweeps do not follow through

   riskPct = MathMin(riskPct,InpRiskCapPct);

   //--- sizing --------------------------------------------------------
   double eq   = AccountInfoDouble(ACCOUNT_EQUITY);
   double risk = eq*riskPct/100.0;
   double pvl  = PointValuePerLot(c);
   if(pvl<=0.0) { c.lastReason="no tick value"; return; }

   double stopPts = riskDist/c.point;
   double lots    = risk/(stopPts*pvl);
   lots = NormalizeLots(c,lots);
   if(lots<=0.0) { c.lastReason="lots below min"; return; }

   //--- margin sanity --------------------------------------------------
   double margin=0.0;
   ENUM_ORDER_TYPE ot=(dir>0)?ORDER_TYPE_BUY:ORDER_TYPE_SELL;
   if(OrderCalcMargin(ot,c.symbol,lots,px,margin))
     {
      double freeMargin=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
      if(margin>freeMargin*0.45)
        {
         lots=NormalizeLots(c,lots*(freeMargin*0.45/MathMax(margin,1e-9)));
         if(lots<=0.0) { c.lastReason="margin"; return; }
        }
     }

   S.valid   = true;
   S.dir     = dir;
   S.entry   = px;
   S.stop    = stop;
   S.t1      = t1;
   S.t2      = t2;
   S.prob    = p;
   S.rr      = rr;
   S.riskPct = riskPct;
   S.lots    = lots;
   S.doPartial = doPartial;
   S.note    = StringFormat("swp%.2f flw%+.2f loc%+.2f vwp%+.2f cnf%+.2f reg%+.2f",
                            c.sweep.quality,sFlow,sLoc,sVwap,sConf,sReg);
   c.lastReason = "ARMED";
  }

//==================================================================//
//  EXECUTION                                                        //
//==================================================================//
bool OpenTrade(SymCtx &c,const Setup &S)
  {
   Trade.SetExpertMagicNumber(InpMagic);
   Trade.SetDeviationInPoints(12);
   Trade.SetTypeFillingBySymbol(c.symbol);

   double sl = NormalizeDouble(S.stop,c.digits);
   double tp = NormalizeDouble((S.t2>0.0?S.t2:S.t1),c.digits);

   string cmt = StringFormat("LVF p=%.2f R=%.2f",S.prob,S.rr);

   bool ok;
   if(S.dir>0) ok = Trade.Buy (S.lots,c.symbol,0.0,sl,tp,cmt);
   else        ok = Trade.Sell(S.lots,c.symbol,0.0,sl,tp,cmt);

   if(!ok)
     {
      PrintFormat("[LVF] %s order failed retcode=%d %s",
                  c.symbol,Trade.ResultRetcode(),Trade.ResultRetcodeDescription());
      return false;
     }

   ulong ticket = Trade.ResultOrder();
   if(ticket==0) ticket = Trade.ResultDeal();

   //--- resolve the actual position ticket ---------------------------
   ulong posTicket=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong t=PositionGetTicket(i);
      if(t==0) continue;
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL)!=c.symbol) continue;
      if(BookFind(t)>=0) continue;
      posTicket=t; break;
     }
   if(posTicket==0) posTicket=ticket;

   double fillPx = S.entry;
   if(PositionSelectByTicket(posTicket))
      fillPx = PositionGetDouble(POSITION_PRICE_OPEN);

   int slot=BookAlloc();
   if(slot>=0)
     {
      Book[slot].used            = true;
      Book[slot].ticket          = posTicket;
      Book[slot].symbol          = c.symbol;
      Book[slot].dir             = S.dir;
      Book[slot].entry           = fillPx;
      Book[slot].initialSL       = sl;
      Book[slot].riskPts         = MathAbs(fillPx-sl)/c.point;
      Book[slot].lots0           = S.lots;
      Book[slot].riskPct         = S.riskPct;
      Book[slot].partialDone     = false;
      Book[slot].beDone          = false;
      Book[slot].opened          = TimeCurrent();
      Book[slot].barsHeld        = 0;
      Book[slot].sweepAnchorPx   = c.sweep.vwapPx;
      Book[slot].sweepAnchorTime = c.sweep.barTime;
      Book[slot].plannedR        = S.rr;
      Book[slot].t1              = S.t1;
      Book[slot].doPartial       = S.doPartial;
     }
   else
      Print("[LVF] position book full - trade opened but will not be managed");

   PrintFormat("[LVF] %s %s %.2f lots @ %s sl=%s tp=%s | p=%.3f rr=%.2f risk=%.2f%% | %s",
               c.symbol,(S.dir>0?"BUY":"SELL"),S.lots,
               DoubleToString(fillPx,c.digits),
               DoubleToString(sl,c.digits),
               DoubleToString(tp,c.digits),
               S.prob,S.rr,S.riskPct,S.note);
   return true;
  }

//==================================================================//
//  TRADE MANAGEMENT                                                 //
//                                                                   //
//  The spine is the sweep-anchored VWAP. While price holds the       //
//  volume weighted average of everyone who traded since the stop     //
//  run, the reversal thesis is intact. When it is lost by more than  //
//  a tolerance, the thesis is dead regardless of the stop.           //
//==================================================================//
void ManagePositions(SymCtx &c,const bool newBar)
  {
   int period=PeriodSeconds(InpSignalTF);

   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong t=PositionGetTicket(i);
      if(t==0) continue;
      if(!PositionSelectByTicket(t)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL)!=c.symbol) continue;

      int slot=BookFind(t);
      if(slot<0) continue;

      long type    = PositionGetInteger(POSITION_TYPE);
      int  dir     = (type==POSITION_TYPE_BUY)?1:-1;
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double tp    = PositionGetDouble(POSITION_TP);
      double lots  = PositionGetDouble(POSITION_VOLUME);
      double px    = (dir>0)?SymbolInfoDouble(c.symbol,SYMBOL_BID)
                            :SymbolInfoDouble(c.symbol,SYMBOL_ASK);

      double riskPx = Book[slot].riskPts*c.point;
      if(riskPx<=0.0) continue;
      double rNow = (px-entry)*dir/riskPx;

      Book[slot].barsHeld = (int)((TimeCurrent()-Book[slot].opened)/period);

      //--- 1. scale out at T1, the structural magnet ------------------
      //  The trigger is the T1 PRICE, not an R multiple. T1 is a POC
      //  or a VWAP -- a place where the auction actually pauses --
      //  and that is where size comes off. The R floor was already
      //  applied at signal time when doPartial was decided.
      if(Book[slot].doPartial && !Book[slot].partialDone && Book[slot].t1>0.0)
        {
         bool reached = (dir>0)?(px>=Book[slot].t1):(px<=Book[slot].t1);
         if(reached)
           {
            double closeLots = NormalizeLots(c,lots*Clamp(InpPartialPct,0.05,0.90));
            if(closeLots>0.0 && closeLots<lots)
              {
               if(Trade.PositionClosePartial(t,closeLots))
                 {
                  Book[slot].partialDone=true;
                  if(InpVerboseLog)
                     PrintFormat("[LVF] %s scaled %.2f lots at T1 %s (%.2fR)",
                                 c.symbol,closeLots,
                                 DoubleToString(Book[slot].t1,c.digits),rNow);
                 }
              }
            else Book[slot].partialDone=true;   // too small to split
           }
        }

      //--- 2. break even --------------------------------------------
      //  After the scale-out, or -- for positions running whole to T2
      //  -- once the trade has covered the same R the scale-out would
      //  have needed.
      bool beEarned = Book[slot].partialDone ||
                      (!Book[slot].doPartial && rNow>=InpT1MinR);
      if(InpBreakEvenAfterT1 && beEarned && !Book[slot].beDone)
        {
         double be = entry + dir*c.atr*InpBEOffsetATR;
         bool better = (dir>0)?(be>sl):(be<sl || sl==0.0);
         if(better)
           {
            if(Trade.PositionModify(t,NormalizeDouble(be,c.digits),tp))
               Book[slot].beDone=true;
           }
        }

      //--- 3. chandelier trail once the trade has earned it ------------
      if(beEarned && InpChandelierATR>0.0 && c.atr>0.0)
        {
         double ext = (dir>0)?SymbolInfoDouble(c.symbol,SYMBOL_BID)
                             :SymbolInfoDouble(c.symbol,SYMBOL_ASK);
         // walk recent extremes on the signal timeframe
         MqlRates rr[];
         int n=CopyRates(c.symbol,InpSignalTF,0,20,rr);
         if(n>3)
           {
            ArraySetAsSeries(rr,true);
            double hh=-DBL_MAX,ll=DBL_MAX;
            for(int k=0;k<n;k++)
              {
               if(rr[k].high>hh) hh=rr[k].high;
               if(rr[k].low <ll) ll=rr[k].low;
              }
            ext=(dir>0)?hh:ll;
           }
         double trail=(dir>0)?(ext-c.atr*InpChandelierATR)
                             :(ext+c.atr*InpChandelierATR);
         bool better=(dir>0)?(trail>sl):(trail<sl || sl==0.0);
         if(better && ((dir>0 && trail<px) || (dir<0 && trail>px)))
            Trade.PositionModify(t,NormalizeDouble(trail,c.digits),tp);
        }

      //--- 4. structural exit: sweep-anchored VWAP lost ---------------
      //  Evaluated on bar close only. That is not a shortcut: an
      //  intrabar wick through the anchored VWAP is noise, and being
      //  stopped out of a good reversal by one is how this rule gets
      //  a bad name. Acceptance below it is what invalidates.
      if(newBar && InpUseSweepVWAPExit && Book[slot].sweepAnchorTime>0)
        {
         AVWAP a;
         if(ComputeAVWAP(a,c.symbol,Book[slot].sweepAnchorTime,"MGT") && a.valid)
           {
            double tol=c.atr*InpSweepVWAPTolATR;
            bool lost=(dir>0)?(px < a.value-tol):(px > a.value+tol);
            if(lost && rNow<0.6)
              {
               if(Trade.PositionClose(t))
                 {
                  PrintFormat("[LVF] %s structural exit: sweep-VWAP lost (%.5f vs %.5f) at %.2fR",
                              c.symbol,px,a.value,rNow);
                  Book[slot].used=false;
                  continue;
                 }
              }
           }
        }

      //--- 5. time stop -------------------------------------------------
      if(newBar && InpTimeStopBars>0 && Book[slot].barsHeld>=InpTimeStopBars &&
         rNow<InpTimeStopMinR && !Book[slot].partialDone)
        {
         if(Trade.PositionClose(t))
           {
            PrintFormat("[LVF] %s time stop after %d bars at %.2fR",
                        c.symbol,Book[slot].barsHeld,rNow);
            Book[slot].used=false;
            continue;
           }
        }
     }
  }

//==================================================================//
//  PER SYMBOL UPDATE                                                //
//==================================================================//
void UpdateSymbol(SymCtx &c)
  {
   if(!c.ready) return;

   //--- signal timeframe rates ---------------------------------------
   ArraySetAsSeries(R_SIG,true);
   int sigCount = CopyRates(c.symbol,InpSignalTF,0,MAX_SIG,R_SIG);
   if(sigCount<InpATRPeriod+InpATRRegimeLook/2) return;

   //--- new bar gate --------------------------------------------------
   bool newBar = (R_SIG[0].time!=c.lastBarTime);

   //--- ATR every tick (cheap enough, needed by the spread filter) ----
   c.atr = ComputeATR(R_SIG,sigCount,InpATRPeriod,1);

   //--- management runs on every tick ---------------------------------
   ManagePositions(c,newBar);

   if(!newBar) return;
   c.lastBarTime = R_SIG[0].time;

   //--- heavy analytics once per bar ----------------------------------
   c.atrPct = ATRPercentile(R_SIG,sigCount,c.atr);

   //--- volume profiles from M1 ---------------------------------------
   datetime aDev  = SessionAnchorTime(0);
   datetime aPrev = SessionAnchorTime(1);

   ArraySetAsSeries(R_M1,false);
   int n1 = CopyRates(c.symbol,PERIOD_M1,aDev,TimeCurrent(),R_M1);
   if(n1>3) BuildProfile(c.vpDev,R_M1,0,n1-1,c.tickSize,aDev);

   int n2 = CopyRates(c.symbol,PERIOD_M1,aPrev,aDev-1,R_M1);
   if(n2>3) BuildProfile(c.vpPrev,R_M1,0,n2-1,c.tickSize,aPrev);

   //--- liquidity, sweep, flow, anchors, regime -----------------------
   BuildLiquidityMap(c,R_SIG,sigCount);
   DetectSweep(c,R_SIG,sigCount);
   UpdateFlow(c,R_SIG,sigCount);
   UpdateAVWAPLattice(c,R_SIG,sigCount);
   UpdateNakedPOCs(c,R_SIG,sigCount);
   ClassifyRegime(c);

   //--- entry ----------------------------------------------------------
   c.lastDir=0; c.lastProb=0.0;

   if(!RiskGuardsOK())              { c.lastReason="halted:"+HaltReason; return; }
   if(!SessionOK())                 { c.lastReason="out of session";     return; }
   if(!SpreadOK(c))                 { c.lastReason="spread";             return; }
   if(CountPositions()>=InpMaxPositions)        { c.lastReason="max pos";     return; }
   if(CountPositions(c.symbol)>=InpMaxPerSymbol){ c.lastReason="max sym pos"; return; }

   Setup S;
   EvaluateSetup(c,R_SIG,sigCount,S);
   if(!S.valid) return;

   if(!CurrencyCapOK(c,S.dir,S.riskPct))
     { c.lastReason="currency exposure cap"; return; }

   if(OpenTrade(c,S))
     {
      // consume the sweep so it cannot re-fire while it stays visible
      c.lastSweepTraded = c.sweep.barTime;
     }
  }

//==================================================================//
//  DISPLAY                                                          //
//==================================================================//
void HLine(const string name,const double price,const color col,
           const ENUM_LINE_STYLE style,const int width)
  {
   if(ObjectFind(0,name)<0)
     {
      ObjectCreate(0,name,OBJ_HLINE,0,0,price);
      ObjectSetInteger(0,name,OBJPROP_SELECTABLE,false);
      ObjectSetInteger(0,name,OBJPROP_HIDDEN,true);
      ObjectSetInteger(0,name,OBJPROP_BACK,true);
     }
   ObjectSetDouble (0,name,OBJPROP_PRICE,price);
   ObjectSetInteger(0,name,OBJPROP_COLOR,col);
   ObjectSetInteger(0,name,OBJPROP_STYLE,style);
   ObjectSetInteger(0,name,OBJPROP_WIDTH,width);
  }

void PanelLine(const int idx,const string txt,const color col)
  {
   string name=OBJ_PREFIX+"L"+IntegerToString(idx);
   if(ObjectFind(0,name)<0)
     {
      ObjectCreate(0,name,OBJ_LABEL,0,0,0);
      ObjectSetInteger(0,name,OBJPROP_CORNER,CORNER_LEFT_UPPER);
      ObjectSetInteger(0,name,OBJPROP_XDISTANCE,10);
      ObjectSetInteger(0,name,OBJPROP_YDISTANCE,18+idx*14);
      ObjectSetInteger(0,name,OBJPROP_FONTSIZE,8);
      ObjectSetString (0,name,OBJPROP_FONT,"Consolas");
      ObjectSetInteger(0,name,OBJPROP_SELECTABLE,false);
      ObjectSetInteger(0,name,OBJPROP_HIDDEN,true);
     }
   ObjectSetString (0,name,OBJPROP_TEXT,txt);
   ObjectSetInteger(0,name,OBJPROP_COLOR,col);
  }

string RegimeName(const ENUM_REGIME r)
  {
   switch(r)
     {
      case REGIME_MIGRATE_UP:   return "VALUE UP  ";
      case REGIME_MIGRATE_DOWN: return "VALUE DOWN";
     }
   return "BALANCE   ";
  }

void DrawPanel()
  {
   if(!InpShowPanel) return;

   int line=0;
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   double dd=(DayStartEq>0.0)?((eq-DayStartEq)/DayStartEq*100.0):0.0;

   MqlDateTime gt;
   TimeToStruct(GMTNow(),gt);

   PanelLine(line++,"LVF  Liquidity / Value / Flow",clrWhite);
   PanelLine(line++,StringFormat("equity %.2f   day %+.2f%%   %s",
             eq,dd,(TradingHalted?("HALT: "+HaltReason):"live")),
             TradingHalted?clrRed:clrLightGray);
   //  Offset on the panel on purpose: if the GMT clock below reads
   //  wrong, every session anchor in the engine is wrong with it, and
   //  that is the one failure that looks like bad signals rather than
   //  a bad clock.
   PanelLine(line++,StringFormat("GMT %02d:%02d   broker offset %+.1fh %s   session %s",
             gt.hour,gt.min,(double)GmtOffsetSec/3600.0,
             ((InpAutoGMTOffset && !MQLInfoInteger(MQL_TESTER))?"auto":"declared"),
             (SessionOK()?"open":"closed")),
             clrLightGray);
   PanelLine(line++,"------------------------------------------------",clrDimGray);

   for(int i=0;i<SymCount;i++)
     {
      int d=Ctx[i].digits;
      color col=clrSilver;
      if(Ctx[i].lastReason=="ARMED") col=clrLime;
      else if(Ctx[i].sweep.active)   col=clrGold;

      PanelLine(line++,StringFormat("%-8s %s  atr %s (p%.0f%%)  %s",
                Ctx[i].symbol,RegimeName(Ctx[i].regime),
                DoubleToString(Ctx[i].atr,d),Ctx[i].atrPct*100.0,
                (Ctx[i].usedRealTicks?"ticks":"proxy")),col);

      if(Ctx[i].vpDev.valid)
         PanelLine(line++,StringFormat("   VP  poc %s  va [%s .. %s]  skew %+.2f  lvn %d",
                   DoubleToString(Ctx[i].vpDev.poc,d),
                   DoubleToString(Ctx[i].vpDev.val,d),
                   DoubleToString(Ctx[i].vpDev.vah,d),
                   Ctx[i].vpDev.skew,Ctx[i].vpDev.lvnCount),clrSteelBlue);

      if(Ctx[i].avSession.valid)
         PanelLine(line++,StringFormat("   VW  ses %s (s %s)  conf x%d  mig %+.2f",
                   DoubleToString(Ctx[i].avSession.value,d),
                   DoubleToString(Ctx[i].avSession.sigma,d),
                   Ctx[i].confluenceCount,Ctx[i].valueMigration),clrMediumPurple);

      PanelLine(line++,StringFormat("   OF  micro %+.2f  absorb %.2f  cvd %+.0f",
                Ctx[i].microDelta,Ctx[i].absorption,
                (Ctx[i].flowCount>0?Ctx[i].cvd[0]:0.0)),clrDarkOrange);

      if(Ctx[i].sweep.active)
         PanelLine(line++,StringFormat("   SW  %s pool %s  q %.2f  pen %.2fatr  %d bars ago",
                   (Ctx[i].sweep.isHigh?"HIGH":"LOW "),
                   DoubleToString(Ctx[i].sweep.poolPrice,d),
                   Ctx[i].sweep.quality,Ctx[i].sweep.penetrationATR,
                   Ctx[i].sweep.barsAgo),clrOrangeRed);

      PanelLine(line++,StringFormat("   >>  %s   p=%.3f  dir %s",
                Ctx[i].lastReason,Ctx[i].lastProb,
                (Ctx[i].lastDir>0?"LONG":(Ctx[i].lastDir<0?"SHORT":"-"))),col);
      line++;
     }
  }

void DrawLevels()
  {
   if(!InpDrawLevels) return;
   for(int i=0;i<SymCount;i++)
     {
      if(Ctx[i].symbol!=_Symbol) continue;
      if(!Ctx[i].vpDev.valid) return;

      HLine(OBJ_PREFIX+"POC",Ctx[i].vpDev.poc,InpColPOC,STYLE_SOLID,2);
      HLine(OBJ_PREFIX+"VAH",Ctx[i].vpDev.vah,InpColVA ,STYLE_DOT ,1);
      HLine(OBJ_PREFIX+"VAL",Ctx[i].vpDev.val,InpColVA ,STYLE_DOT ,1);
      if(Ctx[i].avSession.valid)
         HLine(OBJ_PREFIX+"VWAP",Ctx[i].avSession.value,clrMediumPurple,STYLE_DASH,1);
      if(Ctx[i].sweep.active)
         HLine(OBJ_PREFIX+"SWP",Ctx[i].sweep.poolPrice,InpColSweep,STYLE_SOLID,1);
      for(int k=0;k<Ctx[i].vpDev.lvnCount && k<MAX_LVN;k++)
         HLine(OBJ_PREFIX+"LVN"+IntegerToString(k),Ctx[i].vpDev.lvn[k],
               clrDimGray,STYLE_DOT,1);
      return;
     }
  }

void ClearObjects()
  {
   ObjectsDeleteAll(0,OBJ_PREFIX);
  }

//==================================================================//
//  LIFECYCLE                                                        //
//==================================================================//
int OnInit()
  {
   ArraySetAsSeries(R_M1,false);
   ArraySetAsSeries(R_M5,false);
   ArraySetAsSeries(R_SIG,true);

   for(int i=0;i<MAX_POS;i++) Book[i].used=false;

   //--- parse the universe -------------------------------------------
   string parts[];
   int n=StringSplit(InpSymbols,',',parts);
   SymCount=0;
   for(int i=0;i<n && SymCount<MAX_SYMBOLS;i++)
     {
      string s=parts[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      if(s=="") continue;
      if(InitSymbol(Ctx[SymCount],s)) SymCount++;
     }
   if(SymCount==0)
     {
      Print("[LVF] no tradable symbols resolved from '",InpSymbols,"'");
      return INIT_FAILED;
     }

   Trade.SetExpertMagicNumber(InpMagic);
   Trade.SetAsyncMode(false);

   //  Resolve before anything reads a session anchor.
   ResolveGMTOffset(true);

   DayStartEq = AccountInfoDouble(ACCOUNT_EQUITY);
   PeakEquity = DayStartEq;
   RollDailyState();
   AdoptOrphans();

   PrintFormat("[LVF] initialised on %d symbol(s), signal TF %s, magic %I64d",
               SymCount,EnumToString(InpSignalTF),InpMagic);
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   ClearObjects();
   ChartRedraw(0);
  }

void OnTick()
  {
   RollDailyState();
   BookSync();

   for(int i=0;i<SymCount;i++)
      UpdateSymbol(Ctx[i]);

   static datetime lastPaint=0;
   if(TimeCurrent()-lastPaint>=2)
     {
      lastPaint=TimeCurrent();
      DrawPanel();
      DrawLevels();
      ChartRedraw(0);
     }
  }

//+------------------------------------------------------------------+
