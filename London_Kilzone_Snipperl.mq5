//+------------------------------------------------------------------+
//|                                 London_Killzone_Fade_EA.mq5      |
//|                                  Step 2 - All inputs added       |
//+------------------------------------------------------------------+
#property copyright "Outis"
#property link      ""
#property version   "1.00"
#property strict


// --- Core Trading Parameters
input int      InpMagicNumber       = 202510;     // Unique magic number

// --- Time & Session Handling
input int      InpBrokerGMTOffset   = 2;          // Broker GMT offset in winter (e.g. 2 or 3)
input bool     InpUseDST            = true;       // Automatically adjust +1 hour for DST
input bool     InpUseManualNYOffset = false;      // If true → use InpManualNYOffset instead
input int      InpManualNYOffset    = 7;          // Direct server-to-NY hours difference (common values: 7 or 8)

// --- Risk & Money Management
input double   InpRiskPercent       = 0.25;       // % of equity to risk per setup (0 = use fixed lot)
input double   InpFixedLotIfNoRisk  = 0.01;       // Fallback lot size when risk % = 0 or invalid range
input int      InpBE_Buffer_Pips    = 3;          // Breakeven buffer in pips (your specified 3 pips)
input bool     InpTrailOnNewBarOnly = true;       // Trail SL only on new H1 bar close

// --- Strategy Filters
input bool     InpOneTradePerDay    = true;       // Enforce only one setup per NY day
input double   InpMinRangePips      = 0.0;        // Skip trade if Asian range < this (pips) — 0 = no filter
input double   InpMaxSpreadPips     = 3.0;        // Maximum spread allowed before entry (pips)

// --- Debugging & Visibility
input bool     InpPrintDebug        = true;       // Print detailed logs to Experts tab


//+------------------------------------------------------------------+
// Globals for time handling (persistent across ticks)
//+------------------------------------------------------------------+
int g_ServerToNY_Offset = 0;   // Cached offset in hours (updated when needed)
datetime g_LastNYMidnight   = 0;         // Tracks the midnight NY of the current/previous day
bool     g_RangeCalculated  = false;     // true after we computed today's Asian range
bool     g_HasTradedToday   = false;     // true after first valid setup is taken today
datetime g_AsianRangeStartNY = 0;   // 20:00 NY of current day

//+------------------------------------------------------------------+
// Globals for time handling (persistent across ticks)
//+------------------------------------------------------------------+
datetime g_AsianRangeEndNY   = 0;

double   g_RangeHigh         = 0.0;
double   g_RangeLow          = 0.0;
double   g_RangeSize         = 0.0;
// ────────────────────────────────────────────────

//Killzone notes
bool g_InKillzoneWindow = false;   // true only during 2-5 AM NY candle closes
bool     g_BreakoutDetected     = false;     // true after first valid break
int      g_BreakoutType         = 0;         // 1 = up break, -1 = down break, 0 = none
datetime g_BreakoutCandleTime   = 0;         // close time of the breakout candle (NY)
double   g_EntryPrice           = 0.0;       // planned entry price (next bar open)
double   g_InitialRisk          = 0.0;
double   g_TargetPrice          = 0.0;

//Globals for position tracking
ulong    g_Ticket1 = 0;             // ticket of first position
ulong    g_Ticket2 = 0;             // ticket of second position
bool     g_PartialClosed = false;   // true after first partial close
bool     g_OrdersPlaced = false;    // true after limit orders are submitted

ulong    g_PendingOrder1 = 0;       // first pending order ticket
ulong    g_PendingOrder2 = 0;       // second pending order ticket

int      g_FadeDirection = 0;       // 1 = BUY, -1 = SELL (from breakout)

datetime g_LastTrailBarTime = 0;    // guard trailing logic when configured new-bar only

bool IsTradeRetcodeSuccess(uint retcode)
{
   return (retcode == TRADE_RETCODE_DONE || retcode == TRADE_RETCODE_PLACED);
}

void ResetTradeStateForNewDay()
{
   g_BreakoutDetected   = false;
   g_BreakoutType       = 0;
   g_BreakoutCandleTime = 0;
   g_EntryPrice         = 0.0;
   g_InitialRisk        = 0.0;
   g_TargetPrice        = 0.0;
   g_FadeDirection      = 0;
   g_Ticket1            = 0;
   g_Ticket2            = 0;
   g_PartialClosed      = false;
   g_OrdersPlaced       = false;
   g_PendingOrder1      = 0;
   g_PendingOrder2      = 0;
}

