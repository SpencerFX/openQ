// scripts/dataQuality.q
//
// Data quality check across every yfinance pipeline (eq/fx/futures/
// rateIndices/options _m1_yfinance): connectivity, active/standby rdb
// consistency, duplicate-row detection (live rdb + staged idb + the most
// recent HDB partitions), and basic staleness - every check this session
// actually hit a real bug for (the port-collision/no-active-rdb issue,
// the duplicate-feeder issue, the cold-.Q.pn-cache issue, the Yahoo
// rate-limit issue surfacing as staleness). Prints one row per finding
// as module/table/status/description; takes an optional -extra <path>
// CSV (module|table|status|description, one per line, no header) to
// fold in checks this script can't do itself - see checkDataQuality.sh,
// which adds feeder OS-process liveness this way.
//
// Usage:
//   C:\q\w64\q.exe scripts/dataQuality.q
//   C:\q\w64\q.exe scripts/dataQuality.q -extra C:/tmp/feeder_rows.psv
//
// Duplicate key per table: the bar tables' natural key is (sym;barTime) -
// each bar should appear at most once in a live rdb's current
// accumulation, a staged idb segment, or a given HDB partition.
// options_m1_yfinance is NOT a bar table - it's a point-in-time snapshot
// series, so the SAME contract legitimately appears many times over a
// day (once per poll); its natural key is (sym;timestamp) - two rows are
// only a real duplicate if the exact same poll inserted the exact same
// contract twice.
\c 60 400
args:.Q.opt .z.x;
extraPath:$[`extra in key args; first args`extra; `];

modules:([]
  name:`eq_m1_yfinance`fx_m1_yfinance`futures_m1_yfinance`rateIndices_m1_yfinance`options_m1_yfinance;
  rdb1:5061 5141 5085 5112 5161;
  rdb2:5116 5120 5137 5136 5162;
  idbp:5117 5121 5108 5110 5163;
  hdbp:5063 5143 5087 5083 5164;
  dupKey:(`sym`barTime;`sym`barTime;`sym`barTime;`sym`barTime;`sym`timestamp);
  // staleness thresholds (warn/fail, in hours) - the other 4 modules feed
  // continuously all session, so >24h idle means something's actually
  // stuck; options_m1_yfinance moved to a single once-a-day poll (2026-
  // 12-03, see runOptionsSnapshotDaily.ps1 - the old 5-min continuous
  // loop was what tripped Yahoo's rate limit), so up to ~24h between
  // polls is its NORMAL cadence, not staleness, and a 3-day weekend
  // alone pushes it past 65h - widened so the generic check doesn't
  // WARN/FAIL on expected behavior every single day/long-weekend.
  warnH:24 24 24 24 30;
  failH:96 96 96 96 120);

rows:();  // each: (module;table;status;description)
addRow:{[mdl;tbl;st;msg] `rows set rows,enlist (mdl;tbl;st;msg)};

safeOpen:{[port] @[hopen;(`$":127.0.0.1:",string port;3000);{[e] 0Ni}]};
safeQ:{[h;q] $[null h; `ERR; @[h;q;{[e] `ERR}]]};
keyStr:{[kc] ", " sv string kc};
closeIf:{[h] if[not null h; @[hclose;h;{}]]};
// local (already-fetched) table duplicate count: (total rows;distinct rows on kc)
localDup:{[t;kc] (count t; count distinct ?[t;();0b;kc!kc])};

