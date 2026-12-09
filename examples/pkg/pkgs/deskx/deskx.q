// deskx - example package built on two others. It never \l's them itself:
// its pkg.json lists them as deps, so .util.pkg.require loads them first,
// whatever directory the process was started from.

//@func   | .deskx.spreadPips
//@param  | tab | 98 | quote-shaped table with sym,bid,ask
//@return | 98 | tab plus an `sprdPips column
.deskx.spreadPips:{[tab] update sprdPips:.fxmath.toPips'[sym;ask-bid] from tab};