int CountPendingOrders()
{
   int count = 0;
   int total = OrdersTotal();
   for(int i = 0; i < total; i++)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0 || !OrderSelect(ticket))
         continue;

      long magic = OrderGetInteger(ORDER_MAGIC);
      string symbol = OrderGetString(ORDER_SYMBOL);
      ENUM_ORDER_STATE state = (ENUM_ORDER_STATE)OrderGetInteger(ORDER_STATE);
      if(magic == InpMagicNumber && symbol == _Symbol &&
         (state == ORDER_STATE_PLACED || state == ORDER_STATE_PARTIAL))
      {
         count++;
      }
   }
   return count;
}

void CancelAllPendingOrdersForSymbol()
{
   int total = OrdersTotal();
   for(int i = total - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0 || !OrderSelect(ticket))
         continue;

      long magic = OrderGetInteger(ORDER_MAGIC);
      string symbol = OrderGetString(ORDER_SYMBOL);
      ENUM_ORDER_STATE state = (ENUM_ORDER_STATE)OrderGetInteger(ORDER_STATE);
      if(magic != InpMagicNumber || symbol != _Symbol)
         continue;
      if(state != ORDER_STATE_PLACED && state != ORDER_STATE_PARTIAL)
         continue;

      MqlTradeRequest req = {};
      MqlTradeResult  res = {};
      req.action = TRADE_ACTION_REMOVE;
      req.order = ticket;

      if(!OrderSend(req, res) || !IsTradeRetcodeSuccess(res.retcode))
         Print("Failed to remove pending order: ", ticket, " retcode: ", res.retcode);
   }

   g_PendingOrder1 = 0;
   g_PendingOrder2 = 0;
}

void RefreshTrackedTickets()
{
   g_Ticket1 = 0;
   g_Ticket2 = 0;

   datetime oldest = LONG_MAX;
   datetime newest = 0;

   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong tk = PositionGetTicket(i);
      if(!PositionSelectByTicket(tk))
         continue;

      long magic = PositionGetInteger(POSITION_MAGIC);
      string symbol;
      PositionGetString(POSITION_SYMBOL, symbol);
      if(magic != InpMagicNumber || symbol != _Symbol)
         continue;

      datetime t = (datetime)PositionGetInteger(POSITION_TIME);
      if(t < oldest)
      {
         oldest = t;
         g_Ticket1 = tk;
      }
      if(t > newest)
      {
         newest = t;
         g_Ticket2 = tk;
      }
   }

   if(g_Ticket1 == g_Ticket2)
      g_Ticket2 = 0;
}


//+------------------------------------------------------------------+
//| Calculate hours to subtract from server time to get NY time      |
//| Returns positive value (usually 7 or 8)                          |
//+------------------------------------------------------------------+
int GetServerToNY_OffsetHours(datetime checkTime)
{
   if(InpUseManualNYOffset)
      return InpManualNYOffset;

   // Approximate DST periods with simple but robust rules (MVP)
   MqlDateTime dt;
   TimeToStruct(checkTime, dt);

   bool euDST = false;
   bool usDST = false;

   // EU DST: last Sunday of March to last Sunday of October (approximation by day thresholds)
   if(dt.mon > 3 && dt.mon < 10) euDST = true;
   else if(dt.mon == 3 && dt.day >= 25) euDST = true;
   else if(dt.mon == 10 && dt.day < 25) euDST = true;

   // US DST: second Sunday in March to first Sunday in November (approximation by day thresholds)
   if(dt.mon > 3 && dt.mon < 11) usDST = true;
   else if(dt.mon == 3 && dt.day >= 8) usDST = true;
   else if(dt.mon == 11 && dt.day <= 7) usDST = true;

   int brokerGMT = InpBrokerGMTOffset;
   if(InpUseDST && euDST) brokerGMT += 1;   // assume broker follows EU DST (most do)

   int nyOffsetFromGMT = usDST ? -4 : -5;   // EDT -4, EST -5

   int offsetHours = brokerGMT - nyOffsetFromGMT;   // hours server is ahead of NY

   if(InpPrintDebug)
      PrintFormat("Offset calc for %s: Broker GMT ~%d, NY GMT %d → Offset %d h",
                  TimeToString(checkTime, TIME_DATE|TIME_MINUTES),
                  brokerGMT, nyOffsetFromGMT, offsetHours);

   return offsetHours;
}

//+------------------------------------------------------------------+
//| Get current NY time from server time                             |
//+------------------------------------------------------------------+
datetime GetNYTime(datetime serverTime = 0)
{
   if(serverTime == 0) serverTime = TimeCurrent();

   int dynamicOffset = GetServerToNY_OffsetHours(serverTime);
   if(dynamicOffset != g_ServerToNY_Offset)
      g_ServerToNY_Offset = dynamicOffset;

   return serverTime - g_ServerToNY_Offset * 3600;
}

