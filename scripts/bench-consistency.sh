#!/bin/sh
# Determinism gate for `nearmic bench`: the same binary on the same machine
# must print byte-identical output on every run.
#
# Ten runs of `nearmic bench --json` and two runs of the table mode must all
# be byte-identical (both printers are covered). A difference fails the gate.
# The engine row SET is linkage- and machine-dependent by design; this gate
# checks one binary on one machine, which is exactly the contract.
set -eu
cd "$(dirname "$0")/.."
BIN=${1:-zig-out/bin/nearmic}
[ -x "$BIN" ] || {
  echo "no binary at $BIN; build it first (zig build -Doptimize=ReleaseFast -Dbundle=true)" >&2
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

i=1
while [ "$i" -le 10 ]; do
  "$BIN" bench --json >"$tmp/json.$i" 2>"$tmp/json.$i.err"
  [ -s "$tmp/json.$i.err" ] && { echo "run $i wrote to stderr:" >&2; cat "$tmp/json.$i.err" >&2; exit 1; }
  if [ "$i" -eq 1 ]; then
    cp "$tmp/json.$i" "$tmp/json.first"
  else
    cmp -s "$tmp/json.first" "$tmp/json.$i" || {
      echo "FAIL: bench --json run $i differs from run 1" >&2
      diff "$tmp/json.first" "$tmp/json.$i" >&2 || true
      exit 1
    }
  fi
  i=$((i + 1))
done

"$BIN" bench >"$tmp/table.1" 2>"$tmp/table.1.err"
"$BIN" bench >"$tmp/table.2" 2>"$tmp/table.2.err"
cmp -s "$tmp/table.1" "$tmp/table.2" || {
  echo "FAIL: bench table mode differs between runs" >&2
  diff "$tmp/table.1" "$tmp/table.2" >&2 || true
  exit 1
}
[ -s "$tmp/table.1.err" ] && { echo "table run wrote to stderr:" >&2; cat "$tmp/table.1.err" >&2; exit 1; }

echo "--- bench --json (10 identical runs) ---"
cat "$tmp/json.first"
echo "--- bench table mode (2 identical runs) ---"
cat "$tmp/table.1"
echo "bench-consistency ok: 10 json runs and 2 table runs byte-identical ($BIN)"
