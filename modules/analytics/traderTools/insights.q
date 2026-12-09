//====================================================================
// modules/analytics/traderTools/insights.q
//
// Turns one trader's closed trades into plain-language findings about
// their OWN behaviour. It does not forecast the market: the research in
// patternFinder found no tradeable forecast, but did find habits that
// repeat across thousands of retail accounts (patternFinder/retail/LOG.md,
// cited below as R<n>).
//
// Every check follows the same rules:
//   - pure function of a table; no HDB, no globals except .oq.tt.ins.cfg
//   - returns one row from .oq.tt.ins.row with status
//       `ok        there is a finding
//       `thin      too few trades to say anything
//       `badData   the columns this check needs cannot be trusted
//   - evidence says how far to trust it:
//       `arithmetic  a fact about this account, nothing inferred
//       `study       a comparison with the retail study
//       `estimate    inferred from prices
//
// Input columns: symbol action openTime closeTime openPrice closePrice
//                volume profit, and optionally commission swap
// (exactly what .brk.executed .brk.src.trade returns, or an MT4/MT5 export).
//
// Entry points:
// Checked 2026-12-08 on real accounts: see the notes on each check.
//   .oq.tt.ins.run[t;kind]         all checks; kind is `manual`bot`unknown
//   .oq.tt.ins.exposure pos        net currency exposure of open positions
//   .oq.tt.ins.preTrade[pos;new]   does a new trade repeat an open bet?
//   .oq.tt.ins.strategy pattern    what the research says about a strategy
//====================================================================
.oq.tt.ins.info.loaded:0b;

.oq.tt.ins.cfg:(enlist`)!enlist(::);  // generic dict, so values may differ in type
.oq.tt.ins.cfg[`minCampaigns]:30;   // below this, most findings are noise
.oq.tt.ins.cfg[`minCouples]:10;     // overlapping pairs needed (as in R64)
.oq.tt.ins.cfg[`minDays]:20;        // trading days needed for the luck check
.oq.tt.ins.cfg[`minFit]:20;         // trades per symbol to estimate fees (R27)
.oq.tt.ins.cfg[`minR2]:0.9;         // fit quality needed to estimate fees
.oq.tt.ins.cfg[`minAgree]:0.9;      // P&L sign must match price direction
.oq.tt.ins.cfg[`maxShift]:0.02;     // share of rows with a price in `volume`
.oq.tt.ins.cfg[`maxCouples]:3000;   // most recent campaigns scanned
.oq.tt.ins.cfg[`ccys]:`EUR`USD`GBP`JPY`CHF`AUD`NZD`CAD;

// What happened to accounts after their first 50 closed campaigns (R49):
// share whose whole profit was gone 30 / 90 / 180 days later.
.oq.tt.ins.giveBack:([kind:`bot`bot`bot`manual`manual; record:`perfect`strong`weak`strong`weak]
  n:524 726 334 386 564; d30:22 24 34 25 45; d90:41 42 50 38 59; d180:57 55 58 46 68);