//+------------------------------------------------------------------+
//| Get NY hour (0-23) from server time                              |
//+------------------------------------------------------------------+
int GetNYHour(datetime serverTime = 0)
{
   datetime ny = GetNYTime(serverTime);
   MqlDateTime nyStruct;
   TimeToStruct(ny, nyStruct);
   return nyStruct.hour;
}


//+------------------------------------------------------------------+
//| Returns true if a new NY day has started → resets daily state    |
//+------------------------------------------------------------------+
bool CheckNewNYDayAndReset()
{
   datetime nyNow = GetNYTime();
   
   MqlDateTime nyStruct;
   TimeToStruct(nyNow, nyStruct);
   
   // Force to NY midnight
   nyStruct.hour = 0;
   nyStruct.min  = 0;
   nyStruct.sec  = 0;
   datetime thisNYMidnight = StructToTime(nyStruct);
   
   if(thisNYMidnight > g_LastNYMidnight)
   {
      g_LastNYMidnight  = thisNYMidnight;
      g_RangeCalculated = false;
      g_HasTradedToday  = false;
      ResetTradeStateForNewDay();
      CancelAllPendingOrdersForSymbol();
      
      if(InpPrintDebug)
      {
         Print("New NY trading day started: ", 
               TimeToString(thisNYMidnight, TIME_DATE),
               " → Reset daily flags");
      }
      
      return true;
   }
   
   return false;
}


//+------------------------------------------------------------------+
//| Calculates high/low of Asian range (20:00 – 01:59 NY)            |
//| Only runs once per day, after the period has ended               |
//+------------------------------------------------------------------+
void CalculateAsianRange()
{
   if(g_RangeCalculated) 
   {
      if(InpPrintDebug) Print("Range already calculated today - skipping");
      return;
   }

   datetime nyNow = GetNYTime();
   
   MqlDateTime nyStruct;
   TimeToStruct(nyNow, nyStruct);
   nyStruct.hour = 0;
   nyStruct.min  = 0;
   nyStruct.sec  = 0;
   datetime nyMidnight = StructToTime(nyStruct);
   
   g_AsianRangeStartNY = nyMidnight - 4 * 3600;
   g_AsianRangeEndNY   = nyMidnight + 1 * 3600 + 59 * 60;
   
   int offsetHours = g_ServerToNY_Offset;
   if(offsetHours == 0)
   {
      offsetHours = GetServerToNY_OffsetHours(TimeCurrent());
      g_ServerToNY_Offset = offsetHours;
   }
   datetime startServer = g_AsianRangeStartNY + offsetHours * 3600;
   datetime endServer   = g_AsianRangeEndNY   + offsetHours * 3600;
   
   if(InpPrintDebug)
   {
      Print("Trying to calc Asian range. NY now: ", TimeToString(nyNow));
      Print("Range window (NY): ", TimeToString(g_AsianRangeStartNY), " → ", TimeToString(g_AsianRangeEndNY));
      Print("Server times: ", TimeToString(startServer), " → ", TimeToString(endServer));
      Print("Current NY hour: ", nyStruct.hour, " (need >= ~2 for calc)");
   }
   
   if(nyNow < g_AsianRangeEndNY + 3600) 
   {
      if(InpPrintDebug) Print("Range end not reached yet - waiting");
      return;
   }
   
   int barEnd   = iBarShift(_Symbol, PERIOD_H1, endServer,   false);
   int barStart = iBarShift(_Symbol, PERIOD_H1, startServer, false);
   
   if(InpPrintDebug)
   {
      Print("Bar indices → end: ", barEnd, " | start: ", barStart);
      if(barEnd < 0)   Print("→ barEnd invalid (endServer too old/new)");
      if(barStart < 0) Print("→ barStart invalid (startServer too old/new)");
      if(barStart <= barEnd) Print("→ barStart <= barEnd - wrong order or no bars");
   }
   
   if(barEnd < 0 || barStart < 0 || barStart <= barEnd)
   {
      if(InpPrintDebug) Print("Cannot find valid bar range - skipping");
      return;
   }
   
   double high = -DBL_MAX;
   double low  =  DBL_MAX;
   
   if(InpPrintDebug) Print("Looping bars from ", barEnd, " to ", barStart);
   
   for(int i = barEnd; i <= barStart; i++)
   {
      double h = iHigh(_Symbol, PERIOD_H1, i);
      double l = iLow (_Symbol, PERIOD_H1, i);
      
      if(InpPrintDebug && i == barEnd) Print("Sample bar ", i, ": H=", h, " L=", l);
      
      if(h > high) high = h;
      if(l < low)  low  = l;
   }
   
   if(high <= low || high <= 0 || low <= 0)
   {
      if(InpPrintDebug) Print("Calculated invalid range (high <= low or zero)");
      return;
   }
   
   g_RangeHigh       = high;
   g_RangeLow        = low;
   g_RangeSize       = high - low;
   g_RangeCalculated = true;
   
   DrawAsianRangeVisual();
  
}

