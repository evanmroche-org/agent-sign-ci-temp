#!/bin/bash
# The gateway tests run beside the flood, as in the job go.
cpu=$(sed -n 's/^model name.*: //p' /proc/cpuinfo | head -n 1); bin=$PWD/bin; chmod +x bin/*
(cd relay/internal/gateway && while :; do "$bin/gateway" >/dev/null 2>&1; done) & other=$!
cd relay/internal/server
for round in 1 2 3; do for p in $(shuf -e 20 50 100); do for m in none newest; do
  out=$(timeout 120 "$bin/flood-$p-$m" -test.run 'TestCallsDuringAFlood$' -test.v 2>&1); c=$?
  echo "RESULT $p $m $c $(grep -cE '^ +--- FAIL' <<<"$out") $(grep -oE '[0-9]+ new connections' <<<"$out" | grep -oE '[0-9]+' | tr '\n' ' ') time $(sed -nE 's/^--- .*\((.*)s\)/\1/p' <<<"$out") cpu $cpu"
done; done; done
kill $other