//--------------------------------------------------------------------
// helpers
//--------------------------------------------------------------------
.oq.tt.ins.priv.num:{$[null x;"n/a";string `long$x]};
.oq.tt.ins.priv.pct:{$[null x;"n/a";string[`long$100*x],"%"]};
// EURUSD.pro, eur/usd, EURUSDm -> EURUSD
.oq.tt.ins.priv.norm:{u:upper string x; `$6 sublist u where u within "AZ"};
.oq.tt.ins.priv.isFx:{s:string x; c:.oq.tt.ins.cfg`ccys;
  (6=count s) and ((`$3#s) in c) and ((`$3_s) in c) and not (3#s)~3_s};

//@func  | .oq.tt.ins.row
//@desc  One finding. Severity 0 (information) to 3 (serious).
.oq.tt.ins.row:{[id;status;sev;evidence;n;texts]
  `id`status`severity`evidence`n`headline`detail`action!
    (id;status;sev;evidence;n;texts 0;texts 1;texts 2)};
.oq.tt.ins.priv.thin:{[id;n;need]
  .oq.tt.ins.row[id;`thin;0;`arithmetic;n;("";"Needs ",need,"; found ",string[n],".";"")]};
.oq.tt.ins.priv.bad:{[id;why] .oq.tt.ins.row[id;`badData;0;`arithmetic;0;("";why;"")]};

//@func  | .oq.tt.ins.clean
//@desc
// Usable, de-duplicated trades in one shape: sym side(1/-1) ot ct op cp
// vol gross fee net. `fee` is 0 when the source reports none (myfxbook
// never does; its profit is already net), so net is always right.
//@desc
.oq.tt.ins.clean:{[t]
  if[not `commission in cols t; t:update commission:0n from t];
  if[not `swap in cols t; t:update swap:0n from t];
  t:select symbol:`$string symbol,action:lower `$string action,openTime,closeTime,openPrice,closePrice,volume:`float$volume,
      profit:`float$profit,commission:`float$commission,swap:`float$swap from t;
  t:select from t where action in `buy`sell, openPrice>0, closePrice>0, closeTime>=openTime,
      not null openTime, not null closeTime, not null profit;
  t:distinct t;
  u:distinct t`symbol;
  m:u!.oq.tt.ins.priv.norm each u;
  t:select sym:m symbol, side:1 -1 action=`sell, ot:openTime, ct:closeTime, op:openPrice, cp:closePrice,
      vol:volume, gross:profit, fee:(0f^commission)+0f^swap from t;
  `ot xasc update net:gross+fee from t};

//@func  | .oq.tt.ins.quality
//@desc
// Can these columns be trusted? Some myfxbook rows are shifted one column,
// putting a price in `volume`; openQ's own fix only sees volume>=20, so FX
// rows (a "1.0843 lot" EURUSD) slip through. pnlOk gates everything,
// sizeOk gates checks that use volume.
//@desc
.oq.tt.ins.quality:{[c;nIn]
  m:select from c where gross<>0, cp<>op;
  agree:$[count m; exec avg signum[gross]=signum side*cp-op from m; 1f];
  near:{[v;p] 1e-3>abs -1+v%p};
  x:select vol,s:near[vol;op] or near[vol;cp] from c;
  // a real lot size is a multiple of 0.01; a price rarely is
  shifted:$[count x; exec avg s and (vol>=20) or 1e-6<abs (100*vol)-`long$100*vol from x; 0f];
  noVol:$[count c; exec avg (null vol) or vol<=0 from c; 1f];
  `nIn`nUsed`agree`shifted`pnlOk`sizeOk!(nIn;count c;agree;shifted;
    agree>=.oq.tt.ins.cfg`minAgree;(shifted<=.oq.tt.ins.cfg`maxShift) and noVol<=0.02)};

//@func  | .oq.tt.ins.campaigns
//@desc
// A campaign runs from flat to flat in one symbol, so ten grid legs closed
// together count as one decision, not ten. side is 0 if hedged. `worse` =
// later legs opened after price moved against the average entry so far.
//@desc
.oq.tt.ins.campaigns:{[c]
  if[not count c; :([] sym:`symbol$();cid:`long$();ot:`timestamp$();ct:`timestamp$();legs:`long$();side:`long$();net:`float$();worse:`long$())];
  c:`sym`ot xasc c;
  c:update cid:sums ot>prev maxs ct by sym from c;
  c:update avgPx:prev avgs op, k:i-first i by sym,cid from c;
  `ot xasc 0!select ot:min ot, ct:max ct, legs:count i,
      side:(first side)*1=count distinct side, net:sum net,
      worse:(1=count distinct side)*`long$sum (k>0) and 0<side*avgPx-op
    by sym,cid from c};

//--------------------------------------------------------------------
// checks
//--------------------------------------------------------------------

