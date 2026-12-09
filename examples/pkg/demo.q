// examples/pkg/demo.q - walk-through of core/utils/pkg.q, openQ's package
// manager. Runs from any directory:
//   q examples/pkg/demo.q            (from the openQ root)
//   q ../examples/pkg/demo.q         (from core/, like every openQ role)
// Uses two real modules (spread, markout - each now has a pkg.json) and
// two example packages under examples/pkg/pkgs (fxmath, deskx).

// .z.f is this script's own path - the one thing that lets a script find
// its neighbours without caring about the cwd
here:{"/" sv -1_"/" vs ssr[x;"\\";"/"]} string .z.f;
system "l ",here,"/../../core/utils/pkg.q";
.util.pkg.addPath here,"/pkgs";

hdr:{-1 "\n==== ",x," ====";};

hdr "1. what's on the search path";
show .util.pkg.avail[];

hdr "2. require a package - deps load first, each file once";
.util.pkg.require `deskx;
show .util.pkg.loaded;
q:([] sym:`EURUSD`USDJPY; bid:1.0850 151.20; ask:1.0852 151.23);
show .deskx.spreadPips q;
.util.pkg.require `deskx;   // second call is a no-op
-1 "files loaded after a 2nd require: ",string count .util.pkg.files;

hdr "3. import selected functions, unqualified, into root";
.util.pkg.import[`spread;`compose`waterfall];
sq:([] time:2#.z.p; sym:`EURUSD`GBPUSD; aggression:`low`high; marketStatus:`normal`normal; weight:1 1f; refSprd:0.1 0.2; baseSprd:0.05 0.05; clientSprd:0 0.1; volSprd:0.02 0.08; smoothSprd:0 0f; fallbackSprd:0 0f; alphaSprd:0 -0.01);
show select sym,totalSprd from compose sq;
-1 "compose is a copy of .spread.compose: ",string compose~.spread.compose;

hdr "4. import with aliases into a namespace";
.util.pkg.importTo[`fxmath;`pips`bp!`toPips`bps;`.desk];
-1 ".desk.pips[`USDJPY;0.03] = ",string .desk.pips[`USDJPY;0.03];
-1 ".desk.bp[100;100.25]     = ",string .desk.bp[100;100.25];
// pips still resolves pipSize/jpyPairs inside .fxmath - it kept its home namespace
-1 "home namespace of .desk.pips: ",string first (value .desk.pips) 3;

hdr "5. version constraints and errors are checked";
-1 "fxmath>=2.0.0 -> ",@[{.util.pkg.require x;"ok"};`$"fxmath>=2.0.0";{x}];
-1 "spread`nope    -> ",@[{.util.pkg.import[`spread;x];"ok"};`nope;{x}];
-1 "compose again  -> ",@[{.util.pkg.import[`spread;x];"ok"};`compose;{x}],"  (re-binding our own import is fine)";
compose2:42;
-1 "shadow check   -> ",@[{.util.pkg.import[`spread;x];"ok"};(enlist[`compose2]!enlist`compose);{x}];

hdr "6. import ONLY .markout.calc out of a file (tree-shaken)";
// markOutImpact.q also defines the whole .impact.* engine plus pending
// state tables; fromFile defines just calc and what calc needs
got:.util.pkg.fromFile[here,"/../../modules/analytics/markout/markOutImpact.q";`.markout.calc];
show got;
-1 ".impact.calc defined? ",string .util.pkg.i.defined `.impact.calc;
t0:2026.10.01D10:00:00;
trade:([] tradeID:1 2; tradeTime:t0+0D00:00:01 0D00:00:05; tradeRate:1.1000 1.1010; sym:`EURUSD`EURUSD);
rate:([] time:t0+0D00:00:00.1*til 9000; sym:`EURUSD; mid:1.1+0.00001*til 9000);
r:.markout.calc[trade;rate];
show select tradeID, n:count each grids, lastMarkout:last each markoutVal from r;

hdr "7. where did it come from?";
show .util.pkg.which `compose;
show .util.pkg.which `.deskx.spreadPips;

hdr "8. dependency closure (what push[] would ship to another process)";
show .util.pkg.closure `.desk.pips;

exit 0;
