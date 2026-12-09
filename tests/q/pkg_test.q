// Standalone tests for core/utils/pkg.q (openQ's package manager). Uses
// the real spread/markout modules, the examples/pkg/pkgs packages, and
// throwaway fixture packages written under tests/logs/pkgfix. Run from
// the openQ root:
//   q tests/q/pkg_test.q [-pushPort 5999]
// -pushPort: a running bare q process to test .util.pkg.push against
// (tests/sh/run_pkg_test.sh starts one). Prints PASS:/FAIL: lines and
// exits with the failure count.

system "l core/utils/pkg.q";
.util.pkg.addPath "examples/pkg/pkgs";

pass:0;fail:0;
check:{[ok;msg] $[1b~ok;[pass+:1;-1 "PASS: ",msg];[fail+:1;-1 "FAIL: ",msg]];};
// the error string f[x] signals, or "" if it doesn't
errOf:{[f;x] @[{x y;""}[f];x;{x}]};

// --- fixtures: a dependency cycle and a reloadable package ---------
fix:.util.pkg.i.abs "tests/logs/pkgfix";
wr:{[p;lines] (`$":",p) 0: lines};
wr[fix,"/cycA/pkg.json";enlist "{\"name\":\"cycA\",\"files\":[],\"deps\":[\"cycB\"]}"];
wr[fix,"/cycB/pkg.json";enlist "{\"name\":\"cycB\",\"files\":[],\"deps\":[\"cycA\"]}"];
wr[fix,"/hot/pkg.json";enlist "{\"name\":\"hot\",\"version\":\"1.0.0\",\"files\":[\"hot.q\"]}"];
wr[fix,"/hot/hot.q";enlist ".hot.answer:{[] 1};"];
.util.pkg.addPath fix;

// --- discovery -------------------------------------------------------
reg:exec name from .util.pkg.registry;
check[all `spread`markout`fxmath`deskx`cycA`hot in reg;"index finds module, example and fixture packages"];
check[.util.pkg.root like "*openQ";"root resolved to the openQ checkout"];

// --- require -----------------------------------------------------------
.util.pkg.require `deskx;
order:exec pkg from .util.pkg.files;
check[order~`spread`fxmath`deskx;"require loads deps depth-first, in manifest order"];
nf:count .util.pkg.files;
.util.pkg.require `deskx;
.util.pkg.require `spread;
check[nf=count .util.pkg.files;"require is idempotent - no file loaded twice"];
check[100h=type .deskx.spreadPips;"package code is defined after require"];

// --- versions ----------------------------------------------------------
check[""~errOf[.util.pkg.require;`$"fxmath>=1.0.0"];">= satisfied"];
check[""~errOf[.util.pkg.require;`$"fxmath=1.2.0"];"= satisfied"];
check[""~errOf[.util.pkg.require;`$"fxmath^1.0.0"];"^ satisfied within the same major"];
check[(errOf[.util.pkg.require;`$"fxmath^2.0.0"]) like "*does not satisfy*";"^ rejects a different major"];
check[(errOf[.util.pkg.require;`$"fxmath>=1.10.0"]) like "*does not satisfy*";"versions compare numerically (1.2 < 1.10)"];
check[(errOf[.util.pkg.require;`nosuchpkg]) like "package not found*";"unknown package errors"];

// --- cycles --------------------------------------------------------------
e:errOf[.util.pkg.require;`cycA];
check[e like "dependency cycle: cycA -> cycB -> cycA";"dependency cycle detected and reported"];
check[0=count .util.pkg.loading;"loading stack cleared after a failed require"];

// --- import ------------------------------------------------------------
.util.pkg.import[`spread;`compose`waterfall];
check[(compose~.spread.compose) and waterfall~.spread.waterfall;"import binds exports unqualified in root"];
\d .someNs
.util.pkg.import[`spread;`decompose];
\d .
check[(decompose~.spread.decompose) and not `decompose in key `.someNs;"import from inside another \\d still binds into root"];
.util.pkg.importTo[`fxmath;`pips`bp!`toPips`bps;`.desk];
check[3f=.desk.pips[`USDJPY;0.03];"aliased import works and resolves its home-namespace helpers"];
check[`fxmath~first (value .desk.pips) 3;"bound copy keeps its home namespace"];
check[(errOf[.util.pkg.import[`spread];`snap]) like "not exported*";"non-exported name refused"];
taken:1;
check[(errOf[.util.pkg.import[`spread];(enlist[`taken]!enlist`compose)]) like "*shadow*";"import won't shadow an unrelated existing name"];
check[1~taken;"...and leaves it untouched"];
.util.pkg.cfg.allowShadow:1b;
.util.pkg.import[`spread;(enlist[`taken]!enlist`compose)];
.util.pkg.cfg.allowShadow:0b;
check[taken~.spread.compose;"allowShadow:1b permits it"];
.util.pkg.importTo[`fxmath;`;`.all];
check[all `pipSize`toPips`bps in key `.all;"` imports every export"];