void DrawAsianRangeVisual()
{
   if(!g_RangeCalculated)
      return;

   int offsetHours = g_ServerToNY_Offset;
   if(offsetHours == 0)
   {
      offsetHours = GetServerToNY_OffsetHours(TimeCurrent());
      g_ServerToNY_Offset = offsetHours;
   }

   datetime startServer = g_AsianRangeStartNY + offsetHours * 3600;
   datetime endServer   = g_AsianRangeEndNY   + offsetHours * 3600;

   string boxName  = "AsianRange_Box";
   string highName = "AsianRange_High";
   string lowName  = "AsianRange_Low";

   if(ObjectFind(0, boxName) < 0)
   {
      ObjectCreate(0, boxName, OBJ_RECTANGLE, 0, startServer, g_RangeHigh, endServer, g_RangeLow);
   }
   else
   {
      // MQL5 uses indexed anchors for rectangle corner properties
      ObjectSetInteger(0, boxName, OBJPROP_TIME,  0, startServer);
      ObjectSetDouble (0, boxName, OBJPROP_PRICE, 0, g_RangeHigh);
      ObjectSetInteger(0, boxName, OBJPROP_TIME,  1, endServer);
      ObjectSetDouble (0, boxName, OBJPROP_PRICE, 1, g_RangeLow);
   }

   ObjectSetInteger(0, boxName, OBJPROP_COLOR, clrDarkSlateGray);
   ObjectSetInteger(0, boxName, OBJPROP_BACK, true);
   ObjectSetInteger(0, boxName, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, boxName, OBJPROP_STYLE, STYLE_SOLID);

   if(ObjectFind(0, highName) < 0)
      ObjectCreate(0, highName, OBJ_HLINE, 0, 0, g_RangeHigh);
   ObjectSetDouble(0, highName, OBJPROP_PRICE, g_RangeHigh);
   ObjectSetInteger(0, highName, OBJPROP_COLOR, clrLimeGreen);

   if(ObjectFind(0, lowName) < 0)
      ObjectCreate(0, lowName, OBJ_HLINE, 0, 0, g_RangeLow);
   ObjectSetDouble(0, lowName, OBJPROP_PRICE, g_RangeLow);
   ObjectSetInteger(0, lowName, OBJPROP_COLOR, clrTomato);
}


// Returns pip size in price units for the current symbol
double GetPipSize()
{
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double pt = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   return (digits == 3 || digits == 5) ? pt * 10.0 : pt;
}

double CalculateLotSize()
{
   if(InpRiskPercent <= 0.0)
      return NormalizeDouble(InpFixedLotIfNoRisk, 2);

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskAmount = equity * InpRiskPercent / 100.0;

   // Risk is on two positions → per position risk = total / 2
   double riskPerPos = riskAmount / 2.0;

   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double pointsRisk = g_RangeSize / tickSize;

   if(pointsRisk <= 0 || tickValue <= 0) return InpFixedLotIfNoRisk;

   double lots = riskPerPos / (pointsRisk * tickValue);

   double lotStep   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

   lots = MathFloor(lots / lotStep) * lotStep;
   lots = MathMax(minLot, MathMin(maxLot, lots));

   return NormalizeDouble(lots, 2);
}

int CountOpenPositions()
{
   int count = 0;
   int total = PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(PositionSelectByTicket(ticket))
      {
         long magic = PositionGetInteger(POSITION_MAGIC);
         string symbol;
         PositionGetString(POSITION_SYMBOL, symbol);
         if(magic == InpMagicNumber && symbol == _Symbol)
            count++;
      }
   }
   return count;
}

void CloseAllPositionsForSymbol()
{
   int total = PositionsTotal();
   for(int i = total - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket))
         continue;

      long magic = PositionGetInteger(POSITION_MAGIC);
      string symbol;
      PositionGetString(POSITION_SYMBOL, symbol);
      if(magic != InpMagicNumber || symbol != _Symbol)
         continue;

      double volume = PositionGetDouble(POSITION_VOLUME);
      long posType = PositionGetInteger(POSITION_TYPE);
      ENUM_ORDER_TYPE closeType = (posType == POSITION_TYPE_BUY) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;

      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double price = (closeType == ORDER_TYPE_BUY) ? ask : bid;

      MqlTradeRequest req = {};
      MqlTradeResult res = {};
      req.action = TRADE_ACTION_DEAL;
      req.position = ticket;
      req.symbol = _Symbol;
      req.volume = volume;
      req.type = closeType;
      req.price = price;
      req.deviation = 10;

      if(OrderSend(req, res) && res.retcode == TRADE_RETCODE_DONE)
      {
         Print("Closed position on deinit - Ticket: ", ticket);
      }
      else
      {
         Print("Failed to close position on deinit - Ticket: ", ticket, " retcode: ", res.retcode);
      }
   }
}

