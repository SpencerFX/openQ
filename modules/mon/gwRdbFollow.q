//====================================================================
// Directory: modules/mon/gwRdbFollow.q
//
// About:
// mon_gw-only fixup: core/gw.q's .oq.gw.init connects to exactly one
// static -rdbaddr (see cfg_proc/modules/mon/gw.json), matching every
// other gw in this repo. That's fine for pipelines whose rdb pair only
// flips active/standby at EOD (port1 is "active" the overwhelming
// majority of the time), but mon's own idb.json runs a 2-minute
// -checkpointfreq, and core/idb.q's .oq.idb.pivotAndHarvest flips
// mon_rdb's active/standby roles on EVERY tick of that timer (see
// core/rdb.q's header) - so a static rdbaddr pointed at mon_rdb's
// port1 is wrong roughly half the time by design, not misconfigured.
//
// This polls both halves of the pair directly (bypassing whichever one
// the gw currently has registered) and re-points the gw's single `rdb`
// connection whenever the active half has changed - at a 15s cadence,
// comfortably faster than the 2-minute flip, so the gw is pointed at
// a stale standby for at most ~15s per flip instead of up to 2 minutes.
//
// Namespaces:
//   .mon.gwFollow.* - active-half probe and reconnect-on-flip timer
//====================================================================
.mon.gwFollow.addr1:`:localhost:5021;
.mon.gwFollow.addr2:`:localhost:5101;

//@func   | .mon.gwFollow.probe
//@param  | addr | -11 | Address to probe
//@return | -1 -7h | `.oq.rdb.active`'s value, or 0N on any failure
//@desc
//Short-lived handle, read .oq.rdb.active, close - never touches the
//gw's own long-lived .util.servers.tab connection.
//@desc
.mon.gwFollow.probe:{[addr]
 @[{[a] h:hopen (a;2000); r:h ".oq.rdb.active"; hclose h; r};addr;{[e]0N}]
 };

//@func   | .mon.gwFollow.activeAddr
//@return | -11 | Whichever of the pair currently reports active, ` if neither does
//@desc
//Trusts whichever half says it's active; if both or neither answer that
//way (a mid-pivot race, or one half unreachable), leaves the decision to
//the caller by returning ` so .mon.gwFollow.check makes no change that tick.
//@desc
.mon.gwFollow.activeAddr:{[]
 a1:.mon.gwFollow.probe .mon.gwFollow.addr1;
 a2:.mon.gwFollow.probe .mon.gwFollow.addr2;
 $[a1~1b;.mon.gwFollow.addr1;
   a2~1b;.mon.gwFollow.addr2;
   `]
 };

//@func   | .mon.gwFollow.currentRdbAddr
//@return | -11 | The address currently registered under serverType `rdb`, ` if none
//@desc
.mon.gwFollow.currentRdbAddr:{[]
 rows:exec connSym from .util.servers.tab where procType=`rdb;
 $[count rows;first rows;`]
 };

//@func   | .mon.gwFollow.check
//@desc
//Timer callback: re-points the gw's `rdb` connection at whichever half
//of the pair is currently active, if it isn't already.
//@desc
.mon.gwFollow.check:{[]
 newAddr:.mon.gwFollow.activeAddr[];
 if[newAddr~`;:(::)];
 curAddr:.mon.gwFollow.currentRdbAddr[];
 if[newAddr~curAddr;:(::)];
 .util.log.ex[`INFO;`.mon.gwFollow.check]"mon_rdb active half flipped - re-pointing gw from ",(string curAddr)," to ",string newAddr;
 if[not curAddr~`;.util.servers.remove curAddr];
 .util.servers.add newAddr;
 };

.mon.gwFollow.info.timer:.util.timer.add[.z.p+0D00:00:05;0Wp;0D00:00:15;`.mon.gwFollow.check;`DEF;"mon_gw rdb active-half follower"];
