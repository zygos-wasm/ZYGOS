#!/usr/bin/env bash
# gdb end-to-end session, phases 0-5 (attach and register contract,
# software breakpoint stop and inspection, single-step and result,
# hardware breakpoint, write watchpoint, closing software stop).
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
HW_LOG="$WORK/gdb-hw.log"
WP_LOG="$WORK/gdb-wp.log"
CLOSE_LOG="$WORK/gdb-close.log"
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
GUEST_ADDR="$(echo "$READY" | sed -n 's/.*guest_addr=\(0x[0-9a-f]*\).*/\1/p')"
GUEST_OFF="$(echo "$READY" | sed -n 's/.*guest_off=\(0x[0-9a-f]*\).*/\1/p')"
ORIG_BYTE="$(echo "$READY" | sed -n 's/.*orig_byte=\(0x[0-9a-f]*\).*/\1/p')"
HOST_OS="$(echo "$READY" | sed -n 's/.*os=\([a-z_]*\).*/\1/p')"
[ -n "$PORT" ] && [ -n "$CODE_ADDR" ] && [ -n "$GUEST_ADDR" ] && [ -n "$GUEST_OFF" ] && [ -n "$ORIG_BYTE" ] && [ -n "$HOST_OS" ] || fail 0 "could not parse READY line"

# Wait for the host to report the invocation round of a phase. The
# host's own FAIL line, or the deadline, fails the phase by name.
wait_result() {
    local phase="$1"
    for _ in $(seq 1 600); do
        grep -q "ZYGOS-GDB-E2E RESULT phase=$phase " "$HOST_LOG" 2>/dev/null && return 0
        if grep -q "ZYGOS-GDB-E2E FAIL" "$HOST_LOG" 2>/dev/null; then
            fail "$phase" "host reported: $(grep 'ZYGOS-GDB-E2E FAIL' "$HOST_LOG" | head -1)"
        fi
        kill -0 "$HOST_PID" 2>/dev/null || fail "$phase" "host exited before RESULT phase=$phase"
        sleep 0.1
    done
    fail "$phase" "host RESULT phase=$phase timeout"
}

result_field() {
    grep -m1 "ZYGOS-GDB-E2E RESULT phase=$1 " "$HOST_LOG" | sed -n "s/.*$2=\([a-z0-9]*\).*/\1/p"
}

# Phase 0 (raw probe): a gdb with no target description of its own,
# in the 64-bit configuration a user would point at this engine. The
# server advertises qXfer:features:read and serves the canonical
# description itself, so the raw client fetches it at attach and
# reads the register file in the canonical layout: no size error, a
# rip line in the dump. Before the server served the description,
# this attach read a shorter private layout under the canonical
# names -- every register past the program counter silently carried
# another register's value. The debug-remote log is the evidence:
# it shows the qXfer request the client sent.
timeout 120 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set debug remote 1" \
    -ex "set architecture i386:x86-64" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "info registers" >"$RAW_LOG" 2>&1 || true
grep -q "too long" "$RAW_LOG" && fail 0 "'g' packet size error on the raw attach"
grep -q "qXfer:features:read" "$RAW_LOG" || fail 0 "raw client never fetched the target description (server did not advertise or serve qXfer)"
grep -Eq '(^|[[:space:]])rip[[:space:]]' "$RAW_LOG" || fail 0 "raw attach produced no register read under the served description"
echo "GDB-E2E phase=0 OK (raw client fetched the served description and read the register file under it)"

# Phases 1-2 (main session): attach with the target description, plant
# a software breakpoint at the fixture entry, continue to the stop,
# inspect registers and code bytes, single-step, detach. The register
# evidence is checked against the host's own ground truth, not just
# for shape: the stop PC is the breakpoint address, and the stack
# pointer read at the stop must be a live address on the worker's
# stack, just below the frame anchor the host publishes in its
# RESULT line. Under the server's old private layout every general
# register read rotated (the name rsp carried the rsi slot), and no
# stack address would satisfy that window.
timeout 300 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set tdesc filename $XML" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "info registers" \
    -ex "break *$CODE_ADDR" \
    -ex "continue" \
    -ex "print/x \$rip" \
    -ex "print/x \$rsp" \
    -ex "x/16xb \$rip" \
    -ex "stepi" \
    -ex "print/x \$rip" \
    -ex "detach" >"$MAIN_LOG" 2>&1
cat "$MAIN_LOG"

