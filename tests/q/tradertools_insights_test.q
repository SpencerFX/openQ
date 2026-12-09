// Tests for modules/analytics/traderTools/insights.q: hand-made trades with
// known answers. No HDB, no IPC. Run from anywhere: q <path to this file>
root:{$[count i:ss[x;"tests/q/"]; first[i]#x; ""]} ssr[string .z.f;"\\";"/"];
system "l ",root,"modules/analytics/traderTools/insights.q";

nFail:0;
chk:{[name;ok] if[not ok~1b; nFail+:1; -1 "FAIL  ",name]};
ins:{[r;x] first select from r[`insights] where id=x};
st:2026.01.05D00:00:00;

// n trades: sym, side, open times, hold, entry, exit, lots, profit
mk:{[sym;act;ot;hold;px;vol;pnl] n:count ot;
  ([] symbol:n#sym; action:n#act; openTime:ot; closeTime:ot+hold; openPrice:n#px 0; closePrice:n#px 1;
    volume:n#vol; profit:n#`float$pnl; commission:n#0n; swap:n#0n)};
hourly:{st+0D06:00:00*til x};

// --- cleaning -------------------------------------------------------
t:mk[`EURUSD.pro;`buy;hourly 3;0D01;(1.1;1.101);0.1;10];
c:.oq.tt.ins.clean t,1#t;
chk["duplicate rows dropped";3=count c];
chk["broker suffix removed";all `EURUSD=c`sym];
chk["no fee columns needed";3=count .oq.tt.ins.clean delete commission,swap from t];
chk["net adds reported fees";7f=first exec net from .oq.tt.ins.clean update commission:-2f,swap:-1f from 1#t];
chk["deposits ignored";0=count .oq.tt.ins.clean update action:`balance from t];

// --- data quality ---------------------------------------------------
q:.oq.tt.ins.run[update profit:neg profit from mk[`EURUSD;`buy;hourly 40;0D01;(1.1;1.101);0.1;10];`manual];
chk["P&L opposite to price blocks every finding";all `badData=q[`insights]`status];
q:.oq.tt.ins.quality[.oq.tt.ins.clean mk[`EURUSD;`buy;hourly 40;0D01;(1.10843;1.11);1.10843;10];40];
chk["price in volume column caught below 20 lots";not q`sizeOk];
q:.oq.tt.ins.quality[.oq.tt.ins.clean mk[`EURUSD;`buy;hourly 40;0D01;(1.1003;1.11);1.10;10];40];
chk["genuine 1.10 lots near price kept";q`sizeOk];

// --- campaigns ------------------------------------------------------
g:mk[`EURUSD;`buy;st+0D00:10*0 1 2;0D02;(1.10 1.09 1.08;1.085);0.1;-15 -5 5];   // three buys into a fall
g,:mk[`EURUSD;`buy;enlist st+1D;0D01;(1.10;1.11);0.1;10];
k:.oq.tt.ins.campaigns .oq.tt.ins.clean g;
chk["overlapping legs are one campaign";(3 1~k`legs) and (-15 10f)~k`net];
chk["buying a fall counts as adding to a loser";2 0~k`worse];
k:.oq.tt.ins.campaigns .oq.tt.ins.clean update openPrice:1.08 1.09 1.10 1.10 from g;
chk["buying a rise does not";0 0~k`worse];
k:.oq.tt.ins.campaigns .oq.tt.ins.clean update action:`sell from g;
chk["selling a fall does not";0 0~k`worse];
k:.oq.tt.ins.campaigns .oq.tt.ins.clean update action:`buy`sell`buy`buy from g;
chk["hedged campaign has no side";0 1~k`side];

// --- one loss -------------------------------------------------------
o:mk[`EURUSD;`buy;hourly 40;0D01;(1.1;1.101);0.1;10];
o:update profit:-1000f, closePrice:1.0 from o where i=20;
r:ins[.oq.tt.ins.run[o;`manual];`oneLoss];
chk["one loss that flips the account is raised";(1=r`severity) and r[`headline] like "*difference between profit and loss*"];
chk["recovery counted in typical wins";r[`detail] like "*about 100 typical wins*"];
r:ins[.oq.tt.ins.run[mk[`EURUSD;`buy;hourly 40;0D01;(1.1;1.101);0.1;10];`manual];`oneLoss];
chk["all wins: no false alarm, but no comfort";(0=r`severity) and r[`headline] like "*no closed losses*"];
r:ins[.oq.tt.ins.run[10#o;`manual];`oneLoss];
chk["ten trades are too few";`thin=r`status];

// --- same bet -------------------------------------------------------
days:st+1D*til 20;
a:mk[`EURUSD;`buy;days;0D05;(1.1;1.101);0.1;10];
pair:{[s;act] raze (a;mk[s;act;days+0D01;0D01;(1.3;$[act=`buy;1.301;1.299]);0.1;10])};
sb:{[t] .oq.tt.ins.couples .oq.tt.ins.campaigns .oq.tt.ins.clean t};
chk["buy EURUSD + buy GBPUSD is the same bet";all 1=sb[pair[`GBPUSD;`buy]]`rel];
chk["buy EURUSD + sell USDCHF is the same bet";all 1=sb[pair[`USDCHF;`sell]]`rel];
chk["buy EURUSD + sell GBPUSD is opposite";all -1=sb[pair[`GBPUSD;`sell]]`rel];
chk["buy EURUSD + buy AUDJPY share nothing";all 0=sb[pair[`AUDJPY;`buy]]`rel];
chk["each overlap counted once";20=count sb pair[`GBPUSD;`buy]];
chk["gold is not a currency pair";0=count sb pair[`XAUUSD;`buy]];
chk["trades that never overlap are not couples";0=count sb raze (a;mk[`GBPUSD;`buy;days+0D08;0D01;(1.3;1.301);0.1;10])];
r:ins[.oq.tt.ins.run[pair[`GBPUSD;`buy];`manual];`sameBet];
chk["same-bet finding raised";(`ok=r`status) and 1<=r`severity];

// --- fees -----------------------------------------------------------
system "S 42";
m:400; mv:-0.005+m?0.01; lots:0.1*1+m?5;
f:([] symbol:m#`EURUSD; action:m#`buy; openTime:hourly m; closeTime:0D01+hourly m; openPrice:m#1.1; closePrice:1.1*1+mv;
  volume:lots; profit:lots*(100000*mv)-7; commission:m#0n; swap:m#0n);
e:.oq.tt.ins.estFees .oq.tt.ins.clean f;
chk["hidden 7 per lot recovered within 2%";0.02>abs -1+e[0]%-7*sum lots];
chk["all trades covered";1f=e 1];
r:ins[.oq.tt.ins.run[f;`manual];`fees];
chk["an estimate never looks serious";1>=r`severity];
chk["estimated fees are labelled";(`estimate=r`evidence) and r[`detail] like "*Estimated*"];
r:ins[.oq.tt.ins.run[update profit:lots*100000*mv, commission:-7*lots from f;`manual];`fees];
chk["reported fees are arithmetic";`arithmetic=r`evidence];
w:update profit:lots*(100000*mv)+1-avg mv*100000 from f; w:update profit:profit+(50-sum profit)%count profit, commission:-1f from w;
chk["fees that flip the result are serious";3=ins[.oq.tt.ins.run[w;`manual];`fees]`severity];
r:ins[.oq.tt.ins.run[update profit:profit*m?1f from f;`manual];`fees];
chk["no estimate when P&L doesn't track price";`badData=r`status];

// --- luck -----------------------------------------------------------
lk:{[p] n:count p; ins[.oq.tt.ins.run[update profit:p, closePrice:?[p>0;1.101;1.099] from mk[`EURUSD;`buy;st+1D*til n;0D01;(1.1;1.101);0.1;10];`manual];`luck]};
chk["coin flips are not called skill";(lk[60#10 -10f]`headline) like "*could still be bad luck*"];
chk["steady losing is called out";3=lk[60#-10 -12 5f]`severity];
chk["steady winning passes";0=lk[60#10 12 -5f]`severity];
chk["always winning is not evidence of skill";(lk[60#10 12f]`headline) like "*can't show*"];

// --- record ---------------------------------------------------------
rec:{[p;kind] n:count p; ins[.oq.tt.ins.run[update profit:p, closePrice:?[p>0;1.101;1.099] from mk[`EURUSD;`buy;hourly n;0D01;(1.1;1.101);0.1;10];kind];`record]};
chk["perfect bot quotes 57%";{(x like "*524 similar bots*") and x like "*57%*"} rec[60#10f;`bot]`detail];
chk["strong manual quotes 46%";{(x like "*386 similar manual*") and x like "*46%*"} rec[60#10 10 10 -5f;`manual]`detail];
chk["weak manual quotes 68%";{(x like "*564 similar manual*") and x like "*68%*"} rec[60#10 -9f;`manual]`detail];
chk["perfect manual has no comparison";rec[60#10f;`manual][`detail] like "*no comparison*"];
chk["49 trades are too few";`thin=rec[49#10f;`bot]`status];

// --- before you trade -----------------------------------------------
pos:([] symbol:`EURUSD`AUDJPY; action:`buy`sell; volume:0.2 0.1);
chk["repeat found";(enlist`EURUSD)~.oq.tt.ins.preTrade[pos;`symbol`action`volume!(`GBPUSD;`buy;0.1)]`repeats];
chk["opposite is not a repeat";0=count .oq.tt.ins.preTrade[pos;`symbol`action`volume!(`GBPUSD;`sell;0.1)]`repeats];
chk["nothing open";0=count .oq.tt.ins.preTrade[0#pos;`symbol`action`volume!(`GBPUSD;`sell;0.1)]`repeats];
x:exec ccy!lots from .oq.tt.ins.exposure pos,([] symbol:enlist`GBPUSD; action:enlist`buy; volume:enlist 0.3);
chk["dollar exposure adds up";1e-9>abs 0.5+x`USD];
chk["strategy lookup";`noEdge~first exec verdict from .oq.tt.ins.strategy "rsi"];

// --- edges ----------------------------------------------------------
r:.oq.tt.ins.run[0#o;`manual];
add:{[n] z:mk[`EURUSD;`buy;hourly 40;0D01;(1.1;1.101);0.1;10]; z,mk[`EURUSD;`buy;n#0D00:10+hourly 40;0D00:30;(1.09;1.101);0.1;10]};
chk["constant adding is flagged";2=ins[.oq.tt.ins.run[add 30;`bot];`addLosers]`severity];
chk["occasional adding is not";0=ins[.oq.tt.ins.run[add 2;`bot];`addLosers]`severity];
chk["no trades: no crash, no findings";not any `ok=r[`insights]`status];
chk["six checks every time";6=count r`insights];
txt:{all 10h=type each raze x[`insights]`headline`detail`action};
chk["every message is plain text";all txt each (r;.oq.tt.ins.run[o;`manual];.oq.tt.ins.run[10#o;`bot];.oq.tt.ins.run[f;`manual])];
chk["most serious first";{x~desc x} exec severity from .oq.tt.ins.run[o;`manual][`insights] where status=`ok];

-1 $[nFail;string[nFail]," insight test(s) FAILED";"insight tests passed"];
exit nFail>0
