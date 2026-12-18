#!/usr/bin/env bash
# gdb end-to-end session, phases 0-2 (attach and register contract,
# software breakpoint stop and inspection, single-step and result).
#
# Drives the real gdb binary against the zygos-gdb-e2e-host process.
# Every phase prints a GDB-E2E line; the run ends with GDB-E2E PASS or
# GDB-E2E FAIL phase=<n> and never retries.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOST_BIN="$ROOT/zig-out/bin/zygos-gdb-e2e-host"
XML="$ROOT/tools/gdb-e2e/target.xml"
WORK="$(mktemp -d)"
HOST_LOG="$WORK/host.log"
RAW_LOG="$WORK/gdb-raw.log"
MAIN_LOG="$WORK/gdb-main.log"
FIFO="$WORK/host.stdin"

fail() {
    echo "GDB-E2E FAIL phase=$1 $2"
    exit 1
}

[ -x "$HOST_BIN" ] || fail 0 "host binary missing (run: zig build gdb-e2e-host)"
command -v gdb >/dev/null 2>&1 || fail 0 "gdb binary not found"

mkfifo "$FIFO"
# Hold the host's stdin open on fd 3 for the whole session; closing it
# is the host's cue to shut down if anything below dies early.
exec 3<>"$FIFO"
"$HOST_BIN" <"$FIFO" >"$HOST_LOG" 2>&1 &
HOST_PID=$!
cleanup() {
    exec 3>&-
    kill "$HOST_PID" 2>/dev/null
    wait "$HOST_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

for _ in $(seq 1 200); do
    grep -q "ZYGOS-GDB-E2E READY" "$HOST_LOG" 2>/dev/null && break
    kill -0 "$HOST_PID" 2>/dev/null || fail 0 "host exited before READY"
    sleep 0.1
done
grep -q "ZYGOS-GDB-E2E READY" "$HOST_LOG" || fail 0 "host READY timeout"
READY="$(grep "ZYGOS-GDB-E2E READY" "$HOST_LOG" | head -1)"
echo "$READY"
PORT="$(echo "$READY" | sed -n 's/.*port=\([0-9]*\).*/\1/p')"
CODE_ADDR="$(echo "$READY" | sed -n 's/.*code_addr=\(0x[0-9a-f]*\).*/\1/p')"
ORIG_BYTE="$(echo "$READY" | sed -n 's/.*orig_byte=\(0x[0-9a-f]*\).*/\1/p')"
[ -n "$PORT" ] && [ -n "$CODE_ADDR" ] && [ -n "$ORIG_BYTE" ] || fail 0 "could not parse READY line"

# Phase 0 (raw probe): a gdb with no target description, in the 64-bit
# configuration a user would point at this engine, against the server's
# 160-byte register file. The evidence is recorded either way: the 'g'
# packet size error, or a register read that silently degrades (wrong
# register order, unavailable tail). Failing to attach at all is the
# only failure of this phase.
timeout 120 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set architecture i386:x86-64" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "info registers" >"$RAW_LOG" 2>&1 || true
if grep -q "too long" "$RAW_LOG"; then
    echo "GDB-E2E phase=0 OK (raw 'g' size error observed)"
elif grep -Eq '(^|[[:space:]])rip[[:space:]]' "$RAW_LOG"; then
    echo "GDB-E2E phase=0 OK (premise revised: raw gdb read the registers without the XML; degradation is silent)"
else
    fail 0 "raw attach produced neither the derived 'g' failure nor a register read"
fi

# Phases 1-2 (main session): attach with the target description, plant
# a software breakpoint at the fixture entry, continue to the stop,
# inspect registers and code bytes, single-step, detach.
timeout 300 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set tdesc filename $XML" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "info registers" \
    -ex "break *$CODE_ADDR" \
    -ex "continue" \
    -ex "print/x \$rip" \
    -ex "x/16xb \$rip" \
    -ex "stepi" \
    -ex "print/x \$rip" \
    -ex "detach" >"$MAIN_LOG" 2>&1
cat "$MAIN_LOG"

grep -q "too long" "$MAIN_LOG" && fail 1 "'g' packet size error despite the target description"
grep -q "Breakpoint 1," "$MAIN_LOG" || fail 1 "no breakpoint stop reported by gdb"
mapfile -t PC_VALUES < <(grep -o '\$[0-9]* = 0x[0-9a-f]*' "$MAIN_LOG" | sed 's/.*= //')
[ "${#PC_VALUES[@]}" -eq 2 ] || fail 2 "expected exactly two PC prints (stop and after stepi)"
[ "${PC_VALUES[0]}" = "$CODE_ADDR" ] || fail 1 "stop PC ${PC_VALUES[0]} != breakpoint address $CODE_ADDR"
# The step executes the first real instruction (the patch byte is
# restored before stepping), so the PC advances by that instruction's
# length: strictly forward, at most one maximum-length instruction.
STEP_DELTA=$((PC_VALUES[1] - PC_VALUES[0]))
{ [ "$STEP_DELTA" -ge 1 ] && [ "$STEP_DELTA" -le 15 ]; } || fail 2 "PC after stepi ${PC_VALUES[1]} did not advance by one instruction from $CODE_ADDR"
DUMP_LINE="$(grep -m1 -E '^0x[0-9a-f]+:[[:space:]]' "$MAIN_LOG")"
FIRST_BYTE="$(echo "$DUMP_LINE" | sed 's/^[^:]*://' | grep -o '0x[0-9a-f][0-9a-f]' | head -1)"
[ "$FIRST_BYTE" = "$ORIG_BYTE" ] || fail 1 "first code byte at stop $FIRST_BYTE != original byte $ORIG_BYTE"
echo "GDB-E2E phase=1 OK"
echo "GDB-E2E phase=2 OK"

# Close the host's stdin: the host must now exit 0 on its own, having
# printed the invocation result.
exec 3>&-
for _ in $(seq 1 100); do
    kill -0 "$HOST_PID" 2>/dev/null || break
    sleep 0.1
done
kill -0 "$HOST_PID" 2>/dev/null && fail 2 "host did not exit after the session closed"
wait "$HOST_PID"
HOST_RC=$?
cat "$HOST_LOG"
[ "$HOST_RC" -eq 0 ] || fail 2 "host exit code $HOST_RC"
grep -q "ZYGOS-GDB-E2E RESULT phase=2 value=37" "$HOST_LOG" || fail 2 "host result line missing or value != 37"

trap - EXIT
rm -rf "$WORK"
echo "GDB-E2E PASS"
