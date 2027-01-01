#!/bin/bash
cpu=$(sed -n 's/^model name.*: //p' /proc/cpuinfo | head -n 1); cd relay; L=internal/server/listen.go
go test -race -run '^$' ./... >/dev/null
go test -race -c -o /tmp/gateway ./internal/gateway
# mutation <name>: builds the server tests with this fault
mutation() {
  git checkout -q -- $L
  case $1 in
    newest) perl -0pi -e 's/for e := l\.conns\.Front\(\); e != nil && old == nil; e = e\.Next\(\)/for e := l.conns.Back(); e != nil && old == nil; e = e.Prev()/ or die; s/o\.state == connReading && !now\.Before\(o\.due\)/o.state == connReading/ or die' $L ;;
    delay) perl -0pi -e 's/(\tc\.reading\(connNew\)\n)/\tc.l.mu.Lock()\n\tfresh := c.state == connNew\n\tc.l.mu.Unlock()\n$1\tif fresh {\n\t\ttime.Sleep(60 * time.Millisecond)\n\t}\n/ or die' $L ;;
  esac
  go test -race -c -o "/tmp/server-$1" ./internal/server || exit 1
  git checkout -q -- $L
}
mutation newest; mutation delay
for n in 1 2 3; do
  s=$SECONDS code=0
  go test -race -shuffle=on -count=1 -v ./... >/tmp/all.log 2>&1 || code=$?
  echo "RESULT full $code rounds $(grep -c 'one more round' /tmp/all.log) lost $(grep -oE '[1-9][0-9]* of 50 failed' /tmp/all.log | tr '\n' ',' | tr ' ' '_') flood $(sed -nE 's/^--- (PASS|FAIL): TestCallsDuringAFlood \((.*)s\)/\1 \2/p' /tmp/all.log) tests $((SECONDS - s)) cpu $cpu"
  grep -E '^ *--- FAIL' /tmp/all.log
  (cd internal/gateway && /tmp/gateway >/dev/null 2>&1) & other=$!
  for m in newest delay; do
    out=$(cd internal/server && timeout 200 /tmp/server-$m -test.run 'TestCallsDuringAFlood$' -test.v 2>&1); c=$?
    echo "RESULT $m $c rounds $(grep -c 'one more round' <<<"$out") lost $(grep -oE '[0-9]+ of 50 failed' <<<"$out" | tr '\n' ',' | tr ' ' '_') subtests $(grep -cE '^ +--- FAIL' <<<"$out") cpu $cpu"
  done
  wait $other
done
exit 0