//+------------------------------------------------------------------+
//| Checks if the just-closed killzone candle broke the range        |
//| Sets breakout variables if valid and first one today             |
//+------------------------------------------------------------------+
void CheckForRangeBreakout()
{
   if(!g_InKillzoneWindow) return;                 // not killzone
   if((InpOneTradePerDay && g_HasTradedToday) || g_BreakoutDetected) return;  // already done today
   if(!g_RangeCalculated || g_RangeHigh <= g_RangeLow) return;  // no valid range

   // Get data of the just-closed candle (shift 1)
   double closeHigh = iHigh(_Symbol, PERIOD_H1, 1);
   double closeLow  = iLow (_Symbol, PERIOD_H1, 1);
   
      if(InpPrintDebug)
   {
      PrintFormat("Killzone candle check | High: %.5f  RangeHigh: %.5f  |  Low: %.5f  RangeLow: %.5f",
                  closeHigh, g_RangeHigh, closeLow, g_RangeLow);
   }

   bool brokeHigh = closeHigh > g_RangeHigh;
   bool brokeLow  = closeLow  < g_RangeLow;

   if(brokeHigh || brokeLow)
   {
      g_BreakoutDetected = true;
      g_BreakoutCandleTime = iTime(_Symbol, PERIOD_H1, 1);

      if(brokeHigh)
      {
         g_BreakoutType = 1;                // up break → fade = SELL
         g_FadeDirection = -1;
         if(InpPrintDebug) Print("UP BREAKOUT DETECTED at ", TimeToString(g_BreakoutCandleTime),
                                 " → Fade direction: SELL");
      }
      else if(brokeLow)
      {
         g_BreakoutType = -1;               // down break → fade = BUY
         g_FadeDirection = 1;
         if(InpPrintDebug) Print("DOWN BREAKOUT DETECTED at ", TimeToString(g_BreakoutCandleTime),
                                 " → Fade direction: BUY");
      }

      // Day lock is set only after successful order placement.
   }
}



void HandleEndOfDayClose()
{
   datetime nyNow = GetNYTime();
   MqlDateTime ny;
   TimeToStruct(nyNow, ny);

   if(ny.hour < 16 || (ny.hour == 16 && ny.min < 59))
      return;

   ny.hour = 0;
   ny.min = 0;
   ny.sec = 0;
   datetime nyMidnight = StructToTime(ny);

   if(g_LastEODCloseNY == nyMidnight)
      return;

   if(CountOpenPositions() > 0 || CountPendingOrders() > 0)
   {
      if(InpPrintDebug)
         Print("16:59 NY cut-off reached. Closing all open EA trades and deleting pending orders.");

      CancelAllPendingOrdersForSymbol();
      CloseAllPositionsForSymbol();
      RefreshTrackedTickets();
      g_OrdersPlaced = false;
   }

   g_LastEODCloseNY = nyMidnight;
}