//@func  | .oq.tt.ins.oneLoss
//@desc
// How much of the result rests on the single worst campaign (R1). A fact
// about the past only: checked on 4,339 other accounts, it did not predict a
// big loss in the next 180 days (43% with and without), so severity stops at 1.
//@desc
.oq.tt.ins.oneLoss:{[k]
  need:.oq.tt.ins.cfg`minCampaigns;
  if[need>count k; :.oq.tt.ins.priv.thin[`oneLoss;count k;string[need]," trades or trade groups"]];
  total:sum k`net; worst:min k`net; w:k[`net] where k[`net]>0;
  if[worst>=0; :.oq.tt.ins.row[`oneLoss;`ok;0;`arithmetic;count k;
    ("You have no closed losses yet.";
     "That tells you little about risk: among bots whose first 50 trade groups all won, 57% had lost all that profit 180 days later.";
     "Decide now the most you would lose on one idea.")]];
  wins:$[count w; ceiling neg[worst]%med w; 0N];
  flips:(total<=0) and 0<total-worst;
  sev:`long$flips or (neg[worst]>=0.5*sum w) or wins>=10;
  head:$[flips; "One bad trade is the difference between profit and loss for you.";
    neg[worst]>=0.5*sum w; "Your worst trade cost a large part of everything you won.";
    sev=1; "Your worst trade undid many ordinary wins.";
    "No single loss dominates your account."];
  det:"Your worst trade or group lost ",.oq.tt.ins.priv.num[neg worst],$[count w;", about ",string[wins]," typical wins";""],
    ". Result with it: ",.oq.tt.ins.priv.num[total],"; without it: ",.oq.tt.ins.priv.num[total-worst],".";
  act:$[sev>=1;"Set a maximum loss per idea, counting every position you add to it.";""];
  .oq.tt.ins.row[`oneLoss;`ok;sev;`arithmetic;count k;(head;det;act)]};

//@func  | .oq.tt.ins.addLosers
//@desc
// Adding to positions that are losing (R3, R6, R50). Cut-offs are the top
// fifth (0.42) and second fifth (0.14) of 4,339 accounts not used to design
// this. Their later big-loss rate runs 29% to 54%, but only 2 to 6 points
// remain among accounts with similar win rates, so severity stops at 2.
//@desc
.oq.tt.ins.addLosers:{[k]
  need:.oq.tt.ins.cfg`minCampaigns;
  s:select from k where side<>0;
  if[need>count s; :.oq.tt.ins.priv.thin[`addLosers;count s;string[need]," one-direction trades or groups"]];
  a:s where s[`worse]>0;
  share:(count a)%count s;
  big:$[count a; max a`legs; 0];
  net:sum a`net;
  sev:$[share>=0.42;2; share>=0.14;1; 0];
  head:$[sev>=2; "You often add to trades that are going against you.";
    sev=1; "You sometimes add to trades that are going against you."; "You rarely add to losing trades."];
  det:.oq.tt.ins.priv.pct[share]," of your trades got extra entries after the price moved against you; the largest had ",string[big],
    " entries. Together they made ",.oq.tt.ins.priv.num[net],".",
    $[sev>=2;" Of the accounts that did this most, 54% lost more than all their early wins in one go within 180 days, against 29% of those that did it least. Those accounts also win more often, which explains much of the gap.";""];
  act:$[sev>=2;"Cap the number of entries per idea, and set the total loss before the first one.";""];
  .oq.tt.ins.row[`addLosers;`ok;sev;`study;count s;(head;det;act)]};

//@func  | .oq.tt.ins.priv.ccyVec
//@desc  EURUSD -> +1 EUR, -1 USD over cfg`ccys.
.oq.tt.ins.priv.ccyVec:{[sym] s:string sym; c:.oq.tt.ins.cfg`ccys; (c=`$3#s)-c=`$3_s};

//@func  | .oq.tt.ins.couples
//@desc
// For each FX campaign opened while another pair was open: the other pair
// (latest opened) and whether both lean the same way on a shared currency.
// rel 1 same bet, -1 opposite, 0 no shared currency. chance = chance of `same`
// from how often this account buys that pair anyway.
//@desc
.oq.tt.ins.couples:{[k]
  e:([] i1:`long$();i2:`long$();rel:`long$();chance:`float$();bothLose:`boolean$());
  k:select from k where side<>0, ct>ot;
  u:distinct k`sym; k:k where k[`sym] in u where .oq.tt.ins.priv.isFx each u;
  if[2>count k; :e];
  k:neg[.oq.tt.ins.cfg`maxCouples] sublist `ot xasc k;
  j:{[k;i] last where ((i#k`sym)<>k[`sym] i) and (i#k`ct)>k[`ot] i}[k] each til count k;
  i:where not null j; j:j i;
  if[not count i; :e];
  u:distinct k`sym; v:u!.oq.tt.ins.priv.ccyVec each u;
  link:signum sum each v[k[`sym] i]*v[k[`sym] j];
  rel:link*k[`side][i]*k[`side] j;
  k:update b:side>0 from k;
  k:update pBuy:{$[6<=count x;(sum[x]-x)%-1+count x;count[x]#0n]} b by sym from k;
  p:k[`pBuy] i; wantBuy:0<link*k[`side] j;
  ([] i1:i;i2:j;rel:rel;chance:?[link=0;0n;?[wantBuy;p;1-p]];bothLose:(0>k[`net] i) and 0>k[`net] j)};

//@func  | .oq.tt.ins.sameBet
//@desc  Are simultaneous pairs really one position (R64, R65)?
.oq.tt.ins.sameBet:{[k]
  need:.oq.tt.ins.cfg`minCouples;
  c:.oq.tt.ins.couples k; s:select from c where rel<>0;
  if[need>count s; :.oq.tt.ins.priv.thin[`sameBet;count s;string[need]," overlapping trades that share a currency"]];
  share:avg 0<s`rel; ex:avg s`chance;
  lost:avg exec bothLose from s where rel>0;
  sev:$[(share>=0.75) and 30<=count s;2; share>=0.6;1; 0];
  head:$[sev>=1;"Your separate trades are often the same bet twice.";"Your simultaneous trades are fairly independent."];
  det:"When you held two pairs sharing a currency, ",.oq.tt.ins.priv.pct[share],
    " leaned the same way on it",$[null ex;"";" (your normal buying and selling would give ",.oq.tt.ins.priv.pct[ex],")"],
    ". The study's manual traders averaged 78%.",$[null lost;"";" Both lost in ",.oq.tt.ins.priv.pct[lost]," of yours."];
  act:$[sev>=1;"Treat them as one position: split your normal size between them.";""];
  .oq.tt.ins.row[`sameBet;`ok;sev;`study;count s;(head;det;act)]};

//@func  | .oq.tt.ins.priv.fit
//@desc  Trimmed fit of y on r; returns (slope;intercept;r2), nulls if it fails.
.oq.tt.ins.priv.fit:{[r;y]
  q:til count r; f:0n 0n;
  do[4;
    if[(10<count q) and 0<dev r q;
      f:first (enlist y q) lsq (r q;count[q]#1f);
      e:y-sum f*(r;count[r]#1f);
      q:where abs[e-med e]<=1e-9+4*med abs e-med e]];
  $[null f 0; 3#0n; (f 0;f 1;x*x:(r q) cor y q)]};

//@func  | .oq.tt.ins.estFees
//@desc
// Fees hidden inside reported P&L: P&L per lot against price move, per
// symbol. A trade that went nowhere should make nothing; the shortfall is
// cost (R27). Spread is already in the fill prices, so it is NOT included.
// Returns (fee; share of trades covered), fee<=0 is a cost. Rough: on 311
// accounts that do report fees it gave a median 84% of the true figure, half
// of them between 58% and 109%. So an estimate never raises severity past 1.
//@desc
.oq.tt.ins.estFees:{[c]
  if[not count c; :(0n;0f)];
  c:select from (update r:side*-1+cp%op, y:gross%vol from c) where vol>0;
  g:0!select r,y,vol by sym from c;
  g:g where (.oq.tt.ins.cfg`minFit)<=count each g`r;
  if[not count g; :(0n;0f)];
  f:.oq.tt.ins.priv.fit'[g`r;g`y];
  ok:(f[;0]>0) and f[;2]>.oq.tt.ins.cfg`minR2;
  if[not any ok; :(0n;0f)];
  (sum ok*f[;1]*sum each g`vol; (sum ok*count each g`vol)%count c)};

//@func  | .oq.tt.ins.fees
//@desc  What commission and swap did to the result.
.oq.tt.ins.fees:{[c;q]
  need:.oq.tt.ins.cfg`minCampaigns;
  if[need>count c; :.oq.tt.ins.priv.thin[`fees;count c;string[need]," trades"]];
  rep:0<sum 0<>c`fee;
  if[not rep or q`sizeOk; :.oq.tt.ins.priv.bad[`fees;"No fees are reported and the trade sizes cannot be trusted enough to estimate them."]];
  e:$[rep;(sum c`fee;1f);.oq.tt.ins.estFees c];
  if[0.5>e 1; :.oq.tt.ins.priv.bad[`fees;"No fees are reported, and too few trades fit well enough to estimate them."]];
  ev:$[rep;`arithmetic;`estimate]; net:sum c`net; fee:e 0; before:net-fee;
  if[fee>=0; :.oq.tt.ins.row[`fees;`ok;0;ev;count c;($[rep;"You paid no net commission or swap.";"We could not detect a commission or swap cost."];"Spread is extra and is already inside your prices.";"")]];
  sev:$[(net<0) and before>0;3; neg[fee]>=0.3*abs before;2; neg[fee]>=0.1*abs before;1; 0];
  sev:$[rep;sev;1&sev];
  about:$[rep;"";"roughly "];
  head:$[sev=3;"Fees turned your profit into a loss."; sev>=1;"Fees are a meaningful part of your result."; "Fees are a small part of your result."];
  det:"Commission and swap cost ",about,.oq.tt.ins.priv.num[neg fee],". Before them: ",about,.oq.tt.ins.priv.num[before],
    "; after: ",.oq.tt.ins.priv.num[net],". Spread is extra.",$[rep;"";" Estimated from prices, because your broker data lists no fees; the true figure could be half or twice this."];
  act:$[sev>=1;"Compare your account type and broker, and trade less often for small targets.";""];
  .oq.tt.ins.row[`fees;`ok;sev;ev;count c;(head;det;act)]};

//@func  | .oq.tt.ins.luck
//@desc
// Can the result be told apart from luck? t of daily P&L by close date, so
// grid legs closed together are not counted as independent. The t is not
// shown for accounts that win nearly always or add heavily to losers: their
// rare huge loss may simply not have happened yet.
//@desc
.oq.tt.ins.luck:{[k]
  need:.oq.tt.ins.cfg`minDays;
  d:exec sum net by `date$ct from k; n:count d;
  if[need>n; :.oq.tt.ins.priv.thin[`luck;n;string[need]," trading days"]];
  hid:(0.9<=avg k[`net]>0) or 0.2<=avg k[`worse]>0;
  t:$[0<sdev value d;sqrt[n]*avg[d]%sdev value d;0n];
  if[(t>0) and hid; :.oq.tt.ins.row[`luck;`ok;2;`arithmetic;n;
    ("Your record can't show whether you have an edge.";
     "You win very often or add to losing trades. That style can look good for a long time before one very large loss.";
     "Judge it by the worst loss you could take, not by your win rate.")]];
  days:$[t>0;`long$n*xexp[2%t;2];0N];
  sev:$[t<=-2;3; t<2;1; 0];
  head:$[t<=-2;"Your losses look too steady to be bad luck."; t<=0;"You are losing, but it could still be bad luck.";
    t<2;"Your profit could still be luck."; "Your profit is hard to explain by luck alone."];
  det:"Over ",string[n]," trading days. ",$[t<=-2;"Less than about a 1 in 40 chance for a trader with no edge either way.";
    t<=0;"The results vary too much to tell."; t<2;"At this rate it would take about ",string[days]," trading days to be reasonably sure.";
    "It can still stop working, and trying many approaches makes one look good by chance."];
  act:$[t<=-2;"Stop or cut size until something about the method changes."; t<2;"Keep size small until you have more evidence."; ""];
  .oq.tt.ins.row[`luck;`ok;sev;`arithmetic;n;(head;det;act)]};

//@func  | .oq.tt.ins.record
//@desc
// How safe is an early track record? Grades the first 50 closed campaigns
// and quotes what happened to similar accounts (R49). These are group
// averages: nothing tested could tell which ones would fail (R50, R51).
//@desc
.oq.tt.ins.record:{[k;kind]
  k:`ct xasc k; n:count k;
  if[50>n; :.oq.tt.ins.priv.thin[`record;n;"50 trades or trade groups"]];
  p:50#k`net; w:sum p where p>0; l:neg sum p where p<0;
  rec:$[w<=l;`loss; l=0;`perfect; w>=2*l;`strong; `weak];
  if[rec=`loss; :.oq.tt.ins.row[`record;`ok;1;`arithmetic;n;("The first 50 trades lost money.";"Total of the first 50: ",.oq.tt.ins.priv.num[w-l],".";"")]];
  cum:sums k`net; later:(last k`ct)-k[`ct] 49;
  if[(later>180D) and 0>=last cum; :.oq.tt.ins.row[`record;`ok;3;`arithmetic;n;
    ("The early profit has already been given back.";"After 50 trades: ",.oq.tt.ins.priv.num[cum 49],"; now: ",.oq.tt.ins.priv.num[last cum],".";"Don't rely on the early record.")]];
  b:.oq.tt.ins.giveBack(kind;rec);
  if[null b`n; :.oq.tt.ins.row[`record;`ok;0;`arithmetic;n;("The first 50 trades made money.";"Total: ",.oq.tt.ins.priv.num[w-l],". There is no comparison group for this account type.";"")]];
  sev:$[kind=`bot;2;1];
  head:$[rec=`perfect;"A perfect start is no protection."; "A good start often doesn't last."];
  det:"Of ",string[b`n]," similar ",$[kind=`bot;"bots";"manual accounts"],", ",string[b`d30],"% had lost all their profit 30 days after trade 50, and ",
    string[b`d180],"% after 180 days.",$[later>180D;" This account has lasted longer than that and is still ahead.";""];
  .oq.tt.ins.row[`record;`ok;$[later>180D;0;sev];`study;n;(head;det;"Never copy it with more than you can afford to lose.")]};

//--------------------------------------------------------------------
// entry points
//--------------------------------------------------------------------

//@func  | .oq.tt.ins.run
//@param | t    | trade table (columns in the header)
//@param | kind | `manual`bot`unknown
//@return dict: quality (dict), insights (table, most serious first)
.oq.tt.ins.run:{[t;kind]
  c:.oq.tt.ins.clean t; q:.oq.tt.ins.quality[c;count t];
  ids:`fees`sameBet`oneLoss`addLosers`luck`record;
  if[not q`pnlOk; :`quality`insights!(q;.oq.tt.ins.priv.bad[;"Profit doesn't match the price moves in too many trades."] each ids)];
  k:.oq.tt.ins.campaigns c;
  r:(.oq.tt.ins.fees[c;q]; .oq.tt.ins.sameBet k; .oq.tt.ins.oneLoss k; .oq.tt.ins.addLosers k; .oq.tt.ins.luck k; .oq.tt.ins.record[k;kind]);
  r:update ord:`ok`thin`badData?status from r;
  `quality`insights!(q;delete ord from `ord xasc `severity xdesc r)};

//@func  | .oq.tt.ins.exposure
//@param | pos | table: symbol, action, volume (open positions)
//@return table: ccy, lots - net lots long (+) or short (-) per currency.
// Lots of different pairs are not the same money; use it for direction.
.oq.tt.ins.exposure:{[pos]
  pos:select sym:.oq.tt.ins.priv.norm each symbol, v:volume*1 -1 (lower action)=`sell from pos;
  pos:pos where .oq.tt.ins.priv.isFx each pos`sym;
  if[not count pos; :([] ccy:`symbol$(); lots:`float$())];
  x:sum pos[`v]*.oq.tt.ins.priv.ccyVec each pos`sym;
  r:([] ccy:.oq.tt.ins.cfg`ccys; lots:`float$x);
  `a xdesc select ccy,lots,a:abs lots from r where 1e-9<abs lots};

//@func  | .oq.tt.ins.preTrade
//@param | pos | open positions, as in exposure
//@param | new | dict: symbol, action, volume
//@return dict: repeats (open symbols that are the same bet), message
.oq.tt.ins.preTrade:{[pos;new]
  s:.oq.tt.ins.priv.norm new`symbol;
  if[not .oq.tt.ins.priv.isFx s; :`repeats`message!(`symbol$();"Only major currency pairs can be checked.")];
  x:(1 -1 `sell=lower new`action)*.oq.tt.ins.priv.ccyVec s;
  p:select sym:.oq.tt.ins.priv.norm each symbol, d:1 -1 (lower action)=`sell from pos;
  p:p where .oq.tt.ins.priv.isFx each p`sym;
  r:$[count p; distinct p[`sym] where 0<sum each x*/:p[`d]*.oq.tt.ins.priv.ccyVec each p`sym; `symbol$()];
  `repeats`message!(r;$[count r;"This repeats a bet you already have open: ",(", " sv string r),".";"This does not repeat an open bet."])};

// What the pattern research found, in plain words. net = after spread.
.oq.tt.ins.strategies:flip `name`verdict`finding!flip (
  (`$"moving averages";`noEdge;"79 pairs of averages on five timeframes: none held up in major currencies.");
  (`$"RSI";`noEdge;"47 fast/slow pairs on five timeframes: none held up in major currencies.");
  (`$"MACD, Bollinger, stochastic";`noEdge;"About 1,000 settings: same result as moving averages.");
  (`$"breakouts";`noEdge;"Following or fading them fails after spread, including when related pairs agree.");
  (`$"stop sweeps, equal highs and lows";`noEdge;"Fading the sweep lost money on h1 and h4.");
  (`$"fair value gaps and order blocks";`noEdge;"All versions lost in major currencies after spread.");
  (`$"harmonics, Fibonacci, trendlines";`noEdge;"No better than random lines or ratios.");
  (`$"trailing and break-even stops";`noEdge;"Changing the exit did not rescue an entry with no edge: 0 of 144 versions passed.");
  (`$"AI and machine learning";`noEdge;"Good in training at best, then about zero or a loss on later years.");
  (`$"news trading";`noEdge;"Surprises are slightly predictable, but the price already reflects it.");
  (`$"short-term reversal";`belowCost;"Real on m1 to h1, but the spread is about twice the gain.");
  (`$"gold RSI pullback";`unproven;"Promising on past data, weaker in later checks, not yet confirmed live.");
  (`$"month-end dollar flow";`unproven;"Has a clear reason behind it, but only about 12 trades a year; not confirmed live."));

//@func  | .oq.tt.ins.strategy
//@param | x | string, e.g. "rsi"; "" for all
.oq.tt.ins.strategy:{[x] .oq.tt.ins.strategies where lower[.oq.tt.ins.strategies`name] like "*",(lower x),"*"};

.oq.tt.ins.info.loaded:1b;
