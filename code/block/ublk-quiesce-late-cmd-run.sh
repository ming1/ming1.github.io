#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# vmtest guest script: run ublk selftests with ublk_drv loaded first.
#
# test_recover_05.sh (and test_recover_03.sh) probe "kublk features" before
# _prep_test loads the module, so on a fresh boot with CONFIG_BLK_DEV_UBLK=m
# they exit 4 (skip). Load the module here, then run the tests.
#
#   KERNEL_DIR=~/git/linux ~/git/utils/vmtest/vmtest -c <conf> run \
#       /path/to/ublk-quiesce-late-cmd-run.sh
#
# Build first on the host: make modules && make -C tools/testing/selftests/ublk
# KDIR: kernel tree (default: $KERNEL_DIR, then the current directory)
# TESTS: selftest names, globs allowed (default: test_recover_05.sh)
set -u

KDIR=${KDIR:-${KERNEL_DIR:-$PWD}}
modprobe ublk_drv || { echo "cannot load ublk_drv"; exit 1; }
cd "$KDIR/tools/testing/selftests/ublk" || exit 1

ret=0
# shellcheck disable=SC2086	# TESTS holds globs on purpose
for t in ${TESTS:-test_recover_05.sh}; do
	[ -x "./$t" ] || continue
	echo "=== $t"
	./"$t"; r=$?
	echo "=== $t exit $r"
	# 4 is the selftest skip code
	[ "$r" -eq 0 ] || [ "$r" -eq 4 ] || ret=$r
done

if dmesg | grep -E 'WARNING|BUG:|Oops|KASAN|refcount_t'; then
	ret=1
fi
exit "$ret"
