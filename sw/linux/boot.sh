#!/bin/sh
# Boot Linux on the simulated chip to a shell prompt, run a few commands, stop.
# Takes hours; keep the machine plugged in.
#
#   make linux                    start, or go on from the last checkpoint
#   sw/linux/boot.sh --fresh      start over
#   sw/linux/boot.sh --previous   go on from the checkpoint before the last
#   sw/linux/boot.sh --status     how far it is (from another terminal)
#
# Ctrl-C saves and stops. After a crash or power cut at most the cycles since
# the last checkpoint (every EVERY=20000000) are lost. Everything is in
# linux-run/: the console (console.log), the checkpoints, and the simulator
# that wrote them, so rebuilding the chip does not make them unusable.
#
# It passes when the shell counts 4 processors, and fails on a kernel panic or
# when no hart retires an instruction for STALL cycles.
set -e
cd "$(dirname "$0")/../.."
R=linux-run
IMAGE=${IMAGE:-sw/linux/fw_payload.bin.gz}

if [ "$1" = --status ]; then
    [ -f $R/console.log ] || { echo "no run yet"; exit 1; }
    tail -n 5 $R/console.log
    tail -n 1 $R/progress.log 2>/dev/null
    exit 0
fi
if [ -f $R/pid ] && ps -p "$(cat $R/pid)" -o args= 2>/dev/null | grep -q boot.sh; then
    echo "a boot is already running (sw/linux/boot.sh --status shows how far)"; exit 1
fi
if [ "$1" = --fresh ]; then rm -rf $R; fi
if [ -f $R/passed ]; then echo "the last boot passed: see $R/console.log (--fresh boots again)"; exit 0; fi

CKPT=$R/chip.ckpt
[ "$1" = --previous ] && CKPT=$R/chip.ckpt.1
if [ -f $CKPT ]; then
    set -- "+restore=$CKPT"
elif [ "$1" = --previous ]; then
    echo "there is no earlier checkpoint"; exit 1
else
    make boot-sim
    mkdir -p $R
    cp obj_boot/Vbrians_chip $R/sim
    gzip -dc "$IMAGE" > $R/image.bin
    set -- "+bin=$R/image.bin@0x80000000"
fi

echo "Ctrl-C saves and stops; run the same command to go on."
# macOS: do not go to sleep while this script runs
if command -v caffeinate >/dev/null 2>&1; then caffeinate -is -w $$ & fi
trap '' INT                      # only the simulator acts on Ctrl-C: it saves
echo $$ > $R/pid
rm -f $R/status
(
    rc=0
    $R/sim "$@" +save=$R/chip.ckpt +save_every=${EVERY:-20000000} +verbose \
        +maxcycles=${MAXCYCLES:-10000000000} +stall=${STALL:-200000000} \
        '+input_after= # ' \
        '+input=uname -a; cat /proc/interrupts; echo BOOT_$(grep -c ^processor /proc/cpuinfo)_HARTS\n' \
        +exit_on=BOOT_4_HARTS '+fail_on=Kernel panic' 2>> $R/progress.log || rc=$?
    echo $rc > $R/status
) | tee $R/console.log
rm -f $R/pid
rc=$(cat $R/status)
# a pass is the shell's own answer on the console, not only an exit code
if [ "$rc" = 0 ] && ! grep -q '^BOOT_4_HARTS' $R/console.log; then rc=1; fi
case $rc in
    0) touch $R/passed; echo "Linux booted to a shell on 4 harts. Console: $R/console.log";;
    3) echo "Saved. Run the same command to go on.";;
    *) echo "The boot failed (exit $rc). Console: $R/console.log; checkpoints of the last cycles are in $R/.";;
esac
[ "$rc" = 0 ] || [ "$rc" = 3 ]
