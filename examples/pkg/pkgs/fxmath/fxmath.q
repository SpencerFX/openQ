// fxmath - tiny example package, deliberately written with \d so its
// functions' home namespace is .fxmath and bare names resolve there.
\d .fxmath
jpyPairs:`USDJPY`EURJPY`GBPJPY`AUDJPY
pipSize:{[sym] $[sym in jpyPairs;0.01;0.0001]}
toPips:{[sym;px] px%pipSize sym}
bps:{[ref;px] 1e4*(px-ref)%ref}
\d .