i:0;
while[i<count modules;
  m:modules i;
  mdl:m`name;
  tbl:string mdl;
  kc:m`dupKey;

  h1:safeOpen m`rdb1;
  h2:safeOpen m`rdb2;
  a1:$[null h1; 0b; safeQ[h1;".oq.rdb.active"]~1b];
  a2:$[null h2; 0b; safeQ[h2;".oq.rdb.active"]~1b];
  activeH:$[a1; h1; $[a2; h2; 0Ni]];

  if[(null h1)|null h2;
    addRow[mdl;tbl;`FAIL;"neither rdb instance (:",(string m`rdb1),"/:",(string m`rdb2),") is reachable"];
    ];
  if[(not null h1) and (not null h2);
    nActive:(`long$a1)+`long$a2;
    if[nActive<>1;
      addRow[mdl;tbl;`WARN;"expected exactly 1 active rdb instance, found ",string nActive];
      ];
    ];

  // --- live rdb: duplicate check + staleness ---
  if[not null activeH;
    n:safeQ[activeH;"count ",tbl];
    dn:safeQ[activeH;"count distinct select ",(keyStr kc)," from ",tbl];
    if[(not n~`ERR) and (not dn~`ERR);
      $[n>dn;
        addRow[mdl;tbl;`FAIL;"live rdb: ",(string n-dn)," duplicate row(s) out of ",(string n)," (key: ",keyStr[kc],")"];
        addRow[mdl;tbl;`OK;"live rdb: ",(string n)," row(s), no duplicates"]
       ];
      ];
    maxTs:safeQ[activeH;"exec max timestamp from ",tbl];
    // `exec max timestamp from <empty table>` returns -0Wp (negative
    // infinity, max's identity element), NOT a null - `.z.p - (-0Wp)`
    // then overflows a 64-bit long and wraps to a nonsense negative
    // "age". Guard against -0Wp explicitly, not just null.
    if[(not maxTs~`ERR) and (not null maxTs) and (not maxTs~-0Wp);
      ageSec:`long$(.z.p-maxTs)%1000000000;
      ageH:ageSec%3600;
      $[ageH>m`failH;
        addRow[mdl;tbl;`FAIL;"live rdb: latest tick is ",(string `int$ageH)," hour(s) old - feeder likely down"];
       ageH>m`warnH;
        addRow[mdl;tbl;`WARN;"live rdb: latest tick is ",(string `int$ageH)," hour(s) old - verify this market isn't just closed (weekend/holiday)"];
        addRow[mdl;tbl;`OK;"live rdb: latest tick ",(string `int$(ageSec%60))," minute(s) old"]
       ];
     ];
    if[maxTs~-0Wp;
      addRow[mdl;tbl;`OK;"live rdb is empty right now (just pivoted/flushed) - no staleness to check"];
      ];
    ];
  closeIf h1; closeIf h2;

  // --- idb: staged-rows duplicate check ---
  hi:safeOpen m`idbp;
  if[not null hi;
    // $[0=count segs;...] guards the case where this idb has ZERO staged
    // segments right now (just flushed/caught up, nothing pending) - raze
    // each over an empty segment list gives a generic empty list `()`,
    // not an empty TABLE, and localDup's functional select ('?[t;...]')
    // throws a type error on that shape. 0#value tbl gives a properly
    // typed empty table instead, matching what a real (non-empty-but-
    // zero-row) staged read would look like.
    stagedQ:"{root:.oq.idb.root; sd:string key root; sd:sd where sd like \"[0-9]*\"; segs:`$sd; $[0=count segs;0#value `",tbl,";raze .oq.save.readCheckpointed[`",tbl,";;root] each \"I\"$string segs]}[]";
    staged:safeQ[hi;stagedQ];
    $[staged~`ERR;
      addRow[mdl;tbl;`WARN;"could not read staged idb segments"];
      [dp:localDup[staged;kc]; sn:dp 0; sdn:dp 1;
       $[sn>sdn;
         addRow[mdl;tbl;`FAIL;"idb staged: ",(string sn-sdn)," duplicate row(s) out of ",(string sn)," pending EOD (key: ",keyStr[kc],")"];
         addRow[mdl;tbl;`OK;"idb staged: ",(string sn)," row(s) pending EOD, no duplicates"]
        ]
       ]
     ];
    ];
  closeIf hi;

  // --- hdb: most recent 2 calendar days' worth of partitions, duplicate check ---
  hh:safeOpen m`hdbp;
  if[not null hh;
    maxp:safeQ[hh;"max .Q.pv"];
    $[maxp~`ERR;
      addRow[mdl;tbl;`WARN;"hdb: could not read .Q.pv (no partitions loaded yet?)"];
      [recent:safeQ[hh;"select from ",tbl," where date within ((max .Q.pv)-1;max .Q.pv)"];
       $[recent~`ERR;
         addRow[mdl;tbl;`WARN;"hdb: query failed for the last 2 partitions (",string maxp,")"];
         // this check spans 2 calendar days, so `date` must be part of the
         // dedup key - kc alone (sym;barTime) collides across days, since
         // bar-times legitimately repeat every trading day, manufacturing
         // a large false-positive "duplicate" count on any actively-traded
         // table. Scoped to just this cross-day check, not kc itself,
         // since every other use of kc (live rdb, idb staged) is already
         // within a single day.
         [dp:localDup[recent;kc,`date]; rn:dp 0; rdn:dp 1;
          $[rn=0;
            addRow[mdl;tbl;`OK;"hdb: 0 rows in the most recent 2 partitions (",string maxp,") - nothing promoted there yet"];
           rn>rdn;
            addRow[mdl;tbl;`FAIL;"hdb: ",(string rn-rdn)," duplicate row(s) out of ",(string rn)," in the last 2 partitions (",(string maxp),", key: ",keyStr[kc],")"];
            addRow[mdl;tbl;`OK;"hdb: ",(string rn)," row(s) in the last 2 partitions (",(string maxp),"), no duplicates"]
           ]
          ]
        ]
       ]
     ];
    ];
  closeIf hh;
  i+:1];

report:flip `module`table`status`description!flip rows;
if[not extraPath~`;
  extra:("SSSS";"|") 0: hsym `$extraPath;
  // match the main report's column shapes exactly: module/status are
  // symbols, table/description are strings (general lists of char
  // vectors) - reading all 4 as symbols off disk is simplest, then
  // casting table/description back to match, or `,` below throws a
  // type mismatch joining the two tables
  extraT:flip `module`table`status`description!(extra 0;string extra 1;extra 2;string extra 3);
  report:report,extraT;
 ];

ord:`FAIL`WARN`OK!0 1 2;
report:report iasc ord report`status;
-1 "";
show report;
-1 "";
n:count report; nFail:sum report[`status]=`FAIL; nWarn:sum report[`status]=`WARN;
-1 (string n)," check(s): ",(string nFail)," FAIL, ",(string nWarn)," WARN, ",(string n-nFail-nWarn)," OK";
exit 0