grep -q "too long" "$MAIN_LOG" && fail 1 "'g' packet size error despite the target description"
grep -q "Breakpoint 1," "$MAIN_LOG" || fail 1 "no breakpoint stop reported by gdb"
mapfile -t PC_VALUES < <(grep -o '\$[0-9]* = 0x[0-9a-f]*' "$MAIN_LOG" | sed 's/.*= //')
[ "${#PC_VALUES[@]}" -eq 3 ] || fail 2 "expected exactly three register prints (stop PC, stop SP, PC after stepi)"
[ "${PC_VALUES[0]}" = "$CODE_ADDR" ] || fail 1 "stop PC ${PC_VALUES[0]} != breakpoint address $CODE_ADDR"
# The step executes the first real instruction (the patch byte is
# restored before stepping), so the PC advances by that instruction's
# length: strictly forward, at most one maximum-length instruction.
STEP_DELTA=$((PC_VALUES[2] - PC_VALUES[0]))
{ [ "$STEP_DELTA" -ge 1 ] && [ "$STEP_DELTA" -le 15 ]; } || fail 2 "PC after stepi ${PC_VALUES[2]} did not advance by one instruction from $CODE_ADDR"
DUMP_LINE="$(grep -m1 -E '^0x[0-9a-f]+:[[:space:]]' "$MAIN_LOG")"
FIRST_BYTE="$(echo "$DUMP_LINE" | sed 's/^[^:]*://' | grep -o '0x[0-9a-f][0-9a-f]' | head -1)"
[ "$FIRST_BYTE" = "$ORIG_BYTE" ] || fail 1 "first code byte at stop $FIRST_BYTE != original byte $ORIG_BYTE"
echo "GDB-E2E phase=1 OK"
echo "GDB-E2E phase=2 OK"
wait_result 2
[ "$(result_field 2 stop)" = "served" ] || fail 2 "host round ran without a debugger stop"
STACK_REF="$(grep -m1 "ZYGOS-GDB-E2E RESULT phase=2 " "$HOST_LOG" | sed -n 's/.*stack_ref=\(0x[0-9a-f]*\).*/\1/p')"
[ -n "$STACK_REF" ] || fail 2 "host RESULT line carries no stack anchor"
RSP_VALUE="${PC_VALUES[1]}"
{ [ "$RSP_VALUE" != "0x0" ] && [ $((RSP_VALUE)) -lt $((STACK_REF)) ] && [ $((STACK_REF - RSP_VALUE)) -lt 1048576 ]; } || fail 1 "stack pointer read at the stop $RSP_VALUE is not on the worker stack below the host anchor $STACK_REF (register layout rotated)"

# Phase 3 (hardware execution point): plant a hardware execution
# point at the fixture entry with gdb's hbreak and remove it again.
# The plant reaches the server as a Z1. Where the executing thread
# arms its own debug registers (Windows x86_64, the server's
# self-sync), the registry entry is the whole plant. On POSIX no
# in-process route to another thread's debug registers exists, and a
# registry-only point used to be accepted, answered OK and never
# fire; the server now plants the point through the software patch
# machinery as well whenever the address lies in a JIT code region,
# so one session shape drives a real stop on both platforms: the
# point fires at the fixture entry, the removal happens during that
# stop, and detach lets the invocation complete.
timeout 120 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set tdesc filename $XML" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "hbreak *$CODE_ADDR" \
    -ex "continue" \
    -ex "print/x \$rip" \
    -ex "delete" \
    -ex "detach" >"$HW_LOG" 2>&1
cat "$HW_LOG"
grep -q "Remote failure reply" "$HW_LOG" && fail 3 "server refused a hardware point packet"
HW_PC="$(grep -o '\$[0-9]* = 0x[0-9a-f]*' "$HW_LOG" | sed 's/.*= //' | head -1)"
[ "$HW_PC" = "$CODE_ADDR" ] || fail 3 "hardware stop PC $HW_PC != fixture entry $CODE_ADDR"
wait_result 3
[ "$(result_field 3 stop)" = "served" ] || fail 3 "host round ran without the hardware stop"
echo "GDB-E2E phase=3 OK (hardware execution point fires and serves its stop)"

