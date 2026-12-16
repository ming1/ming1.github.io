---
title: "Linux Block Layer Issue Notes"
category: linux kernel
tags: [linux kernel, block, blk-mq, ublk, nvme, scsi, dm, loop, io-uring, debugging, regression, race, lore, hung-task, vfork, fd-lifetime, io-wq, scheduler, thread-handoff, signals, del-gendisk, global-lock, idr, rwsem, lock-convoy, lseek, quiesce, memory-barrier]
---

* TOC
{:toc}

Running notes on Linux block layer issues I work on upstream — one section
per issue, each covering symptom, root-cause chain, fix, and how the fix was
validated. Sources are lore threads, syzbot and bugzilla reports, and patch
review. Written so the reasoning is reproducible later, not just the
conclusion.

{::comment}
Section skeleton — copy below this block, renumber, fill in. See CLAUDE.md
("Issue notes") for the rules.

# N. <subsystem>: <what breaks, in one line>

[Report](https://lore.kernel.org/linux-block/<msgid>/) · found by <lore
report | syzbot | bugzilla | review | own testing> · affects <vX.Y+, since
`<12-char sha>` ("subject")> · component <blk-mq | ublk | nvme | scsi | dm |
loop | ...> · fix: <one line> · Status: <analysis only | posted vN | applied
to block-X.Y | in vX.Y-rcN | stable backport pending>

## N.1 The story in one view
thesis · lane diagram with #N gutter markers · numbered cause→effect chain ·
map of which subsection proves which step

## N.2 Report            symptom, splat / hung-task trace, reproducer
## N.3 Analysis          bottom-up `why?` tree with file:line
## N.4 Fix               the patch, why it is safe, alternatives rejected
## N.5 Validation        A/B table: stock REPRODUCED -> patched clean
## N.6 Takeaways
{:/comment}

# 1. ublk: a dead server's requests fail only on the last /dev/ublkcN release

| | |
|---|---|
| Report | [lore](https://lore.kernel.org/linux-block/20260918-eisbrecher-toilette-worum-eb11f777c563@brauner/), Christian Brauner, 2026-09-18, two test programs attached |
| Affects | v6.15+, since `82a8a30c581b` ("ublk: improve detection and handling of ublk server exit") |
| Component | ublk, `drivers/block/ublk_drv.c` |
| Fix | fail the request when its server task exits; check it in `ublk_timeout()` and `ublk_stop_dev()` |
| Status | analysis + prototype, tested in a VM, not posted |
| Code base | `5dd1818b15d9` (v7.3-rc3+313); all `file:line` refer to it |

## 1.1 The story in one view

ublk learns that its server died from one event only: the last reference to
`/dev/ublkcN` goes away. A forked helper holds a second reference. So the
server can be dead while ublk still thinks it is alive.

```
#1   server S ──fd──┐                                 ublk_ch_open()       one struct file per device
                    ├──→ struct file /dev/ublkcN ──→  ublk_ch_release()    runs when refs == 0
     helper H ──fd──┘                                  └ ublk_abort_queue()  the ONLY abort of S's I/O
     dup_fd() at fork()


     time ───────────────────────────────────────────────────────────────────────────────→

#2   S        ublk_dispatch_req() ───────── ✗ dies
              io = OWNED_BY_SRV              ublk_uring_cmd_cancel_fn(): idle FETCH cmds only
#3   refs     2 ─────────────────────────── 1 ──────────────────────────── 0    H exits / is killed
     WRITE    COMMIT from io->task only ─── orphaned ───────────────────── ublk_abort_queue(): -EIO
     waiters                                blkdev_fsync() · del_gendisk() · sync_bdevs()   all in D

#4   fix                                    ▲ ublk_abort_dead_io()  ← ublk_timeout(), ublk_stop_dev_unlocked()
```

| # | function | what it does here |
|---|---|---|
| 1 | `ublk_ch_open()` | only one open is allowed (`UB_STATE_OPEN`): one `struct file` |
|   | `dup_fd()` | `fork()` gives H a second reference to it |
| 2 | `ublk_dispatch_req()` | gives the WRITE to S: io is `OWNED_BY_SRV` |
|   | `ublk_ch_uring_cmd_local()` | COMMIT is accepted from `io->task` only, i.e. from S |
| 3 | `ublk_uring_cmd_cancel_fn()` | S dies: completes idle FETCH cmds, skips owned ios |
|   | `ublk_abort_queue()` | the only abort; called only from `ublk_ch_release()`, which waits for H |
|   | `ublk_stop_dev_unlocked()` | no abort → `del_gendisk()` → `sync_blockdev()`: D |
|   | `ublk_timeout()` | normal (privileged) device: `BLK_EH_RESET_TIMER`, nothing else |
| 4 | `ublk_abort_dead_io()` (new) | `io->task` is exiting → complete with `-EIO`, like a COMMIT |
|   | | called from `ublk_timeout()` and from `ublk_stop_dev_unlocked()` before `del_gendisk()` |

```
#1–#3   1.2 report → 1.3 analysis → 1.4 worse cases        #4   1.5 fix → 1.6 test
```

## 1.2 Report

Both test programs hang on `5dd1818b15d9`.

**Test (1)** — a forked helper holds the fd, the server dies with a WRITE:

```
# helper 357 forked by the server, holds the inherited fds
# server 354 died with the WRITE in hand
# writer 358   D   folio_wait_writeback ← blkdev_fsync
# STOP_DEV     D   folio_wait_writeback ← bdev_mark_dead ← __del_gendisk ← ublk_stop_dev_unlocked
# killing helper 357
# WRITER fsync returned -1 errno 5          ← only now
# STOP_DEV returned after the helper died
```

**Test (2)** — a vfork child holds the fd: the child stays in D even after
the server is killed with `kill -9`.

**Found during the test, not in the report** — one stuck request stops the
whole machine:

```
stuck WRITE
 ├─ writer          fsync()         → D
 ├─ STOP_DEV        del_gendisk()   → D, holds ub->mutex
 ├─ sync(2)         sync_bdevs()    → D, holds disk->open_mutex   ← power-off calls this
 └─ open/close      bdev_release()  → D, waits for disk->open_mutex
                                        → VM cannot power off, killed from the host
```

## 1.3 Analysis

From the symptom down to the cause:

```
writer in D, STOP_DEV never returns
 └─ why?   the WRITE is owned by the server, and nobody completes it
 └─ why not the server-exit path?
           cancel_fn → ublk_start_cancel(): sets ->canceling          (:2896, :2747)
                     → ublk_cancel_cmd(): returns unless ACTIVE        (:2772)
           an io is ACTIVE or OWNED_BY_SRV, never both (:1627-1633) → skipped
           ->canceling only blocks NEW requests                        (:2160, :2193)
 └─ who fails OWNED_BY_SRV requests?
           ublk_abort_queue()                                          (:2718)
           only caller: ublk_ch_release_work_fn()                      (:2566)
           ← ublk_ch_release() = f_op->release = LAST fput             (:2618)
 └─ why does release not run?
           fork(): dup_fd() takes a ref on every file                  (kernel/fork.c:1682)
           server exit drops 2 → 1, not 0
 └─ why does STOP_DEV not help?
           ublk_stop_dev_unlocked(): no abort, calls del_gendisk()     (:2994-3007)
           → bdev_mark_dead(): sync_blockdev()                         (block/bdev.c:1325)
           waits for the same WRITE, while holding ub->mutex
 └─ why does the timeout not help?
           ublk_timeout(): normal device → BLK_EH_RESET_TIMER          (:2126)
```

**It is a regression.** Before v6.15, ublk watched the server *task*, not
the file:

```
≤ v6.14   cancel_fn ────────────────────────────┐
          ublk_timeout(): daemon dying           ├→ ublk_abort_queue()     at server exit
                          + all ios in server  ──┘
v6.15+    ublk_ch_release() ───────────────────→ ublk_abort_queue()        at last fput only
```

`82a8a30c581b` had a good reason: when all ios sit in the server, there is
no idle FETCH to cancel, and the old code waited 30 s for the timeout.
Release handles both cases at once. The commit considered release running
*too early* (an intended close), but not *too late* (a leaked fd). Later
commits then relied on "char device closed ⇒ nobody holds a request
reference" (`e63d2228ef83`).

**What can helper H do with the fd?** This decides whether ublk may fail the
request before the last fput.

| H does | result | why |
|---|---|---|
| COMMIT an io that S owned | `-EINVAL` forever | `io->task` is S (`:3423`) |
| FETCH that io again | `-EBUSY` | device is ready (`__ublk_fetch()`) |
| user copy (`read`/`write`) | allowed | takes `io->ref` (`:4098-4110`) |
| register / unregister io buffer | allowed | takes `io->ref` |
| batch `COMMIT_IO_CMDS` | allowed | batch has no `io->task`, only `OWNED_BY_SRV` is checked (`:3762`) |
| mmap | rejected | different mm |

The I/O command path has no process check. It only checks *who fetched
this io*. So:

```
non-batch   H cannot complete S's io, only hold refs on it
            → once io->task is exiting, nobody can ever complete it: safe to fail
            → but H may be a real server for ios it fetched itself: do not fail those
batch       any fd holder can complete any io
            → "nobody can complete it" cannot be decided
```

## 1.4 Two cases that make it worse

**vfork: the holder is also the waiter.**

```
 server S (one thread)                     child C (vfork: shares mm, own copy of fds)
 ─────────────────────                     ──────────────────────────────────────────
 vfork() → waits until C execs or exits    open /dev/ublkbN, write 4K, close()
   (killable wait, runs no task work)        last opener → sync_blockdev()      C: D
 WRITE dispatch work queued to S  ←──────    WRITE sent to ublk
   cannot run, S is waiting                                      ── deadlock A
 kill -9 S
   task work runs first → WRITE given to S
   S exits → WRITE is orphaned             C still D: only C's exit can drop the
                                           last ublkc ref, and C waits for the WRITE
                                                                 ── deadlock B (this bug)
```

- A is the server's own mistake.
- B is ublk's problem: it survives `kill -9` of every task.
- The "task work runs first" step is from reading the code
  (`kernel/signal.c:2822`), not from a trace.

**Async partition scan** (`7fc4da6a304b`):

```
START_DEV returns ──→ scan work: lock disk->open_mutex, read partition table
                         server dies here, fd leaked → scan waits forever
                              ├─ open(/dev/ublkbN) → mutex_lock(open_mutex)       D
                              └─ del_gendisk()     → needs open_mutex before sync  D
```

So the fix must fail the request *before* `del_gendisk()`, not inside it.

## 1.5 Fix

Keep `ublk_ch_release()` as the normal path. Add one question: *can anybody
still complete this io?* If not, fail it.

```
                 who may COMMIT the io?        the io is orphaned when
non-batch        io->task only                 io->task is exiting (PF_EXITING)
batch, stock     any fd holder                 cannot tell
batch, fixed     opener's process only         opener's process has exited
```

Where it is checked:

```
ublk_ch_release()         unchanged: fast path, handles the normal exit
ublk_timeout()            not REISSUE: fail this rq's io if orphaned → BLK_EH_DONE
                          (batch: also drain requests queued but never fetched)
ublk_stop_dev_unlocked()  fail all orphaned ios → then del_gendisk()
```

**Batch mode needs an owner first.** It has no `io->task`, so the prototype
binds the char device to the process (thread group) that opened it. Anyone
else gets `-EPERM` for batch commands and user copy.

- KVM and vhost do the same, but check the mm. We check the tgid: a vfork
  child shares the mm, so an mm check cannot prove "nobody else can
  complete it".
- Threads, io-wq workers and SQPOLL share the tgid, so the real server is
  not affected.
- Non-batch is not changed: a forked per-io server is allowed there.

```c
static bool ublk_io_orphaned(struct ublk_device *ub, const struct ublk_io *io)
{
	if (ublk_dev_support_batch_io(ub))
		return ublk_srv_exited(ub);	/* opener's thread group has exited */
	t = READ_ONCE(io->task);
	return t && (READ_ONCE(t->flags) & PF_EXITING);
}

static bool ublk_abort_dead_io(struct ublk_device *ub, struct ublk_io *io)
{
	if (!ublk_io_orphaned(ub, io))
		return false;

	ublk_start_cancel(ub);			/* first: see "tag reuse" below */

	mutex_lock(&ub->cancel_mutex);		/* vs. the release abort */
	if (batch)
		ublk_io_lock(io);		/* as batch COMMIT does */
	if (io->flags & UBLK_IO_FLAG_OWNED_BY_SRV) {
		req = io->req;
		io->flags &= ~UBLK_IO_FLAG_OWNED_BY_SRV;
		io->res = -EIO;
		if (ublk_dev_need_req_ref(ub))
			compl = ublk_sub_req_ref(io);	/* same as COMMIT */
	}
	...
	if (req && compl)
		__ublk_complete_rq(req, io, ublk_dev_need_map_io(ub), NULL);
}
```

Full diff:
[`ublk-dead-daemon-abort-prototype.diff`]({{ site.baseurl }}/code/block/ublk-dead-daemon-abort-prototype.diff)
(+152/−1, one file).

**Why it is safe:**

| risk | answer |
|---|---|
| server completes the io at the same time | COMMIT needs `current == io->task`; an exiting task sends no commands, and its task work aborts at `:1790` |
| H holds a reference (user copy, buffer) | `ublk_sub_req_ref()` keeps those refs, same as COMMIT; the request ends when H drops them |
| release aborts the same io | both clear `OWNED_BY_SRV` under `cancel_mutex` |
| tag is reused, but the io has no uring_cmd | `->canceling` is set first, so `queue_rq` never uses the old `io->cmd` |
| healthy server | its `io->task` is alive → nothing changes; `STOP_DEV` still flushes |
| `REISSUE` recovery | skipped in the timeout path, so the next server gets the I/O |

The first version completed requests twice. Release left `OWNED_BY_SRV` set
after failing an io; the new check in `ublk_stop_dev_unlocked()` saw it and
failed the io again:

```
server exits normally
  → ublk_ch_release_work_fn(): ublk_abort_queue() fails io, flag stays set
  → ublk_stop_dev_unlocked(): ublk_abort_dead_ios() sees flag → fails io again
  → WARNING block/blk.h:703 req_ref_put_and_test, then panic      (test_generic_06)
fix: ublk_abort_queue() clears the flag
```

Only the normal selftests found it; the bug reproducers did not.

**Rejected:**

| idea | problem |
|---|---|
| always abort in `STOP_DEV` | loses data on a healthy device |
| `blk_mark_disk_dead()` before `del_gendisk()` | skips the sync, but `blk_mq_freeze_queue_wait()` still waits for the request |
| use `f_op->flush` as "opener closed it" | also fires on `dup()`+`close()` and on normal fd passing |
| go back to the v6.14 cancel_fn abort | misses a full queue; that is why it needed the 30 s timeout |
| bind to the opener's mm | a vfork child passes the check |
| process check for non-batch too | breaks a forked per-io server |
| only document it | `fork()` without `exec` still hangs the machine |

**Open:**

- **Batch owner check changes the ABI.** A launcher that opens
  `/dev/ublkcN` and passes the fd to another process stops working.
  `UBLK_F_BATCH_IO` shipped in v7.0, so either decide now or make it
  opt-in. The user-copy part is not tested: `kublk add -b -u` fails even on
  stock.
- **Recovery cannot start** while the fd is leaked:
  `START_USER_RECOVERY` needs the char device closed (`:5116`). The fix
  only lets the admin delete the device.
- **Zero copy + leaked ring:** H also gets the io_uring fd. A buffer
  registered there keeps its `io->ref` until that ring is closed.
- `PF_EXITING` and `io->flags` are read without a barrier. A miss is retried
  by the next timeout, but check this before posting.

## 1.6 Test

virtme-ng, `5dd1818b15d9` stock vs. + prototype, ublk_drv=m, lockdep on.

| test | what it does | script |
|---|---|---|
| (1), (2) | Brauner's programs | [`ublk-dead-server-ab.sh`]({{ site.baseurl }}/code/block/ublk-dead-server-ab.sh) |
| (1t) | (1) without `STOP_DEV`: tests the timeout path | [variant diff]({{ site.baseurl }}/code/block/ublk-inherited-fd-no-stop-variant.diff) |
| (3), (4) | kublk server, fd taken with `pidfd_getfd()`; non-batch / batch | [`ublk-leak-kublk.sh`]({{ site.baseurl }}/code/block/ublk-leak-kublk.sh), [`ublk-leak-steal-fd.py`]({{ site.baseurl }}/code/block/ublk-leak-steal-fd.py) |
| (5) | non-owner sends `COMMIT_IO_CMDS` to a batch device | [`ublk-leak-steal-cmd.c`]({{ site.baseurl }}/code/block/ublk-leak-steal-cmd.c) |

| test | stock | patched |
|---|---|---|
| (1) helper holds fd, `STOP_DEV` | hangs until the helper is killed | `STOP_DEV` returns, fsync `-EIO`, helper still alive |
| (1t) no `STOP_DEV` | writer in D forever | fsync `-EIO` after ~30 s |
| (2) vfork child `close()` | child in D forever, device cannot be deleted | `STOP_DEV` frees it; no D tasks, no devices left |
| (3) kublk, non-batch, `del` | writer D, disk stays | writer `-EIO`, disk gone in 1 s |
| (3t) same, no `del` | — | writer `-EIO` via timeout |
| (4) kublk, batch | same hang as (3) | same result as (3); timeout path OK |
| (5) non-owner batch command | accepted (`-EFAULT` only on the null buffer) | `-EPERM`; server's own I/O works |
| VM power-off | hangs in `sync_bdevs()` | clean |
| lockdep / WARN / hung task | 3 hung tasks | none |
| ublk selftests: generic, recover, batch, stress 01–05, 08–09 | — | 25 pass, 0 fail, 1 skip |

Note: `DEL_DEV` still waits for H's file reference before it frees the
device id. This wait is interruptible and by design. The tests check what
must not wait for H: the writer and the disk.

## 1.7 Takeaways

- **"Last close" is about a `struct file`, not a process.** fork, vfork,
  `SCM_RIGHTS` and `pidfd_getfd()` all separate them. To know "my server is
  gone", watch the server task, not the fd.
- **One detector can replace two only if it covers both cases.** Release
  covered the full queue, but lost the leaked-fd case.
- **Teardown must not wait for the thing it tears down.** Fail the requests
  first, then call `del_gendisk()`.
- **"Nobody can complete it" needs a rule for who *may*.** Non-batch has one
  per io. Batch had none, so it needs an owner check first.
- **A flag that stays set after its state is gone breaks the next reader.**
  Run the full selftests, not only the bug reproducer.
- **For ublk servers:** open `/dev/ublkcN` with `O_CLOEXEC`, call
  `close_range()` in forked helpers, and never let a child use the device
  while the server waits for that child.

# 2. io_uring: when an inline request blocks, give the submitter's identity to a worker

| | |
|---|---|
| Source | [RFC PATCH 00/15](https://lore.kernel.org/io-uring/9ca64fc2-c1b3-4978-8610-0c844ee6238a@kernel.dk/T/#t), Jens Axboe, 2026-09-11 |
| Code | `git://git.kernel.dk/linux.git io_uring-thread-handoff.3`, on v7.3-rc2 |
| Size | 15 patches, +2167/−116; new files `kernel/thread_handoff.c`, `io_uring/handoff.c` |
| Arch | x86-64 and arm64 only |
| Status | RFC, in review |

## 2.1 The problem

fsync, statx, fadvise, openat `O_TMPFILE`, `*at` ops, ... have no
nonblocking path, so io_uring always sends them to io-wq. Most of the time
they do not block (tmpfs fsync, cached statx), and the round trip costs
more than the work:

```
 submitter T                                io-wq worker W
 io_queue_iowq() ─────────── wake ────────→ run fsync on tmpfs (a few µs)
 wait for the CQE ◄──────── wake ────────── done

 2 wakeups + 4 context switches for a few µs of work
```

## 2.2 The idea

Run the request in T. If it does not block, there is no worker at all. If
it **does** block, T gives its **identity** to an idle worker W:

```
 T (tid 100)                            idle worker W
 io_issue_sqe()
   io_handoff_begin()
   __io_issue_sqe() → ... → schedule()
     io_uring_task_sleeping()
       io_wq_handoff_claim() ─────────→ io_wq_worker_promoted(): wake up
       io_wq_handoff_commit():          io_handoff_resume()
         T becomes an io-wq worker        io_submit_sqes(): the rest
 ...sleeps...                             thread_handoff_finish(): take T's
 request done                               tid, registers, signals, creds
   io_handoff_complete(): queue CQE     ret_from_fork()
   io_wq_handoff_worker(): worker loop    syscall_exit_to_user_mode():
                                          return as tid 100
```

**The identity moves only so the syscall can return.** The blocked request
needs no identity: T finishes it like an io-wq worker. W needs it to
return from `io_uring_enter()` as the same thread, after it submits the
rest of the SQEs, and after it waits for `min_complete` CQEs if
`IORING_ENTER_GETEVENTS` is set. So an app that waits for the blocked
request's own CQE gains nothing: W waits for that CQE too. io-wq provides
both sides: an idle worker of the same process, created in advance (the
sleep hook can't fork), and a worker slot for T afterwards.

Why move the identity, and not the work? A blocked request is a half-done
call chain on T's kernel stack (`io_fsync → vfs_fsync → ... → schedule()`):

```
 option                       why not
 ───────────────────────────  ────────────────────────────────────────────
 give the request to io-wq    no other thread can resume T's stack frames
 let T sleep                  io_uring_enter() does not return: sync, not async
 move the stack to W          the waker wakes T, and T owns the locks
 move the identity to W       ✓ T keeps the stack, W returns to user space
```

Moving the stack instead, with kernel coroutines, is compared in
[Linux Kernel Coroutines for io_uring io-wq]({% post_url 2026-09-23-linux-kernel-coroutine-io-wq %}).

## 2.3 Results

From the cover letter (VM, 8 vCPU), ops/s against the feature off:

| request | QD 1 | QD 8 | QD 32 |
|---|---|---|---|
| fsync, tmpfs | **+681%** | +170% | +71% |
| statx, ext4 | **+414%** | +38% | −29% |
| fadvise DONTNEED, ext4 | +478% | +99% | +1% |
| renameat, ext4 | +81% | +21% | +28% |
| openat O_TMPFILE, ext4 | +81% | −44% | −49% |
| fsync, ext4 (always blocks) | −26% | −51% | −65% |

- **No block: a big win.** The whole worker round trip is gone.
- **Blocks: a loss.** It costs the same wakeups as io-wq, plus the identity
  move and a cold CPU for the app thread.
- **High QD: a loss.** io-wq runs slow requests on many CPUs; with handoff
  most work stays in one thread.

## 2.4 How it works

A new hook in the scheduler, next to the ones for workqueue and io-wq
workers:

```c
	/* sched_submit_work(), before a task sleeps */
	if (task_flags & PF_WQ_WORKER)
		wq_worker_sleeping(tsk);
	else if (task_flags & PF_IO_WORKER)
		io_wq_worker_sleeping(tsk);
	else if (task_flags & PF_IO_HANDOFF)		/* new */
		io_uring_task_sleeping(tsk);
```

```
 1. T issues      io_handoff_begin(): blockable op + idle worker? → set
                  PF_IO_HANDOFF, issue with blocking allowed
 2. T sleeps      io_uring_task_sleeping(): claim W, unlock uring_lock,
                  move the io_uring task context to W; T becomes a worker
 3. W resumes     io_handoff_resume(): submit the rest,
                  thread_handoff_finish(): take the identity, return to user
```

**Many blocking SQEs in one call.** Each hop moves only the creds; the full
identity moves once, at the end. Each hop needs a spare: an idle io-wq
worker. The pool is refilled toward 2 after each call. With 32 blocking
SQEs and 2 spares:

```
 SQE 1       2 spares → inline in T, blocks → hand off to W1
 SQE 2       1 spare  → inline in W1, blocks → hand off to W2
 SQE 3..32   0 spares → io-wq, as today
```

- No spare, no inline: a blocking request would leave the app thread stuck
  in `io_uring_enter()`.
- No new spare during the call: the handoff runs just before a task sleeps,
  where it can't create a thread.
- Each blocked request still sleeps on a thread (T, W1, 30 io-wq workers).
  The handoff saves the round trip only for requests that do **not** block.

## 2.5 What moves

```
 goes to W (what user space sees)       stays on T (the unfinished work)
 ─────────────────────────────────────  ─────────────────────────────────
 tid, signals, creds, robust futexes,   stack, held locks, journal_info,
 rseq, sched attrs, cgroup, registers   block plug, NOFS/NOIO scopes
```

State that belongs to the `task_struct` itself cannot move, so the handoff
is refused: ptrace, perf, PI futexes, RT/deadline, audit, and more.

## 2.6 Important problems

*Author's review, from the code, not tested.*

**1. Raw `task_struct` pointers do not follow the identity.** References by
tid (pidfd, `/proc/<tid>`) move to W, because `exchange_tids()` swaps the
`struct pid`. But code that saved `current` still points at T, which is
now a worker. ublk shows it:

```
 ublk server T: ublk uring_cmds + FSYNC to the backing file, one ring
   FSYNC blocks inline → handoff → the tid now runs on W
     ublk dispatch:     current != io->task → I/O aborted
     COMMIT from W:     current != io->task → -EINVAL
```

The RFC excludes `uring_cmd` itself, but not a ring that mixes them with
FSYNC. This is Jens's own question: "Does anything depend on a thread's
user identity staying on one `task_struct`?" Yes.

**2. `PR_SET_IO_FLUSHER` does not move.** It sets `PF_MEMALLOC_NOIO`, so
that a FUSE/NBD/ublk server's reclaim never waits on its own device. The
series leaves NOIO out on purpose. If W was forked before the prctl, tid
100 runs **without** NOIO after the handoff: a deadlock risk. Fix: refuse
the handoff when the flags differ.

**3. The sleep hook runs again only by luck of order.** After a handoff,
`T->io_uring` is NULL, and `io_uring_task_sleeping()` does not check it. T
is safe only because `PF_IO_WORKER` is tested first in the `else if`
chain. A NULL check would make it robust.

**4. A closed file stays open until another request ends.** *Tested in a
VM.* The last `fput()` queues `____fput` as task_work on `current`, to run
before the thread returns to user space. The handoff moves only io_uring's
own task_work, so this one stays on T:

```
 one io_uring_enter():  SQE 1 CLOSE(fd with a flock)   SQE 2 FSYNC(big file)

 T  CLOSE: last fput → ____fput queued on T; CLOSE CQE deferred
    FSYNC → blocks → handoff
 W  io_submit_flush_completions()          → CLOSE CQE posted
    returns to user as tid 100             ← the file is still open
 T  ...FSYNC done... → ____fput → the flock is released
```

**This breaks what apps expect from a CLOSE CQE: if the fd held the last
reference, the file is released,** like after `close(2)`. Without the
handoff, an inline CLOSE releases the file before the call returns. With
it, the app sees the CLOSE CQE as soon as the call returns (W flushes T's
deferred completions early in `io_handoff_resume()`), but the file
is released only when the unrelated FSYNC ends.

[`fput_test.c`]({{ site.baseurl }}/code/io-uring-handoff/fput_test.c)
checks the file from userspace when each CQE arrives: a new fd tries
`flock(LOCK_NB)`, and `/proc/locks` is read. ext4 on null_blk:

```
 kernel.io_uring_handoff=1
 enter returned      1.4 ms
 CLOSE CQE           1.5 ms: flock(new fd) EWOULDBLOCK, the file is still open
                  /proc/locks: 1: FLOCK  ADVISORY  WRITE 259 fc:00:13 0 EOF
 FSYNC CQE         337.2 ms: flock(new fd) ok, the file is released

 kernel.io_uring_handoff=0
 CLOSE CQE           0.2 ms: flock(new fd) ok, the file is released
```

The same in 3 of 3 runs each way. An app that acts on the CLOSE CQE, by
taking the lock again, opening a block device with `O_EXCL`, or
unmounting, fails until the unrelated FSYNC ends. The last
`mntput()` has the same problem. Fix: refuse the handoff in
`__io_handoff_begin()` when task_work is pending.

**5. `/proc/<tid>` follows the identity, per-task state does not.** procfs
keeps a `struct pid` in its inodes and looks up the task on each access,
and `exchange_tids()` moves the `struct pid`. So `/proc/100/...`, even an
fd opened before the handoff, shows W after it. comm, start time,
accounting and sched attributes move too, so `stat` and `status` look
continuous. What stays with the `task_struct` shows the problem:

```
 /proc/100/stack, wchan   show W; the blocked request is on T, listed as
                          iou-wrk-.../308
 /proc/100/attr/*         AppArmor's task context stays on T: an onexec
                          profile change asked for before the handoff is
                          lost, and the next exec() runs without it
 Yama PR_SET_PTRACER      the exception is keyed by the group leader's
                          task_struct; if T is the leader, the handoff
                          moves leadership to W, and the allowed debugger
                          can no longer attach
```

The same class as problem 1: state keyed by the `task_struct`, not the
tid.

# 3. ublk: a canceled io command still counts as ready, and the disk dispatches to it

| | |
|---|---|
| Report | [PATCH 0/9](https://lore.kernel.org/linux-block/20260928-b4-ublk-cancel-stop-v1-0-4a4360232a46@toxicpanda.com/), Josef Bacik, 2026-09-28, found by own testing (QEMU, KASAN, lockdep, KCSAN) |
| Affects | by `Fixes:` tag — route 1: v6.7+, `85248d670b71` ("ublk: move ublk_cancel_dev() out of ub->mutex"); route 2: v6.15+, `728cbac5fe21` ("ublk: move device reset into ublk_ch_release()"); route 3: v7.0+, `3f3850785594` ("ublk: fix batch I/O recovery -ENODEV error") |
| Component | ublk, `drivers/block/ublk_drv.c` |
| Fix | keep the queue `->canceling` while it has a canceled command; claim commands under the lock the ready path takes; refuse START_DEV over canceled commands |
| Status | posted v1 (9 patches, +344/−65), in review, v2 announced |
| Code base | `fe2ec83746e5` (v7.3-rc4+70); all `file:line` refer to it |

## 3.1 The story in one view

A cancel completes a fetched io command and sets `io->cmd = NULL`. The slot
still counts as ready. From then on, only `ubq->canceling` keeps
`ublk_queue_rq()` away from the NULL. Three control paths leave it `false`,
so START_DEV or END_USER_RECOVERY brings up a disk that dispatches to NULL.

```
          state of one io slot           nr_io_ready  io->cmd  CANCELED  ubq->canceling   ublk_queue_rq()
#1        fetched, idle                  counted      cmd      -         false            dispatch to cmd       OK
#2        canceled                       counted      NULL     set       true             abort the rq          OK
#3        canceled, ->canceling lost     counted      NULL     set       false            ublk_queue_cmd(NULL)  OOPS
          after last close of ublkcN     reset        NULL     cleared   -                needs a new FETCH     OK

#3 how ->canceling gets lost
   route 1   STOP_DEV before START_DEV:     cancels commands, never sets ->canceling
   route 2   partial FETCH, task exits:     the last FETCH of the queue clears ->canceling
   route 3   recovery, ready queue exits:   ublk_start_cancel() skips marking the queue

#4 fix      ->canceling stays set while the queue has a CANCELED io     (patches 1, 2, 7, 8)
            START_DEV / END_USER_RECOVERY → -ENODEV                     (patch 9, RFC)
```

1. **#1** A FETCH counts the slot as ready. When all slots are ready,
   START_DEV adds the disk.
2. **#2** A cancel takes the command away. The count stays the same, and
   `->canceling` protects the slot.
3. **#3** Three paths clear or skip `->canceling`, but the count stays
   full, so the device goes live over dead slots.
4. **#4** Make the ready transition look at CANCELED, and make every
   cancel mark the queues first.

```
#1–#3   3.2 report → 3.3 analysis         #4   3.4 fix → 3.5 validation → 3.6 review
sibling  3.7 QUIESCE_DEV cancels too little, or the wrong round
race     3.8 STOP_DEV's cancel runs outside ub->mutex
```

## 3.2 Report

The crash is in `ublk_queue_cmd()` (`:2085`):

```c
	struct io_uring_cmd *cmd = ubq->ios[rq->tag].cmd;	/* NULL after a cancel */
	struct ublk_uring_cmd_pdu *pdu = ublk_get_uring_cmd_pdu(cmd);

	pdu->req = rq;						/* oops */
	io_uring_cmd_complete_in_task(cmd, ublk_cmd_tw_cb);
```

- Before `f7700a4415af` ("ublk: fix use-after-free in ublk_cancel_cmd()"),
  `io->cmd` was not cleared, so the same path used a **freed** io_uring
  request.
- `1133b93fc7f6` ("ublk: set canceling flag even when disk is not
  allocated") fixed one route: io_uring exit before the first start.
  The three routes below were still open.
- One small io_uring reproducer per route; each one oopses on for-next.
  They are not attached to the posting.

## 3.3 Analysis

From the symptom down to the cause:

```
ublk_queue_cmd() uses io->cmd == NULL                                  (:2087)
 └─ why?   __ublk_queue_rq_common(): ubq->canceling is false           (:2193)
 └─ who set io->cmd = NULL?
           ublk_cancel_cmd(): sets CANCELED, io->cmd = NULL, completes  (:2794)
           nr_io_ready is not decremented; ACTIVE stays set
 └─ why can the disk go live?
           START_DEV / END_USER_RECOVERY only wait for the count        (:4536, :5136)
           → count is full, canceled or not
 └─ why is ->canceling false?   route 1, 2 or 3 below
```

**Why it usually works:** a server usually exits as a whole. The last close
of `/dev/ublkcN` runs `ublk_reset_ch_dev()` (`:2405`), which resets the
count and every io. A new server must FETCH again. The bug needs a cancel
**while the char device stays open**, or a cancel with no close at all.

### Route 1: STOP_DEV on a ready device, then START_DEV

```
 server                   STOP_DEV  (ublk_stop_dev, :3009)              START_DEV
 FETCH all tags
 → ready, no disk yet
                          lock ub->mutex
                          ublk_stop_dev_unlocked(): state DEAD → return (:2999)
                          unlock ub->mutex
                          ublk_cancel_dev(): all io->cmd = NULL         (:3015)
                          ->canceling is never set
                                                                        wait ready: passes (:4536)
                                                                        add_disk() (:4584)
                                                                        partition scan read → OOPS
```

- `ublk_cancel_dev()` runs without `ub->mutex` since `85248d670b71`
  ("ublk: move ublk_cancel_dev() out of ub->mutex").
- START_DEV or FETCH can also run while STOP_DEV is still canceling: see
  §3.8.

### Route 2: partial FETCH, the task exits, another task finishes the queue

A and B are two server threads. They share one open file of `/dev/ublkcN`,
so when A exits, the file is not released.

```
 task A (tags 0-3)          task B (tags 4-7)        queue 0
 FETCH 0-3                                           nr_io_ready 4/8
 exits → cancel_fn
   ublk_start_cancel()                               ->canceling = true
   ublk_cancel_cmd() 0-3                             cmd[0-3] = NULL, still counted
                            FETCH 4-7                nr_io_ready 8/8 → queue ready
                            ublk_queue_reset_io_flags()
                                                     ->canceling = false     ✗ (:3030)
 START_DEV (first start) or END_USER_RECOVERY (disk attached) → rq on tag 0 → OOPS
```

- `ublk_queue_reset_io_flags()` clears `->canceling` and does not check
  for CANCELED ios.
- A second race hides the flag even when a check exists. `__ublk_fetch()`
  publishes `io->cmd` (`:3282`); later, `ublk_mark_io_ready()` →
  `ublk_reset_io_flags()` (`:3047`) clears CANCELED. A control path cancel
  between the two sets CANCELED, and then the flag is lost. This is not
  the race that `f7700a4415af` fixed; that one was cancel vs.
  `ublk_reset_ch_dev()`.

### Route 3: recovery, a queue is ready and its task exits early

`ub->canceling` means "every queue is marked". Since `3f3850785594`, a queue
clears its own flag when it becomes ready, but `ub->canceling` is cleared
only when **all** queues are ready (`:3068`). So the meaning is wrong
during this window:

```
 recovery, new server                  ub->canceling   q0->canceling
 q0 ready                              true            false
 q0 task exits → cancel_fn
   ublk_start_cancel(): ub->canceling
     is true → goto out (:2738)        true            false     ✗ q0 not marked
   ublk_cancel_cmd(): q0 cmd = NULL
 next rq on q0: a new one, or a requeued one that
 END_USER_RECOVERY kicks (:5158)                       false     → OOPS
```

There is a second window in the same path. `ublk_uring_cmd_cancel_fn()`
drops `cancel_mutex` after it marks the queues and before it cancels the
command:

```
 cancel_fn                           last FETCH of the queue
 ublk_start_cancel(): queues marked
   cancel_mutex dropped
                                     ublk_mark_io_ready(): ready, no CANCELED io
                                       ->canceling = false
 ublk_cancel_cmd(): io->cmd = NULL   → same OOPS
```

## 3.4 Fix

The invariant: **a slot that counts as ready either has its command, or its
queue is canceling.** Each patch makes one path respect it.

| patch | change | route |
|---|---|---|
| 1 | at the ready transition, keep `->canceling` if any io is CANCELED (batch: if `->force_abort` is set); clear CANCELED and publish `io->cmd` in one `cancel_lock` section | 2 |
| 2 | clear `ub->canceling` together with the queue flag, so a later cancel marks and quiesces again | 3 |
| 3, 4 | switch `io->cmd`/`io->req` (one union) under `io->lock` in all commit paths; cancel reads under `io->lock` | prep |
| 5 | a cancel that comes before `io_uring_cmd_mark_cancelable()` sets `UBLK_IO_FLAG_CANCEL_DEFERRED`; the issuer completes the command later | prep |
| 6 | split `ublk_claim_cmd()` (take the cmd) out of `ublk_cancel_cmd()` (complete it) | prep |
| 7 | cancel_fn marks the queues and claims the cmd in one `cancel_mutex` hold | 3 |
| 8 | STOP_DEV marks the queues and claims the cmds **under `ub->mutex`**, completes them after unlock | 1 |
| 9 | START_DEV / END_USER_RECOVERY return `-ENODEV` if a queue is canceling or has a canceled cmd | behaviour change |

Why patch 8 must claim under `ub->mutex`: START_DEV needs `ub->mutex` before
it can add a disk. So a queue that becomes ready later sees the CANCELED
ios and stays canceling. Setting `->canceling` alone is not enough: the
last FETCH of the round can still come first and clear it.

Why patch 9: with 1–8, the device no longer crashes, but START_DEV still
brings up a disk on which every request fails:

```
 plain device                      every rq → -EIO
 USER_RECOVERY, no FAIL_IO         every rq requeued, never kicked
                                   → partition scan hangs, holds disk->open_mutex
                                   → every open() of the disk hangs behind it
```

The canceled commands can never be fetched again: FETCH gets `-EBUSY`
(device ready) or `-EINVAL` (io still ACTIVE). Failing early is clearer. Patches 1–8 can go in without 9.

## 3.5 Validation

*From the cover letter; I did not run it.*

| test | for-next | + series |
|---|---|---|
| one reproducer per route | OOPS | `-ENODEV` or pass |
| server exit + restart, full USER_RECOVERY cycle (controls) | not given | pass |
| ublk selftests | not given | pass |
| ADD_DEV vs STOP_DEV / DEL_DEV race under fio, every commit path incl. `UBLK_F_BATCH_IO` | not given | pass |

## 3.6 Review and open issues

| from | point | answer |
|---|---|---|
| Caleb | patch 1 clears `->force_abort` again; `8a14be55bdc6` ("ublk: clear force_abort in ublk_queue_reset_io_flags()") does it already | patch 1 reads the flag **before** that clear, so an old quiesce would keep the new queue canceling. v2 moves the clear to the release work instead of adding a second one |
| Caleb | the fetch-side lock duplicates `f7700a4415af` | different race: that one is cancel vs. reset; this one is cancel vs. fetch |
| Caleb | patch 3 takes a spinlock on **every** COMMIT_AND_FETCH; can the `ublk_cancel_dev()` callers wait for tags to go idle instead? | no answer yet: **the main open question** |
| Randy | doc wording in patch 9 | — |

Not fixed by this series (from the cover letter):

- **QUIESCE_DEV** can hang, and can cancel a new server's commands:
  see §3.7.
- `ublk_batch_attach()` publishes a fetch cmd before io_uring marks it
  cancelable. A separate fix is coming.

## 3.7 QUIESCE_DEV: cancels too little, or the wrong round

*From the same cover letter; not fixed by the series. Code reading at
`fe2ec83746e5`, not reproduced.*

QUIESCE_DEV must cancel all commands of the current server, so that the
server can exit. It does one pass:

```
ublk_ctrl_quiesce_dev()                                  (:5266)
  QUIESCED / FAIL_IO: ret = 0, jump to the cancel        (:5285)
  mark the queues canceling
  wait until each queue has one idle io                  (:5223)
  ublk_cancel_dev(): one pass, no lock                   (:5306)
```

### 3.7.1 Too little: the server never exits

```
 io during the pass       pass       later
 idle                     canceled   ok
 busy (server has a req)  skipped    COMMIT_AND_FETCH arms a new cmd  (:3491)
                                     → no request and no cancel reach it
                                     → server waits forever, device stays LIVE
```

It needs I/O during the pass. Josef, under fio: 2% of quiesces hang on
for-next, 4% with his series.

### 3.7.2 The wrong round: the new server's commands are canceled

```
                      old round                   new round
 resent QUIESCE_DEV   server gone, QUIESCED       new server FETCHes all tags
                                                  QUIESCE_DEV returns 0,
                                                  but still cancels them
 stalled QUIESCE_DEV  pass stops at tag T ...     ... wakes up, takes T's new cmd
 both                                             END_USER_RECOVERY → oops (§3.3)
```

### 3.7.3 Cause and fix

```
 QUIESCE_DEV means     cancel THIS server's commands
 ublk_cancel_dev()     cancel whatever is active NOW
```

| problem | fix idea | status |
|---|---|---|
| too little | keep canceling until the old server has no command left | late COMMIT: closed by `b79225a8965f`; two more cases: §7 |
| resent | don't cancel when QUIESCE_DEV returns early | open; the alternative fix turns the oops into `-ENODEV` |
| stalled | check and take under `cancel_mutex`, which a reset needs | closed by the alternative fix |

A second pass can't fix it. Only the round, reset by `ublk_reset_ch_dev()`,
tells an old command from a new one.

## 3.8 STOP_DEV's cancel runs outside ub->mutex

*Code reading at `fe2ec83746e5`; the sequential case is route 1 (§3.3) and
is reproduced, the concurrent cases are not.*

`ublk_stop_dev()` drops the mutex before it cancels:

```
ublk_stop_dev()                                            (:3009)
  lock ub->mutex
  ublk_stop_dev_unlocked()     never started: state DEAD, does nothing
  unlock ub->mutex                                         (:3013)
  ── window W: START_DEV and FETCH can take ub->mutex ──
  cancel_work_sync(partition scan)                         (:3014)
  ublk_cancel_dev()            no lock, marks nothing      (:3015)
    per io, ublk_cancel_cmd():                             (:2763)
      (a) ACTIVE?              unlocked read               (:2772)
      (b) request started?     skip if yes                 (:2786)
      (c) take io->cmd         under cancel_lock           (:2789)
      (d) io_uring_cmd_done(ABORT)
```

Check (b) is only safe if no request can start after it. That holds only
when the queue is quiesced and `->canceling` is set *before* (b), as the
io_uring cancel callback does. STOP_DEV never sets it.

### 3.8.1 START_DEV in the window

```
 STOP_DEV (cancel pass)          START_DEV                    request R on tag T
 unlock ub->mutex
                                 lock ub->mutex, all ready
                                 add_disk(): LIVE
 T: (a) ACTIVE, (b) not started
                                                              queue_rq: canceling false
                                                              ublk_queue_cmd(io->cmd)
                                                              → task work queued on cmd
 T: (c) take cmd, (d) done(ABORT)                             task work runs on the
                                                              same, completed cmd:
                                                              completed twice (:2776)
 ── or R comes after (c) ──                                   ublk_queue_cmd(NULL) → oops
```

### 3.8.2 FETCH in the window

```
 STOP_DEV (cancel pass)          server
 unlock ub->mutex
                                 FETCH tag T (ub->mutex)
 T: taken, nothing marked
                                 queues ready → START_DEV → oops, as route 1
```

If the fetching server is a new one, STOP_DEV also cancels a command it was
never meant to stop.

### 3.8.3 FETCH: published before it is cancelable

FETCH makes its command visible in `io->cmd` first, and puts it on
io_uring's cancelable list only later, after `ub->mutex` is dropped:

```
 FETCH (server)                               STOP_DEV cancel pass
 lock ub->mutex                         (:3303)
   __ublk_fetch(): io->cmd = C, ACTIVE  (:3282)
   ublk_mark_io_ready()
 unlock ub->mutex                       (:3311)
                                              T: ACTIVE, take C
                                              io_uring_cmd_done(C)   C completed
 ublk_prep_cancel(C)                    (:3419)
   io_uring_cmd_mark_cancelable(C)            → a completed request is added to
                                                the ring's cancelable list
```

- A later io_uring cancel walks that list and calls into ublk with a request
  that is already freed: use after free.
- `io_uring_cmd_done()` removes a command from the list
  (`io_uring/uring_cmd.c:160`), so the order "marked, then done" is safe.
  Only "done, then marked" is broken.
- `ub->mutex` can't close it: FETCH has dropped the mutex before the window
  opens.

COMMIT_AND_FETCH does the same on a live device: `io->cmd = C` at `:3463`,
`ublk_prep_cancel()` at `:3491`. After `del_gendisk()` a commit that just
re-armed its command can have it completed by STOP_DEV's pass in between.
QUIESCE_DEV's pass has the same window.

**Fix direction, no lock in the fast path:** mark the command cancelable
*before* it is published.

```
 today                           reordered
 publish io->cmd = C             ublk_prep_cancel(C)    on the list
 ...  ← window                   publish io->cmd = C
 ublk_prep_cancel(C)             any pass that sees ACTIVE can done(C)
```

- FETCH marks before it takes `ub->mutex`. Marking under the mutex would
  take `uring_lock` for a FETCH from io-wq: `ub->mutex → uring_lock`, the
  old AB-BA.
- COMMIT_AND_FETCH makes the same call as today, only earlier, so the fast
  path costs nothing more.
- An error after the mark must complete through `io_uring_cmd_done()` and
  return `-EIOCBQUEUED`. A plain error return leaves the command on the list
  (`io_uring/uring_cmd.c:282`).
- The io_uring cancel callback may now see a command that is not published
  yet (only when it was issued from io-wq). Return instead of
  `WARN_ON_ONCE(io->cmd != cmd)`; io_uring retries the cancel.

Josef's patch 5 fixes the same window with `io->lock`, which needs his
patches 3–4: a spinlock on every COMMIT_AND_FETCH.

### 3.8.4 The partition scan in the window

*From Josef's patch 8.*

```
 STOP_DEV                        START_DEV
 unlock ub->mutex
                                 set GD_SUPPRESS_PART_SCAN, add_disk()
                                 schedule_work(partition scan)        (:4598)
                                 (trusted server, auto scan on)
 cancel_work_sync(scan)  ← cancels the NEW disk's scan               (:3014)
                                 the scan work is the only one that clears
                                 GD_SUPPRESS_PART_SCAN (:2444)
                                 → the new disk never shows its partitions
```

No crash, but a lost scan. Josef moves `cancel_work_sync()` before the
unlock.

### 3.8.5 What each fix does

| fix | sequential | START in W | FETCH in W |
|---|---|---|---|
| mark the round in `ublk_stop_dev()` before the unlock | ok | ok | ok, but also marks a device where nothing was fetched: a later new server can't start it |
| mark in `ublk_cancel_cmd()` after (b), before (c) | ok | **not closed**: R can start between (b) and the quiesce inside the mark | marks, but still cancels a new server's command |
| claim under `ub->mutex`, complete after the unlock (Josef's patch 8) | ok | ok: START waits for the mutex, then sees the mark | ok: a later FETCH is not claimed |

The partition scan (§3.8.4) needs its own one-line move in every case, and
the cancelable window (§3.8.3) its own reorder: none of these fixes closes
it.

The last one keeps the claim inside the mutex that START_DEV and FETCH need:

```
lock ub->mutex
  ublk_stop_dev_unlocked()
  cancel_work_sync(partition scan)
  claim every idle ACTIVE io: set CANCELED, keep io->cmd    (cancel_lock)
  claimed anything → mark the round
unlock ub->mutex
complete the claimed ios: io->cmd = NULL, io_uring_cmd_done(ABORT)
```

- Completing after the unlock is needed: `io_uring_cmd_done()` may take
  the ring's `uring_lock`, and FETCH holds `uring_lock` before `ub->mutex`.
  That is why `85248d670b71` moved the cancel out of the mutex.
- CANCELED already means "someone owns this command": the io_uring cancel
  callback skips it, and a reset can't run before the commands are done.

### 3.8.6 The fix: count under the mutex, complete exactly that many

*Patches `fd25fc8ae457`, `4a4c74742213`, `4bfd622129a1` (branch
`ublk-stop-cancel-mutex`).*
**A** = the server attached when STOP_DEV runs. **B** = a new server that
opens the device after A's release.

```
ublk_stop_dev()
lock stop_mutex                     one STOP_DEV / TRY_STOP_DEV / DEL_DEV at a time
lock ub->mutex                      FETCH, PREP, START_DEV wait
  ublk_stop_dev_unlocked()          disk gone: no request holds a command
  cancel_work_sync(scan)            §3.8.4
  lock cancel_mutex                 cancel callbacks wait
    per queue: stop_nr = pending    per io: ACTIVE && !CANCELED
                                    batch: linked fcmds except the active one,
                                           and set force_abort
    N > 0: set STOPPING, stop_canceling
  unlock cancel_mutex
unlock ub->mutex
N > 0:
  wake a waiting START_DEV
  per queue: complete stop_nr cmds  io_uring_cmd_done(ABORT), may take uring_lock
  stop_canceling = false
unlock stop_mutex
```

| state | checked by | effect | cleared by |
|---|---|---|---|
| `STOPPING` | FETCH, PREP, START_DEV | ABORT / `-EBUSY` | reset in A's release |
| `stop_canceling` | both cancel callbacks, under `cancel_mutex` | leave the command to STOP_DEV | STOP_DEV, after its pass |
| `stop_nr` | STOP_DEV | complete exactly this many | next STOP_DEV |
| `stop_mutex` | `ublk_stop_dev()` | one at a time | — |

**Why A's commands pin the device.** Only STOP_DEV can complete a counted
command (QUIESCE_DEV aside, §3.7), so `/dev/ublkcN` stays open until the
last one:

```
STOP_DEV completes  cmd 1 ... cmd N      then only clears stop_canceling
A's release                         ──▶  reset clears STOPPING
B opens, fetches                         ──▶  never touched by this STOP_DEV
```

**Why an exact count, not a walk.** `ublk_cancel_dev()` takes every
ACTIVE io and can't tell A from B:

```
walk: completes A's last cmd ─▶ A released ─▶ B fetches tag k
      ...reaches tag k          ─▶ takes B's cmd: NULL io->cmd, queue not canceling
```

**Why `stop_canceling` ends with the pass, not at release.** A batch fetch
command that was active during the count is not counted. After the pass,
A's cancel callback takes it. A skip until release would leave nobody to
complete it, and A's exit would spin forever.

**Why `stop_mutex`.** Two STOP_DEVs share `stop_nr`. The first could resume
after A's release and use the second one's budget. Lock order:
`stop_mutex → ub->mutex → cancel_mutex`. `stop_mutex → uring_lock` is fine:
these control commands get `-EAGAIN` under `IO_URING_F_NONBLOCK` and run
from io-wq, never under `uring_lock`.

What the cases from §3.8.1–§3.8.4 do now:

| case | result |
|---|---|
| STOP_DEV, then START_DEV (route 1) | `-EBUSY` until A is gone |
| START_DEV in W | waits for `ub->mutex`, then `-EBUSY` |
| FETCH in W | `UBLK_IO_RES_ABORT` while STOPPING |
| nothing fetched yet | nothing canceled: the server can still fetch and start |
| B after A's release | not touched |
| partition scan | canceled under `ub->mutex`, before START_DEV can run |

Compared with the claim (§3.8.5, last row): both pin A's commands. The
count marks nothing per command and needs no claimed list for batch; in
exchange, the cancel callbacks check `stop_canceling` under `cancel_mutex`.

Validation: `generic_18` (9 modes) passes on KASAN and lockdep kernels, with
no splat. One full-suite run hung once in `generic_18`; that is still being
investigated.

## 3.9 Takeaways

- **Two facts need one invariant.** "The slot is counted as ready" and "the
  slot has a command" are stored separately. A cancel breaks the second but
  not the first, and one flag (`->canceling`) must cover the gap. Every path
  that clears the flag must check the gap first.
- **A summary flag breaks when a per-item flag starts to change alone.**
  `ub->canceling` meant "all queues marked". `3f3850785594` let a queue
  clear its own flag, and the summary became false without anybody
  noticing.
- **Claim under the lock that the other side needs.** STOP_DEV canceled
  after dropping `ub->mutex`, which START_DEV takes. Claiming under that
  mutex gives the order for free.
- **The fix has a hot-path cost.** Taking `io->lock` on every commit is the
  price of cancels from the control path while the server is still
  committing. Whether that is acceptable decides v2.
- **A cancel must belong to one round.** Take commands under the lock that
  a reset needs, or a late cancel hits the next server.
- **"Is the request started?" is only a check if nothing can start
  after it.** Quiesce and set `->canceling` first, or take the commands
  under the lock that starting the device needs.

# 4. ublk: a control command queued on io-wq hangs the exit of the task that issued it

| | |
|---|---|
| Report | [\[PATCH\] ublk: return from ublk_wait_dev_ready_and_lock() on group exit](https://lore.kernel.org/linux-block/20260930042335.16199-1-zcgao@amazon.com/), Nathan Gao, 2026-09-30, found by `test_generic_17.sh` hanging in a few percent of runs |
| Affects | v6.2+, `fa8e442e832a` ("ublk: honor IO_URING_F_NONBLOCK for handling control command") |
| Component | ublk ↔ io-wq ↔ signals: `drivers/block/ublk_drv.c`, `io_uring/io-wq.c`, `io_uring/cancel.c`, `kernel/signal.c` |
| Fix | stable: fail the sleeping control commands with `-EINTR` once the issuing task's thread group is exiting (Nathan's check, extended to DEL_DEV, QUIESCE_DEV and exec). v7.4: `044e5f30b3e0` ("io_uring/cancel: cancel and wait for all requests on process exit") cancels the queued command before io-wq is drained |
| Status | v1 posted; review reply drafted (DEL_DEV, exec, wording); v7.4 covered on the io_uring side; stable patch waits for v2 |
| Code base | `3e11e07a196c` (v7.3-rc2+96: for-7.4/block + 12 ublk patches); all `file:line` refer to it, `ublk_drv.c` when no file is given |

## 4.1 The story in one view

A sleeping control command runs on an io-wq worker **of the task that
issued it**. If that task exits while the command is still queued, the
worker consumes its SIGKILL first and runs the command afterwards. The
command waits for a server that never comes, and the exit waits for the
worker. The task is left in D state, unkillable.

```
 issuing task (control)                     io-wq worker, idle                        ublk
#1 START_DEV → -EAGAIN (NONBLOCK) → queued    woken, not running yet
#2 raise(SIGKILL) → do_exit()
     io_uring_files_cancel()
       cancels io_uring-file requests only
       io_wq_exit_start(): EXIT
       io_wq_put_and_exit(): wait ────────┐
                                          │   signal_pending → get_signal()
#3                                        │     dequeues SIGKILL; PF_USER_WORKER: return
                                          │   EXIT and queue not empty → drain
#4                                        │     START_DEV is bound work: not canceled
                                          │     ublk_wait_dev_ready_and_lock()
                                          │       nothing pending → sleeps forever        waits for FETCH:
    D state, forever ◄────────────────────┘                                              server gone, or is this task
#5 stable: the wait checks SIGNAL_GROUP_EXIT → -EINTR
   v7.4:   a group exit cancels every request of the task before the wait
```

1. **#1** ublk defers every sleeping control command to io-wq (`:5928`).
2. **#2** `do_exit()` cancels only requests on io_uring files, then waits
   for the workers (`cancel.c:603`, `io-wq.c:1403`).
3. **#3** The worker dequeues the SIGKILL and returns instead of dying
   (`signal.c:3033`), then drains the queue (`io-wq.c:751`).
4. **#4** The drain cancels only unbound work (`io-wq.c:654`); uring_cmd
   is bound. START_DEV runs with no signal pending and waits forever.
5. **#5** End the wait from the group exit state, which outlives the
   signal; or cancel the command before io-wq is drained.

```
#1–#4   4.2 report → 4.3 analysis      #5   4.4 fix → 4.5 validation
side    4.6 can STOP_DEV from another task end the wait?   4.7 io-wq: bound vs unbound, why exit drains
```

## 4.2 Report

The warning is io-wq giving up on waiting, with the exiting task's own
trace (`io-wq.c:1378`):

```
WARNING: io_uring/io-wq.c:1373 at io_wq_put_and_exit+0x10f/0x2d0, CPU#5: kublk/215924
 io_uring_clean_tctx+0x85/0xb0
 io_uring_cancel_generic+0x171/0x340
 do_exit+0xb7/0x470
 do_group_exit+0x2c/0x80
 get_signal+0x8f8/0x940
```

`test_generic_17.sh` recovers a device with `--die_during_fetch`: kublk's
daemon issues END_USER_RECOVERY from its main thread, and the fault_inject
target calls `raise(SIGKILL)` from a queue thread at tag 1. So in that
test the issuing task and the server are the same process, and both die
at once. That is a kublk layout, not the model: the ublk tool and ublksrv
issue control commands from a separate process.

**Reproducer** [`ublk-ctrl-exit-hang.c`]({{ site.baseurl }}/code/block/ublk-ctrl-exit-hang.c)
([runner]({{ site.baseurl }}/code/block/ublk-ctrl-exit-hang-run.sh)) needs
no server. The control task pins itself and its io-wq worker to one CPU,
runs SCHED_FIFO, queues START_DEV and dies at once. The worker cannot run
before the task sleeps in `io_wq_put_and_exit()`, so the window is hit
every time:

```
iter 0: pid 361 stuck in exit after SIGKILL
  361 iowq_drain_hang   wchan=io_wq_put_and_exit     ← do_exit ← do_group_exit ← get_signal
  362 iou-wrk-361       wchan=ublk_wait_dev_ready_and_lock
      ublk_ctrl_start_dev ← ublk_ctrl_uring_cmd ← io_uring_cmd ← io_wq_submit_work
      ← io_worker_handle_work ← io_wq_worker
```

Modes: `raise` (tgkill), `exit` (exit_group), `kill` (kill(pid)), `del`
(DEL_DEV instead of START_DEV), `open` (START_DEV with `/dev/ublkcN` held
open, like kublk). A hung run is followed by a STOP_DEV / DEL_DEV rescue
attempt from another task (§4.6).

## 4.3 Analysis

From the symptom down to the cause:

```
exiting task stuck in io_wq_put_and_exit()                                  (io-wq.c:1403)
 └─ why?   a worker never finishes: it sleeps in ublk_wait_dev_ready_and_lock()   (:4551)
 └─ why doesn't the wait return?   signal_pending() is false
      ├─ the worker's get_signal() dequeued SIGKILL and returned             (io-wq.c:740, signal.c:3033)
      └─ TIF_NOTIFY_SIGNAL was cleared by io_run_task_work() before the work (io-wq.c:590)
 └─ why does the worker run the command at all?
      ├─ after the signal, EXIT + queued work → drain                        (io-wq.c:751)
      ├─ the drain cancels only IO_WQ_WORK_UNBOUND                           (io-wq.c:654)
      └─ URING_CMD has no unbound_nonreg_file → bound                        (opdef.c:417, io_uring.c:388)
 └─ why didn't do_exit() cancel it first?
      └─ io_uring_cancel_generic(false) stops at tctx_inflight(tracked)      (cancel.c:603)
         tracked = REQ_F_INFLIGHT = requests on io_uring files only          (cancel.c:404)
 └─ why can't the server end the wait?
      └─ it is dead, or it is this process: its /dev/ublkcN closes in
         exit_files(), after the io-wq wait                                  (exit.c:948, exit.c:1003)
```

**Which commands sleep.** `ublk_ctrl_uring_cmd_may_sleep()` (`:5903`)
returns `-EAGAIN` under `IO_URING_F_NONBLOCK` for everything but the
GET_* commands (`:5928`), so io_uring queues them to io-wq. Three of them
wait for the server:

| command | waits in | for |
|---|---|---|
| START_DEV, END_USER_RECOVERY | `ublk_wait_dev_ready_and_lock()` (`:4551`) | every queue fetched |
| DEL_DEV | `wait_event_interruptible(ublk_idr_wq, …)` (`:5057`) | the device freed, i.e. `/dev/ublkcN` closed |
| QUIESCE_DEV | `msleep()` loop (`:5385`) | idle io, bounded by a user timeout |

**Why it usually works: which pending set the SIGKILL lands in.**

```
 how the task dies         where SIGKILL goes                                     after the worker's get_signal()
 kill(pid, SIGKILL)        signal->shared_pending (process-directed)             still pending for every thread → wait returns -EINTR
                                                                      (signal.c:1036)
 tgkill / raise()          complete_signal(): one copy per thread, t->pending    dequeued once → nothing left
                                                                      (signal.c:1002)
 exit_group()              zap_other_threads(): same, per thread                 (signal.c:1343)
 exec()                    de_thread() → zap_other_threads(), before
                           io_uring_task_cancel()                                (exec.c:1152, :1160)
```

`kill -9` from a shell does not hang. A thread that calls `raise()`, a
process that calls `exit()`, and an `exec()` do. The second condition is
timing: the worker must be idle, so it takes the signal path instead of
finishing a command with SIGKILL still pending, and it must run after the
task has entered `io_wq_put_and_exit()`.

## 4.4 Fix

The group exit state outlives the signal: `SIGNAL_GROUP_EXIT` is set before
SIGKILL is sent to each thread (`signal.c:997`, `exit.c:1145`) and never
cleared, and `group_exec_task` is set while exec kills the other threads
(`exec.c:944`). Check it before each wait:

```c
static bool ublk_ctrl_task_exiting(void)
{
	struct signal_struct *sig = current->signal;

	return (READ_ONCE(sig->flags) & SIGNAL_GROUP_EXIT) ||
		READ_ONCE(sig->group_exec_task);
}

static int ublk_wait_dev_ready_and_lock(struct ublk_device *ub)
{
	while (true) {
		/* nobody is waiting for the result any more */
		if (ublk_ctrl_task_exiting())
			return -EINTR;
		if (wait_var_event_interruptible(&ub->nr_queue_ready,
						 ublk_dev_ready_or_stopping(ub)))
			return -EINTR;
		...
```

The same check guards the DEL_DEV wait and the QUIESCE_DEV loop. Nathan's
v1 has the START_DEV site only, without `group_exec_task`.

**Why it is safe.** A worker dequeues a signal only between two work items
(`io-wq.c:740`), never inside one. If the group exit starts after the
check, the worker has SIGKILL pending for the rest of the command, and
every interruptible or killable wait in it returns as before. A plain
`exit_group()` with START_DEV in flight now fails the command with
`-EINTR` instead of hanging: nobody will read the result anyway.

**Alternatives.**

| alternative | why not |
|---|---|
| mark `IORING_OP_URING_CMD` `unbound_nonreg_file` so the drain cancels it | nvme passthrough on `/dev/ngXnY` is short, bound work by nature; unbound also lifts the per-CPU worker cap for it |
| cancel bound work in the drain after a fatal signal | changes io-wq for every bound user (file reads at exit) |
| re-arm `TIF_NOTIFY_SIGNAL` before the drain | `io_run_task_work()` clears it before each work item (`io-wq.c:590`) |
| `044e5f30b3e0` ("io_uring/cancel: cancel and wait for all requests on process exit") | right layer: on `SIGNAL_GROUP_EXIT` the exit passes `IO_CANCEL_ALL`, `io_wq_cancel_cb()` cancels the queued command or notifies a running one, and the exit waits for inflight to drain. v7.4 behaviour, not a stable fix. Exec is still open: `de_thread()` runs before `io_uring_task_cancel()` |

So for v7.4 the ublk check is belt and braces; for stable it is the fix.

## 4.5 Validation

All on `3e11e07a196c`, 3 runs per mode, 1 vCPU pinned; the ublk patch is
`ublk-ctrl-group-exit`, the io_uring one is `block/for-7.4/io_uring` merged
onto the base with no ublk change.

| kernel | START_DEV raise | exit_group | kill(pid) | DEL_DEV raise | `test_generic_17.sh` × 40 |
|---|---|---|---|---|---|
| stock | 3/3 hung | 3/3 hung | clean | 3/3 hung | hung at run 25 |
| + ublk check | clean | clean | clean | clean | clean; `run_generic` all pass |
| + for-7.4/io_uring | clean | clean | clean | clean | clean |

Nathan, on v7.3-rc5: unpatched hangs within 3–45 iterations, patched 150
clean.

## 4.6 Can STOP_DEV from another task end the wait?

The 12 ublk patches on the base (§3) make `ublk_wait_dev_ready_and_lock()`
also wake on `UB_STATE_STOPPING`. That is not a fix, but it changes what
an operator can do with a stuck task:

```
 stuck task holds /dev/ublkcN (kublk layout)     stuck task holds only /dev/ublk-control
 STOP_DEV from another task:                    STOP_DEV: "no server: nothing to cancel"   (:3082)
   sets STOPPING, wake_up_var()       (:3076, :3087)     nobody is woken
   START_DEV wakes → -EBUSY → exit continues    DEL_DEV from outside: blocks on the ref
   3/3 hung, 3/3 rescued                          START_DEV holds → 3/3 hung, 0 rescued
```

`test_generic_17.sh` gets no help from it: the test waits for the
foreground recover process to exit before it would issue DEL_DEV.

## 4.7 io-wq: bound vs unbound, and why exit drains the queue

Two questions the story raises: what "bound" means, and why SIGKILL does
not make io-wq drop its queue.

**Bound and unbound** are the two lifetimes io-wq knows, from
`c5def4ab8494` ("io-wq: add support for bounded vs unbunded work"):

```
                  bound                                        unbound
 meaning          completes in finite time on its own          may never complete on its own
 typical          read/write on a regular file or bdev         socket send/recv, accept, connect, poll, pipe read
 workers          IO_WQ_ACCT_BOUND, max min(sq_entries, 4×cpus)  IO_WQ_ACCT_UNBOUND, max RLIMIT_NPROC
                  (tctx.c:41, io-wq.c:1279)                    (io-wq.c:1280)
 queue            one list per account, so unbound work can't starve bound work      (f95dc207b93d)
 at exit          runs to completion                           canceled, -ECANCELED            (io-wq.c:654)
```

The class is decided per request in `io_prep_async_work()`
(`io_uring.c:361`), by the file first and the opcode second:

```
 regular file or block device                    → bound, always
 anything else: char device, socket, pipe, none  → unbound only if the opcode has unbound_nonreg_file
    with the flag     READ*, WRITE*, SEND*, RECV*, ACCEPT, CONNECT, POLL_ADD, SPLICE, TEE, EPOLL_CTL
    without it        URING_CMD, FSYNC, OPENAT*, STATX, ...   → bound on every file     (opdef.c:417)
```

So a uring_cmd on `/dev/ublk-control` is bound. The flag belongs to the
opcode, and uring_cmd was built for nvme passthrough, where bound is the
right answer: the device completes it.

**Why the queue is not dropped on SIGKILL.** Exit handles the two halves
of the queue differently:

```
 work arriving after exit started   io_wq_enqueue(): EXIT set → io_run_cancel() → -ECANCELED    (io-wq.c:1048)
 work already queued                the worker drains it: bound runs, unbound is canceled       (io-wq.c:751, :654)
```

The drain is deliberate. Until `c60eb049f4a1` ("io-wq: cancel unbounded
works on io-wq destroy") every queued item ran at exit; that commit
cancels the unbound half, because a pipe read had hung an exit exactly
like this one. The bound half still runs, on the assumption from
`c5def4ab8494` that it "will finish in a finite amount of time": the
storage completes it, nobody in userspace has to act, and canceling it
would throw away file I/O the application has already submitted. SIGKILL
does not change that. The worker reads the signal as "exit", and exits
after the drain.

The assumption holds for every bound opcode but one: a `->uring_cmd()`
that waits for userspace. Bound by opcode, unbounded by behaviour, and
that is the gap ublk fell through. `044e5f30b3e0` leaves io-wq's rule
alone and fixes the task side instead: on a group exit the task cancels
its own queued work through `io_wq_cancel_cb()` before the drain can see
it.

**Is it a regression of `c60eb049f4a1`?** No. That commit narrowed the
hang; the drain is as old as io-wq, and the class test it added was right
for every opcode that existed. The gap opened later:

```
 v5.5   771b53d033e8  ("io-wq: small threadpool implementation for io_uring")   workers run everything still queued at exit
 v5.5   c5def4ab8494  ("io-wq: add support for bounded vs unbunded work")        bound = finite on its own, unbound = may never finish
 v5.12  c60eb049f4a1  ("io-wq: cancel unbounded works on io-wq destroy")         exit cancels unbound, bound still runs   ← the proxy
 v5.19  ee692a21e9bf  ("fs,io_uring: add infrastructure for uring-cmd")          bound by opcode, may wait for userspace  ← the gap opens
 v6.2   fa8e442e832a  ("ublk: honor IO_URING_F_NONBLOCK for handling control command")   ublk's waits move onto io-wq   ← ublk steps in
```

Before `c60eb049f4a1` the same exit hung on unbound items too, so a
bisect never lands on it. `Fixes:` goes to `fa8e442e832a` for the ublk
patch, and would go to `ee692a21e9bf` for an io_uring-side one. The class
test itself is still the right rule for the drain: a bound item that can
block on userspace is a misclassified opcode or a driver sleeping where
io-wq assumed it would not, and neither is fixable inside the drain
without also canceling the file I/O the drain exists to finish.

## 4.8 Takeaways

- A control command belongs to the task that issued it: its io-wq, its
  signals, its exit. "The server dies" is the wrong frame unless the
  server is that task.
- io-wq runs bound work to completion at exit and cancels only unbound
  work. A bound work item that can sleep until userspace acts needs its
  own exit condition.
- A thread-directed SIGKILL is dequeued once per thread. After the worker
  took it, `fatal_signal_pending()` is false; the group exit flag is the
  state that remains.
- `kill -9` does not reproduce a hang that `raise()` or `exit()` does: the
  pending set differs, not the signal.

# 5. ublk: one device with a stuck filesystem blocks ADD_DEV and DEL_DEV of every other device

| | |
|---|---|
| Report | [\[PATCH 0/2\] ublk: don't let one stuck device block control of all ublk devices](https://lore.kernel.org/linux-block/20261105-ublk-del-gendisk-hang-v1-0-913a91a4314d@gmail.com/), Mark Korenberg, 2026-11-04, with a reproducer; hit with btrfs on a zoned ublk device whose writeback deadlocked |
| Affects | every ublk since `71f28f3136af` ("ublk_drv: add io_uring based userspace block driver", v6.0): DEL_DEV has always called `del_gendisk()` under the global `ublk_ctl_mutex`, and `del_gendisk()` has always synced the filesystem |
| Component | ublk control path, `drivers/block/ublk_drv.c` |
| Fix | patch 2: DEL_DEV takes no `ublk_ctl_mutex`; patch 1 makes that safe: a new device becomes findable by its id only after its char device is added |
| Status | v1 posted 2026-11-04; reviewed here, A/B verified in a VM; both patches correct, two remarks for the reply (§5.4) |
| Code base | `05441d697f7f` (v7.4-rc1-132); all `file:line` refer to it, `ublk_drv.c` when no file is given. The series is based on `c339f4010dea` and applies cleanly |

## 5.1 The story in one view

`ublk_ctl_mutex` is global, and DEL_DEV holds it while `del_gendisk()`
flushes the filesystem on the disk. A filesystem that cannot flush turns
one stuck device into a stuck ublk: no device can be added or deleted
until reboot.

```
 DEL_DEV 0  (fs on ublkb0 cannot write its log)        ADD_DEV 1  (any other device)
 ─────────────────────────────────────────────         ──────────────────────────────
#1 ublk_ctrl_del_dev()
     mutex_lock_killable(&ublk_ctl_mutex) ───────┐
     ublk_remove() → ublk_stop_dev()             │
       mutex_lock(&ub->mutex)                    │
#2     del_gendisk()                             │
         fs_bdev_mark_dead(surprise = false)     │
           sync_filesystem(): xlog_wait  D       │      #3 ublk_ctrl_add_dev()
           forever: the log device is suspended  │           mutex_lock_killable(&ublk_ctl_mutex)  D
                                                 │           every ADD_DEV / DEL_DEV queues here
 server of 0 dead instead: the release work      │
   runs the same del_gendisk() under ub->mutex,  │
   DEL_DEV sleeps on ub->mutex, mutex held ──────┘

#4 fix, patch 2   DEL_DEV takes no ublk_ctl_mutex: test_and_set_bit(UB_STATE_DELETED) picks the
                  one deleter, the unprivileged-device counter becomes atomic
#5 fix, patch 1   ADD_DEV reserves the id with a NULL idr entry and publishes the device only
                  after ublk_add_chdev() succeeded, so DEL_DEV can never find a half-built device
```

1. **#1** DEL_DEV holds `ublk_ctl_mutex` across `ublk_remove()`, which
   stops the disk (`:5028-5037`, `:4506`, `:3040`).
2. **#2** `del_gendisk()` is a graceful removal: it asks the filesystem to
   write back everything before the disk goes (`block/genhd.c:724`,
   `fs/super.c:1477`). If the filesystem is stuck, this never returns.
   ublk cannot help: the I/O it waits for is not ublk's.
3. **#3** The mutex has four users, all in ADD_DEV and DEL_DEV. So every
   ADD_DEV and DEL_DEV of every other device sleeps behind the stuck one.
   The sleep is killable, but the command never completes: no new ublk
   device until reboot. A dead server does not help: its release work
   runs the same `del_gendisk()` under `ub->mutex`, and DEL_DEV then
   sleeps on `ub->mutex` with `ublk_ctl_mutex` held.
4. **#4** DEL_DEV needs three things from the mutex: one deleter, a
   consistent `unprivileged_ublks_added`, and no ADD_DEV still building
   the device it found. The first two have lock-free replacements.
5. **#5** The third was never really given: ADD_DEV puts the device into
   the idr first and builds it afterwards, and DEL_DEV takes its reference
   before the mutex. Publishing the id last closes that, and lets DEL_DEV
   drop the mutex.

```
#1–#3   5.2 report → 5.3 analysis       #4–#5   5.4 fix → 5.5 validation
```

## 5.2 Report

Mark's reproducer, without btrfs or zoned: XFS on a ublk loop device, its
external log on dm-linear over null_blk, the log device suspended so the
next log write never completes. DEL_DEV is sent raw, as libublk does:
`kublk del` and `ublk del` send STOP_DEV first, which hangs the same way
but holds only `ub->mutex`.

```
  dmsetup suspend --nolockfs --noflush <log>
  write a file; syncfs                  # blocks, as expected
  kill -9 <ublk server>                 # optional
  DEL_DEV 0                             # directly, as libublk does
  ADD_DEV 1                             # null target
  dmsetup resume <log>                  # everything unwinds

           DEL_DEV 0                         ADD_DEV 1
  master   D, survives SIGKILL               hangs on ublk_ctl_mutex
  series   D, survives SIGKILL               ok
```

Reproduced on `05441d697f7f` with
[`ublk-del-dev-ctl-mutex.sh`]({{ site.baseurl }}/code/block/ublk-del-dev-ctl-mutex.sh)
([`ublk-del-dev.c`]({{ site.baseurl }}/code/block/ublk-del-dev.c) sends
the raw DEL_DEV). Both control commands run on io-wq workers of their
issuers (§4); `/proc/<tid>/stack` of the two workers, server alive:

```
DEL_DEV 0   iou-wrk  D  xlog_wait
  xlog_wait_on_iclog / xfs_fs_sync_fs / sync_filesystem
  fs_bdev_mark_dead / bdev_mark_dead / blk_report_disk_dead / __del_gendisk / del_gendisk
  ublk_stop_dev_unlocked / ublk_stop_dev / ublk_remove / ublk_ctrl_del_dev
  ublk_ctrl_uring_cmd / io_uring_cmd / ... / io_wq_worker

ADD_DEV 1   iou-wrk  D  ublk_ctrl_add_dev          ← mutex_lock_killable(&ublk_ctl_mutex)
  ublk_ctrl_add_dev / ublk_ctrl_uring_cmd / io_uring_cmd / ... / io_wq_worker
```

Server killed first (`kill` argument): the release work owns the flush and
DEL_DEV waits for the device lock, holding the global one (`sysrq-w`):

```
kworker/0:1   D  xlog_wait ... fs_bdev_mark_dead / __del_gendisk / del_gendisk
                 ublk_stop_dev_unlocked / ublk_ch_release_work_fn        ← holds ub->mutex
iou-wrk       D  __mutex_lock / ublk_stop_dev / ublk_remove / ublk_ctrl_del_dev   ← holds ublk_ctl_mutex
iou-wrk       D  ublk_ctrl_add_dev                                       ← ADD_DEV 1, stock only
```

After `dmsetup resume` the log write completes, XFS logs "Block device
removal (0x20) detected at fs_bdev_mark_dead ... Shutting down
filesystem", and both commands return. On stock the hung ADD_DEV
completes too and leaves a device behind, created by a server nobody
waits for any more.

The second bug has no production trace: Mark injected a failure into
`ublk_add_chdev()` and got an oops in `kill_device()` from
`cdev_device_del()`. Reproduced the same way, with
[`ublk-inject-add-chdev-fail.diff`]({{ site.baseurl }}/code/block/ublk-inject-add-chdev-fail.diff)
(sleep 1 s after `device_initialize()`, then fail) and a DEL_DEV loop on
the id ([`ublk-add-fail-del-race.sh`]({{ site.baseurl }}/code/block/ublk-add-fail-del-race.sh)):

```
BUG: kernel NULL pointer dereference, address: 0000000000000108
RIP: 0010:kill_device+0x33/0x50
 device_del / cdev_device_del / ublk_remove / ublk_ctrl_del_dev
 ublk_ctrl_uring_cmd / io_uring_cmd / ... / io_wq_worker
Kernel panic - not syncing: Fatal exception
```

## 5.3 Analysis

**The hang**, from the symptom down:

```
ADD_DEV 1 never returns
 └─ why?   sleeps in mutex_lock_killable(&ublk_ctl_mutex)                 (:4896)
 └─ who holds it?
           DEL_DEV 0: mutex_lock_killable() ... ublk_remove()              (:5028, :5033)
             ublk_stop_dev() → mutex_lock(&ub->mutex)                      (:3070)
             ublk_stop_dev_unlocked() → del_gendisk()                      (:3040)
 └─ why does del_gendisk() not return?
           __del_gendisk(): blk_report_disk_dead(disk, surprise=false)     (block/genhd.c:724)
             → bdev_mark_dead() → bd_holder_ops->mark_dead                 (:652, block/bdev.c:1317)
             → fs_bdev_mark_dead(): sync_filesystem(sb) before ->shutdown  (fs/super.c:1477, :1481)
           XFS: xfs_fs_sync_fs → xlog_wait_on_iclog: the log device is suspended
 └─ why does killing the server not help?
           ublk_ch_release_work_fn(): mutex_lock(&ub->mutex)               (:2598)
             ublk_nosrv_should_stop_dev() → ublk_stop_dev_unlocked()       (:2608, :2617)
             the same del_gendisk(), now under ub->mutex
           DEL_DEV: ublk_stop_dev() blocks on ub->mutex, holding ublk_ctl_mutex   (:3070)
 └─ what does the mutex protect?
           :4896/:5007 ADD_DEV, :5028/:5037 DEL_DEV — nothing else
```

Both variants were seen in the VM (§5.2). Either way DEL_DEV sleeps in D
with the global mutex held.

**Why the sync is there.** `del_gendisk()` is the *graceful* removal: the
driver says the disk is going away, and the filesystem gets to write its
dirty data first (`d8530de5a6e8`, "block: call into the file system for
bdev_mark_dead"; before v6.6 the same was `fsync_bdev()`). Only a
*surprise* removal (`blk_mark_disk_dead()`, GD_DEAD set first) skips the
sync. ublk uses the graceful path on purpose: with a live server the
flush succeeds and no data is lost. The cost is that the flush can block
on anything the filesystem depends on, here a dm device that has nothing
to do with ublk, and `ublk_stop_dev()` holds `ub->mutex` for all of it.
That part is the same for STOP_DEV and is not what this series fixes. The
series only stops one device's flush from taking the global lock with it.

**What ublk_ctl_mutex gives DEL_DEV, and what DEL_DEV takes before it.**

```
 DEL_DEV n                                       ADD_DEV (holds ublk_ctl_mutex)
 ublk_ctrl_uring_cmd()
   ublk_get_device_from_id(n)      :5959         ublk_alloc_dev_number(): idr_alloc(ub)        :4411
     idr_find → ub                 :4523         ... tag set, queues, copy_to_user ...
     kobject_get_unless_zero       :1243         ublk_add_chdev()
       0 before device_initialize() → NULL, -ENODEV     device_initialize(): kref = 1          :4457
       1 after it → reference taken                     dev_set_name() / cdev_device_add() fail :4467
 ublk_ctrl_del_dev()                                    put_device(): drops the initial ref     :4475
   mutex_lock_killable(&ublk_ctl_mutex) waits ...     mutex_unlock(&ublk_ctl_mutex)             :5007
   ublk_remove()                   :5033
     cdev_device_del() of a device that was never added → device_del() → kill_device():
       dev->p is NULL                         (fs/char_dev.c:579, drivers/base/core.c:3930, :3901)
     ublk_put_device(): the initial ref again → freed under the callers that still hold it   :4509
```

So the mutex serializes DEL_DEV *behind* ADD_DEV, but DEL_DEV already
holds a reference to a device whose setup may still fail. The window is
`device_initialize()` to `cdev_device_add()` returning, and it needs a
failure there, so nobody hit it in production. It matters now because
dropping the mutex would make the same DEL_DEV run *concurrently* with
the setup. Patch 1 has to come first.

**Why it usually works.** Three things have to meet: a filesystem that
cannot flush, a DEL_DEV without STOP_DEV before it (libublk, or a server
that died with the device in `UBLK_S_DEV_LIVE`), and a second device to
add. kublk and ublksrv send STOP_DEV first, so their hang holds only
`ub->mutex` and stays on the one device.

## 5.4 Fix

**Patch 1, publish the id last.** `idr_alloc(..., NULL, ...)` reserves
the id (`idr_find()` and `idr_for_each_entry()` skip NULL entries), and
`idr_replace()` installs the device once `ublk_add_chdev()` succeeded.
`idr_replace()` on a reserved slot returns the old NULL and keeps the
slot (`lib/idr.c:300-306`); the error paths still `idr_remove()` the
reserved id.

```c
	err = idr_alloc(&ublk_index_idr, NULL, i, i + 1, GFP_NOWAIT);	/* was: ub */
...
static void ublk_publish_dev_number(struct ublk_device *ub)
{
	spin_lock(&ublk_idr_lock);
	WARN_ON_ONCE(idr_replace(&ublk_index_idr, ub, ub->ub_number) != NULL);
	spin_unlock(&ublk_idr_lock);
}
...
	ret = ublk_add_chdev(ub);
	if (!ret)
		ublk_publish_dev_number(ub);
```

A control command on an id being added now gets `-ENODEV` instead of a
reference to a half-built device. A specific id requested twice still
fails with `-EEXIST`: the reserved slot is occupied.

**Patch 2, no ublk_ctl_mutex in DEL_DEV.**

```c
	if (!test_and_set_bit(UB_STATE_DELETED, &ub->state)) {
		ublk_remove(ub);
		if (unprivileged)
			atomic_dec(&unprivileged_ublks_added);
	}
	*p_ub = NULL;
	ublk_put_device(ub);
	if (wait && wait_event_interruptible(ublk_idr_wq, ublk_idr_freed(idx)))
		return -EINTR;
```

| guarantee | before: `ublk_ctl_mutex` | after |
|---|---|---|
| DEL_DEV never acts on a device ADD_DEV is still building | serialized behind ADD_DEV, but the reference was already taken (§5.3) | not findable until built (patch 1); ADD_DEV touches `ub` no more after publishing |
| exactly one `ublk_remove()` per device | `test_bit` + `set_bit` under the mutex | `test_and_set_bit()`, an atomic RMW |
| `unprivileged_ublks_added` limit | `++`/`--` under the mutex | atomic; check and `inc` still under the mutex, `dec` without. A `dec` racing the check only makes the count read high: the limit holds, an ADD_DEV at the limit may get `-EACCES` where it used to wait for the deletion |
| the id is reusable when DEL_DEV returns | wait for `ublk_idr_freed()` outside the mutex | unchanged; `idr_remove()` in `ublk_cdev_rel()` and `idr_alloc()` both run under `ublk_idr_lock` (`:4429`, `:4411`) |
| a second DEL_DEV of the same device | blocks on the mutex, then skips | skips at once and waits interruptibly for the id, unless `DEL_DEV_ASYNC` |
| module exit | `idr_for_each_entry()` → `ublk_remove()` | NULL entries are skipped, and no ADD_DEV can be in flight: `/dev/ublk-control` holds the module |

Nothing else in the file takes `ublk_ctl_mutex`, so STOP_DEV, START_DEV,
recovery and the release work are not affected: they work on a referenced
`ub` under `ub->mutex`, as before.

**What the series does not fix**, and says so: the stuck device itself.
Its DEL_DEV or STOP_DEV still sleeps in `del_gendisk()` until the
filesystem moves, and a dead server's release work sleeps there too, with
`ub->mutex` held. A surprise removal (`blk_mark_disk_dead()` first) would
skip the sync, but `->shutdown()` and the writeback flush in
`bdi_unregister()` can block the same way, and doing it without
`ub->mutex` races recovery and a new server attaching. Mark defers that
to an RFC; it is the same wall as §1.4.

**Alternatives.**

| alternative | why not |
|---|---|
| keep the mutex, take it after `ublk_remove()` only for the counter | still serializes the DEL_DEVs on the stuck one; the counter is the easy part |
| a per-device lock instead of the global one for DEL_DEV | `ub->mutex` already is that lock, taken in `ublk_stop_dev()`; the global one adds nothing for one device |
| `blk_mark_disk_dead()` before `del_gendisk()` in DEL_DEV | loses the flush for every healthy device deleted without STOP_DEV; the stuck-device RFC, not this fix |
| `mutex_lock_interruptible()` in ADD_DEV | frees the caller, not the system: still no new device until reboot |

**For the reply.** Both patches are correct and minimal; the ordering is
right and the commit messages say why. Two remarks:

- Patch 2 has no `Fixes:` tag. The hang is as old as DEL_DEV, so
  `Fixes: 71f28f3136af`, with patch 1 as its dependency, if it is meant
  for stable.
- The `-EACCES`-instead-of-wait change at the unprivileged limit is a
  visible behaviour change for `DEL_DEV_ASYNC` followed by ADD_DEV. The
  commit message documents it; worth one line in `Documentation/`?
  Otherwise fine.

## 5.5 Validation

virtme-ng, 16 vCPUs, `05441d697f7f` stock vs. + series, lockdep on,
ublk built in, XFS and null_blk modules.

| test | script | stock | + series |
|---|---|---|---|
| DEL_DEV of the stuck device, then ADD_DEV 1, server alive | [`ublk-del-dev-ctl-mutex.sh`]({{ site.baseurl }}/code/block/ublk-del-dev-ctl-mutex.sh) | REPRODUCED: ADD_DEV 1 in D in `ublk_ctrl_add_dev()` for 15 s, returns after `dmsetup resume` | ADD_DEV 1 returns at once; DEL_DEV 0 stays in `del_gendisk()` until the resume |
| same, server killed first (`kill` argument) | same | REPRODUCED: release work in `del_gendisk()`, DEL_DEV on `ub->mutex`, ADD_DEV 1 on `ublk_ctl_mutex` | ADD_DEV 1 returns at once; DEL_DEV 0 waits on `ub->mutex` until the resume |
| DEL_DEV loop (~200 calls / 4 s) racing an ADD_DEV that fails 1 s into `ublk_add_chdev()`, 3 rounds | [`ublk-add-fail-del-race.sh`]({{ site.baseurl }}/code/block/ublk-add-fail-del-race.sh) + [injection]({{ site.baseurl }}/code/block/ublk-inject-add-chdev-fail.diff) | REPRODUCED in round 1: `BUG: kernel NULL pointer dereference` in `kill_device()`, panic | every DEL_DEV `-ENODEV`, no warning, id reusable afterwards |
| ublk selftests `run_generic` | `vmtest run ublk_test_grp run_generic` | — | 11 pass, 0 fail, no warnings (`generic_02` runs without a verdict line on both kernels: bpftrace) |

In every run the stuck DEL_DEV itself returned only after the resume
*and* the unmount: the mounted filesystem holds the disk, the disk holds
the device (`ublk_free_disk()`, `:1335`), and a sync DEL_DEV waits for the
id to be freed. That is by design and the same on both kernels.

## 5.6 Takeaways

- **A global lock must never be held across a wait on I/O.**
  `del_gendisk()` is such a wait: it flushes a filesystem, and the
  filesystem may depend on another device. Hold it under the device's own
  lock only.
- **"Serialized behind X" is not "cannot see X's half-built object".** A
  lookup that hands out references has to publish the object last, or
  the lock only orders the crash.
- **Reserve, then publish.** `idr_alloc(NULL)` + `idr_replace()` is the
  idiom: the id is taken, the object is invisible until it is whole.
- **When removing a lock, list what it protected and give each item its
  own replacement**, as patch 2's message does. The one item it could not
  replace is what makes patch 1 a dependency, not a cleanup.
- **A flush-on-remove is a policy, not a property of the lock.** Dropping
  the mutex fixes the collateral damage; the stuck device needs a surprise
  removal policy, which is a separate, harder decision.

# 6. block: lseek() on a block device waits for every buffered read in flight

| | |
|---|---|
| Report | [\[REGRESSION\] block: lseek()+read() on one block device is serialized across processes since c0e473a0d226](https://lore.kernel.org/linux-block/CAFgQXt9Z6DJ6mrkhDwbeu3Qaj7F2e2oDOre8cecNbDGjeBCmmQ@mail.gmail.com/), Frédéric Nass, 2026-12-15, with a dm-delay reproducer and a tested diff. First seen by Théophile Bastian on [ceph-users](https://lists.ceph.io/hyperkitty/list/ceph-users@ceph.io/thread/P3YST27UQPQ7KREREY6OZUHWADOLIGFX/): random reads on RBD over slow HDDs |
| Affects | v6.15+, since `c0e473a0d226` ("block: fix race between set_blocksize and read paths"); also 6.1.y, 6.6.y, 6.12.y through stable, per the report (not checked here) |
| Component | block device file operations, `block/fops.c` |
| Fix | `blkdev_llseek()` takes no `i_rwsem` (the report's diff) |
| Status | analysis + A/B in a VM; the diff is correct but not posted as a patch yet (no Signed-off-by, tabs lost) |
| Code base | `36727e33dc6a` (v7.4-rc6-3); all `file:line` refer to it |

## 6.1 The story in one view

Since v6.15 a buffered read of a block device holds the device inode's
`i_rwsem` until its I/O is done. `lseek()` takes the same lock exclusive.
So each `lseek()` waits for all reads in flight, and `lseek()`+`read()`
from N processes runs the reads almost one at a time.

```
     process A                    process B                   process C
     ────────────────────────     ────────────────────────    ────────────────────────
#1   read()
       inode_lock_shared() ──┐
       filemap_read()        │ I/O, 100 ms
#2                           │    lseek()
                             │      inode_lock()  D ──┐
#3                           │                        │     read()
                             │                        │       inode_lock_shared()  D
       inode_unlock_shared() ┘                        │       writer waits: readers queue
                                    seek, unlock  ◄───┘
                                  read(): I/O, 100 ms         lseek() waits again ...
#4   reads run almost one at a time: N processes take up to N times as long
#5   fix: blkdev_llseek() takes no lock (size: bd_size_lock, SEEK_CUR: f_lock)
```

1. **#1** `c0e473a0d226` holds `i_rwsem` shared across `filemap_read()`,
   I/O wait included, so `set_blocksize()` cannot change the folio size
   under a reader (`block/fops.c:880-893`).
2. **#2** `blkdev_llseek()` takes it exclusive (`:592`): it waits for
   every read on the device, from any process.
3. **#3** While a writer waits, new readers wait too. Reads overlap only
   in small batches between two `lseek()`s.
4. **#4** N processes take up to N times as long (here 2.5× at N=4, 4.2×
   at N=8). `pread()`, `O_DIRECT` and a second mapping of the same image
   (its own inode) are not affected.
5. **#5** The lock in `blkdev_llseek()` protects nothing since v3.11.
   Remove it.

```
#1–#4   6.2 report → 6.3 analysis       #5   6.4 fix → 6.5 validation
```

## 6.2 Report

Reproducer from the report: dm-delay adds 100 ms to each I/O; each process
does 20 random 100 KiB reads, one `dd skip=` (`lseek()` + `read()`) each.

```
truncate -s 2400M /tmp/loop.img
L=$(losetup -f --show /tmp/loop.img)
dmsetup create slow --table "0 $(blockdev --getsz $L) delay $L 0 100"
dd if=/dev/mapper/slow bs=100k skip=$((RANDOM % 22500)) count=1 of=/dev/null   # x 20
```

The reporter's numbers, wall time per process:

| kernel | 1 process | 4 processes | 4, `O_DIRECT` |
|---|---|---|---|
| 6.1.158 (before the stable backport) | 2.1 s | 2.1 s | – |
| 6.1.187 | 2.1 s | 7.6–8.2 s | 2.2 s |
| 6.18.3 | 2.1 s | 7.4–7.8 s | 2.1 s |
| 7.4-rc7 | 2.1 s | 8.3 s (8 processes: 17.3 s) | 2.1 s |

`pread()` instead of `lseek()`+`read()`: parallel again. One rbd mapping
per process: parallel again. Stack samples on 6.1.187, 4 `dd`: always 3 in
`lseek()`, 1 in `read()`:

```
3 x  blkdev_llseek / ksys_lseek / do_syscall_64
1 x  folio_wait_bit_common / filemap_get_pages / filemap_read / blkdev_read_iter
```

Reproduced on `36727e33dc6a` with
[`bdev-llseek-read-serialize.sh`]({{ site.baseurl }}/code/block/bdev-llseek-read-serialize.sh)
(numbers in §6.5). `sysrq-w` while 4 `dd` run, 3 samples, top frames of
each blocked `dd`:

```
6 x  rwsem_down_write_slowpath < down_write < blkdev_llseek < ksys_lseek        #2
3 x  folio_wait_bit_common < filemap_update_page < filemap_get_pages < filemap_read   #1
1 x  rwsem_down_read_slowpath < down_read < blkdev_read_iter < vfs_read         #3
```

The last line is a `read()` queued behind a waiting `lseek()`.

## 6.3 Analysis

```
N processes take N times as long
 └─ why?   one read in flight; the others sleep in blkdev_llseek()     (§6.2)
 └─ why does lseek() sleep?
           blkdev_llseek(): inode_lock(bd_inode), exclusive         block/fops.c:592
           a reader holds it shared until its I/O is done:
             blkdev_read_iter(): lock shared, then filemap_read()   block/fops.c:880-893
 └─ why do reads not overlap between two lseek()s?
           rwsem fast path fails when anybody waits          kernel/locking/rwsem.c:128
           slow path: no stealing while readers own it       kernel/locking/rwsem.c:1029
           → the next read() queues behind the waiting lseek()
 └─ why does read() hold i_rwsem?
           c0e473a0d226 (v6.15): set_blocksize() must not change i_blkbits and
           the folio order under a reader (crash: 8 KiB blocks on 4 KiB pages)
 └─ why does lseek() take i_rwsem?
           no reason since v3.11: before 5d48f3a2de56 ("block_dev: switch to
           fixed_size_llseek()") block_llseek() updated f_pos by hand under
           i_mutex; the conversion kept the mutex
```

Who takes the device inode's `i_rwsem` (all proven from the code):

| function | mode | when | `file:line` |
|---|---|---|---|
| `blkdev_read_iter()`, buffered | shared, across the I/O | every read | `block/fops.c:880-893` |
| `blkdev_splice_read()` | shared | every splice | `block/fops.c:911` |
| `blkdev_buffered_write()` | shared | every buffered write | `block/fops.c:734` |
| **`blkdev_llseek()`** | **exclusive** | **every `lseek()`** | `block/fops.c:592` |
| `set_blocksize()` | exclusive | mount, `BLKBSZSET` | `block/bdev.c:202` |
| `blkdev_fallocate()` | exclusive | rare | `block/fops.c:960` |
| `blk_ioctl_discard()`, `_secure_erase()`, `_zeroout()` | exclusive | rare | `block/ioctl.c:147, :196, :235` |
| `blkdev_reset_zone()` | exclusive | rare | `block/blk-zoned.c:546` |

`blkdev_llseek()` is the only exclusive user on a hot path.

**Why not exactly N times.** When a reader reaches the head of the rwsem
queue, all queued readers get the lock together, past the writers
(phase-fair wakeup, `kernel/locking/rwsem.c:505-514`). So reads that
queued at the same time overlap. How many depends on timing: the report's
`dd` loop got close to N×, the Python loop in §6.5 gets 2.5× at N=4.

**Why it usually works.** Before v6.15 no hot path took this lock, so the
lock in `lseek()` was always free. Now it hurts only when all of these
meet:

| condition | why it matters | not affected |
|---|---|---|
| several processes or threads on one device | one device inode, one `i_rwsem` | a second mapping of the same image |
| `lseek()` + `read()` | `lseek()` takes the lock exclusive | `pread()` |
| buffered I/O | only buffered reads hold the lock | `O_DIRECT` |
| slow device | the lock is held as long as the I/O | fast NVMe hides it |

`dd skip=` on RBD over HDDs has all four.

## 6.4 Fix

The report's diff
([`bdev-llseek-no-i_rwsem.diff`]({{ site.baseurl }}/code/block/bdev-llseek-no-i_rwsem.diff),
tabs restored):

```c
 static loff_t blkdev_llseek(struct file *file, loff_t offset, int whence)
 {
 	struct inode *bd_inode = bdev_file_inode(file);
-	loff_t retval;

-	inode_lock(bd_inode);
-	retval = fixed_size_llseek(file, offset, whence, i_size_read(bd_inode));
-	inode_unlock(bd_inode);
-	return retval;
+	return fixed_size_llseek(file, offset, whence, i_size_read(bd_inode));
 }
```

**Why it is safe.** What `lseek()` touches, and what protects it without
`i_rwsem`:

| state | protected by | evidence |
|---|---|---|
| device size, `i_size` | written under `bd_size_lock`; `i_size_read()` needs no lock, also on 32-bit (seqcount) | `bdev_set_nr_sectors()`, `block/bdev.c:532` |
| `f_pos`, `SEEK_CUR` | `file->f_lock`: a device file has no `FMODE_ATOMIC_POS`, so `file_seek_cur_needs_f_lock()` is true | `fs/open.c:968`, `fs/file.c:1388`, `fs/read_write.c:180-181` |
| `f_pos`, `SEEK_SET` / `SEEK_END` | nothing, by design, as for any file without `f_pos_lock` | `fs/read_write.c:155-157` |
| block size, folio order, page cache (what `c0e473a0d226` protects) | not touched by `lseek()` | — |

The lock never ordered `lseek()` against `read()` either: `ksys_read()`
stores `f_pos` after `vfs_read()` returns, outside `i_rwsem`
(`fs/read_write.c:697-698`).

**What other `.llseek` implementations do.** After the fix,
`blkdev_llseek()` behaves like `generic_file_llseek()` on a regular file:

| implementation | `SEEK_SET` / `CUR` / `END` | takes a lock for |
|---|---|---|
| `generic_file_llseek()` (nfs, ceph files, default case of most filesystems), `fs/read_write.c:246` | no inode lock | — |
| ext4 (`fs/ext4/file.c:1032`), btrfs (`fs/btrfs/file.c:3768`) | no inode lock | `SEEK_HOLE` / `SEEK_DATA` only, shared |
| xfs (`fs/xfs/xfs_file.c:1977`) | no inode lock | nothing at the VFS level |
| shmem (`mm/shmem.c:3885`) | no inode lock | `SEEK_HOLE` / `SEEK_DATA` only |
| fuse (`fs/fuse/file.c:2727`) | no lock for `SET` / `CUR` | `SEEK_END` (size comes from the server), hole / data |
| the 19 other `fixed_size_llseek()` callers (mtdchar, ubi, pci sysfs, ...) | no inode lock | — |
| `default_llseek()` (`fs/read_write.c:332`), `/dev/mem` (`mm/char-mem.c:575`) | exclusive | they update `f_pos` by hand, as `block_llseek()` did before v3.11 |
| **`blkdev_llseek()`** | **exclusive** | **nothing left to protect** |

Filesystems lock to walk extents or to refresh a remote size. A block
device has neither: `fixed_size_llseek()` rejects `SEEK_HOLE` and
`SEEK_DATA`, and the size is local.

**Alternatives.**

| alternative | why not |
|---|---|
| `inode_lock_shared()` in `blkdev_llseek()` | ends the convoy too, but keeps a lock that protects nothing |
| in `blkdev_read_iter()`, hold `i_rwsem` only while folios are set up, not during the I/O | changes the `c0e473a0d226` design inside `filemap_read()`; too big for stable |
| tell users to use `pread()` | it is a regression; `dd skip=` and many tools use `lseek()` |

**What stays.** The rare exclusive users (`set_blocksize()`, discard,
zero-out, fallocate, zone reset) still wait for all reads in flight, and
new reads wait behind them. That is the cost of `c0e473a0d226`, and
acceptable for admin operations.

**For the reply.** Analysis and diff are correct. To post it:

- send it with `git send-email` or b4: the mail turned tabs into spaces,
  so the diff does not apply as posted;
- add `Signed-off-by:`, `Fixes: c0e473a0d226`, `Cc: stable@vger.kernel.org`,
  `Reported-by:` Théophile Bastian, `Link:` to the ceph-users thread; Cc
  Darrick Wong and Christoph Hellwig (author and reviewer of `c0e473a0d226`);
- the commit message should give the three reasons in the table above;
- the report's `SEEK_DATA`/`SEEK_HOLE` check proves nothing:
  `fixed_size_llseek()` returns `-EINVAL` for both, before and after
  (`fs/read_write.c:264-272`).

## 6.5 Validation

[`bdev-llseek-read-serialize.sh`]({{ site.baseurl }}/code/block/bdev-llseek-read-serialize.sh)
in vmtest: 2 vCPUs, 3 GiB, lockdep on. Same tree, `36727e33dc6a` stock
vs. + [the diff]({{ site.baseurl }}/code/block/bdev-llseek-no-i_rwsem.diff).
Timing: wall time per process, 20 reads of 100 KiB, 100 ms dm-delay; one
Python process per worker with a start barrier, so exec time does not
count.

| test | stock | + fix |
|---|---|---|
| 1 × `lseek()`+`read()` | 2.4 s | 2.0 s |
| 4 × `lseek()`+`read()` | **5.4–6.1 s** | 2.0 s |
| 8 × `lseek()`+`read()` | **9.5–10.5 s** | 2.0–2.1 s |
| 4 × `lseek()`+`read()`, `O_DIRECT` | 2.1 s | 2.1 s |
| 4 × `pread()`, no `lseek()` | 2.1 s | 2.1 s |
| `sysrq-w`, 4 × `dd`, 3 samples (`stacks`) | 6 in `blkdev_llseek()`, 3 in I/O, 1 `read()` behind a waiting `lseek()` | 12 in I/O, none in `blkdev_llseek()` |
| `lseek()` results, 12 cases, every whence, in and out of range (`stress`) | baseline | identical |
| 60 s: 8 × `lseek()`+`read()`, buffered writes, `BLKBSZSET`, resize, discard (`stress`) | no warning; 1386 `BLKBSZSET` | no warning; 1836 `BLKBSZSET` |

Not run: blktests, xfstests, 32-bit.

## 6.6 Takeaways

- **A lock held across I/O changes every other user of that lock.** When a
  commit makes a lock wait for I/O, check each exclusive user: a cheap one
  on a hot path becomes a convoy.
- **An rwsem is fair: one waiting writer stops all new readers.** Shared
  readers plus one frequent writer run almost one at a time.
- **Old locks outlive their reason.** This one lost its job in v3.11 and
  cost nothing until v6.15 made it contended.
- **Controls find the cause fast.** `pread()`, `O_DIRECT` and a second
  mapping each remove one condition; together they point at the device
  inode lock before any stack trace.

# 7. ublk: QUIESCE_DEV leaves one server command pending, so the server never exits

| | |
|---|---|
| Report | [\[PATCH 0/2\] ublk: cancel commands left pending during recovery](https://lore.kernel.org/linux-block/202612151506363504N2QOwB5zywEb4ibd879G@zte.com.cn/), Shao Mingyin, 2026-12-15: one driver patch and one selftest. Follow-up to `b79225a8965f` ("ublk: cancel commits arriving after the quiesce scan") and to [its review](https://lore.kernel.org/r/avkYMF-_bBaIfBly@fedora-laptop). Continues §3.7.1 |
| Affects | v6.16+, since `b465ae7b2524` ("ublk: add feature UBLK_F_QUIESCE"); only devices with `UBLK_F_QUIESCE`, and only with `UBLK_F_NEED_GET_DATA` (gap A) or a registered request buffer (gap B) |
| Component | ublk command cancel path, `drivers/block/ublk_drv.c` |
| Fix | patch 1/2: the command handler re-checks `->canceling` after it publishes a command; a new flag `UBLK_IO_FLAG_COMMIT_READY` lets the scan cancel a committed command whose old request is still held |
| Status | posted, no reply yet. Both gaps reproduced here, the patch closes both. Review points open (§7.5): cost on the I/O path, no `Cc: stable`. A cleaner fix with no I/O path cost is designed in §7.7, not implemented |
| Code base | `block/for-7.5/block` at `5db33d25592c` (v7.4-rc2-57); all `file:line` refer to it. Tests ran on `36727e33dc6a` + `b79225a8965f` (§7.6) |

## 7.1 The story in one view

QUIESCE_DEV cancels the server's commands in **one scan**. A command that
the scan skips, or that arrives after it, is canceled by nobody. The
server waits for that command forever and the device stays LIVE.
`b79225a8965f` fixed the late COMMIT. Two cases are left.

```
     QUIESCE_DEV (control task)      ublk server, tag T              tag T
     ──────────────────────────      ────────────────────────────    ─────────────────────
#1                                   gap B: COMMIT_AND_FETCH, T's    cmd ACTIVE, old
                                     buffer is still registered      request still started
#2   ->canceling = 1, queue quiesced
     wait: one idle tag per queue
#3   ublk_cancel_dev(): ONE scan
       idle FETCH       → ABORT
       request started  → skip       gap B: T is skipped             cmd not canceled
#4   returns 0
#5                                   gap A: NEED_GET_DATA, copy      ACTIVE, no request
                                     fails → request is requeued     will use the cmd
#6                                   gets N-1 ABORTs, waits for      device stays LIVE
                                     the last one forever
#7   fix: the handler checks ->canceling after it publishes a command (A);
          COMMIT marks the command COMMIT_READY, so the scan may cancel it (B)
```

1. **#2–#3** QUIESCE_DEV sets `->canceling`, waits until each queue has
   one idle tag, then scans every tag once (`:5475-5519`).
2. **#3** The scan cancels a command only if no request is started on
   its tag (`:2881`). That rule protects a command with task work
   queued.
3. **#1, #3 gap B** A committed request with a registered buffer stays
   started until the buffer is released. Its new command looks busy and
   is skipped.
4. **#5 gap A** After the scan, NEED_GET_DATA publishes a command. If
   the copy fails, the request is requeued and the command stays. With
   `->canceling` set, `ublk_queue_rq()` never gives it a request again.
5. **#6** The server exits only when all its commands are back. One is
   missing, so it waits. The device stays LIVE.
6. **#7** Patch 1/2 covers both cases.

```
#1–#6   7.2 report → 7.3 analysis       #7   7.4 fix → 7.5 review → 7.6 validation
#2      the wait is a no-op: 7.7, with a fix that leaves the I/O path alone
```

## 7.2 Report

The series has two patches.

| patch | what it does |
|---|---|
| 1/2 `ublk: cancel commands left pending during recovery` | driver fix, +38/−11 in `ublk_drv.c` |
| 2/2 `selftests: ublk: exercise cancellation during recovery` | `test_recover_05.sh` and two cases in `ublk_cancel_ready.c` |

The test has three cases. Each uses one queue and waits for an ABORT on
every tag.

| case | setup | what must happen |
|---|---|---|
| delayed COMMIT | `fault_inject --delay_us 3000000`, one direct write, then quiesce | write done, QUIESCED |
| late NEED_GET_DATA (gap A) | depth 4; quiesce first, then NEED_GET_DATA with address `~0` | 4 ABORTs, QUIESCED |
| held COMMIT (gap B) | depth 4, zero copy; register buffer, COMMIT, then quiesce | 4 ABORTs, write done, QUIESCED |

The reporter's result, next-20261204, QEMU/TCG, two runs per kernel:

```
                            unpatched              patched
  delayed COMMIT            write done, QUIESCED   write done, QUIESCED
  late NEED_GET_DATA        3/4 ABORT              4/4 ABORT
  held COMMIT               3/4 ABORT              4/4 ABORT
```

My run of the same test gives the same numbers (§7.6):

```
delayed COMMIT: write completed, device QUIESCED
only 3/4 commands aborted                          <- late NEED_GET_DATA
held COMMIT: only 3/4 commands aborted
recover_05 : [FAIL]
```

## 7.3 Analysis

**What the scan sees.** A tag is in one of five states when the scan
passes. `ACTIVE` means the driver holds a command of the server for this
tag (`:160`). The scan is `ublk_cancel_cmd()` (`:2860-2885`).

| # | state of the tag | `ACTIVE` | request started | scan | who cancels the command later |
|---|---|---|---|---|---|
| 1 | idle, FETCH pending | yes | no | **cancel** | done |
| 2 | new request, task work queued | yes | yes | skip, must | task work runs; then as state 3 |
| 3 | server owns the request | no | yes | skip | COMMIT: the check of `b79225a8965f` (`:3617`) |
| 4 | server owns it, then NEED_GET_DATA fails | yes | no (requeued) | already passed | **nobody: gap A** |
| 5 | committed, buffer still registered | yes | yes (old request) | skip, wrong | **nobody: gap B** |

States 2 and 5 look the same to the scan: `ACTIVE` and a started
request. Only state 2 has task work on the command.

**Why, bottom-up.**

```
server never exits, device stays LIVE                        (test: 3/4 ABORT)
 ├─ why?  one command of the server is never completed
 │   ├─ gap A  UBLK_IO_NEED_GET_DATA after the scan
 │   │    ublk_fill_io_cmd(): command published, ACTIVE          (:3628, :3273)
 │   │    ublk_get_data() → ublk_start_io(): nothing mapped,
 │   │      blk_mq_requeue_request(), return false               (:1810)
 │   │    handler returns -EIOCBQUEUED, no ->canceling check     (:3630-3635)
 │   │    requeued request → ublk_queue_rq(): ->canceling is set,
 │   │      __ublk_abort_rq(), never ublk_queue_cmd()            (:2248-2251)
 │   │
 │   └─ gap B  COMMIT_AND_FETCH before ->canceling is set
 │        ublk_need_complete_req() is false: a registered
 │          buffer holds a reference, request stays started      (:3609)
 │        ->canceling is 0, so the check at :3617 does nothing
 │        scan: ACTIVE, request started → return                 (:2881)
 │        buffer released later → request completes,
 │          nothing looks at the command again                   (:3308)
 └─ why only one scan?  QUIESCE_DEV waits for ONE idle tag per
    queue, then scans once                                       (:5458, :5516)
```

**The guarantee that broke.** "Every command of the server is canceled
once `->canceling` is set." The scan gives it for state 1. Dispatch gives
it for state 2. `b79225a8965f` gives it for a late COMMIT. No code gives
it for states 4 and 5.

**Why it usually works.**

| condition | why the bug hides |
|---|---|
| NEED_GET_DATA copy succeeds | the command completes at once with `UBLK_IO_RES_OK` (`:3630-3633`) |
| no registered buffer at COMMIT | the request completes in the handler, the tag is idle at the scan |
| a second QUIESCE_DEV, STOP_DEV, or the server is killed | the commands are scanned again; by then neither request is started |

## 7.4 Fix

Patch 1/2 makes three changes.

| change | where | closes |
|---|---|---|
| after COMMIT and after a failed NEED_GET_DATA: `smp_mb()`, read `->canceling`, call `ublk_cancel_cmd()` | end of `ublk_ch_uring_cmd_local()` | gap A, and the late COMMIT as before |
| COMMIT sets `UBLK_IO_FLAG_COMMIT_READY`; `ublk_queue_cmd()` and `ublk_queue_rqs()` clear it before they queue task work; the scan skips the started-request rule when it is set | `:2138`, `:2311`, `:2860`, `:3609` | gap B |
| `smp_mb()` in `ublk_cancel_cmd()` before it reads `io->flags` | `:2867` | scan and handler cannot both miss each other |

The scan after the patch, trimmed:

```c
	smp_mb();		/* pairs with the handler */
	flags = READ_ONCE(io->flags);
	if (!(flags & UBLK_IO_FLAG_ACTIVE))
		return;
	req = blk_mq_tag_to_rq(ub->tag_set.tags[ubq->q_id], tag);
	if (!(flags & UBLK_IO_FLAG_COMMIT_READY) && req &&
	    blk_mq_request_started(req) && req->tag == tag)
		return;
	ublk_complete_cancelled_cmd(ubq, io, issue_flags);
```

`COMMIT_READY` tells state 5 from state 2:

```
 COMMIT handler            set COMMIT_READY    "no task work uses this command"
 queue_rq, new request     clear COMMIT_READY, then queue task work
 scan, flag set            cancel, even if the old request is still started
 scan, flag clear          keep the started-request rule
```

**Why it is safe.**

| risk | answer |
|---|---|
| the scan cancels a command with task work queued | `queue_rq` clears the flag first. `->canceling` is set with the queue quiesced, so every `queue_rq` that ran before it is finished and its clear is visible |
| scan and handler complete one command twice | both go through `ublk_complete_cancelled_cmd()`: `cancel_lock` and `CANCELED` allow one winner (`:2839`) |
| scan and handler both miss | handler: store `ACTIVE`, `smp_mb()`, load `->canceling`. Scan: store `->canceling`, `smp_mb()`, load `ACTIVE`. One of them sees the other |
| the old request after its command is canceled | it completes from `ublk_io_release()` and does not use `io->cmd`; the test checks that the write returns 4096 |
| `queue_rq` writes `io->flags` without a lock | the cancel side writes `CANCELED` only when `queue_rq` can no longer reach the clear: `->canceling` is set under quiesce, or the disk is deleted (STOP_DEV, `:3143`). Correct, but see §7.5 |

## 7.5 Review

The analysis in the series is correct and the patch closes both gaps.
These points are open.

| # | point | weight |
|---|---|---|
| 1 | **Cost on the I/O path.** Every COMMIT_AND_FETCH now runs `smp_mb()`. Every request adds a store to `io->flags` in `queue_rq`, from the submitting CPU, to a cache line the server task writes. The series has no performance numbers | should be measured (null target, `t/io_uring`) |
| 2 | **A new writer for `io->flags`.** Until now only the server task wrote it, plus `CANCELED` under `cancel_lock`. The clear in `queue_rq` is a read-modify-write of the whole word from another context. A separate byte in `struct ublk_io` would make it a plain store and remove the rule | design |
| 3 | **The patch also fixes a race in `b79225a8965f`, and does not say so.** There the COMMIT handler cancels with no check for task work. Sequence: the handler completes the old request, the tag is reused, `queue_rq` queues task work on the new command, quiesce finishes, the handler sees `->canceling` and completes the command. The task work then runs on a completed command. It needs the handler to stall for one RCU grace period. *From reading the code, not reproduced.* The patch routes this through `ublk_cancel_cmd()`, which keeps the rule | worth a line in the commit log; argues for `Cc: stable` |
| 4 | **No `Cc: stable`.** `b79225a8965f` has it and the same `Fixes:` tag. This patch needs it too, and depends on that commit | tags |
| 5 | **A small window is left in gap A.** `ublk_prep_req()` starts the request (`:2222`) before `queue_rq` checks `->canceling` (`:2248`). If the requeued request is in that window when the handler runs `ublk_cancel_cmd()`, the command is skipped again. The requeue is delayed by 3 ms, so it needs an early kick. *Inference, not seen* | low |
| 6 | **The test skips on a fresh boot with `CONFIG_BLK_DEV_UBLK=m`.** `_have_feature` runs before `_prep_test` loads the module, as in `test_recover_03.sh`. It exits 4 here until `ublk_drv` is loaded by hand | test |
| 7 | Evidence is two runs per kernel under TCG. FETCH_REQ returns before the new check; batch mode has its own cancel path and is not touched | note |

One alternative for point 1, not tested: let the slow side pay. The
handler runs "publish, read `->canceling`" under `rcu_read_lock()`, and
the control path calls `synchronize_rcu()` between setting `->canceling`
and the scan. That gives the same ordering with no barrier per I/O. It
does not remove the `queue_rq` store.

## 7.6 Validation

Patch 2/2's `test_recover_05.sh` in vmtest (KVM, 16 vCPUs, lockdep on),
through
[`ublk-quiesce-late-cmd-run.sh`]({{ site.baseurl }}/code/block/ublk-quiesce-late-cmd-run.sh),
which loads `ublk_drv` first (§7.5 point 6). Kernel: `36727e33dc6a`
(v7.4-rc6-3) with `b79225a8965f` applied; "patched" adds patch 1/2. Only
`ublk_drv.ko` differs. Two boots per kernel.

| test | + `b79225a8965f` | + patch 1/2 |
|---|---|---|
| delayed COMMIT | write done, QUIESCED | write done, QUIESCED |
| late NEED_GET_DATA (gap A) | **3/4 ABORT**, 2 of 2 runs | 4/4 ABORT, QUIESCED, 2 of 2 |
| held COMMIT (gap B) | **3/4 ABORT**, 2 of 2 runs | 4/4 ABORT, write done, QUIESCED, 2 of 2 |
| `test_recover_05.sh` | FAIL | PASS |
| 32 selftests, one boot: recover 01–05, generic, null, loop, stripe, stress 01–05 | not run | 31 PASS, 1 skip (`test_generic_02.sh`), no kernel warning |

Not run: a performance comparison, batch mode, auto buffer registration,
a weakly ordered architecture, blktests.

## 7.7 A cleaner fix: drain with the queue quiesced, then cancel

*Design and test plan. Not implemented: only the 4-line spike in §7.7.5
was run. `file:line` as in the rest of §7, plus `block/` at the same
commit.*

### 7.7.1 The wait before the scan never waits

QUIESCE_DEV calls `ublk_wait_for_idle_io()` before the scan (`:5507`).
It is meant to wait for the server's in-flight I/O. It returns at once:

```
blk_mq_tagset_busy_iter()        passes only STARTED requests
                                 (block/blk-mq-tag.c:373, :460)
ublk_count_busy_req()   (:5415)  counts only NOT started requests → 0
ubq_has_idle_io()       (:5428)  0 < q_depth → always true
ublk_wait_for_idle_io()          first pass succeeds, no sleep
```

So the scan runs while the server still owns requests. The late COMMIT
and both gaps of §7.3 come from that. It has been so since
`b465ae7b2524`.

### 7.7.2 The design

The server can close the char device only when all its commands are
back. One scan returns them all only if no request is in flight. So:
drain first, and keep the queue quiesced from the drain to the scan.

```
 today                                    proposed
 ─────────────────────────────────        ───────────────────────────────────────
 quiesce; ->canceling = 1; unquiesce      blk_mq_quiesce_queue()         ┐
 wait (no-op)                             wait: no request started       │ queue
 scan once                                ok:   ->canceling = 1; scan    │ stays
                                          fail: change nothing           │ quiesced
                                          blk_mq_unquiesce_queue()       ┘
```

```c
	blk_mq_quiesce_queue(disk->queue);
	quiesced = true;
	ret = ublk_wait_for_idle_io(ub, timeout_ms);	/* no started request */
	if (!ret) {
		mutex_lock(&ub->cancel_mutex);
		ublk_set_canceling(ub, true);
		mutex_unlock(&ub->cancel_mutex);
	}
	...
	mutex_unlock(&ub->mutex);
	if (quiesced && !ret) {
		synchronize_rcu();		/* proof step 5 */
		ublk_cancel_dev(ub);
	}
	if (quiesced)
		blk_mq_unquiesce_queue(disk->queue);
```

| piece | change |
|---|---|
| `ublk_count_busy_req()` | count every request it gets: the iterator passes only started ones |
| `ubq_has_idle_io()` | "no busy request"; new name and comments |
| `ublk_ctrl_quiesce_dev()` | the order above; `quiesced` keeps the early-return paths from unquiescing |
| I/O path | nothing: no barrier, no flag, no store in `queue_rq` |

### 7.7.3 Why one scan is now enough

Non-batch mode.

| # | claim | why |
|---|---|---|
| 1 | a quiesced queue starts no request | `blk_mq_start_request()` is called only from `ublk_prep_req()` (`:2222`); `queue_rqs` is skipped when quiesced (`block/blk-mq.c:2882`) |
| 2 | "no started request" stays true once seen | from 1: the count only falls |
| 3 | then the server owns no tag and no task work is pending | both states keep the request started. The paths that idle a request run with the command back in the driver: failed copy (`:1810`), short READ requeue (`:1661`), dispatch on an exiting task (`:1708`) |
| 4 | so every command is held by the driver and passes the started-request rule | command and request alternate per tag (`:2881`) |
| 5 | the scan sees every command published before the request went idle | x86: store order. Elsewhere `synchronize_rcu()` puts every CPU through a full barrier, as `membarrier` relies on |
| 6 | no command arrives after the scan | COMMIT and NEED_GET_DATA need a tag the server owns (`:3576`); FETCH refuses an `ACTIVE` tag (`:3418`); new requests meet `->canceling` (`:2248`) |

The three cases follow from 3:

| case | what keeps a request started | at the scan |
|---|---|---|
| late COMMIT | the server has not committed | committed, command idle |
| late NEED_GET_DATA (gap A) | the server has not answered; a failed copy requeues | request idle, command held |
| held COMMIT (gap B) | the registered buffer | buffer released, command idle |

### 7.7.4 What changes for users, and what stays open

| | today | proposed |
|---|---|---|
| success | returns at once; the server may hang (§7.3) | returns after in-flight I/O is done; every command is aborted |
| `-EBUSY`, `-EINTR` | `->canceling` stays set, I/O is parked | nothing changed, device fully LIVE |
| timeout 0 | returns at once | really waits; a signal or the server's death ends it |
| server dies during the wait | — | the release work aborts its requests before it takes `ub->mutex` (`:2633`), so the wait ends |

Open, and left alone on purpose:

| point | why not now |
|---|---|
| the early `ret = 0` path still scans (`:5494`, §3.7.2 "resent") | a second behavior change; its own patch |
| the COMMIT check of `b79225a8965f` (`:3617`) | dead on the quiesce path after this, but `ublk_start_cancel()` also sets `->canceling`; remove later, or never |
| batch mode | the wait returns 0 early for it (`:5442`); not covered |
| the wait runs under `ub->mutex`; a long quiesce parks requests | a long drain blocks other control commands and queue freezes until the timeout; needs a line in the UAPI comment |
| the scan still runs after `ub->mutex` is dropped | §3.7.2 "stalled" is where it was |

Compared with patch 1/2 of the series:

| | patch 1/2 | drain, then cancel |
|---|---|---|
| I/O path | `smp_mb()` per COMMIT, store per request, new flag | none |
| server hears of the quiesce | at once | after its in-flight I/O |
| quiesce with a buffer held forever | aborts the command, write stays out | `-EBUSY`, device stays LIVE |
| size | +38/−11 | about 25 lines, slow path only |

### 7.7.5 Tests

Run so far: the
[spike]({{ site.baseurl }}/code/block/ublk-quiesce-wait-all-idle-spike.diff)
only (fixed count, old order), on `36727e33dc6a` without `b79225a8965f`,
two boots each.

| test | master | + spike |
|---|---|---|
| delayed COMMIT (case 1 of `test_recover_05.sh`) | **device stays LIVE**, 2 of 2 | QUIESCED, 2 of 2 |
| `test_recover_01`..`04` | not run | PASS |

Cases 2 and 3 of the series' test expect an ABORT while the server owns
a request. That state cannot occur here, so they must become `-EBUSY`
cases. As written, case 2 hung in its own cleanup under the spike.

Plan for the full change, A/B against master, lockdep on:

| # | test | proves |
|---|---|---|
| 1 | delayed COMMIT; `test_recover_01`..`05`; `test_batch_*` | the fix; no regression |
| 2 | quiesce with a short timeout while NEED_GET_DATA is pending, then I/O | `-EBUSY` changes nothing |
| 3 | the same with a held buffer; release it; quiesce again | the retry succeeds |
| 4 | every tag of a queue busy, then quiesce | the case the old wait was written for |
| 5 | kill the server while quiesce waits with timeout 0 | no deadlock; device ends QUIESCED |
| 6 | QUIESCE_DEV twice on a QUIESCED device | no unbalanced unquiesce |
| 7 | a signal during the wait | `-EINTR`, device LIVE |
| 8 | STOP_DEV and DEL_DEV during the wait | they finish after it; no lock inversion |
| 9 | fio with quiesce and recover in a loop | stress |
| 10 | `WARN_ON_ONCE()` after the scan if a tag is not `CANCELED` | proof steps 3–6, checked by every test above |
| 11 | object code of `ublk_queue_rq()` and the COMMIT handler, before and after | I/O path untouched |

Not testable here: a weakly ordered CPU (proof step 5).

## 7.8 Takeaways

- **One scan cannot cancel what arrives later.** Every path that
  publishes a command must check the cancel flag itself, after it
  publishes.
- **"Request started" is not "command in use".** A committed request
  can stay started while its buffer is registered. A rule built on the
  request state then blocks the cancel of a free command.
- **Store, barrier, load on both sides.** A flag set by one task and a
  command published by another need a full barrier each, or both can
  miss.
- **A fix for a rare path should not tax the fast path unmeasured.** A
  barrier and a shared store per I/O need numbers.
- **Check that a wait waits.** The helper counted idle requests under an
  iterator that passes only started ones. Each half looks right alone, and
  the races it left were fixed one by one downstream.
- **Write the test first.** The three cases show which gaps a fix leaves:
  the first fix passed case 1 and failed cases 2 and 3.
