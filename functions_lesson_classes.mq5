//+------------------------------------------------------------------+
//|                                             functions_lesson.mq5 |
//|                                  Copyright 2026, MetaQuotes Ltd. |
//|                                             https://www.mql5.com |
//+------------------------------------------------------------------+
#property copyright "Copyright 2026, MetaQuotes Ltd."
#property link      "https://www.mql5.com"
#property version   "1.00"

input double maxSpread  = 5.0;

//Create classes here

class CSpreadChecker {
private: 
  double spread;
  string spreadStatus;
  
public:
   void CSpreadChecker();
   string CkeckSpread(double pBid, double pAsk);
  }
  
  void CSpreadChecker::CSpreadChecker(void) {
     spreadStatus = "";
  
  }
  
 string CSpreadChecker::CkeckSpread(double pBid,double pAsk) {
   //use ask and bid to determine spread 
   double spread  = (pBid - pAsk)/_Point;
 }
  
  
//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
//---
   
//---
   return(INIT_SUCCEEDED);
  }
//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
//---
   
  }
//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
  {
//---
   double currentSpread = CalculateSpread(SymbolInfoDouble(_Symbol, SYMBOL_BID), SymbolInfoDouble(_Symbol, SYMBOL_ASK));
   string spreadStatus = "";
   //implement spread message output
   if(currentSpread > maxSpread) {
     spreadStatus = "Spread too wide and maybe too expensive to trade: ";
   } else {
   
      spreadStatus = "Spread is okay and tradeable : ";
    }
   Comment(spreadStatus, DoubleToString(currentSpread, 0), "\n", "Point size is: ", DoubleToString(_Point, 5));
  }
//+------------------------------------------------------------------+

//initialize spread calculation function
double CalculateSpread(double pBid, double pAsk)
  {
     double spread = (pAsk - pBid)/_Point;
     return spread;
  }
  
  
  