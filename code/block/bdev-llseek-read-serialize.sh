#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# vmtest-desc: lseek()+read() on one block device from N processes runs one read at a time (c0e473a0d226)
# vmtest-requires: root, dmsetup, losetup, python3
#
# Reproducer for "[REGRESSION] block: lseek()+read() on one block device is
# serialized across processes since c0e473a0d226" (lore
# CAFgQXt9Z6DJ6mrkhDwbeu3Qaj7F2e2oDOre8cecNbDGjeBCmmQ@mail.gmail.com).
#
#   dm-delay (100 ms per I/O) over a loop device on a sparse file.
#   Each process does 20 random 100 KiB buffered reads, each an lseek() +
#   read(). Every process gets its own seed and the page cache is dropped
#   before each run, so every read misses.
#
#   timing    wall time per process, N = 1, 4, 8, O_DIRECT, pread (default).
#             One python process per worker and a start barrier, so the
#             time is the reads only, not exec or interpreter start.
#             Parallel: ~2.1 s each, for any N; serialized: N x 2.1 s.
#   stacks    4 processes doing `dd skip=` per read, as in the report;
#             sysrq-w, top frames of each blocked dd
#   stress    lseek() results for every whence, then 60 s of lseek()+read()
#             from 8 processes racing buffered writes, BLKBSZSET, resize and
#             BLKDISCARD on a second loop device; fails on any dmesg warning
#
# Run it via vmtest, one or more modes per boot:
#   vmtest -c <conf> run /path/to/bdev-llseek-read-serialize.sh [timing] [stacks] [stress]
set -eu

. "${VMTEST_DIR:?run me via vmtest}/lib/common.sh"
vt_load_config
vt_require_root
vt_require_cmd dmsetup losetup blockdev python3
vt_require_module dm-delay
vt_install_trap

IMG=/tmp/bdev-llseek.img
NR=22500			# 100 KiB slots in the 2400 MiB device

truncate -s 2400M "$IMG"
vt_atexit "rm -f $IMG"
L=$(losetup -f --show "$IMG")
vt_atexit "losetup -d $L"

# elapsed seconds since $1 (date +%s.%N)
since() { awk -v t0="$1" -v t1="$(date +%s.%N)" 'BEGIN { printf "%.1f", t1 - t0 }'; }

# one process: 20 x (lseek + read) with dd; $1 seed, $2 extra dd flags
dd_loop() {
	local t0 _
	t0=$(date +%s.%N)
	RANDOM=$1
	for _ in $(seq 20); do
		# shellcheck disable=SC2086
		dd if="$D" bs=100k skip=$((RANDOM % NR)) count=1 $2 \
			of=/dev/null 2>/dev/null
	done
	since "$t0"
}

# one process: 20 reads; $1 seed, $2 lseek | direct | pread, $3 processes.
# Waits until all $3 processes are ready, then times the reads only.
py_loop() {
	python3 - "$D" "$1" "$NR" "$2" "$3" <<'EOF'
import mmap, os, random, sys, time
dev, seed, nr, how, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
random.seed(seed)
fd = os.open(dev, os.O_RDONLY | (os.O_DIRECT if how == "direct" else 0))
buf = mmap.mmap(-1, 102400)			# page aligned, for O_DIRECT
ready = "/tmp/bdev-llseek.ready"
open("%s/%d" % (ready, seed), "w").close()
while len(os.listdir(ready)) < n:		# start barrier
    time.sleep(0.01)
t0 = time.time()
for _ in range(20):
    off = random.randrange(nr) * 102400
    if how == "pread":
        os.preadv(fd, [buf], off)
    else:
        os.lseek(fd, off, os.SEEK_SET)
        os.readv(fd, [buf])
print("%.1f" % (time.time() - t0))
EOF
}

# $1 label, $2 processes, $3 seed base, $4 lseek | direct | pread
run() {
	local i out=/tmp/bdev-llseek.out
	sync; echo 3 > /proc/sys/vm/drop_caches
	rm -rf /tmp/bdev-llseek.ready; mkdir /tmp/bdev-llseek.ready
	for i in $(seq "$2"); do
		py_loop $(( $3 + i )) "$4" "$2" > "$out.$i" &
	done
	wait
	printf '%-34s' "$1"
	for i in $(seq "$2"); do printf ' %5s' "$(cat "$out.$i")"; done
	echo
	rm -f "$out".*
}

# where do the dd processes sleep?  sysrq-w three times, 0.7 s apart: it
# dumps every blocked (D) task; print the top non-scheduler frames of each dd
sample_stacks() {
	local _
	vt_dmesg_clear
	for _ in 1 2 3; do
		sleep 0.7
		echo w > /proc/sysrq-trigger
	done
	dmesg | awk '
		/ task:/        { flush(); dd = ($0 ~ / task:dd /); n = 0; chain = ""; next }
		/<\/TASK>/      { flush(); next }
		/ \? /          { next }	# unreliable frame
		dd && n < 4 && match($0, / [a-z_][a-z0-9_.]*\+0x/) {
			f = substr($0, RSTART + 1, RLENGTH - 4)
			if (f ~ /^(__schedule|schedule|schedule_preempt_disabled|io_schedule)$/) next
			chain = chain (n ? " < " : "") f; n++
		}
		function flush() { if (dd && n) print chain; dd = 0; n = 0 }
	' | sort | uniq -c | sort -rn
}