void OpenFadePositions()
{
   if(!g_BreakoutDetected || g_BreakoutType == 0)
      return;

   RefreshTrackedTickets();

   int existing = CountOpenPositions();
   int pending = CountPendingOrders();
   if(existing > 0 || pending > 0 || g_OrdersPlaced)
   {
      if(InpPrintDebug)
         Print("Existing position/pending order with this magic on symbol, skipping new entry");
      return;
   }

   double lot = CalculateLotSize();
   if(lot <= 0)
      return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double spreadPips = (ask - bid) / GetPipSize();
   if(spreadPips > InpMaxSpreadPips)
   {
      if(InpPrintDebug)
         Print("Spread too high: ", DoubleToString(spreadPips, 1), " pips > max ", InpMaxSpreadPips);
      return;
   }

   double rangePips = g_RangeSize / GetPipSize();
   if(InpMinRangePips > 0.0 && rangePips < InpMinRangePips)
   {
      if(InpPrintDebug)
         Print("Range too small: ", DoubleToString(rangePips, 1), " pips < min ", InpMinRangePips);
      return;
   }

   if(g_FadeDirection == 0)
      g_FadeDirection = (g_BreakoutType == 1 ? -1 : 1);

   ENUM_ORDER_TYPE orderType = (g_FadeDirection == 1) ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_SELL_LIMIT;
   double entry = (g_FadeDirection == 1) ? g_RangeLow : g_RangeHigh;
   g_EntryPrice = NormalizeDouble(entry, _Digits);

   double slDistance = g_RangeSize;
   double sl = (g_FadeDirection == 1) ? (g_EntryPrice - slDistance) : (g_EntryPrice + slDistance);

   g_InitialRisk = MathAbs(sl - g_EntryPrice);
   if(g_InitialRisk <= 0.0)
      return;

   if(g_FadeDirection == 1)
      g_TargetPrice = NormalizeDouble(g_EntryPrice + 5.0 * g_InitialRisk, _Digits);
   else
      g_TargetPrice = NormalizeDouble(g_EntryPrice - 5.0 * g_InitialRisk, _Digits);

   MqlTradeRequest request = {};
   MqlTradeResult result = {};

   request.action      = TRADE_ACTION_PENDING;
   request.symbol      = _Symbol;
   request.volume      = lot;
   request.type        = orderType;
   request.price       = g_EntryPrice;
   request.sl          = NormalizeDouble(sl, _Digits);
   request.tp          = 0;
   request.deviation   = 10;
   request.magic       = InpMagicNumber;
   request.type_time   = ORDER_TIME_DAY;
   request.type_filling= ORDER_FILLING_RETURN;
   request.comment     = "Fade Limit 1";

   if(!OrderSend(request, result) || !IsTradeRetcodeSuccess(result.retcode))
   {
      Print("Pending order 1 failed: ", result.retcode);
      return;
   }

   g_PendingOrder1 = result.order;

   request.comment = "Fade Limit 2";
   if(!OrderSend(request, result) || !IsTradeRetcodeSuccess(result.retcode))
   {
      Print("Pending order 2 failed: ", result.retcode);
      if(g_PendingOrder1 > 0)
      {
         MqlTradeRequest cancelReq = {};
         MqlTradeResult cancelRes = {};
         cancelReq.action = TRADE_ACTION_REMOVE;
         cancelReq.order = g_PendingOrder1;
         bool cancelSent = OrderSend(cancelReq, cancelRes);
         if(!cancelSent || !IsTradeRetcodeSuccess(cancelRes.retcode))
            Print("Failed to rollback pending order 1 after order 2 failure, retcode: ", cancelRes.retcode);
      }
      g_PendingOrder1 = 0;
      return;
   }

   g_PendingOrder2 = result.order;
   g_PartialClosed = false;
   g_OrdersPlaced = true;

   if(InpOneTradePerDay)
      g_HasTradedToday = true;

   if(InpPrintDebug)
      Print("Placed two ", (g_FadeDirection == 1 ? "BUY LIMIT" : "SELL LIMIT"),
            " orders at range edge: ", DoubleToString(g_EntryPrice, _Digits),
            " | SL distance: ", DoubleToString(slDistance, _Digits));
}


