/ ============================================================
/ retail - fill missing per-date splays for the mql5-side partitioned
/ tables (trade_mql, snap_mql, equity_mql, growth_mql). fxbook's v7 crawl
/ pushed trade_myfxbook back to 2010-01-25, long before mql5's own
/ coverage starts, so ~990 dates (including the OVERALL NEWEST date for
/ trade_mql/snap_mql specifically) never got an mql5-side splay at all -
/ not even an empty one. A partitioned root only auto-registers a table's
/ NAME from the overall-newest partition, so trade_mql/snap_mql stopped
/ resolving as table names entirely once the newest date lacked them.
/ Same pattern as .bf.ensureSiblings/.un.backfill elsewhere in this
/ project, generalized to all 4 affected mql5-side tables at once.
/ -
/   q fill_missing_partitions.q -hdb C:/data/retail
/ ============================================================

.fp.args:.Q.opt .z.x
.fp.hdb:$[`hdb in key .fp.args; first .fp.args`hdb; "C:/data/retail"]
.fp.root:hsym `$.fp.hdb

-1 "[fill] hdb=",.fp.hdb;

.fp.dates:asc "D"$ {x where x like "[12][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]"} string key .fp.root;
-1 "[fill] ",string[count .fp.dates]," date partitions, ",string[first .fp.dates]," -> ",string[last .fp.dates];

.fp.deenum:{[t] {[t;c] $[20h=type t c; @[t;c;value]; t]}/[t;cols t] }

.fp.hasTable:{[root;tname;dt] (tname in key .Q.dd[root;`$string dt]) and `.d in key .Q.dd[.Q.dd[root;`$string dt];tname]}

/ find one date that has a COMPLETE splay for tname, to copy its schema
.fp.templateFrom:{[root;dates;tname]
  ok:.fp.hasTable[root;tname;] each dates;
  if[not any ok; :(::)];
  dt:first dates where ok;
  tdir:.Q.dd[.Q.dd[root;`$string dt];tname];
  cs:get .Q.dd[tdir;`.d];
  .fp.deenum flip cs!{[tdir;c] get .Q.dd[tdir;c]}[tdir;] each cs }

.fp.writeStub:{[root;dt;tname;emptyT]
  if[`date in cols emptyT; emptyT:delete date from emptyT];
  tdir:.Q.dd[.Q.dd[root; `$string dt]; tname];
  {[tdir;t;c] (.Q.dd[tdir;c]) set t c}[tdir;emptyT;] each cols emptyT;
  (.Q.dd[tdir;`.d]) set cols emptyT; }

.fp.fillTable:{[root;dates;tname]
  tmpl:.fp.templateFrom[root;dates;tname];
  if[tmpl~(::); -1 "[fill] ",string[tname],": no existing complete partition found anywhere - cannot synthesize a schema, skipped"; :0];
  emptyT:0#tmpl;
  missing:dates where not .fp.hasTable[root;tname;] each dates;
  {[root;tname;emptyT;dt] .fp.writeStub[root;dt;tname;emptyT]}[root;tname;emptyT;] each missing;
  -1 "[fill] ",string[tname],": stubbed ",string[count missing]," missing date(s) (schema from an existing partition, ",string[count cols tmpl]," cols)";
  count missing }

tnames:`trade_mql`snap_mql`equity_mql`growth_mql;
totals:.fp.fillTable[.fp.root;.fp.dates;] each tnames;
-1 "[fill] done. ",string[sum totals]," total stub(s) written across ",string[count tnames]," table(s).";
exit 0