# dm-delay over the loop device; use the devtmpfs node /dev/dm-N and do not
# wait for udev, which can take minutes in a VM on a busy host
slow_dev() {
	local i
	if [ -z "${SLOW:-}" ]; then
		dmsetup create --noudevsync slow \
			--table "0 $(blockdev --getsz "$L") delay $L 0 100"
		vt_atexit "dmsetup remove --noudevsync slow"
		SLOW=/dev/dm-$(dmsetup info -c --noheadings -o minor slow | tr -d ' ')
		for i in $(seq 50); do [ -b "$SLOW" ] && break; sleep 0.1; done
		[ -b "$SLOW" ] || vt_die "no $SLOW"
	fi
	D=$SLOW
}

timing() {
	slow_dev
	echo "kernel $(uname -r); wall time per process, 20 reads of 100 KiB, 100 ms delay"
	run "1 x lseek+read"               1 100 lseek
	run "4 x lseek+read"               4 200 lseek
	run "8 x lseek+read"               8 300 lseek
	run "4 x lseek+read, O_DIRECT"     4 400 direct
	run "4 x pread, no lseek"          4 500 pread
}

stacks() {
	local i
	slow_dev
	echo "kernel $(uname -r): 4 x lseek+read (dd), 3 x sysrq-w; count, top frames"
	sync; echo 3 > /proc/sys/vm/drop_caches
	for i in 1 2 3 4; do dd_loop $(( 600 + i )) "" > /dev/null & done
	sample_stacks
	wait
}

# lseek() results for every whence, in and out of range: must not change
semantics() {
	python3 - "$D" <<'EOF'
import errno, os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
size = os.lseek(fd, 0, os.SEEK_END)
cases = [("SET", 0, 0), ("SET", 0, size), ("SET", 0, size + 1), ("SET", 0, -1),
         ("CUR", 4096, 4096), ("CUR", 4096, -8192), ("CUR", 4096, 0),
         ("END", 0, 0), ("END", 0, -4096), ("END", 0, 1),
         ("DATA", 0, 0), ("HOLE", 0, 0)]
for name, start, off in cases:
    os.lseek(fd, start, os.SEEK_SET)
    try:
        r = os.lseek(fd, off, getattr(os, "SEEK_" + name))
        r = "size" if r == size else r
    except OSError as e:
        r = errno.errorcode[e.errno]
    print("  lseek(%-4s %+d) from %d -> %s" % (name, off, start, r))
EOF
}

stress() {
	local end pids=() i img2=/tmp/bdev-llseek-2.img
	truncate -s 512M "$img2"
	vt_atexit "rm -f $img2"
	D=$(losetup -f --show "$img2")
	vt_atexit "losetup -d $D"
	IMG=$img2
	echo "kernel $(uname -r): lseek() semantics on $D"
	semantics
	vt_dmesg_clear
	end=$(( $(date +%s) + 60 ))
	for i in $(seq 8); do		# lseek + read, all whence values
		python3 - "$D" "$i" "$end" <<'EOF' &
import os, random, sys, time
dev, seed, end = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
random.seed(seed)
fd = os.open(dev, os.O_RDONLY)
while time.time() < end:
    size = os.lseek(fd, 0, os.SEEK_END)
    try:
        os.lseek(fd, random.randrange(max(size, 1)), os.SEEK_SET)
        os.lseek(fd, random.choice([-4096, 0, 4096]), os.SEEK_CUR)
        os.read(fd, 65536)
    except OSError:
        pass			# EINVAL while the device shrinks
EOF
		pids+=($!)
	done
	( while [ "$(date +%s)" -lt "$end" ]; do	# buffered writes
		dd if=/dev/zero of="$D" bs=64k count=16 seek=$((RANDOM % 1000)) \
			conv=notrunc 2>/dev/null || true
	done ) & pids+=($!)
	( while [ "$(date +%s)" -lt "$end" ]; do	# set_blocksize, discard, resize
		blockdev --setbsz 1024 "$D" 2>/dev/null && echo x >> /tmp/bdev-llseek.bsz
		blockdev --setbsz 4096 "$D" 2>/dev/null && echo x >> /tmp/bdev-llseek.bsz
		blkdiscard -o 0 -l 1M "$D" 2>/dev/null || true
		truncate -s 400M "$IMG"; losetup -c "$D"
		truncate -s 512M "$IMG"; losetup -c "$D"
		echo x >> /tmp/bdev-llseek.rounds
	done ) & pids+=($!)
	wait "${pids[@]}"
	echo "kernel $(uname -r): 60 s stress done," \
		"$(wc -l < /tmp/bdev-llseek.rounds) rounds of setbsz/discard/resize," \
		"$(cat /tmp/bdev-llseek.bsz 2>/dev/null | wc -l) BLKBSZSET ok"
	rm -f /tmp/bdev-llseek.rounds /tmp/bdev-llseek.bsz
	if vt_dmesg_has 'WARNING|BUG|lockdep|circular|KASAN|Call Trace'; then
		dmesg | tail -60
		vt_die "kernel warning during stress"
	fi
	vt_pass "no warning in dmesg"
}

[ $# -gt 0 ] || set -- timing
for mode in "$@"; do
	case $mode in
	timing|stacks|stress) "$mode" ;;
	*) vt_die "unknown mode $mode (timing | stacks | stress)" ;;
	esac
done
