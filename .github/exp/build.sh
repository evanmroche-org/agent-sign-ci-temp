#!/bin/bash
set -euo pipefail
out=$PWD/bin; mkdir -p "$out"; cd relay; L=internal/server/listen.go C=internal/server/conns_test.go
for p in 20 50 100; do for m in none newest; do
  git checkout -q -- $L $C
  [ $p = 20 ] || perl -0pi -e 's/(n\.Add\(1\)\n\t+time\.Sleep\()20( \* time\.Millisecond\))/${1}'$p'$2/ or die' $C
  [ $m = none ] || perl -0pi -e 's/for e := l\.conns\.Front\(\); e != nil && old == nil; e = e\.Next\(\)/for e := l.conns.Back(); e != nil && old == nil; e = e.Prev()/ or die; s/o\.state == connReading && !now\.Before\(o\.due\)/o.state == connReading/ or die' $L
  go test -race -c -o "$out/flood-$p-$m" ./internal/server
done; done
git checkout -q -- $L $C
go test -race -c -o "$out/gateway" ./internal/gateway