// --- reload --------------------------------------------------------------
.util.pkg.import[`hot;`answer];
check[1=answer[];"fixture package imported"];
wr[fix,"/hot/hot.q";enlist ".hot.answer:{[] 2};"];
.util.pkg.reload `hot;
check[2=answer[];"reload re-reads the files and rebinds imported names"];

// --- loadFile ------------------------------------------------------------
wr[fix,"/plain.q";enlist "plainCount:@[get;`plainCount;0]+1;"];
r1:.util.pkg.loadFile fix,"/plain.q";
r2:.util.pkg.loadFile "tests/logs/pkgfix/../pkgfix/plain.q";
check[(1b~r1) and (0b~r2) and 1=plainCount;"loadFile loads once, whatever the path spelling"];

// --- fromFile (tree-shaking) -------------------------------------------
got:.util.pkg.fromFile["modules/analytics/markout/markOutImpact.q";`.markout.calc];
check[(asc got)~asc `.markout.calc`.markout.gridNS`.markout.gridSecs`.util.explode`.util.toTimespan`.util.buildGrid;"fromFile defines exactly calc + its transitive deps"];
check[not any .util.pkg.i.defined each `.impact.calc`.markout.pending`.markout.onTrade;"...and nothing else from the file"];
t0:2026.10.01D10:00:00;
trade:([] tradeID:1 2; tradeTime:t0+0D00:00:01 0D00:00:05; tradeRate:1.1000 1.1010; sym:`EURUSD`EURUSD);
rate:([] time:t0+0D00:00:00.1*til 9000; sym:`EURUSD; mid:1.1+0.00001*til 9000);
shaken:.markout.calc[trade;rate];
.util.pkg.require `markout;
check[shaken~.markout.calc[trade;rate];"tree-shaken calc gives the same result as the fully-loaded module"];
// \d-style file: bare names must be qualified by the namespace they were written under
delete pipSize,toPips,bps,jpyPairs from `.fxmath;
got2:.util.pkg.fromFile["examples/pkg/pkgs/fxmath/fxmath.q";`.fxmath.toPips];
check[(asc got2)~asc `.fxmath.toPips`.fxmath.pipSize`.fxmath.jpyPairs;"fromFile follows \\d namespaces"];
check[3f=.fxmath.toPips[`EURJPY;0.03];"...and the result runs"];
check[(errOf[.util.pkg.fromFile["examples/pkg/pkgs/fxmath/fxmath.q"];`.fxmath.nope]) like "not defined*";"fromFile errors on an unknown name"];

// --- which / closure ---------------------------------------------------
w:.util.pkg.which `compose;
check[(w[`package]~`spread) and (string w`file) like "*spread/spread.q";"which reports package and file"];
check[(asc .util.pkg.closure `.desk.pips)~asc `.desk.pips`.fxmath.pipSize`.fxmath.jpyPairs;"closure follows globals through the home namespace"];

// --- loading pkg.q a second time keeps state -------------------------
n0:count .util.pkg.loaded;
system "l core/utils/pkg.q";
check[n0=count .util.pkg.loaded;"re-loading pkg.q doesn't wipe loaded state"];

// --- push over IPC -------------------------------------------------------
pp:"J"$first (.Q.opt .z.x)`pushPort;
$[null pp;-1 "SKIP: push (no -pushPort)";
  [h:hopen pp;
   sent:.util.pkg.push[h;`.deskx.spreadPips];
   check[`.fxmath.pipSize in sent;"push ships the transitive closure"];
   res:h ".deskx.spreadPips ([] sym:`EURUSD`USDJPY; bid:1.0850 151.20; ask:1.0852 151.23)";
   check[2 3f~res`sprdPips;"pushed function runs on the remote process"];
   hclose h]];

-1 "\n",string[pass]," passed, ",string[fail]," failed";
exit fail;