void ManagePositions()
{
   RefreshTrackedTickets();
   if(g_Ticket1 == 0 && g_Ticket2 == 0) return;

   // Opposite range edge for partial close
   double oppositeLevel = (g_FadeDirection == 1) ? g_RangeHigh : g_RangeLow;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double currentPrice = (g_FadeDirection == 1) ? bid : ask;

   bool hitOpposite = (g_FadeDirection == 1 && currentPrice >= oppositeLevel) ||
                      (g_FadeDirection == -1 && currentPrice <= oppositeLevel);

   if(brokeOpposite && !g_BETriggered)
   {
      double buf = InpBE_Buffer_Pips * GetPipSize();
      double beSL = (g_FadeDirection == 1) ? (g_EntryPrice + buf) : (g_EntryPrice - buf);

      ulong tickets[2] = { g_Ticket1, g_Ticket2 };
      for(int i = 0; i < 2; i++)
      {
         ulong tk = tickets[i];
         if(tk == 0 || !PositionSelectByTicket(tk))
            continue;

         MqlTradeRequest mod = {};
         MqlTradeResult modRes = {};
         mod.action = TRADE_ACTION_SLTP;
         mod.position = tk;
         mod.sl = NormalizeDouble(beSL, _Digits);
         mod.tp = PositionGetDouble(POSITION_TP);

         bool modSent = OrderSend(mod, modRes);
         if(!modSent || !IsTradeRetcodeSuccess(modRes.retcode))
            Print("Failed to move SL to BE for ticket ", tk, " retcode: ", modRes.retcode);
      }

      g_BETriggered = true;

      if(InpPrintDebug)
         Print("Opposite range edge broken. SL moved to breakeven+buffer and hourly trailing armed.");
   }

   if(!g_BETriggered)
      return;

   bool allowTrail = true;
   if(InpTrailOnNewBarOnly)
   {
      datetime currentBarTime = iTime(_Symbol, PERIOD_H1, 0);
      allowTrail = (currentBarTime != g_LastTrailBarTime);
      if(allowTrail) g_LastTrailBarTime = currentBarTime;
   }

   if(!allowTrail)
      return;

   double prevHigh = iHigh(_Symbol, PERIOD_H1, 1);
   double prevLow  = iLow(_Symbol, PERIOD_H1, 1);

   ulong tickets[2] = { g_Ticket1, g_Ticket2 };
   for(int i = 0; i < 2; i++)
   {
      ulong tk = tickets[i];
      if(tk == 0 || !PositionSelectByTicket(tk))
         continue;

      double runnerSL = PositionGetDouble(POSITION_SL);
      double newSL = runnerSL;

      if(g_FadeDirection == 1)
      {
         if(runnerSL == 0.0 || prevLow > runnerSL) newSL = prevLow;
      }
      else if(g_FadeDirection == -1)
      {
         if(runnerSL == 0.0 || prevHigh < runnerSL) newSL = prevHigh;
      }

      if(newSL != runnerSL && newSL > 0.0)
      {
         double runnerVolume = PositionGetDouble(POSITION_VOLUME);
         double runnerSL     = PositionGetDouble(POSITION_SL);

         bool targetHit = false;
        if(g_TargetPrice > 0.0)
        {
           if(g_FadeDirection == 1 && currentPrice >= g_TargetPrice) targetHit = true;
           if(g_FadeDirection == -1 && currentPrice <= g_TargetPrice) targetHit = true;
        }

         if(targetHit)
         {
            MqlTradeRequest closeReq = {};
            MqlTradeResult closeRes = {};
            closeReq.action = TRADE_ACTION_DEAL;
            closeReq.position = g_Ticket2;
            closeReq.symbol = _Symbol;
            closeReq.volume = runnerVolume;
            long posType2 = PositionGetInteger(POSITION_TYPE);
            ENUM_ORDER_TYPE closeType2 = (posType2 == POSITION_TYPE_BUY) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
            closeReq.type = closeType2;
            closeReq.price = (closeType2 == ORDER_TYPE_BUY) ? ask : bid;
            closeReq.deviation = 10;

            if(OrderSend(closeReq, closeRes) && closeRes.retcode == TRADE_RETCODE_DONE)
            {
               Print("Runner closed at 5R target - Ticket: ", g_Ticket2);
               g_Ticket2 = 0;
               return;
            }
            else
            {
               Print("Failed to close runner at 5R, retcode: ", closeRes.retcode);
            }
         }

         bool allowTrail = true;
         if(InpTrailOnNewBarOnly)
         {
            datetime currentBarTime = iTime(_Symbol, PERIOD_H1, 0);
            allowTrail = (currentBarTime != g_LastTrailBarTime);
            if(allowTrail) g_LastTrailBarTime = currentBarTime;
         }

         if(!allowTrail)
            return;

         double prevHigh = iHigh(_Symbol, PERIOD_H1, 1);
         double prevLow  = iLow(_Symbol, PERIOD_H1, 1);
         double newSL = runnerSL;

        if(g_FadeDirection == 1)
        {
           if(runnerSL == 0.0 || prevLow > runnerSL) newSL = prevLow;    // BUY → raise to prior low
        }
        else if(g_FadeDirection == -1)
        {
           if(runnerSL == 0.0 || prevHigh < runnerSL) newSL = prevHigh;  // SELL → lower to prior high
        }

         if(newSL != runnerSL && newSL > 0.0)
         {
            MqlTradeRequest trailReq = {};
            MqlTradeResult trailRes = {};
            trailReq.action = TRADE_ACTION_SLTP;
            trailReq.position = g_Ticket2;
            trailReq.sl = NormalizeDouble(newSL, _Digits);
            trailReq.tp = 0;

            if(OrderSend(trailReq, trailRes) && trailRes.retcode == TRADE_RETCODE_DONE)
            {
               Print("Runner SL trailed to: ", DoubleToString(newSL, _Digits));
            }
            else
            {
               Print("Failed to trail runner SL, retcode: ", trailRes.retcode);
            }
         }
      }
   }
}