# Phase 4 (watchpoint session): plant a write watchpoint on the
# writer's word and let the host's writer round store the round's
# word there. The two platforms reach the stop through different
# mechanisms that now speak the same stop shape. Where debug
# registers arm on the executing thread (Windows x86_64), the point
# is planted at the word's host address and the hardware trap stop
# carries the watch field gdb attributes the hit from. On POSIX the
# arming is inert and the mechanism is the interpreter's software
# check, which compares memory offsets (the same offsets the 'm'
# route serves for guest memory): the point is planted at the
# offset, the stop is reported after the store lands and carries the
# watch field, so gdb attributes the hit and prints its old/new
# value banner, and the stored word reads back over the wire at the
# stop. (The POSIX stop used to arrive before the store with no
# watch field: gdb showed a bare signal stop, and a stop reported
# before the store could not be attributed by value at all.)
if [ "$HOST_OS" = "windows" ]; then
    timeout 120 gdb -batch -nx \
        -ex "set confirm off" -ex "set pagination off" \
        -ex "set tdesc filename $XML" \
        -ex "target remote 127.0.0.1:$PORT" \
        -ex "watch *(int*)$GUEST_ADDR" \
        -ex "continue" \
        -ex "delete" \
        -ex "detach" >"$WP_LOG" 2>&1
    cat "$WP_LOG"
    grep -q "Remote failure reply" "$WP_LOG" && fail 4 "server refused a watchpoint packet"
    grep -q "Hardware watchpoint 1" "$WP_LOG" || fail 4 "gdb did not report the watchpoint stop"
    wait_result 4
    [ "$(result_field 4 value)" = "1432778632" ] || fail 4 "host writer result is not the round word"
    [ "$(result_field 4 stop)" = "served" ] || fail 4 "host writer round ran without a stop"
    echo "GDB-E2E phase=4 OK"
else
    timeout 120 gdb -batch -nx \
        -ex "set confirm off" -ex "set pagination off" \
        -ex "set tdesc filename $XML" \
        -ex "target remote 127.0.0.1:$PORT" \
        -ex "watch *(int*)$GUEST_OFF" \
        -ex "continue" \
        -ex "print *(int*)$GUEST_OFF" \
        -ex "delete" \
        -ex "detach" >"$WP_LOG" 2>&1
    cat "$WP_LOG"
    grep -q "Remote failure reply" "$WP_LOG" && fail 4 "server refused a watchpoint packet"
    grep -q "Hardware watchpoint 1" "$WP_LOG" || fail 4 "gdb did not plant the watchpoint"
    grep -q "New value = 1432778632" "$WP_LOG" || fail 4 "gdb did not attribute the watchpoint hit with the stored value (stop lacks the watch field or precedes the store)"
    grep -Eq '\$[0-9]+ = 1432778632' "$WP_LOG" || fail 4 "the round word was not read back over the wire at the watchpoint stop"
    wait_result 4
    [ "$(result_field 4 value)" = "1432778632" ] || fail 4 "host writer result is not the round word"
    [ "$(result_field 4 stop)" = "served" ] || fail 4 "host writer round ran without a stop"
    echo "GDB-E2E phase=4 OK (POSIX: software watchpoint stop carries the watch field; gdb attributes the hit and the stored word reads back over the wire)"
fi

# Phase 5 (closing session): a deliberate software breakpoint stop
# after the hardware rounds, closed by detach. The detach resumes the
# parked worker, whose completion the host reports; the session ends
# stopped-and-detached by design, since the server has no program-exit
# event to announce.
timeout 120 gdb -batch -nx \
    -ex "set confirm off" -ex "set pagination off" \
    -ex "set tdesc filename $XML" \
    -ex "target remote 127.0.0.1:$PORT" \
    -ex "break *$CODE_ADDR" \
    -ex "continue" \
    -ex "print/x \$rip" \
    -ex "detach" >"$CLOSE_LOG" 2>&1
cat "$CLOSE_LOG"
grep -q "Breakpoint 1," "$CLOSE_LOG" || fail 5 "no closing breakpoint stop reported by gdb"
CLOSE_PC="$(grep -o '\$[0-9]* = 0x[0-9a-f]*' "$CLOSE_LOG" | sed 's/.*= //' | head -1)"
[ "$CLOSE_PC" = "$CODE_ADDR" ] || fail 5 "closing stop PC $CLOSE_PC != breakpoint address $CODE_ADDR"
wait_result 5
[ "$(result_field 5 stop)" = "served" ] || fail 5 "host closing round ran without a stop"
echo "GDB-E2E phase=5 OK"

# Close the host's stdin: the host must now exit 0 on its own, having
# printed every round's result.
exec 3>&-
for _ in $(seq 1 100); do
    kill -0 "$HOST_PID" 2>/dev/null || break
    sleep 0.1
done
kill -0 "$HOST_PID" 2>/dev/null && fail 5 "host did not exit after the session closed"
wait "$HOST_PID"
HOST_RC=$?
cat "$HOST_LOG"
[ "$HOST_RC" -eq 0 ] || fail 5 "host exit code $HOST_RC"
for phase in 2 3 4 5; do
    grep -q "ZYGOS-GDB-E2E RESULT phase=$phase " "$HOST_LOG" || fail "$phase" "host result line missing"
done

trap - EXIT
rm -rf "$WORK"
echo "GDB-E2E PASS"