//+------------------------------------------------------------------+
//| Returns true if the given server time corresponds to a candle    |
//| that closed at 2:00, 3:00, 4:00 or 5:00 NY time                  |
//+------------------------------------------------------------------+
bool IsKillzoneCandleClose(datetime serverCloseTime)
{
   datetime nyTime = GetNYTime(serverCloseTime);
   MqlDateTime ny;
   TimeToStruct(nyTime, ny);
   
   int hourNY = ny.hour;
   
   bool isKillzone = (hourNY == 2 || hourNY == 3 || hourNY == 4 || hourNY == 5);
   
   if(InpPrintDebug && isKillzone)
   {
      Print("Killzone candle detected — NY close time: ", 
            TimeToString(nyTime, TIME_MINUTES), " (", hourNY, ":00 NY)");
   }
   
   return isKillzone;
}

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
   if(_Period != PERIOD_H1)
   {
      Print("ERROR: EA must run on H1 timeframe only");
      return(INIT_PARAMETERS_INCORRECT);
   }

   if(InpPrintDebug)
   {
      Print("London Killzone Fade EA initialized");
      Print("Magic number: ", InpMagicNumber);
      Print("Risk mode: ", (InpRiskPercent > 0 ? DoubleToString(InpRiskPercent,2) + " % per setup" : 
                           "Fixed lots " + DoubleToString(InpFixedLotIfNoRisk,2)));
      Print("Time config: Broker GMT winter = ", InpBrokerGMTOffset,
            InpUseDST ? " (DST enabled)" : "",
            InpUseManualNYOffset ? " → Manual NY offset = " + IntegerToString(InpManualNYOffset) : "");
      Print("Filters: One trade/day = ", InpOneTradePerDay ? "Yes" : "No",
            " | Min range = ", InpMinRangePips, " pips | Max spread = ", InpMaxSpreadPips, " pips");
   }

   // Cache timezone offset once at startup
   g_ServerToNY_Offset = GetServerToNY_OffsetHours(TimeCurrent());

   if(InpPrintDebug)
   {
      datetime nyNow = GetNYTime();
      MqlDateTime nyStruct;
      TimeToStruct(nyNow, nyStruct);
      PrintFormat("Approx current NY time: %02d:%02d  (offset used: %d hours)",
                  nyStruct.hour, nyStruct.min, g_ServerToNY_Offset);
   }

   return(INIT_SUCCEEDED);
}


//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(InpPrintDebug)
      Print("EA deinitialized. Reason: ", reason);

   CancelAllPendingOrdersForSymbol();
   CloseAllPositionsForSymbol();

   ObjectDelete(0, "AsianRange_Box");
   ObjectDelete(0, "AsianRange_High");
   ObjectDelete(0, "AsianRange_Low");
}


//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
   static datetime lastBarTime = 0;
   datetime thisBarTime = iTime(_Symbol, PERIOD_H1, 0);
   bool isNewBar = (thisBarTime != lastBarTime);

   // Monitor open positions every tick; trailing mode decides if SL moves intra-bar.
   ManagePositions();

   if(!isNewBar)
      return;

   lastBarTime = thisBarTime;

   // 1. Reset if new NY day
   CheckNewNYDayAndReset();

   // 2. Calculate range if not yet done and period ended
   CalculateAsianRange();

   // 3. Check if the just-closed candle was a killzone candle
   datetime prevBarCloseTime = thisBarTime;
   // open time of current bar = close time of previous
   g_InKillzoneWindow = IsKillzoneCandleClose(prevBarCloseTime);

   // 4. Detect breakout and place limit orders immediately at close of breakout candle
   CheckForRangeBreakout();
   if(g_BreakoutDetected)
   {
      OpenFadePositions();
   }
   
   if(InpPrintDebug && g_InKillzoneWindow && !g_HasTradedToday && g_RangeCalculated)
   {
      Print("Killzone active + range ready + no trade yet → ready to check for breakout on this candle");
   }
   
   // Debug status on chart
   if(InpPrintDebug)
   {
      double rangePips = g_RangeSize / GetPipSize();
      string status = StringFormat(
         "NY Day: %s\n"
         "Range: %s\n"
         "High: %.5f   Low: %.5f   Size: %.1f pips\n"
         "Killzone: %s\n"
         "Breakout: %s   Direction: %s\n"
         "Trade today: %s",
         TimeToString(g_LastNYMidnight, TIME_DATE),
         g_RangeCalculated ? "Yes" : "Waiting",
         g_RangeHigh, g_RangeLow, rangePips,
         g_InKillzoneWindow ? "Active" : "No",
         g_BreakoutDetected ? "Yes" : "No",
         (g_BreakoutType == 1 ? "Up → Fade SELL" : 
          g_BreakoutType == -1 ? "Down → Fade BUY" : "None"),
         g_HasTradedToday ? "Locked" : "Available"
      );
      Comment(status);
   }
}
