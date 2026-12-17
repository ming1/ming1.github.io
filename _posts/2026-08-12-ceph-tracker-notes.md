---
title: "Ceph Tracker Notes"
category: storage
tags: [ceph, bluestore, bluefs, aio, eventfd, io500, write_v2, deferred, tracker, debugging, wal, ebpf, network, tcp, checksum, clone, libaio, posix-aio, freebsd, asan, containers, osd, messenger, throttle, mclock, latency, lease, peering, laggy, rdma, rgw, s3, ec, cuobject, page-cache, o_direct, bfq, scheduler, wfq, qos, elevator, prioritycache, autotuner, osd_memory_target, crimson, seastar, cpu-affinity, smt, l3-cache]
---

* TOC
{:toc}

Running notes on Ceph tracker issues I work on upstream — one section per
issue, each covering symptom, root-cause chain, fix, and how the fix was
validated. Written so the reasoning is reproducible later, not just the
conclusion.

Issues are grouped by the component where the root cause lives:

| Part | Component | Sections |
|---|---|---|
| I | BlueStore and BlueFS | 1–10 |
| II | OSD | 11–14 |
| III | Messenger and the cluster network | 15–16 |
| IV | RGW | 17 |
| V | Crimson OSD | 18 |

# Part I — BlueStore and BlueFS

## 1. Tracker #79141 — BlueFS assert aborts every OSD on 16K-page hosts

[Issue](https://tracker.ceph.com/issues/79141) · v20.2.3 regression ·
component BlueFS (WAL v2 "envelope mode")

### 1.1 The story in one view

A new BlueFS assert checks two cursors modulo the **page size**. The code keeps
them in step only modulo the **block size** (4K). On x86 the two sizes are
equal. On a 16K-page host they are not, so the assert fires and every OSD
aborts.

```
    file cursor (pos1)                     memory cursor (pos2)
    ------------------                     --------------------
#1  flush_buffer() pads the stream         chunk base from posix_memalign(page)
    to 4K (super.block_size)
#2  envelope sealed, stream ends at        buffer empty: next head goes into
    0x7000 (4K-aligned)                    a fresh chunk at 16K-aligned addr A
#3  append_hole(8): pos1 = 0x7000          pos2 = A
#4  assert  pos1 ≡ pos2  (mod CEPH_PAGE_SIZE)
       4K page : 0x7000 mod 4K  = 0      = A mod 4K    -> pass, always
       16K page: 0x7000 mod 16K = 0x3000 ≠ A mod 16K   -> FAILED ceph_assert
#5  OSD restarts, WAL resumes at a position not chosen -> abort loop
```

1. **Normal path (#1–#2).** In envelope mode each WAL envelope starts with an
   8-byte header. The header's file offset and its memory address advance in
   step, but only modulo 4K.
2. **Where it breaks (#3–#4).** Commit `4c03bbea4437` (backported to v20.2.3)
   asserts the two are equal modulo `CEPH_PAGE_SIZE`. That value is read at
   runtime: 16K on these hosts. Only one 4K-aligned offset in four passes.
3. **Cost (#5).** Every OSD on the 16K-page hosts aborts at startup, again and
   again. x86 hosts on the same version are fine.
4. **What should have caught it.** CI on a 16K-page host. But the series was
   built and CI-tested only where page = block = 4K, so the wrong modulus was never seen.
5. **The gap.** The assert was meant as a tripwire for tracker #74010 (a header
   in an unaligned chunk). The intent is right; the modulus is wrong.
6. **The fix.** Use `min(page_size, block_size)` as the modulus. Review found a
   second bug on 16K hosts: the appender can be sized to 0 pages. Fix: round up.

Map: §1.2 is the report. §1.3 proves #1–#5. §1.4 explains why the assert
exists. §1.5 is the fix. §1.6–§1.7 reproduce it on x86 and validate it.

### 1.2 Report

Setup: a mixed cluster upgraded to v20.2.3. On aarch64 hosts with 16K pages
(Asahi Linux), all OSDs abort in a loop at startup:

```
BlueFS.cc: 4088: FAILED ceph_assert(p2aligned(pos1 ^ pos2, ceph::_page_size))
```

Stack: `BlueStore::_kv_sync_thread` → RocksDB `WriteToWAL` →
`BlueFS::append_try_flush`.

| | x86 hosts (18) | arm hosts |
|---|---|---|
| page size | 4K | 16K |
| `block_size` | 4096 | 4096 |
| v20.2.3, same pools | OK | abort loop |
| back to 20.2.2, same disks | — | OK |

Conclusion: the cause arrived between 20.2.2 and 20.2.3, and it depends on the
page size, not on the data.

### 1.3 Analysis: what the assert checks vs. what the code keeps

```
OSD aborts: BlueFS.cc:4088 p2aligned(pos1 ^ pos2, ceph::_page_size)
 why? pos1 mod 16K = 0x3000, pos2 mod 16K = 0                     (#4)
  why? pos1 is only 4K-phase: flush_buffer() pads to block_size    (#1)
       pos2 restarts at a page-aligned chunk base                  (#2)
   why? the assert uses CEPH_PAGE_SIZE (16K here),
        not the 4K block size the code actually keeps
```

**The assert.** It came in with upstream commit `4c03bbea4437` (backported as
`7560ac9152f`). It is part of the WAL v2 "envelope mode" series
(`bluefs_wal_envelope_mode`, default `true`; about 50% fewer `fdatasync`
calls for the RocksDB WAL). At the start of each envelope,
`append_try_flush()` makes an 8-byte hole for the header and checks it:

```cpp
if (h->file->envelope_mode() && h->get_buffer_length() == 0) {
  h->envelope_head_filler = h->append_hole(File::envelope_t::head_size());
  uint32_t pos1 = h->get_effective_write_pos() - File::envelope_t::head_size();
  uint32_t pos2 = reinterpret_cast<uintptr_t>(h->envelope_head_filler.c_str());
  ceph_assert(p2aligned(pos1 ^ pos2, CEPH_PAGE_SIZE));
}
```

Three facts to read it correctly:

- `pos1` is a **file offset**. `pos2` is a **memory address**.
- `p2aligned(pos1 ^ pos2, N)` is a **congruence** test: pos1 ≡ pos2 (mod N).
  It does not test that either value is aligned. Each value is almost always
  unaligned; the test is that their low bits match.
- `CEPH_PAGE_SIZE` is **not a constant**. It is `ceph::_page_size =
  sysconf(_SC_PAGESIZE)`, set at process start (`src/common/page.cc`):
  4096 on x86, 16384 on the Asahi hosts.

So the assert requires: *the header's offset inside a memory page equals its
offset inside a page-sized window of the file.*

**What the code keeps.** The two cursors move in step by construction, but
only **modulo the BlueFS block size (4K)**:

| Cursor | How it moves | Guaranteed phase |
|---|---|---|
| file (`pos1`) | each envelope flush pads the stream to `super.block_size`: `flush_buffer()` sets `io_end = p2roundup(..., super_block_size)` and re-appends the partial-block tail for the next write | 4K |
| memory (`pos2`) | `get_page_aligned_appender()` → `create_page_aligned()` → `posix_memalign(..., CEPH_PAGE_SIZE)`: chunk *bases* are page-aligned. On a fresh chunk (chunk full, or `buffer.clear()` when a header would not fit) the memory cursor resets to 0; the file cursor does not move | 4K relative to `pos1`, nothing more |

On a 4K-page host, "mod page" and "mod block" are the same test. The assert
equals the kept invariant and can never fire. On a 16K-page host the assert
is four times stricter than what the code keeps. The diagram in §1.1 (#2–#4)
shows a concrete case: stream at 0x7000, fresh chunk at 16K-aligned address A.

**Why every OSD hits it.** Only one 4K-aligned WAL position in four is also
16K-aligned. OSD startup resumes the WAL at a position it does not choose,
hence the abort loop.

**Why it runs on every envelope, not only on empty files.**
`get_buffer_length()` subtracts the already-flushed duplicated tail
(`buffer.length() - (pos - buffer_pos)`). So it reads 0 after every seal.

### 1.4 Why the assert exists

The mechanism was clear; the *intent* was not. The question asked:

> ❯ why did commit 4c03bbea4437a1260ef549b435e0c27462f48611 add the assert?
> does really the buffer have to be page aligned? where is the buffer
> allocated?

The three answers decide whether relaxing the assert is a fix or a cover-up.

**Why was it added?** As a tripwire for tracker
[#74010](https://tracker.ceph.com/issues/74010) ("wal v2 envelope header
mislocation"). The commit message says: *"a check step before implementing
fix that makes buffer always page aligned."* The #74010 bug:
`bufferlist::append_hole()` has a fallback. When the current chunk has fewer
than 8 free bytes, it calls `refill_append_space()`. That allocates a
`raw_combined` chunk with **align = 0** (plain malloc placement). A header
there breaks the memory↔disk phase match that the `flush_buffer()`
splice/dup-tail scheme depends on. The companion fix (`dafa173733c`) closes
that path; the assert detects it. The intent is sound; only the modulus is
wrong. On every machine where the series was developed and CI-tested,
page = block = 4K, so the assert was never tested as written.

**Must the buffer be page-aligned?** No. Envelope files always write with
O_DIRECT (`_flush_range_F`: `buffered = envelope_mode() ? false : conf`).
The direct-I/O rule is enforced in `KernelDevice::write`/`aio_write`:

```cpp
bl.rebuild_aligned_size_and_memory(block_size, block_size, IOV_MAX)
```

The kernel needs O_DIRECT iovecs aligned to the *device logical block size*.
And this is not an assert: a misaligned buffer is silently rebuilt (a memcpy).
That costs speed, not correctness. Page alignment is just the allocator giving
more than this rule needs.

**Where is the buffer allocated?** Two paths. The difference between them is
the whole #74010 story:

```
intended    FileWriter page_aligned_appender
              _refill()
                create_page_aligned()
                  posix_memalign(..., CEPH_PAGE_SIZE)   big page-aligned chunks

accidental  bufferlist::append_hole() internal fallback
              refill_append_space()
                raw_combined, align = 0                 unaligned  <- #74010
            post-74010: FileWriter::append_hole() refills through
            the aligned appender first, so this path is not taken
```

So the assert checks "the header stayed on the intended path". Relaxing it to
the real invariant keeps that check: the two paths already differ at block
granularity, so the #74010 tripwire still works. Note: on a 16K host the
allocator gives *stronger* alignment (16K chunks) than x86 ever had. The only
failure is comparing two cursors locked at 4K using a 16K modulus.

### 1.5 The fix

Two changes, both found or refined in review (§1.7).

#### 1.5.1 Bug 1: the assert modulus

Assert the congruence the code actually keeps. The first version used
`super.block_size` alone. Review showed the right modulus is the *smaller* of
the two sizes: if `bdev_block_size` is set above the page size, the memory
side is only page-aligned.

```cpp
ceph_assert(p2aligned(pos1 ^ pos2,
                      std::min<uint32_t>(CEPH_PAGE_SIZE, super.block_size)));
```

#### 1.5.2 Bug 2: appender sized to 0 pages

- **Observation.** A latent bug of the same kind, in the `FileWriter`
  constructor's appender sizing:

  ```cpp
  max(bluefs_alloc_size, 2 * super_block_size) / CEPH_PAGE_SIZE
  ```

- **Root cause.** Integer division truncates to **0 pages** when
  `bluefs_alloc_size` ≤ page size (for example the 4K-alloc configs of
  existing tests, on a 16K host). Then `refill()` allocates nothing, and
  `append_hole()` falls back to the unaligned `raw_combined` path. The #74010
  bug comes back, and even the corrected assert fires.
- **Fix.** Round up: `p2roundup(...) / CEPH_PAGE_SIZE`.
- **Validation.** The small-alloc test case in §1.6.

#### 1.5.3 Why safe, and the rejected alternative

On stock 4K x86 both changes do nothing: `min(4096, 4096)`, and a division
that is already exact.

Rejected: pad the WAL stream to the page size. That costs up to 16K/64K of
padding per WAL sync, only to satisfy an assert. The assert's real intent
("this write will not trigger a KernelDevice rebuild") is fully covered at
block granularity.

### 1.6 Reproducing on x86, no ARM hardware needed

`ceph::_page_size` is a mutable global. That is part of the bug (a memory
value leaking into a storage invariant), but it also makes the bug testable
anywhere. An RAII guard in `test_bluefs.cc` sets
`_page_size/_page_mask/_page_shift` to simulate a 16K host, then runs the
existing envelope-mode small-writes workload:

```cpp
PageSizeOverride page_size_override(16384);
conf.SetVal("bluefs_wal_envelope_mode", "true");
conf.SetVal("bluefs_alloc_size", "65536");     // second case: 4096
many_small_writes("db.wal", "wal1.log", content, 256 * 1024, 4076, 4077);
```

| Case | `bluefs_alloc_size` | Covers |
|---|---|---|
| plain 16K page | 65536 | assert modulus (§1.5.1) |
| small alloc | 4096 (< page) | 0-page truncation (§1.5.2) |

Before the fix, both abort within a second with the tracker's exact assert,
on x86.

### 1.7 Validation

Test first, then fix, on both machines:

| Step | Result |
|---|---|
| both tests, pre-fix (laptop + lab) | abort: `FAILED ceph_assert(p2aligned(pos1 ^ pos2, ceph::_page_size))` |
| both tests, post-fix | pass (~1.1s total) |
| full `ceph_test_bluefs`, laptop | 48/48 |
| full `ceph_test_bluefs`, lab VM | 47/47 (v1), 16K cases re-run for v2 |
| live OSD smoke, NVMe lab | restart on existing data (= WAL replay, the field crash path), 45s+15s `rados bench` at 4K, ~10K envelope WAL flushes, 0 asserts |

The live restart matters more than the bench. The field OSDs abort during WAL
*replay plus append at an inherited file position*. A bench on a fresh WAL
would skip the "resume at an arbitrary 4K-aligned offset" case.

A multi-agent adversarial review of the two commits produced the `min()`
refinement, the truncation fix, and a 16× smaller test workload. All were
folded in before submission.

Workaround until the fix ships: `bluefs_wal_envelope_mode = false`. Set it
before the first successful boot on the new version; the option only affects
newly created WAL files.

### 1.8 Takeaways

- **"4096" means three things**: device logical block, BlueFS block, VM page.
  x86 makes them all equal. Apple Silicon (16K) and 64K-page arm64 kernels
  separate them. Treat any storage invariant written against
  `CEPH_PAGE_SIZE` with suspicion.
- **`p2aligned(x ^ y, N)` is congruence, not alignment.** Reading it as "the
  buffer must be page aligned" sends you to the allocator, which is innocent
  here. The story is the two *cursors* and the modulus under which they stay
  in step.
- **An assert states an invariant; use the invariant's true modulus.** Here
  that is `min(page_size, block_size)`. Stricter aborts on someone's
  hardware. Looser stops catching #74010-style drift.
- **Runtime globals cut both ways.** `sysconf` leaking into an on-disk
  invariant caused the bug. The same mutability gave a deterministic x86
  reproducer, so red/green testing worked on every machine.

### 1.9 Appendix — code paths under the reproducer

The test workload: `many_small_writes()` (append a 4076/4077-byte chunk,
`fsync`, repeat to 256K), a remount, then `many_small_reads()` with the same
sizes. One panel per phase. Indentation is call depth; the lone `│` separates
workload phases. The skipped journal flush in the first panel is the reason
envelope mode exists.

**Write — append + fsync per chunk:**

```
many_small_writes           append 4076/4077 B, fsync, repeat to 256K
   │
open_for_write              WAL dir + conf ⇒ envelope mode
  _create_writer            page-aligned appender; stamp = f(uuid, ino)
   │
append_try_flush            per chunk
  append_hole(8)            buffer empty ⇒ reserve envelope head
                            ★ the #79141 alignment assert
  h->append                 copy into page-aligned chunks
                            (4 KB < min_flush_size ⇒ no early flush)
   │
fsync → _fsync              per chunk
  _flush_envelope_F         append 8 B stamp; patch length into the
                            reserved head (contiguous_filler)
    _flush_range_F          allocate extents on first need
      flush_buffer          pad to 4K, splice out, keep dup tail,
                            clear() if the next head would not fit
      KernelDevice          aio_write, O_DIRECT
  _flush_bdev               device flush              (fdatasync #1)
  _flush_and_sync_log_LD    only if extents changed: journal
                            op_file_update_inc + flush (fdatasync #2 —
                            SKIPPED for pure content growth: the whole
                            point of envelope mode)
```

**Remount — sizes rebuilt from data, not journal:**

```
mount → _replay             journal restores extents, NOT sizes
  _envmode_index_file       walk the file end to end
    _read_envelope          read 8 B head → skip len → verify 8 B stamp;
                            append {content_off, file_off, len} to
                            envelopes[]; bad stamp ⇒ torn tail discarded;
                            content_size / size := scan results
```

**Read — content offsets in, translated reads out:**

```
many_small_reads            read 4076/4077 B at content offsets
   │
open_for_read               FileReader (indexes file if needed)
   │
read(h, off, len)           per chunk; off/len are CONTENT offsets
  _read_envmode             dispatch: envelope files only (BlueFS.h)
    _envmode_seek_to        envelopes[] walk: content off → envelope +
                            bytes left inside it
    _read                   file_off = env.file_off + 8 + (off −
                            env.content_off); one call per envelope
                            crossed — 16 B stamp+head hopped invisibly
      FileReaderBuffer      miss: fnode.seek() → extent
        _bdev_read          read rounded + prefetch, serve the slice
```

The final `ASSERT_EQ(content, read_content)` closes the loop. Header patching,
padding, journal-less size recovery and offset translation must all agree
byte for byte for the two 256K streams to match.

## 2. ceph-bluestore-tool silently re-enables WAL envelope mode

Found while validating the #79141 workaround, prompted by Igor Fedotov's
review comment · affects: `ceph-bluestore-tool` commands that open the
store read-write · component: BlueFS / ceph-bluestore-tool · fix:
proposed (§2.3) · Status: analysis confirmed on the lab; tracker issue
not filed yet — needs review and confirmation first.

### 2.1 Report

The #79141 workaround disables WAL v2 envelope mode, either with
`ceph config set osd bluefs_wal_envelope_mode false` or with a
ceph.conf edit. Both reach only the OSD daemon.

`ceph-bluestore-tool` does not see the disable. Any tool command that
opens the store read-write (`repair`, `quick-fix`, …) creates a new WAL
file for its session, and that file is in **envelope mode again**. The
operator's disable is silently undone. On a big-page host that still
runs an unfixed binary, the tool itself can abort mid-command with the
#79141 assert.

Reproducer:
[`envmode-tool-repro.sh`]({{ site.baseurl }}/code/ceph/envmode-tool-repro.sh).
Run it from a vstart build directory with the mon up; it prints a
verdict. The verdict comes from the fnode record in the BlueFS journal,
not from tool output, so it works on any page size. Output on an
unfixed build:

```
revert-wal-to-plain success
baseline WAL:          plain
repair success
WAL created by repair: ENVELOPE
BUG REPRODUCED
```

### 2.2 Analysis

Three pieces, each fine alone. The bug needs all three.

```
 operator                  ceph-bluestore-tool (OSD stopped)          BlueFS on disk
 --------                  ---------------------------------          --------------
 envelope_mode=false
 (mon DB or ceph.conf)
        |
        X  #1 never read   config = compiled defaults + -c/CLI
                             -> bluefs_wal_envelope_mode = true
                           BlueFS::mount()
                             #2 conf_wal_envelope_mode = true (snapshot)
                           repair / quick-fix
                             #3 RW DB::Open -> recovery -> new WAL
                                open_for_write(*.log) --------------> fnode.encoding = ENVELOPE
                                                                      (persisted per file)
```

| # | piece | what it adds to the bug |
|---|---|---|
| #1 | tool is blind to the operator's config | the wrong decision |
| #2 | envelope-ness is fixed per file, at creation | the lasting damage |
| #3 | a RW RocksDB open creates a WAL file | the file-creation event inside the tool |

**#1 — config blindness.** The tool initializes with
`global_init(..., CODE_ENVIRONMENT_UTILITY,
CINIT_FLAG_NO_DEFAULT_CONFIG_FILE)`. This is the form without
`--osd-instance`, which is the form everyone uses. In `global_pre_init`
the same flag *also* sets `no_mon_config = true` (global_init.cc):

```
  if (flags & (CINIT_FLAG_NO_DEFAULT_CONFIG_FILE |
               CINIT_FLAG_NO_MON_CONFIG)) {
    conf->no_mon_config = true;
  }
```

So the tool's config is compiled defaults plus explicit `-c`/CLI
overrides. It reads neither the mon config database nor, in this form,
any config file. This is on purpose: an offline tool must work with the
cluster down. But it hides the operator's disable from the tool.

**#2 — per-file decision.** `open_for_write()` marks a new `*.log` file
`ENVELOPE` when the member `conf_wal_envelope_mode` is set. That member
is a one-time snapshot of the config option, taken in `BlueFS::mount()`.

**#3 — the trigger.** Read-write tool commands open RocksDB. A RW
`DB::Open` creates a new WAL file after recovery. It does so through
BlueRocksEnv, so through the tool's BlueFS and the tool's config
snapshot — which says envelope mode is on (the compiled default).

Operational notes:

- The tool takes exclusive ownership of the store. So the normal admin
  sequence — stop the OSD, `repair`, start it — is exactly the trigger.
- `fsck` does *not* trigger it: it opens read-only and creates no WAL.
  Only the writing commands do. To an operator who sometimes checks and
  sometimes fixes, the behavior looks nondeterministic.
- The daemon is not at fault. An OSD started under the same setting
  reports it via asok and creates only plain WALs (verified separately).
  Only the tool bypasses the disable.

### 2.3 Proposed fix

Utilities should never *introduce* envelope files. In `BlueFS::mount()`,
qualify the snapshot:

```cpp
conf_wal_envelope_mode =
  cct->_conf.get_val<bool>("bluefs_wal_envelope_mode") &&
  g_code_env == CODE_ENVIRONMENT_DAEMON;
```

Why "always plain" is the safe direction: plain and envelope WAL files
coexist freely. Reads and appends follow each file's own persisted
`fnode.encoding`, not the config. So the cost is lopsided:

| cluster state | tool creates a plain WAL (with fix) | tool creates an envelope WAL (today) |
|---|---|---|
| healthy, envelope on | loses one file's optimization until the OSD's next WAL rotation — harmless | fine |
| operator disabled envelope | fine | re-breaks the cluster |

The fix takes the direction that is safe in both cases. It also makes
every tool command safe on big-page hosts that run pre-fix binaries.

**Scope of the gate.** The config reaches more than file creation.
`open_for_write()` runs its conf-gated block on *every* `.log` open,
existing files included. With the option on, the block re-stamps
`encoding = ENVELOPE` and regenerates the stamp at reopen. Under the
gate a utility skips that block. Both reopen cases stay safe:

| file reopened by a utility | result with the gate |
|---|---|
| existing envelope file | keeps its encoding: the block only ever sets, never clears; the stamp is already rebuilt deterministically at mount by `_envmode_index_file()` (`generate_stamp(uuid, ino)`) |
| existing plain file | stays plain |

So existing files behave as before. The gate's only effect: new `.log`
files created by utilities are plain.

Side observation from the same block: with the option on, a daemon that
reopens an existing *plain* `.log` for write flips it to ENVELOPE
mid-life. Content that was never envelope-framed gets re-marked. This is
a pre-existing sharp edge, reachable only via WAL-reuse paths (off by
default). The gate blunts it for utilities as a side effect. It is one
more reason the #79141 workaround needs the config flip, not only
conversion.

Alternatives considered:

- Persist "envelope disabled" in the BlueFS superblock. More principled,
  but needs a tri-state (disabled vs not-yet-enabled) plus an upgrade
  story. Too much for the problem.
- Let the tool fetch mon config. Not possible: offline tools must work
  with the monitors down.

Interim guidance until a fix lands: after any `ceph-bluestore-tool`
command that opens the store read-write, either re-run
`revert-wal-to-plain`, or pass the option to the tool for that session:

```
ceph-bluestore-tool --path ... --command repair --bluefs_wal_envelope_mode=false
```

`revert-wal-to-plain` itself needs no override: it force-marks its output
files plain internally.

## 3. PR #70892 follow-up — a fix that needed two more commits

Status: commits local on the dev branch, PR not yet refreshed. The
findings below come from a review of two cleanup commits. They sit on top
of the #79068 fix (`72d06908f15`, PR
[#70892](https://github.com/ceph/ceph/pull/70892)), which is still
unmerged. The review ran at high effort, with independent verifier agents.

### 3.1 The story in one view

The #79068 fix closes its race, but it is not safe alone. It creates one
hazard and puts an old one on its critical path. Two follow-up commits
close them, so the three commits must ship as one series.

```
commit          what it does                        what it leaves open
--------------  ----------------------------------  ---------------------------------
72d06908f15     reserves seqs early -> closes the   waits late -> reserve-then-park
(79068 fix)     lost-bucket race                    window                        #1
pre-wait        moves the wait before reservation   every flush now tests the
                -> window gone                      forbidden-flag wait           #2
wakeup fix      clear + notify under log.lock       --
                -> the wait loses no wakeup
                -> no hung fsync                                                  #3
```

1. `#1` The fix reserves early but still waits late. A flusher can sleep
   while it holds reserved seqs. Result: OSD crash, or silent data loss
   once the old assert is gone (§3.2).
2. `#2` The pre-wait removes that window. But now every flush reaches a
   wait that can lose its wakeup (§3.3).
3. `#3` The wakeup fix makes that wait reliable.

Each commit is the precondition for the one above it to be safe. In git,
`72d06908f15` is the base and depends on nothing above it. The real
dependency goes the other way: it is a **correctness dependency**.
Without the follow-ups, the fix trades one failure mode for another. The
PR is unmerged, so the three belong in one refreshed series. A
merge-then-repair sequence would let backporters split them.

### 3.2 Hazard 1: the fix's own ordering creates a reserve-then-park window

Conclusion: the fix moved seq reservation early but left the wait late.
Together they create a new state: a flusher parked with
reserved-but-unwritten seqs.

The fix's core move: *reserve all log seqs atomically under `dirty.lock`,
before anything else*. This closes #79068's lost-bucket race. The
resulting sequence in `_flush_and_sync_log_LD()` is:

```
flusher A                                             flusher B
take log.lock, dirty.lock
consume dirty bucket N into the shared log.t    #1    <- staged
reserve seq N (extension) + N+1 (main)          #2    <- under dirty.lock (the fix)
release dirty.lock
_extend_log():
    while (log_forbidden_to_expand)             #3    <- async compaction running
        log_cond.wait(ll)                             <- RELEASES log.lock, A parked
                                                      takes log.lock, advances seq  #4
                                                      at 72d06908f15:   OSD crash   #5a
                                                      after cleanups:   appends the
                                                      shared log.t (incl. A's ops)
                                                      under later seqs              #5b
wakes, appends its earlier seqs behind B's      #6
```

- `#3` A sleeps with reserved-but-unwritten seqs and with its ops staged
  in the shared `log.t`. This state could not exist before the fix.
  Pre-fix, the extension seq was taken *late*, and that lateness was
  exactly the #79068 bug.
- `#5a` At `72d06908f15` itself, B's seq advance trips the old
  `ceph_assert(log.t.seq == log.seq_live)`: parked A left `log.t.seq` two
  behind. Result: an **OSD crash** under compaction + concurrent-fsync
  load. This is an availability regression that rides along with the
  durability fix.
- `#5b`, `#6` The cleanup commits removed that assert. Now the same
  interleaving completes silently. Replay treats the first out-of-order
  seq as end-of-log and discards fsync-acknowledged transactions.

So: crash before the cleanups, data loss after. In both cases, the window
comes from the fix.

**Follow-up 1 (pre-wait).** Move the wait to the *top* of
`_flush_and_sync_log_LD()`, before consuming and reserving. Setting
`log_forbidden_to_expand` requires `log.lock`. So once a flusher is past
the wait, nothing can raise the flag before its append. Reservation and
append become effectively atomic with respect to compaction. Seqs reach
the journal in reservation order — the invariant the fix wanted now
holds. The wait inside `_extend_log()` is now unreachable; it became an
assert, so the parked-reservation window cannot come back silently.

### 3.3 Hazard 2: the wait can lose its wakeup

Conclusion: the compactor cleared the flag and notified without the lock
that waiters use, so a waiter can miss the wakeup.

```
flusher (under log.lock)                   compactor (no lock held)
reads log_forbidden_to_expand == true  #1
                                           log_forbidden_to_expand = false  #2
                                           log_cond.notify_all()            #3
                                             <- nobody parked yet: lost
log_cond.wait(ll) -> parked            #4
sleeps until the next compaction signals -- which may never come
```

Cost: a hung fsync, a wedged `kv_sync_thread`, a stuck OSD.

The bug is pre-existing. But the fix keeps this wait as a structural part
of its design, and the pre-wait (§3.2) broadens exposure: **every** flush
now tests the flag, not just the rare runway-short ones. The pre-wait is
a safe parking spot only because a flusher there holds nothing. That is
true only if the flusher reliably wakes.

**Follow-up 2 (wakeup fix).** Clear the flag and notify under `log.lock`.
A waiter is then either not yet parked and sees the cleared flag, or
fully parked before the compactor can take the lock.

### 3.4 Other findings, still open

The same review found three more items:

| finding | origin | effect / status |
|---|---|---|
| runway re-check window in the async-compaction pre-check | born in the fix | loud `bl.length() <= runway` abort, not corruption |
| #79068-sibling lost-update in the *sync* compaction path | predates the fix | needs its own tracker and a bucket-merge design |
| hardening assert `log.seq_appended + 1 == log.seq_live` at the reservation sites | proposed by this review | survived 48/48 tests and 1766 forced log compactions on the lab OSD, no false positive |

### 3.5 Takeaways

- **A fix can create the very state it set out to forbid.** Moving the
  reservation early was right. But then every code path between
  "reserved" and "appended" had to be checked for places that release
  locks. The one `cond.wait` in that span was the whole bug.
- **Delete a tripwire only after the trap is gone.** The cleanup that
  removed the old assert turned a crash into silent data loss. The right
  order: fix the fire first, then remove the alarm.
- **Unmerged is an advantage.** #70892 has not merged, so the fix and its
  two follow-ups can land as one series. No backport can pick up the
  window without its cure.

## 4. Making BlueFS WAL flushes synchronous — and proving which callers can take it

How found: review of my own perf change (a review note, not a tracker issue) ·
affects: BlueFS WAL and journal flush latency · component: BlueFS `_flush_data()` ·
fix: commit `c1f32446720` on `kv-committing-local` ·
Status: local only, not pushed, not yet compiled.

The change is three lines. The interesting part is the call-graph argument that
decides *which* writers may take it.

### 4.1 The story in one view

A BlueFS flush that is one disk write, with an fsync right behind it, gains
nothing from aio. Write it synchronously — but only for writers that really
fsync next (the WAL and the BlueFS journal), not for every one-write flush.

```
      caller                       BlueFS                          aio completion thread
      ------                       ------                          ---------------------
#1    WAL Sync() / journal sync -> _flush_data: 1 extent
                                   bdev->aio_write --------------> write done
#2                                 _flush_bdev: wait  <----------- wake caller
                                   fdatasync                       (2 bounces: ~30us of ~35us)
#3    first cut:  single_segment                 -> bdev->write(), no aio thread
#4    SST Append() >= 512K, no fsync after        -> also single_segment: compaction blocks
#5    fix:  single_segment && fsync_follows       -> sync write only for WAL + journal
#6    bluefs_buffered_io=true: SST / plain WAL writes were already sync
      -> real change = journal + envelope WAL;  write() return value is dropped
```

1. **Normal path.** `_flush_data()` is the only aio submitter in BlueFS. A WAL
   commit or a journal write fsyncs right after it, so `_flush_bdev` waits for
   the aio thread.
2. **Cost.** A flush inside one physical extent is one write. There is nothing
   to overlap it with. The two bounces through the completion thread are almost
   all of the fsync time.
3. **First cut.** Use `bdev->write()` when the flush is a single segment.
4. **The gap.** That tests *geometry*. The reason for the change is *"the caller
   fsyncs next"*. An SST writer's `append_try_flush()` also produces
   single-segment flushes, with no fsync after them. It would now block
   compaction.
5. **Fix.** Also require `fsync_follows` (WAL writer, or journal `ino <= 1`).
   The call tree proves the journal always fsyncs next, and the WAL does
   for every ordinary commit (§4.4).
6. **Twist.** With `bluefs_buffered_io=true` (the default), SST and plain-WAL
   writes were already synchronous. The change really moves only the journal and
   envelope-mode WAL. On the sync path the write's return value is ignored, so
   an `EIO` is acknowledged as durable (still open).

Map: §4.2 = the numbers and the first cut (#1–#3) · §4.3–§4.4 = the call tree
and which callers fsync next (#4–#5) · §4.5 = `bluefs_buffered_io` (#6) ·
§4.6 = why the single-segment test stays · §4.7 = the ignored return value (#6).

### 4.2 The observation

On a ramdisk OSD at qd=1, the aio completion bounces measured **~30µs of a
~35µs** BlueFS WAL fsync. Most of the operation is scheduling, not I/O.

Why: a flush whose range falls inside one physical extent is exactly one disk
write. Aio buys no parallelism for it. When the caller fsyncs at once, aio costs
two trips through the block device's completion thread only to learn that the
one write finished.

The first cut called `bdev->write()` instead of `bdev->aio_write()` for a
single segment:

```cpp
bool single_segment = (x_off + length <= p->length);
...
if (cct->_conf->bluefs_sync_write || single_segment) {
```

This condition is about *geometry*. The justification is about *the caller
fsyncing right after*. They are not the same thing. The review is about that gap.

### 4.3 Who actually reaches `_flush_data()`

**Conclusion:** every journal flush is followed by an fsync. On the file side,
only `append_try_flush`, `flush` and `flush_range` reach `_flush_data` without
an fsync behind them. So the gate must test the writer, not only the geometry.

`_flush_data()` is the only `aio_write` submitter in BlueFS. Every other
`bdev->write()` in the file (superblock, `migrate_file`, device expand) was
already synchronous. So the callers of this one function decide everything. It
has two entries, and asserts make them mutually exclusive:

- `_flush_range_F()` opens with `ceph_assert(h->file->fnode.ino > 1)` —
  RocksDB files only.
- `_flush_special()` opens with `ceph_assert(h->file->fnode.ino <= 1)` —
  the BlueFS journal only.

Reverse call tree. Every edge was read at the call site; line numbers are from
PR #71122's head:

```
BlueFS::_flush_data                                    BlueFS.cc:4137

  BlueFS::_flush_range_F           [private]  BlueFS.cc:4124   ceph_assert(ino > 1)
    BlueFS::_flush_envelope_F      [private]  BlueFS.cc:4077
      BlueFS::flush_range          [public]   BlueFS.cc:4059   cond: envelope_mode()
      BlueFS::_flush_F             [private]  BlueFS.cc:4351   cond: envelope_mode()
        -> (see BlueFS::_flush_F)
    BlueFS::flush_range            [public]   BlueFS.cc:4061   cond: !envelope_mode()
      BlueRocksWritableFile::RangeSync  [rocksdb boundary]  BlueRocksEnv.cc:282
                                       cond: wal_bytes_per_sync != 0 (unset in Ceph)
    BlueFS::_flush_F               [private]  BlueFS.cc:4353   cond: !envelope_mode()
      BlueFS::append_try_flush     [public]   BlueFS.cc:4296
                                       cond: buffer >= bluefs_min_flush_size
        BlueRocksWritableFile::Append  [rocksdb boundary]  BlueRocksEnv.cc:198
        BlueFS::revert_wal_to_plain  [tool]   BlueFS.cc:2446
          BlueStore::revert_wal_to_plain      BlueStore.cc:11119
            ceph-bluestore-tool downgrade-wal-to-v1  bluestore_tool.cc:743
      BlueFS::flush                [public]   BlueFS.cc:4316
                                       cond: force || buffer >= bluefs_min_flush_size
        BlueRocksWritableFile::Flush   [rocksdb boundary]  BlueRocksEnv.cc:228
                                       (passes force=false)
      BlueFS::truncate             [public]   BlueFS.cc:4397   cond: get_buffer_length()
        BlueRocksWritableFile::Truncate  [rocksdb boundary]  BlueRocksEnv.cc:215
      BlueFS::_fsync               [private]  BlueFS.cc:4484
        BlueFS::fsync              [public]   BlueFS.cc:4473
          BlueRocksWritableFile::Sync      [rocksdb boundary]  BlueRocksEnv.cc:233
          BlueRocksWritableFile::Close     [rocksdb boundary]  BlueRocksEnv.cc:223
          BlueRocksWritableFile::InvalidateCache  [rocksdb bnd]  BlueRocksEnv.cc:271
          BlueFS::revert_wal_to_plain  [tool]  BlueFS.cc:2450
            -> (see BlueFS::revert_wal_to_plain)
        BlueFS::close_writer       [public]   BlueFS.cc:4925
          BlueRocksWritableFile::~BlueRocksWritableFile   BlueRocksEnv.cc:182
          BlueFS::revert_wal_to_plain  [tool]  BlueFS.cc:2454
            -> (see BlueFS::revert_wal_to_plain)

  BlueFS::_flush_special           [private]  BlueFS.cc:4373   ceph_assert(ino <= 1)
    BlueFS::_flush_and_sync_log_core   [private]  BlueFS.cc:3846
      BlueFS::_flush_and_sync_log_LD   [private]  BlueFS.cc:3925
        BlueFS::mkfs             [public]     BlueFS.cc:798
          BlueStore::_open_db_and_around       BlueStore.cc:7941
        BlueFS::_fsync           [private]    BlueFS.cc:4502
                                       cond: dirty.seq_stable < file->dirty_seq
          -> (see BlueFS::_fsync)
        BlueFS::sync_metadata    [public]     BlueFS.cc:4756
          BlueRocksDirectory::Fsync        [rocksdb boundary]  BlueRocksEnv.cc:314
          BlueRocksEnv::{Rename,Delete,Link}  [rocksdb bnd]  BlueRocksEnv.cc:403,444,505
          BlueStore::_kv_sync_thread / umount  BlueStore.cc:20472, 21674
      BlueFS::_flush_and_sync_log_jump_D  [private]  BlueFS.cc:3952
        BlueFS::_compact_log_async_LD_LNF_D  [private]  BlueFS.cc:3510
          -> (see BlueFS::_compact_log_async_LD_LNF_D)
    BlueFS::_compact_log_sync_LNF_LD    [private]  BlueFS.cc:3359
      BlueFS::revert_wal_to_plain  [tool]   BlueFS.cc:2483
        -> (see BlueFS::revert_wal_to_plain)
      BlueFS::compact_log        [public]   BlueFS.cc:3055
                                       cond: bluefs_compact_log_sync
        BlueStore::_open_db_and_around       BlueStore.cc:20457
      BlueFS::_maybe_compact_log_LNF_NF_LD_D  [private]  BlueFS.cc:4771
                                       cond: bluefs_compact_log_sync
                                             && _should_start_compact_log_L_N()
        BlueFS::append_try_flush [public]   BlueFS.cc:4306  cond: flushed_sum
        BlueFS::flush            [public]   BlueFS.cc:4320  cond: flushed
        BlueFS::_fsync           [private]  BlueFS.cc:4504
        BlueFS::sync_metadata    [public]   BlueFS.cc:4761  cond: !avoid_compact
    BlueFS::_compact_log_async_LD_LNF_D  [private]  BlueFS.cc:3631
      BlueFS::compact_log        [public]   BlueFS.cc:3057  cond: !bluefs_compact_log_sync
      BlueFS::_maybe_compact_log_LNF_NF_LD_D  [private]  BlueFS.cc:4773
        -> (see BlueFS::_maybe_compact_log_LNF_NF_LD_D)
```

What follows each entry into `_flush_data`:

| side | frame | fsync right after? |
|---|---|---|
| journal (`_flush_special`) | `_flush_and_sync_log_LD` / `_jump_D` | yes — `_flush_bdev(log.writer)` |
| journal | `_compact_log_sync_LNF_LD` | yes — `_wait_for_aio` + `_flush_bdev()` |
| journal | `_compact_log_async_LD_LNF_D` | yes — `_flush_bdev(new_log_writer, false)` |
| file (`_flush_range_F`) | `_fsync`, `truncate` | yes — `_flush_bdev(h)` on the next line |
| file | `append_try_flush` | **no** |
| file | `flush` | **no** |
| file | `flush_range` | **no** |

- **The journal has no exception, and cannot get one.** The `ino > 1` /
  `ino <= 1` assert pair makes the two halves of the tree disjoint. No public
  API can route journal data through the `_flush_range_F` side.
- **`append_try_flush()` is the no-fsync row that matters.** RocksDB's
  `Append()` lands on it. It flushes to disk as soon as the writer's buffer
  crosses `bluefs_min_flush_size` (512K), with no fsync behind it. During
  compaction, an SST writer used to submit that aio and go straight back to
  memcpy'ing the next 512K. A sync write parks the compaction thread in
  `pwritev` for a write nobody is waiting on.
- **A loop.** `append_try_flush` and `flush` both call
  `_maybe_compact_log_LNF_NF_LD_D()` after flushing, and that is a route into
  `_flush_special`. So a RocksDB `Append()` can end up writing the journal, not
  just its own file.
- **Tests add no edges.** `ceph_test_bluefs` calls `compact_log()` and
  `revert_wal_to_plain()` directly (`test_bluefs.cc:576`, `:1144` and others).
  Those are public roots already in the tree.

Not on any path (verified):

| function | why not |
|---|---|
| `BlueFS::_write_super` (`BlueFS.cc:1345`) | calls `bdev->write()` directly, no FileWriter |
| `BlueFS::migrate_file`, device expand (`:2102`, `:2227`, `:2367`) | call `bdev->write()` directly, no FileWriter |
| `BlueFS::preallocate` (`:4710`) | only allocates |
| `BlueFS::_flush_bdev` | reaps aio and fdatasyncs; never submits |
| `BlueFS::_close_writer` (`:4907`) | `_drain_writer` + `delete`, no flush |

Watch the look-alike: `_close_writer` (`:4907`) is *not* the public
`close_writer` (`:4912`), which does `_fsync` first. They differ by one
underscore, and by whether unflushed data survives.

So the fix tests the writer, not only the geometry:

```cpp
bool fsync_follows =
  h->writer_type == WRITER_WAL || h->file->fnode.ino <= 1;
bool single_segment = (x_off + length <= p->length);
bool sync_write =
  cct->_conf->bluefs_sync_write || (single_segment && fsync_follows);
```

- `writer_type` is set from the filename in `_open_writer`: `.log` →
  `WRITER_WAL`, `.sst` → `WRITER_SST`, anything else `WRITER_UNKNOWN`.
- The journal writer comes from `_create_writer` and never gets a type, so
  `ino <= 1` catches it.
- Compaction's `new_log` inherits `log_file->fnode.ino`, so the same test
  catches it.

### 4.4 Are the no-fsync paths reachable for the WAL?

**Conclusion:** for an ordinary WAL commit, the only disk write in the whole
Append/Flush/Sync sequence is the one inside `_fsync`, with `_flush_bdev(h)`
right behind it — exactly the shape being optimized. For the journal the
no-fsync paths are unreachable, enforced by the assert.

The WAL, via `BlueRocksEnv`'s `WritableFile`:

| RocksDB call | BlueFS call | reached? | writes to disk? |
|---|---|---|---|
| `RangeSync()` | `flush_range()` | never — RocksDB issues it only when `bytes_per_sync` / `wal_bytes_per_sync` is set; the `bluestore_rocksdb_options` default sets neither | dead path |
| `Flush()` | `fs->flush(h)` | yes | no — `flush()` defaults to `force=false`; `_flush_F` returns early while the buffer is below `bluefs_min_flush_size`, so a normal commit stays in the writer buffer |
| `Append()` | `append_try_flush()` | yes | only above 512K |

Records ≥512K do exist in Ceph: deferred-write payloads ride inside the WAL
record. For them, the lost overlap is only the memcpy of the rest of the batch
before RocksDB's `Sync()` arrives.

The journal: `append_try_flush`, `flush()` and `flush_range()` all go through
`_flush_range_F`, and the journal cannot pass its `ino > 1` assert. Its only
route is `_flush_special`: three call sites, no `min_flush_size` check, and an
fsync behind every one. 100% fsync-shaped.

### 4.5 What actually changes — the `bluefs_buffered_io` subtlety

**Conclusion:** on stock config most of the change is a no-op. Only the journal
and envelope-mode WAL were on the real aio path. Know this before measuring.

`KernelDevice::aio_write` begins:

```cpp
if (aio && dio && !buffered) { ...real aio... }
else { _sync_write(off, bl, buffered, write_hint); }
```

| traffic | `buffered` passed | path before the change |
|---|---|---|
| SST files | `bluefs_buffered_io` (default **true**), passed through by `_flush_range_F` | already `_sync_write` |
| plain (non-envelope) WAL files | same | already `_sync_write` |
| envelope-mode WAL files (`bluefs_wal_envelope_mode` defaults to true) | `false` — forced by `_flush_range_F` | real aio |
| BlueFS journal | `false` — `_flush_special`, always | real aio |

The two real-aio rows are exactly the two the gate now targets. That is luck,
not design: the `buffered` fallback had been doing half the job, invisibly, for
years.

### 4.6 Why the single-segment test stays

**Conclusion:** keep it. N synchronous segments cost N device latencies, and
that is worse than one aio bounce on real devices.

- The first idea on review was to drop it: for a WAL, two sequential sync
  writes on the same device looked cheaper than one aio completion bounce.
- That idea came from ramdisk numbers. Ramdisk write latency is exactly the
  value that does not generalize.
- The ~30µs bounce is CPU/scheduling cost and roughly device-independent. The
  write is not. On any real NVMe — and even more on a spilled WAL on a slow
  device — N device latencies are more than a single bounce.

The first draft's commit message was also wrong on one claim: that a small WAL
commit "cannot straddle" an extent boundary because it is block-aligned.

- Extent boundaries sit at allocation-unit multiples in *file-offset* space
  (`_allocate` does `need = round_up_to(len, alloc_unit)`). 4K alignment says
  nothing about 1M boundaries.
- A WAL append straddles about once per allocation unit: 1M with a dedicated WAL
  device, 64K when the WAL is on the shared device.
- But `bluefs_fnode_t::append_extent` merges contiguous extents. On an
  unfragmented device the boundaries merge away, and every flush is
  single-segment.

Either way it is harmless — a straddling flush just takes aio. But the code
should not be described as relying on a guarantee it does not have.

### 4.7 Still open: the ignored return value

**Conclusion:** on the sync path, an `EIO` on a WAL commit is silently
acknowledged as durable. The change moves the journal and every envelope WAL
onto that path.

`_flush_data` ignores what the write returns:

```cpp
bdev[p->bdev]->write(p->offset + x_off, t, buffered, h->write_hint);
```

The two paths fail differently:

```
aio path                                  sync path
--------                                  ---------
KernelDevice::_aio_thread                 _sync_write: derr, return -errno
  note_io_error_event()                     -> nobody reads it
  ceph_abort_msg("Unexpected IO error")   _flush_bdev: fdatasync, nothing to sync
  => fail-stop + device telemetry         log seq marked stable
                                          => RocksDB told the WAL is durable
```

- This already existed under `bluefs_sync_write=true`. That knob is off by
  default and is in practice a debug path.
- The change puts the journal and every envelope WAL on it — exactly where a
  dropped write hurts most.
- The same file does check this call elsewhere: `int w = bdev[to_bdev]->write(...)`
  in `migrate_file`.
- Left out of this commit on purpose; it needs its own.

### 4.8 Takeaways

- **A performance condition should test the property its justification names.**
  "Single segment" matched "the caller fsyncs next" often enough to measure
  well, and would have quietly taxed compaction. The real predicate
  (`fsync_follows`) makes the code say what the commit message says.
- **Find the one function that owns the behaviour, then list all its callers.**
  `_flush_data` being the only `aio_write` submitter made an exhaustive argument
  possible. The `ino > 1` / `ino <= 1` assert pair turned "probably never" into
  "cannot".
- **Check what the layer below already does.** Half the intended change was
  redundant: `aio_write` silently becomes a sync write whenever `buffered` is
  set, which is the default. Measuring without knowing that would credit the
  win to the wrong writers.
- **Ramdisk numbers show latency structure, not latency size.** They isolate the
  completion-thread bounce well. They say nothing useful about the cost of
  serializing two device writes.


## 5. Tracker #80501 — a `#ifdef` that made `fsync()` a no-op on FreeBSD for nine years

Reported as a heap-use-after-free in `~FileWriter()` · affects BlueFS on
every platform built with POSIX AIO (FreeBSD) — Linux is not affected ·
component os/bluestore (BlueFS) · fix: a named `HAVE_AIO` guard, four lines in BlueFS ·
Status: root cause differs from the report's; proposed PR #71766 fixes the
symptom and leaves the durability hole open

### 5.1 The story in one view

On FreeBSD, BlueFS `fsync()` does not wait for its writes. The wait is
inside `#ifdef HAVE_LIBAIO`, and FreeBSD builds with `HAVE_POSIXAIO`.
The use-after-free is the visible cost. The hidden cost is that
`fsync()` returns 0 before the data is on disk.

```
    writer thread (T0)                         aio completion thread (T4)
    ────────────────────────────────────       ──────────────────────────
#1  fsync(h)
      _flush_F → aio_write: submit aio ──────► kernel owns the I/O
#2    _flush_bdev(h)
        #ifdef HAVE_LIBAIO _wait_for_aio
          → compiled out on FreeBSD
        bdev->flush(): io_since_flush
          sometimes still false → no fdatasync
      return 0      (data not on disk)
#3  delete writer
      ~FileWriter → ~IOContext
      → frees list<aio_t>
                                           #4  I/O completes
                                               reads the freed aio_t → UAF
```

1. **Normal path (#1–#2).** `fsync()` submits aios. Then `_flush_bdev()`
   waits until none is running, and `bdev->flush()` calls `fdatasync`.
   This is what happens on Linux.
2. **Where it breaks (#2).** The wait is guarded by `HAVE_LIBAIO`. That
   flag names one AIO backend (libaio). FreeBSD uses the other one (POSIX
   AIO), so the wait is compiled out.
3. **Cost (#2, #3–#4).** `fsync()` returns before the aio completes.
   If the aio has not completed yet, `flush()` sees
   `io_since_flush == false` and skips `fdatasync`: the data is not
   durable. If the writer is then deleted, the in-flight
   `aio_t` is freed and the completion thread reads it: the ASan report.
4. **What hid it.** Until PR #71449, `KernelDevice::aio_write` was also
   `HAVE_LIBAIO`-only. FreeBSD never submitted an aio; all writes were
   synchronous. A missing wait for nothing did no harm.
5. **The gap.** PR #71449 widened the `aio_write` guard to POSIX AIO but
   not the BlueFS wait guards.
6. **The fix.** Name the condition "some AIO backend exists" as
   `HAVE_AIO`, and use it at the four BlueFS sites. PR #71766 (a wait in
   `~FileWriter()`) fixes only the crash, not the durability hole.

Map: §5.2 reproduces #3–#4 on Linux; §5.3.1 proves #2 and steps 4–5;
§5.3.2 proves the durability cost; §5.4.3 measures both costs, A/B.

### 5.2 Report

#### 5.2.1 The observation

[Tracker #80501](https://tracker.ceph.com/issues/80501) (Willem Jan
Withagen, 2026-09-13, FreeBSD): `unittest_bluefs
--gtest_filter=BlueFS_wal.wal_v2_simulate_crash` crashes about once in
200 runs. Under AddressSanitizer it crashes every time within ~120
iterations:

```
==54046==ERROR: AddressSanitizer: heap-use-after-free
READ of size 8 at 0x5130000061a8 thread T4
    #0 aio_t::get_return_value()          src/blk/aio/aio.h:76
    #1 KernelDevice::_aio_thread()        src/blk/kernel/KernelDevice.cc:730

freed by thread T0 here:
    #9  std::list<aio_t>::~list()
    #10 IOContext::~IOContext()           src/blk/BlockDevice.h:79
    #11 BlueFS::FileWriter::~FileWriter() src/os/bluestore/BlueFS.h:481
    #12 BlueFS_wal_wal_v2_simulate_crash_Test::TestBody()
                                          src/test/objectstore/test_bluefs.cc:1339
previously allocated by thread T0 here:
    #7  std::list<aio_t>::push_back(aio_t&&)
    #8  KernelDevice::aio_write()         src/blk/kernel/KernelDevice.cc:1216
    #9  BlueFS::_flush_data()             src/os/bluestore/BlueFS.cc:4230
```

The device's completion thread reads an `aio_t` that the writer's
destructor already freed. The reporter's view: `fsync()` only *submits*
aios and never waits, so a `FileWriter` deleted without `close_writer()`
still has I/O in flight. Proposed fix
([PR #71766](https://github.com/ceph/ceph/pull/71766)): call
`aio_wait()` on each `IOContext` inside `~FileWriter()`.

The test ([`test_bluefs.cc:1300`](https://github.com/ceph/ceph/blob/v21.3.0/src/test/objectstore/test_bluefs.cc#L1300))
simulates a crash: 100 rounds of `append_try_flush` + `fsync`, then a
bare `delete writer` (comment: *"close without orderly shutdown,
simulate failure"*), then remount and verify the data. The bare delete
is on purpose: after a real crash nothing calls `close_writer()` either.

#### 5.2.2 Reproducing it

FreeBSD is not needed. The race depends only on the build
configuration, and Linux can copy it by hand (§5.3.1 shows these four
lines are the whole difference):

```bash
# in src/os/bluestore/BlueFS.cc (3 sites) and BlueFS.h (1 site):
sed -i 's|^#ifdef HAVE_LIBAIO$|#if 0 /* what FreeBSD sees */|' \
    src/os/bluestore/BlueFS.cc src/os/bluestore/BlueFS.h

cmake -DWITH_ASAN=ON -DWITH_TESTS=ON ..   # RelWithDebInfo
ninja bin/unittest_bluefs
export ASAN_OPTIONS=halt_on_error=1:abort_on_error=1
for i in $(seq 1 200); do
  bin/unittest_bluefs --gtest_filter='BlueFS_wal.wal_v2_simulate_crash' \
    > /dev/null 2>&1 || { echo "crash at iteration $i"; break; }
done
```

Two control builds: unmodified `main` (guards in), and the four guards
widened to `defined(HAVE_LIBAIO) || defined(HAVE_POSIXAIO)` (the fix in
§5.4). Results: §5.4.3.

### 5.3 Analysis

#### 5.3.1 Root cause, top to bottom

The report's chain starts one level too high. `fsync()` on Linux *does*
wait. The question is why it does not wait on FreeBSD.

```
completion thread reads a freed aio_t
 └─ why?   ~FileWriter() → ~IOContext() → list<aio_t>::~list() freed
           it while the kernel still owned the I/O   (BlueFS.h:473)
 └─ why was I/O still in flight after 100 fsync() calls?
           on Linux it cannot be: _fsync → _flush_bdev(h) →
           _wait_for_aio(h) → IOContext::aio_wait() blocks until
           num_running == 0                          (BlueFS.cc:4479)
 └─ so why is it in flight on FreeBSD?
           that block — _claim_completed_aios + _wait_for_aio —
           is wrapped in  #ifdef HAVE_LIBAIO,  and FreeBSD builds
           with HAVE_POSIXAIO, not HAVE_LIBAIO     (CMakeLists.txt:250)
           → on FreeBSD the wait is compiled out and fsync() returns
             the moment the aios are *submitted*
 └─ why did nothing notice for nine years?
           until PR #71449 (2026-09, same author) KernelDevice::aio_write
           was ALSO #ifdef HAVE_LIBAIO — so FreeBSD never submitted an
           aio at all; every write fell through to the synchronous
           path, and a wait for nothing was harmless
                                                (KernelDevice.cc:1171)
 └─ why is the guard wrong?
           2017-09: FreeBSD POSIX-AIO support lands   (9ae94e48be8)
           2017-11: "build bluestore w/o libaio" wraps the BlueFS
                    waits in HAVE_LIBAIO             (57e792bcae2)
           KernelDevice::aio_write was ALREADY #ifdef HAVE_LIBAIO
           (since 2016, before the port), so FreeBSD I/O was
           synchronous from day one and the BlueFS guards were
           consistent with that. PR #71449 widens one side and not
           the other — that is where the inconsistency is born
```

The bottom cause: the guard names one *implementation* of the AIO
interface, not the interface. `IOContext` puts its
`pending_aios`/`running_aios` lists and `aio_wait()` under the correct
two-backend guard. BlueFS just never calls them on the second backend.

The guarded sites (the fix changes all four):

| Site | What it removes on FreeBSD |
|---|---|
| [`BlueFS.cc:3333`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.cc#L3333) `_rewrite_log_and_layout_sync` | wait for the log rewrite before writing the new superblock |
| [`BlueFS.cc:4200`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.cc#L4200) | the definitions of `_claim_completed_aios` / `_wait_for_aio` |
| [`BlueFS.cc:4479`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.cc#L4479) `_flush_bdev(FileWriter*)` | the wait inside every `fsync()` |
| [`BlueFS.h:710`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.h#L710) | the declarations of the same two functions |

`_drain_writer()`
([`BlueFS.cc:4848`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.cc#L4848))
is *not* guarded; it calls `aio_wait()` directly. So `close_writer()`
is safe on FreeBSD, and only the bare `delete` crashes. The report saw
correctly that "close_writer drains, the destructor doesn't", but that
is not where the bug is.

#### 5.3.2 Why the crash is the small problem

What `fsync()` does per backend, on the current tree with PR #71449
applied:

```
   Linux (HAVE_LIBAIO)                    FreeBSD (HAVE_POSIXAIO)

   fsync(h)                               fsync(h)
   ├─ _flush_F        submit aio          ├─ _flush_F        submit aio
   ├─ _flush_bdev(h)                      ├─ _flush_bdev(h)
   │  ├─ _wait_for_aio  ◄── blocks ──┐    │  │   #ifdef HAVE_LIBAIO
   │  │    until num_running == 0    │    │  │   ... compiled out ...
   │  └─ bdev->flush()  fdatasync    │    │  └─ bdev->flush()
   └─ return 0                       │    │       io_since_flush is
                                     │    │       still false (the
   aio thread: kernel done ──────────┘    │       aio thread has not
                                          │       run) → returns 0
                                          │       WITHOUT fdatasync
                                          └─ return 0
                                                   ▲
                                          aio thread: kernel done, later
```

Two things go wrong on the right. Only the second is visible.

1. **The data is not durable when `fsync()` returns.** `KernelDevice::flush()`
   ([`KernelDevice.cc:504`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/kernel/KernelDevice.cc#L504))
   checks `io_since_flush`. The *completion* thread sets that flag. If
   the aio has not completed, the flag is false and `flush()` returns
   without calling `fdatasync`
   ([`:517`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/kernel/KernelDevice.cc#L517)).
   The write is neither complete nor synced, but the caller (RocksDB's
   WAL) is told it is. The code's own comment says so:
   *"we are not really protecting data here."*
2. **The `aio_t` lives longer than its owner.** No wait exists on the
   path, so the last `fsync()` before `delete writer` leaves the aio in
   flight. `~IOContext` frees the list node; the completion thread then
   reads it. This is the ASan report.

PR #71766 adds `aio_wait()` in `~FileWriter()`. That fixes (2) only.
`fsync()` on FreeBSD still returns before the data is on disk. The
destructor is the last point where a stale aio can cause a crash, so a
wait there makes the *test* pass. It does not make the *filesystem*
correct.

#### 5.3.3 Why Linux never sees it

`HAVE_LIBAIO` is true on every Linux build with libaio present
([`CMakeLists.txt:259`](https://github.com/ceph/ceph/blob/v21.3.0/CMakeLists.txt#L259)),
so all three waits are compiled in. The wake/wait protocol between
`try_aio_wake()`
([`BlockDevice.h:122`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/BlockDevice.h#L122))
and `aio_wait()`
([`BlockDevice.cc:62`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/BlockDevice.cc#L62))
is correct:

- The completion thread decrements `num_running` under the context
  lock. After that it touches neither `ioc` nor `aio[]`
  (KernelDevice.cc:755; a comment there says exactly this).
- So a waiter that sees `num_running == 0` knows the completion thread
  is done with every node in the list.
- `_claim_completed_aios` splices `running_aios` out *before* the wait
  and frees the spliced list *after* it. The splice relinks nodes and
  does not free them, so the completion thread's pointers stay valid.

No window on Linux.

### 5.4 Proposed solution

#### 5.4.1 The fix

Two commits.

**Commit 1: refactor, no behaviour change.** The condition "some AIO
backend is present" is written as
`defined(HAVE_LIBAIO) || defined(HAVE_POSIXAIO)` at nine sites in
`BlockDevice.{h,cc}` and once in cmake. Give it a name, next to where
the two backend flags are set:

```cmake
# CMakeLists.txt, right after HAVE_LIBAIO / HAVE_POSIXAIO are decided
if(HAVE_LIBAIO OR HAVE_POSIXAIO)
  set(HAVE_AIO ON)
endif()
```

It is exported through `acconfig.h` as `#cmakedefine HAVE_AIO`. Every
site that tested the pair now tests `#ifdef HAVE_AIO`. The backend
*selectors* in `aio.h`/`aio.cc` (`#if HAVE_LIBAIO … #elif
HAVE_POSIXAIO`) stay as they are: they pick an implementation, while
`HAVE_AIO` only says one exists. Preprocessed `BlockDevice.cc` before
and after: byte-identical.

**Commit 2: the fix, four lines.**

```diff
 // src/os/bluestore/BlueFS.cc  (3 sites)  and  BlueFS.h  (1 site)
-#ifdef HAVE_LIBAIO
+#ifdef HAVE_AIO
```

Now the guard says what these sites mean — *there are aios to wait
for* — and does not name one backend. A third backend cannot bring the
bug back. The fix restores the `fsync()` wait on the platform that
PR #71449 just made asynchronous. On Linux `HAVE_AIO` equals
`HAVE_LIBAIO`, so nothing changes.

**PR #71766 is still useful, not redundant.** Public `flush()` submits
without waiting on every platform. So `flush(); delete writer;` (flushed,
never fsynced) would hit the same UAF on Linux today. Nothing in-tree
does that, and `close_writer()` is the documented contract
(`// NOTE: caller must call
BlueFS::close_writer()`, [`BlueFS.h:467`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueFS.h#L467)).
But only the destructor wait covers that case. It does not make
`fsync()` honest; that needs the guard fix.

#### 5.4.2 Why it is safe

| Where | Effect |
|---|---|
| Linux | No-op. `HAVE_LIBAIO` is already defined; the new condition gives the same result. Object code is byte-for-byte the same. |
| FreeBSD | Enables code that already compiles. `_claim_completed_aios` and `_wait_for_aio` use only `IOContext` members (`running_aios`, `aio_wait()`) that `BlockDevice.h` already provides under `HAVE_POSIXAIO`. Neither function uses a libaio-specific type. |
| FreeBSD *without* PR #71449 | No behaviour change. `aio_write` still takes the synchronous path, `num_running` is always 0, and `aio_wait()` returns at once. |

**It fixes both problems at once.** After the wait, the completion
thread has run (that is what the wait waits for). So `io_since_flush` is
set when `flush()` is called, and `fdatasync` is issued. And the
`aio_t` list is empty when the destructor runs.

#### 5.4.3 Validation

Builds of `unittest_bluefs` on one host (c28, Fedora 42, gcc 15,
RelWithDebInfo + ASan). A–C use `main` at `a2c71ca9282`; D is rebased
on `44fded082ce`. Each is run 200× with `ASAN_OPTIONS=halt_on_error=1`:

| Build | Guards | Simulates | Result |
|---|---|---|---|
| A · `main` unmodified | in | Linux today | **0** crashes |
| B · guards forced to `#if 0` | out | FreeBSD + PR #71449 | **23** crashes, first at iteration 2 |
| C · guards widened (§5.4.1) | in, both backends | FreeBSD with this fix | **0** crashes — binary byte-identical to A (same md5) |
| D · `HAVE_AIO` form (§5.4.1), rebased on `44fded082ce` | in, both backends | the two commits as proposed | **0** crashes; `_flush_bdev` under FreeBSD macros contains the wait; `-fsyntax-only` clean |

`nm -C` confirms `_wait_for_aio` is present in A and C and absent in B:
2 symbols, 0, 2.

**Arm B reproduces the tracker** at ~11 % per run, about 20× the
reporter's 1 in 200 (ASan and a faster host widen the window). The
Linux ASan stack adds one fact to the tracker's stack. The freed `aio_t`
was allocated by this call chain:

```
many_small_writes:1050
 └─ BlueFS::_fsync          ◄── the LAST fsync(); it returned without waiting
     └─ _flush_F
         └─ _flush_envelope_F
             └─ _flush_data
                 └─ KernelDevice::aio_write
```

The UAF site is one frame earlier than on FreeBSD:
`get_next_completed` writing `paio[i]->rval`
([`aio.cc:110`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/aio/aio.cc#L110)),
not `get_return_value` reading it. libaio's `io_event.obj` still points
at the freed node, so the first access faults instead of the second.

**The durability hole, measured.** A bpftrace script on the same
binaries, five runs each. Uprobes: `BlueFS::fsync` entry/return,
`libc:fdatasync`, and the return of `aio_queue_t::get_next_completed`.

| | `fsync()` calls | returned **without any `fdatasync`** |
|---|---|---|
| A · guards in | 95 | **0** |
| B · guards out | 95 | **13** |

In B, one `fsync()` in seven returns 0 with no wait for its aio and no
`fdatasync`. `KernelDevice::flush()` saw `io_since_flush == false` (the
completion thread had not run yet) and took its early exit. In A, the
wait ensures the completion thread *has* run before `flush()`, so the
flag is always set.

PR #71766's destructor `aio_wait()` would take arm B's crashes from 23
to 0 and leave the 13 unchanged.

#### 5.4.4 Takeaways

- **A guard that names an implementation is a hidden bug for every
  other implementation.** In 2017 `HAVE_LIBAIO` meant "we have async
  I/O", because libaio was the only one. When a second backend came,
  every such guard needed a decision: is this block about *libaio*, or
  about *async I/O*? The FreeBSD port decided correctly in
  `BlockDevice.h`. `BlueFS.cc` and `KernelDevice.cc` were never
  checked; they agreed with each other only because both were wrong in
  the same way. A named condition (`HAVE_AIO`) removes the need to
  decide site by site.
- **A code path that never runs can hide a wrong guard for years.**
  For nine years FreeBSD's `aio_write` was synchronous, so the missing
  wait had nothing to wait for. PR #71449 made the I/O asynchronous, and
  the missing wait became a real bug. Both PRs are from the same author,
  weeks apart; the second diagnoses a result of the first.
- **Fix the broken promise, not the place where the crash shows.**
  The UAF is in the destructor. The broken promise is `fsync()`
  returning early. A wait in the destructor makes the test pass and
  leaves the WAL non-durable. The ASan trace points at the *last* access
  to the freed object; the bug is at the *first* place the wait should
  have happened.
- **Read the platform's build flags before its stack trace.** This
  whole bug follows from one line of `CMakeLists.txt`.

## 6. Tracker #72848 — a blob merge that assumes checksum chunks are never split

[Issue](https://tracker.ceph.com/issues/72848) · one abort in a rados qa run
· tentacle dev `20.3.0-2326-g0672d1a6` · component BlueStore (elastic shared
blobs) · fix: one guard · Status: fix and regression test local on
`wip-72848-merge-blob-csum`, upstream PR pending, tracker still New

### 6.1 The story in one view

`merge_blob()` walks a blob's pextents, but copies its checksums in whole
csum chunks. If one csum chunk is split across two pextents, there is no
whole chunk to copy, and the OSD aborts. `can_merge_blob()` never checks
for this.

```
      write path (object a)                  clone path (dup_esb)
      ------------------------------------   -----------------------------------
 #1   alloc hint SEQUENTIAL_READ+IMMUTABLE
      -> csum chunk 32K > min_alloc 4K
 #2   blob A is shared by a clone, so the
      next 32K goes to a new blob B, same
      blob_start as A; fragmented free
      space -> 32K stored as two pextents
 #3                                          make_range_shared_maybe_merge():
                                             B + shared A at the same blob_start
 #4                                          can_merge_blob(A, B) -> true
                                             (no csum alignment check)
 #5                                          merge_blob -> move_data(len 0x3000)
                                             0x3000 % 0x8000 != 0 -> assert, abort
 #6   fix                                    can_merge_blob -> false
                                             -> make_blob_shared(B), always correct
```

1. **Normally** the csum chunk is `block_size` ≤ `min_alloc_size`, so every
   pextent boundary is also a chunk boundary. **#1** breaks that: the hint
   makes the chunk 32 KiB.
2. **#2** puts a pextent boundary *inside* a chunk.
3. **#3–#5**: the next clone tries to merge B into A, and the merge aborts.
   Without the assert it is worse: an AU that is never freed.
4. **The gap:** `can_reuse_blob()` checks chunk alignment of logical
   offsets; `can_merge_blob()` checks none. **Fix (#6):** refuse the merge; the caller falls back to
   `make_blob_shared()`.

Proof: §6.2 reproduces #1–#5 (a unit test and an aged store) and shows
blob B on disk. §6.3 shows
why the chunk can be split and why qa finds it. §6.4 is the fix and its
validation.

### 6.2 Report

#### 6.2.1 The abort

`ceph_test_objectstore` aborted once, inside a clone, in the randomised
synthetic workload:

```
BlueStore.cc: 2835: FAILED ceph_assert((len % (1 << csum_chunk_order)) == 0)
 in function 'BlueStore::Blob::merge_blob(...)::<lambda(uint32_t, uint32_t)>'

 3: BlueStore::ExtentMap::make_range_shared_maybe_merge(...)+0x1d7
 4: BlueStore::ExtentMap::dup_esb(...)+0x12f
 5: BlueStore::_do_clone_range(...)+0x1ed
 6: BlueStore::_clone(...)+0x7f3
 7: BlueStore::_txc_add_transaction(...)+0x15fb
11: StoreTestBase::doSyntheticTest(...)+0x560
```

`dup_esb` is the elastic-shared-blob clone path
(`bluestore_elastic_shared_blobs`, default `true`). It must make every
source blob shared. Merging with a neighbour is an optional shortcut:

```
dup_esb -> make_range_shared_maybe_merge()
             for each unshared blob in the range:
               find_mergable_companion()   (a shared blob, same blob_start)
                 ├─ none, or can_merge_blob() = false
                 │    -> make_blob_shared()        normal path, always correct
                 └─ can_merge_blob() = true
                      -> merge_blob()
                           -> move_data() per pextent
                                -> ceph_assert(len % csum_chunk == 0)   abort
```

So `can_merge_blob()` returning `false` is always safe: it leads to the
path BlueStore takes all the time.

#### 6.2.2 Unit reproducer

`ExtentMapFixture` in `src/test/objectstore/test_bluestore_types.cc` builds
an unmounted `BlueStore` and calls `ExtentMap::dup_esb()` directly — no
device, no KV store, deterministic. A helper `write_blob()` does what the
write path does to a new blob: set a 32 KiB csum chunk, set one csum slot,
store the allocator's fragments unchanged, add the lextent, take a ref.
Four calls:

```cpp
t_onode a = create(), c1 = create(), c2 = create();

write_blob(a, 0, 0, csum_chunk, {csum_chunk});                  // blob A
clone(a, c1, csum_chunk);                                       // A -> shared
write_blob(a, 0, csum_chunk, 2 * csum_chunk, {0x3000, 0x5000}); // blob B
clone(a, c2, 2 * csum_chunk);                                   // -> merge
// clone(from, to, len) = dup_esb(from, to, off 0, len, dstoff 0)
```

Blob B is written at blob offset 32 KiB of a 64 KiB blob that starts at 0
(what `suggested_boff` does, §6.3.2), so A and B share one csum grid. The
fragments `{0x3000, 0x5000}` are the bug; `{0x8000}` is the aligned
control, and the test keeps both:

| case | `can_merge_blob()` | result |
|---|---|---|
| aligned, `{0x8000}` | true | merged: A grows to 64 KiB, B is gone |
| fragmented, no fix | true | abort: `move_data(pos 0x8000, len 0x3000)` |
| fragmented, with fix | false | B becomes its own shared blob (`sbid 2`); csum item intact |

Run it with the test commit from `wip-72848-merge-blob-csum`:

```bash
ninja -C build unittest_bluestore_types
build/bin/unittest_bluestore_types \
  --gtest_filter=ExtentMapFixture.merge_blob_csum_chunk_unaligned
```

Without the fix, the test stops at `ASSERT_FALSE(can_merge_blob(...))`.
Change it to `EXPECT_FALSE` and the clone gives the reported abort — same
chain, same `dup_esb+0x12f` offset:

```
BlueStore.cc: FAILED ceph_assert((len % (1 << csum_chunk_order)) == 0)
 5: BlueStore::Blob::merge_blob(...)
 6: BlueStore::ExtentMap::make_range_shared_maybe_merge(...)
 7: BlueStore::ExtentMap::dup_esb(...)+0x12f
```

With the fix: `[ OK ]`.

#### 6.2.3 End to end: it needs an aged store

The same hinted write-clone-write-clone through `queue_transactions()` on a
fresh real store does not fail, even with the fragmentation knob:

| setting | value |
|---|---|
| config | `min_alloc_size` 4096, crc32c, `max_blob_size` 64 KiB, `bluestore_allocator = stupid`, `bluestore_debug_small_allocations = 4` |
| result | 32 objects, 32 merges, 0 aborts |

The knob shortens each `allocate_int()` result, and only the `stupid`
allocator honours it. But on a fresh device the next result is physically
adjacent, and `StupidAllocator::allocate()` merges it back into one
pextent. The knob can only fragment space that is already fragmented.

So fragment the free space for real (2 GiB data device, RocksDB on its own
`block.db` so that filling the data device does not starve it):

```
0. fresh store: write hinted 0~0x8000, clone     -> blob A shared
1. fill: 1 MiB objects until < 5 MiB free,
         then 64 KiB, then 32 KiB until < 32 KiB free
2. checkerboard 32 of the 64 KiB fillers:
   16 KiB zeroed, 4 KiB kept                     -> every free run < 32 KiB
3. write hinted 0x8000~0x8000, clone             -> 2 pextents -> abort
```

On a tree without the fix, step 3 aborts through the production path, with
no debug knob:

```
BlueStore.cc: 2845: FAILED ceph_assert((len % (1 << csum_chunk_order)) == 0)
 2: BlueStore::ExtentMap::make_range_shared_maybe_merge(...)
 3: BlueStore::ExtentMap::dup_esb(...)
 4: BlueStore::_do_clone_range(...)
 5: BlueStore::_clone(...)
 7: BlueStore::queue_transactions(...)
```

It takes 82 s (the unit case takes milliseconds, so the unit case is the one
in the suite), but it proves ordinary use reaches the bug.

#### 6.2.4 Blob B on disk

Nothing on disk is malformed. The onode (same in both stores) carries the hint in one byte
(format: [§7 of the on-disk format post]({% post_url 2026-08-07-bluestore-v21-ondisk-format %})):

```
80 80 04            size = 0x10000
80 80 80 02         expected_object_size = 4 MiB
80 80 08            expected_write_size  = 128 KiB
24                  alloc_hint_flags = SEQUENTIAL_READ (0x04) | IMMUTABLE (0x20)
```

That byte `24` makes `_choose_write_options()` use `ctz(expected_write_size)`
instead of `block_size_order`; `_do_alloc_write()` then caps it at
`ctz(write length)` = 15 here. Blob B from the
aged store:

```
   03                    extents: 3
   ff ff ff ff ff ff ff ff ff 01   lba INVALID_OFFSET (hole)
   23                    length = 0x8000
   52 ff 07 00           lba 0x3ffa9000
   17                    length = 0x5000
   34 ff 07 00           lba 0x3ff9a000
   0f                    length = 0x3000
   04 04 0f              FLAG_CSUM, crc32c, csum_chunk_order 15 (32 KiB)
   08                    csum_data: 8 B = TWO items
   00 00 00 00 b1 41 77 79
```

Two csum items, three pextents (a hole, then 20 KiB + 12 KiB of data). This
order is what the allocator returned; the unit case (§6.2.2) builds the
mirror image, `0x3000` + `0x5000`, which the diagrams use. Either way the
first `move_data()` gets less than one whole chunk. On a fresh store the same blob has one 32 KiB data pextent (`extents: 2`) and
byte-identical `csum_data`. No field ties pextents to csum items: for an
uncompressed blob the logical length is not stored (it is the sum of pextents), and the item count
is just `csum_data.length() / 4`. So no on-disk check can catch this.

### 6.3 Analysis

#### 6.3.1 Root cause, top to bottom

```
clone aborts inside merge_blob
 └─ why?   move_data() copies csum data in whole chunks and asserts the
           pextent it gets is chunk-aligned               (BlueStore.cc:2845)
 └─ why an unaligned pextent?
           merge_blob calls move_data(src_pos, src_it->length) once per
           pextent; pextents are min_alloc granular, csum items are not
 └─ why is the chunk bigger than min_alloc?
           SEQUENTIAL_READ + IMMUTABLE hint -> _choose_write_options() sets
           csum_order from ctz(expected_write_size); _do_alloc_write()
           caps it at ctz(write length)                   (BlueStore.cc:17876)
 └─ why is one chunk split?
           _do_alloc_write() stores the allocator's PExtentVector as-is;
           fragmented space returns 32K as 0x5000 + 0x3000 (BlueStore.cc:17645)
 └─ why was the merge tried?
           can_merge_blob() checks same csum order, same tracker au_size,
           disjoint extents — never chunk alignment       (BlueStore.cc:2720)
```

The cause is a missing precondition, not a wrong computation.

#### 6.3.2 One blob, three views

A blob describes its range three times. For blob B of the unit case (§6.2.2):

```
csum chunk 0x8000, min_alloc 0x1000

               0                               0x8000      0xb000       0x10000
  csum_data    [====== item 0: no data =======][====== item 1: the data ======]
  pextents     [========== hole ==============][= 0x3000 =][===== 0x5000 =====]
  use tracker  [============ au 0 ============][============ au 1 ============]
                                                           ^
                                                  pextent boundary inside item 1
```

**Where the hole and the shared `blob_start` come from.** No 64 KiB blob
is ever allocated. B gets 32 KiB of disk. The write path *places* B's data
in the second half of a 64 KiB blob, so B lines up with A.
`blob_start = logical_offset − blob_offset` (`BlueStore.h:918`):

```
2nd write: object 0x8000~0x8000; A is shared → can_reuse_blob() says no → new blob B

_do_alloc_write(), new blob                                  (BlueStore.cc:17472)
  suggested_boff = logical_offset % max_blob_size      (no padding: b_off0 == b_off, :17268)
                 = 0x8000 % 0x10000 = 0x8000
  checks: on the csum grid (0x8000 % 0x8000 == 0), fits in 64 KiB, > b_off 0
  → B's data goes to blob offset 0x8000; the allocator is asked for 0x8000

object offset  0x0000            0x8000            0x10000
               |                 |                 |
blob A         [ 32 KiB         ]                        blob_start = 0x0000 - 0x0000 = 0
blob B         [ hole, no disk  ][0x3000 | 0x5000 ]      blob_start = 0x8000 - 0x8000 = 0
                                  └ allocator's pieces (unit-case order)
```

The code comment says why: *"try to align blob with max_blob_size to
improve its reuse ratio, e.g. in case of reverse write"* — a later write to
`0x0~0x8000`, made before B is shared, could fill B's hole. A was not shifted: its `suggested_boff`
is `0 % 0x10000 = 0`, not above `b_off 0`. The next clone looks for merge
partners by `blob_start` (`find_mergable_companion()`), so A and B meet
there, on one csum grid.

`merge_blob()` walks the **pextent** row but copies the **csum** row in
whole items:

```cpp
auto move_data = [&](uint32_t pos, uint32_t len) {
  if (src_blob.has_csum()) {
    ceph_assert((pos % (1 << csum_chunk_order)) == 0);
    ceph_assert((len % (1 << csum_chunk_order)) == 0);   // <-- 72848
    ...
  }
  ...
};
...
move_data(src_pos, src_it->length);      // called per pextent
```

It needs *every pextent to start and end on a chunk boundary*. Nothing
states this. Three mechanisms usually give it:

| mechanism | gives | holds with the hint? |
|---|---|---|
| `get_release_size()` = `max(csum chunk, min_alloc)` | no hole *inside* a chunk | yes |
| allocator granularity | pextents are `min_alloc_size` multiples | yes |
| `csum_order = block_size_order` | chunk ≤ `min_alloc_size` | **no** |
| `can_merge_blob()` | — | **never checked** |

The hint rule in `_choose_write_options()`: `SEQUENTIAL_READ` without
`RANDOM_READ`, plus `IMMUTABLE` or `APPEND_ONLY`, and no `RANDOM_WRITE`
→ `csum_order = max(min_alloc_size_order, ctz(expected_write_size))`.
(Compressed blobs can also have big chunks, but they are never merge
candidates: `scan_shared_blobs()` and `make_range_shared_maybe_merge()`
skip them.)

The write path already has the right guard, in `can_reuse_blob()`:

```cpp
// Currently for the sake of simplicity we omit blob reuse if data is
// unaligned with csum chunk. Later we can perform padding if needed.
if (get_blob().has_csum() &&
   ((b_offset % get_blob().get_csum_chunk_size()) != 0 ||
    (end % get_blob().get_csum_chunk_size()) != 0)) {
  return false;                                   // can_reuse_blob()
}
```

But it checks *logical* offsets. B's write (`b_off 0x8000`, length `0x8000`)
passes. The split is a *physical* boundary that the allocator adds later.
`can_merge_blob()` needs the physical version of this check.

#### 6.3.3 Why qa finds it and a cluster rarely does

`SyntheticWorkloadState::touch()` gives *every* object a random alloc hint:

```cpp
boost::uniform_int<> u(17, 22);
boost::uniform_int<> v(12, 17);
t.set_alloc_hint(cid, new_obj, 1ull << u(*rng), 1ull << v(*rng),
                 get_random_alloc_hints());
```

| draw | probability |
|---|---|
| `SEQUENTIAL_READ` without `RANDOM_READ` | 1/4 |
| an `IMMUTABLE`/`APPEND_ONLY` bit | 3/5 |
| no `RANDOM_WRITE` | 3/4 |
| → hint that raises the csum order | 9/80 ≈ 11% |
| `expected_write_size` (4K–128K) above 4K `min_alloc_size` | 5/6 of those |
| → oversized csum chunk | ~9% of objects |

`StoreTest.Synthetic` runs 10 000 ops (matrix rows: 50 000); half fragment
the device (write/zero/truncate/unlink), 10% clone. A hit is only a matter
of time — one so far.

In production it needs the same two things: an immutable, sequential-read
hint (RGW and CephFS issue these) and fragmented free space. Both are normal
on an aged OSD and absent on a fresh one. That is how it survived years of
qa.

### 6.4 Proposed solution

#### 6.4.1 The fix

`can_merge_blob()` already walks the dissolved blob's valid extents for the
disjointness test. Add the alignment check there — two compares per extent.
`csum_chunk_size` is 0 when the blob has no csum. Only the dissolved blob is
checked: `merge_blob()` never moves the survivor's extents.

```cpp
  while (xi != xe.end() && yi != ye.end()) {
    if (xp <= yp) {
      if (yp < xp + xi->length) {
        // collision
        can_merge = false;
        break;
      }
+     if (csum_chunk_size != 0 &&
+         ((xp % csum_chunk_size) != 0 ||
+          (xi->length % csum_chunk_size) != 0)) {
+       // x's extent splits a csum chunk; move_data() could not move it
+       can_merge = false;
+       break;
+     }
      xp += xi->length;
      ++xi;
```

The same test goes into the trailing loop (x extents that y never reached).

#### 6.4.2 Why it is safe

| question | answer |
|---|---|
| does refusing change anything? | No. `find_mergable_companion()` returning `nullptr` already takes the same `make_blob_shared()` path; it is the normal case. |
| why not just relax the assert? | **Use tracker: wrong.** Both fragments sit in one AU and are both valid (a sub-AU hole cannot exist); each adds `src_tracker_aus[i]`, so the count never reaches zero and the AU is never freed. **Csum copy: right only by an unwritten invariant** (no chunk is ever co-owned, which `Blob::copy_from()` also relies on). A crash fix should not start depending on it. |
| what does it cost? | The merge is skipped only for chunk-split blobs: hinted objects (~9% in qa) on fragmented space. Everything else still merges; the test checks it. |
| a better fix later? | Make `move_data()` copy each csum item at most once (watermark) and add the tracker as one array. ~15 lines, deletes both asserts — but it depends on that same invariant, so it needs its own tests. Deferred. |

#### 6.4.3 Validation

| | without the fix | with the fix |
|---|---|---|
| `can_merge_blob()`, fragmented pair | true | **false** |
| the clone | abort at `BlueStore.cc:2845` | two shared blobs, csum item intact |
| aligned pair | merges | still merges |
| `unittest_bluestore_types` | — | **154/154** |
| `ceph_test_objectstore`, qa filter | — | 180 passed, 4 skipped, 68 min |
| — synthetic matrix tests | — | **61/61** (44 min) |
| aborts / signals in that run | — | **0** |
| guard rejections in that run | — | **0** |
| aged-store clone (§6.2.3) | abort in `queue_transactions()` | succeeds, data verified |

Four `ceph_test_objectstore` tests fail on that branch (`CompressionTest`,
`BlueStoreReconstructAllocationsTest`, `BluestoreStatFSTest`,
`garbageCollection`), the same way with and without the patch.

Zero rejections: the qa run does build oversized chunks
(`csum_chunk=0x2000, min_alloc=0x1000`) but never fragments one, since
nothing drains the device. So the run shows the guard is free; the two
reproducers prove the mechanism.

#### 6.4.4 Takeaways

- **Code that moves one view of a blob must respect the coarsest view.**
  `merge_blob()` walks pextents and copies csum chunks; only an assert held
  that contract.
- **An invariant built from three unrelated mechanisms breaks when one
  changes.** One alloc hint removed the third.
- **Copy the first user's guards.** `can_reuse_blob()` had the alignment
  check; `can_merge_blob()`, a second user of the same layout, did not.
- **Deleting the assert is not a fix.** It turns a crash into space that is
  never freed — much harder to find.
- **`bluestore_debug_small_allocations` does not fragment a fresh store.**
  Only `StupidAllocator` honours it (not the default `hybrid`), and it
  coalesces adjacent results.

## 7. Tracker #78144 — a unit test that aborts because a syscall was denied

[Issue](https://tracker.ceph.com/issues/78144) · `unittest_bluefs_ex` under
`make check` on Ubuntu 24.04 · component BlueStore (test) · one of five
tickets from one environment defect · Status: probe-and-skip patch local and
validated, not submitted; the sibling ticket's PR does not cover this one

### 7.1 The story in one view

The noble build container denies `io_getevents(2)`. BlueStore's aio thread
aborts on that error, two `fork()`s below the assertion that reports it. So
the test fails at line 180, and the message says nothing about aio. The fix
probes aio once, in the outer process, and skips the test.

```
outer (gtest)         middle process        grandchild            bstore_aio thread
-------------         --------------        ----------            -----------------
[fix] probe aio;                                                                      #8
GTEST_SKIP, no fork

fork_for_test ---->   create bdev
                      fork ------------>    add_block_device
                                            KernelDevice::open
                                            _aio_start ---->      io_getevents(),     #1
                                                                  timeout 250 ms
                                                                  filter: -EPERM      #2
                                            SIGABRT <------       ceph_abort          #3
                                            (no mkfs(), no
                                            _exit(107))
                      waitpid: wants 107
                      gets !WIFEXITED,
                      exits 107 itself                                                #4
waitpid: wants 0
gets 107: FAIL at
test_bluefs_ex.cc:180                                                                 #5
```

1. **#1** Opening a block device starts the `bstore_aio` thread. It polls
   `io_getevents(2)` with a 250 ms timeout (`bdev_aio_poll_ms`).
2. **#2** In the noble container, a syscall filter (seccomp, or an
   AppArmor/LSM policy) denies that call with `EPERM`. `io_setup(2)` still
   succeeds.
3. **#3** `_aio_thread()` treats every error except `EINTR` as fatal, so it
   aborts. The grandchild dies before `mkfs()`. It never reaches the
   compaction or its `_exit(107)`.
4. **#4** The middle process sees `WIFEXITED` false and exits 107 itself.
5. **#5** The outer process sees a bad exit status and fails at line 180.
   The same defect breaks every test that opens a BlueStore block device; five were filed as separate tickets.
6. **What should prevent it:** a test that needs aio should skip when aio
   is unusable. PR #70572 (for sibling #78148) adds a probe, but it only
   turns the abort into an error return. This test still fails. Its skip is
   an `exit 77` in a shell script, which a gtest binary cannot use.
7. **The gap:** with a zero timeout and an empty ring, libaio returns 0
   without a syscall, so a zero-timeout probe reports aio as healthy. And a
   skip decided in the grandchild can only change an exit code.
8. **#8 The fix:** `probe_libaio()` with a 1 ms timeout, in the outer
   process before any fork, then `GTEST_SKIP()`.

Map: §7.2 shows the log and reproduces #1–#5 on a healthy machine. §7.3
proves #2–#3, step 7 (the libaio branch) and step 6 (PR #70572). §7.4 is the
fix (#8) and its validation.

### 7.2 Report

#### 7.2.1 The observation

`unittest_bluefs_ex` fails on noble and passes everywhere else. The test
body never runs:

```
BlueFS_ex.test_interrupted_compaction
KernelDevice.cc: 718: ceph_abort_msg("got unexpected error from io_getevents")
 3: KernelDevice::_aio_thread()
 4: KernelDevice::AioCompletionThread::entry()
...
test_bluefs_ex.cc:180: Failure
Value of: (((stat) & 0xff00) >> 8) == 0
```

Line 718 is in the reporter's tree. On main today the same abort is at
lines 699–701.

The abort and the failure are three processes apart; this is why the report
is hard to read. The test forks twice (diagram in §7.1). The grandchild
should kill itself mid-compaction with `_exit(107)`, because the test checks
that BlueFS recovers from an interrupted log compaction. Here it aborts
before `mkfs()`, on the first `io_getevents()`.

#### 7.2.2 Reproducing it

The denial comes from the environment, so on a working machine you inject
it. libaio returns `-errno`, so the shim is one function:

```c
/* deny_aio.c — what the noble container's syscall filter does */
#define _GNU_SOURCE
#include <libaio.h>
#include <errno.h>
int io_getevents(io_context_t ctx, long min_nr, long nr,
                 struct io_event *events, struct timespec *timeout)
{
    return -EPERM;
}
```

```bash
gcc -shared -fPIC -o deny_aio.so deny_aio.c
LD_PRELOAD=$PWD/deny_aio.so bin/unittest_bluefs_ex
```

On a machine where aio works, this reproduces the ticket exactly: the same
abort, then the same `Actual: false` at line 180. Fedora 42 without the
shim: 8 runs, 8 passes, ~50 s each. The test is fine; the environment is
not.

### 7.3 Analysis

#### 7.3.1 Root cause, top to bottom

```
unittest_bluefs_ex reports a bad exit status at line 180
 └─ why?   the grandchild died of SIGABRT rather than _exit(107), so
           WIFEXITED is false and the middle process exits 107 itself
 └─ why did it abort?
           get_next_completed() retries -EINTR internally (aio.cc:105);
           _aio_thread() treats every other negative return as fatal
                                              (KernelDevice.cc:699-701)
 └─ what did it get?
           -EPERM from io_getevents(2), on the first poll after the
           device was opened
 └─ why EPERM?
           the kernel's io_getevents has no EPERM of its own — its errors
           are EINVAL, EFAULT, EINTR, ENOSYS — so it came from a syscall
           filter (seccomp, or an AppArmor/LSM policy) in the noble
           build container
 └─ why does every poll hit it?
           BlueStore polls with bdev_aio_poll_ms = 250, and any non-zero
           timeout issues the syscall (§7.3.2)
```

Proven vs. inferred for `EPERM`:

- #78144's own log has no errno: the fixture sets `log_to_stderr false`.
- #78148 proves it: `_aio_thread got (1) Operation not permitted`, same
  builder run, 24 seconds earlier.
- For #78144 it is inferred from the identical abort site. The shim of
  §7.2.2 reproduces #78144's output exactly. That is as close to proof as
  the log allows.

#### 7.3.2 Which call is denied, and which is not

The sibling ticket says the kernel has two paths, one of them
policy-checked. In fact the split is in userspace, inside libaio.
Disassembly of libaio 0.3.111 (Fedora 42):

```
io_getevents@@LIBAIO_0.4:
   cmpl  $0xa10a10a1,0x10(%rdi)   ; ring->magic == AIO_RING_MAGIC ?
   cmpq  $0x0,(%r8)               ; timeout->tv_sec  == 0 ?
   cmpq  $0x0,0x8(%r8)            ; timeout->tv_nsec == 0 ?
   mov   0xc(%rdi),%eax
   cmp   %eax,0x8(%rdi)           ; ring->head == ring->tail ?
   je    -> xor %eax,%eax ; ret   ; all yes: return 0, no syscall at all
   jmp   -> syscall
```

```
io_getevents(ctx, min_nr, nr, events, timeout)
   │
   ├── timeout == {0,0} AND ring empty ──> return 0   no syscall issued, so
   │                                                  a zero-timeout probe
   │                                                  reports aio as healthy
   │
   └── anything else ────────────────────> syscall ─> denied, -EPERM, so every
                                                      250 ms BlueStore poll dies
```

So the probe in §7.4.1 uses a 1 ms timeout, not the cheaper zero.

**A zero-timeout poll loop is not a workaround.** The no-syscall branch
cannot harvest anything. It only answers "the ring is empty". Check: I
submitted a write, waited for it to land, then polled with a zero timeout.
It returned the completion, so it took the syscall. Such a loop works only
while there is nothing to collect.

#### 7.3.3 One cause, five tickets, two fixes

`io_setup(2)` succeeds and `io_getevents(2)` does not. So every test that
opens a BlueStore block device dies the same way. Five tickets were filed
on the same day; #78144 and #78148 are 24 seconds apart in one builder run:

| ticket | test | project | needs |
|---|---|---|---|
| #78148 | `safe-to-destroy.sh` | RADOS | shell-level skip — has [PR #70572](https://github.com/ceph/ceph/pull/70572) |
| #78144 | `unittest_bluefs_ex` | bluestore | gtest-level skip — **this section** |
| #78145/6/7 | `run-rbd-unit-tests-*.sh` | rbd | same abort, unaddressed |
| #77592 | umbrella: `unittest_bluefs`, `unittest_bdev`, and more | Dashboard | filed 2026-06-23; also lists tox failures with other causes |

PR #70572 fixes #78148. For #78144 it improves the output but does not fix
the test. Its probe in `aio_queue_t::init()` turns the abort into an error
return:

```
with PR #70572, unittest_bluefs_ex:
 grandchild   aio_queue_t::init() probe fails -> error return
              KernelDevice::open() fails -> add_block_device() fails
              "test_bluefs_ex.cc:140: Failure", exits 0 (not 107)
 middle       still exit(107)
 outer        ASSERT_TRUE still fails at line 180
```

The diagnostics are better: a named source line and a new message,
`io_getevents(2) is not permitted`, instead of a `SIGABRT`. The test is
still red. The PR's CTest skip is an `exit 77` in a shell script; a gtest
binary gets nothing from it. So #78144 shares a cause with #78148, but not
a fix. Closing it as a duplicate would mark it resolved while it still
fails.

### 7.4 Proposed solution

#### 7.4.1 The fix

Probe once, in the outer process, before either fork. A skip decided in the
grandchild cannot be reported; it can only change an exit code.

```cpp
static int probe_libaio()
{
#if defined(HAVE_LIBAIO)
  io_context_t ctx = 0;
  int r = io_setup(1, &ctx);
  if (r < 0) {
    return r;
  }
  io_event event;
  struct timespec timeout = {0, 1000 * 1000}; // 1ms — must be non-zero
  r = io_getevents(ctx, 1, 1, &event, &timeout);
  io_destroy(ctx);
  if (r < 0) {
    return r;
  }
#endif
  return 0;
}
```

```cpp
TEST_F(BlueFS_ex, test_interrupted_compaction)
{
  int aio_probe = probe_libaio();
  if (aio_probe < 0) {
    GTEST_SKIP() << "libaio is unusable in this environment ("
                 << cpp_strerror(aio_probe)
                 << "); BlueFS cannot open a block device here";
  }
```

`GTEST_SKIP` exits 0. CTest records a pass, and the skip shows in the
test's own output. This is on purpose. `exit 77` reads as a skip only when
the test has CMake's `SKIP_RETURN_CODE` property, and `SKIP_RETURN_CODE`
appears nowhere in Ceph's build. `safe-to-destroy.sh` is registered with a
plain `add_ceph_test`, so PR #70572's `exit 77` would today be reported as a
failure.

#### 7.4.2 What was ruled out

| option | why not |
|---|---|
| `bdev_aio = false` | The option exists and is documented `advanced`, but `KernelDevice::open()` answers it with `ceph_abort_msg("non-aio not supported")` (KernelDevice.cc:227). Verified by running it: the test dies on that abort instead. The option is a trap. |
| zero-timeout poll loop | Cannot collect completions (§7.3.2). |
| wait for PR #70572 | Leaves this test failing (§7.3.3). |

#### 7.4.3 Validation

The shim stands in for the noble policy:

| scenario | result |
|---|---|
| unpatched + shim | `ceph_abort_msg(...)`, then `Actual: false` at line 180 — the ticket, exactly |
| patched + shim | `[ SKIPPED ]` with the reason, exit 0 |
| patched, no shim | `[ OK ] ... (48620 ms)`, exit 0 — the test still really runs |
| unpatched, no shim | 8 runs, 8 passes |

### 7.5 Takeaways

- **The fix is a skip, and a skip is not a fix.** A green `make check` on
  noble then means BlueStore was never tested there. The environment needs
  the repair. The skip only stops one broken environment from looking like
  a code bug.
- **`EPERM` from a syscall that has no `EPERM` means a filter, not a bug.**
  The kernel's `io_getevents` returns EINVAL, EFAULT, EINTR or ENOSYS.
  Reading the man page's error list ruled out the whole aio subsystem in
  one step and pointed at seccomp/AppArmor.
- **A probe must take the same branch as the real caller.** libaio answers
  a zero timeout without a syscall. So the natural cheap probe is exactly
  the one that cannot detect this.
- **Fork depth hides the cause.** The abort was two `fork()`s below the
  assertion that reported it. When it surfaced, it was only an integer.
  Probing before the fork is the only place where a diagnosis can be
  printed.

## 8. Tracker #80982 — a deferred write that lands after the data that replaced it

[Issue](https://tracker.ceph.com/issues/80982) · `bluestore_write_v2=true`,
`min_alloc_size` larger than the block size, deferred writes (HDD) ·
component BlueStore (Writer) · Status: fix local, validated on a live OSD
with and without it, not submitted

### 8.1 The story in one view

write_v2 can reuse a disk block in the same transaction that frees it. The
new blob then marks the rest of the allocation unit (AU) "unused", which
promises that no IO is pending there, so a later write into it goes straight
to disk. But a deferred write queued earlier still targets those bytes. It
lands later and overwrites the new data.

```
16K AU at disk X          deferred queue               disk X+8K
----------------          --------------               ---------
write A 0~16K             (new AU, direct)             A
write B 8K~4K             "B -> X+8K" queued      #1   A   (B pending)
zero 4K~16K                                            A
write C 0~4K              AU released, reused     #2
                          as C's deferred target;
                          rest of AU "unused"     #3
write D 8K~4K             unused -> direct aio    #4   D
deferred queue drains     "B -> X+8K" applied     #5   B   <- D is gone
read after restart        csum mismatch -> EIO    #6
[fix] no "unused" on a reused deferred target:
      D is deferred too, queued after B           #7   D
```

1. **#1** `B` overwrites live data inside an existing AU, so it cannot go
   direct. It becomes a deferred write: a record in RocksDB, copied to X+8K
   later, in a batch.
2. **#2** Writing `C` removes the last reference to the AU, so the AU is
   released inside this transaction. [`_defer_or_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1312) reuses released
   space as the target of the next small deferred write, and picks the same
   AU for `C`.
3. **#3** The new blob marks the rest of the AU unused
   ([`add_unused_all()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L796)), because `min_alloc_size` is larger than the block
   size.
4. **#4** `D` falls into the unused part, so it is issued as a direct
   aio write, without the deferred log.
5. **#5** The queued `B` lands on X+8K after `D`.
6. **#6** The checksum stored for `D` no longer matches the disk: EIO. With
   `bluestore_csum_type=none` the read silently returns `B`.
7. **#7 The fix:** a blob whose data is written deferred does not mark the
   rest of the AU unused. `D` then becomes a deferred write too, and the
   deferred queue applies writes in order.

The BlueStore functions behind each step, on main `986f3c892e7`. Every op
enters through [`queue_transactions()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L16132) → [`_txc_add_transaction()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L16250). A write then runs [`_write()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18254) → [`_do_write_v2()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18115) → [`Writer::do_write()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1415) → [`do_write_with_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1435), which in order punches the
old references ([`_punch_hole_2()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L44)), writes into space the object
already has ([`_try_put_data_on_allocated()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L980)), and places the
rest ([`_defer_or_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1312), [`_do_put_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1092)).
After the ops, [`queue_transactions()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L16132) adds the txc's deferred writes to its
RocksDB batch ([`PREFIX_DEFERRED`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L16168)) and starts
[`_txc_state_proc()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L14784).

| Step | BlueStore path |
|---|---|
| #1 `B` deferred | [`do_write_with_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1435) → [`_try_put_data_on_allocated()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L980) → [`_try_reuse_allocated_l()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L825) → [`get_unused_mask()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L827) = 0 → [`_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713) → [`_get_deferred_op()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15785). After the KV commit: [`_kv_finalize_thread()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15748) → [`_txc_state_proc()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L14784) → [`_deferred_queue()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L14878) keeps it queued |
| zero 4K~16K | The range reaches the object's end, so [`PrimaryLogPG::do_osd_ops()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/osd/PrimaryLogPG.cc#L6245) turns it into a truncate → [`_truncate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18377) → [`_do_truncate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18338) → [`ExtentMap::punch_hole()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L4588) → [`_wctx_finish()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L17749). The gtest's `t.zero()` takes [`_zero()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18285) → [`_do_zero()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L18306) → `punch_hole()` instead. Not write_v2; the 0~4K reference keeps the AU |
| #2 AU reused | [`do_write_with_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1435) → [`_punch_hole_2()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L44) puts the AU in [`released`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L95) → [`_defer_or_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1320): [`do_deferred`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L97) |
| #3 rest unused | [`_do_put_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1092) (A's blob was pruned, so neither [`_find_mutable_blob_left()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L237) nor [`_right()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L270) finds a blob) → [`_do_put_new_blobs()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1046) → [`_blob_create_with_data()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L485): [`_get_disk_space()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L299) from [`released`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L95), [`add_unused_all()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L513), [`_schedule_io()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L764) → [`_get_deferred_op()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15785), [`mark_used()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L802) for 0~4K |
| #4 `D` direct | [`_try_put_data_on_allocated()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L980) → [`_try_reuse_allocated_l()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L825) on C's blob → [`get_unused_mask()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L827) = 1 → [`_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L726) → [`bdev->aio_write()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/blk/kernel/KernelDevice.cc#L1160); submitted by [`_txc_state_proc()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L14784) → [`_txc_aio_submit()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L14801) |
| #5 `B` lands | [`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L5664) (every ~`bluestore_max_defer_interval`, 3 s) or [`_kv_finalize_thread()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15766) once the batch fills (`bluestore_deferred_batch_ops`) → [`deferred_try_submit()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15842) → [`_deferred_submit_unlock()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15878) → [`bdev->aio_write()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15910) → [`_deferred_aio_finish()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15943) |
| #6 EIO | [`read()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L12907) → [`_do_read()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13286) → [`_read_cache()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L12978) miss → [`_prepare_read_ioc()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13075) → [`_generate_read_result_bl()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13144) → [`_verify_csum()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13191) fails; `_do_read()` retries `bluestore_retry_disk_reads` (3) times, then returns EIO |


Each row was checked on a live OSD: gdb attached to `ceph-osd` during the
reproducer, with breakpoints on these functions and a backtrace per hit.
Two frames do not show in the backtraces: `_txc_state_proc()` ends in tail
calls to `_txc_aio_submit()` and `_deferred_queue()`.

#1 and #4 run the same [`_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713) and take opposite branches;
one bit from [`get_unused_mask()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L827) decides. In this sequence the fix (#7)
touches only #3; §8.4.1 closes the same hole in
[`_blob_put_data_subau_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L447).

Map: §8.2 shows the live OSD and the gtest. §8.3 proves #2–#5 in the code
and explains why the v1 write path is safe. §8.4 is the fix (#7), why it
leaks no space, and its validation.

### 8.2 Report

#### 8.2.1 The observation

A vstart OSD with `bluestore_write_v2=true` and
`bluestore_min_alloc_size_hdd=16384`, all other options default. The steps
of §8.1 are five plain librados ops on one object, then an OSD restart and
a read:

```
read FAILED: [errno 110] RADOS timed out (Ioctx.read(p): failed to read race)
_verify_csum bad crc32c/0x1000 checksum at blob offset 0x2000,
  got 0x9042a7fd, expected 0x45dcb42b
```

`0x9042a7fd` is the crc32c of a 4K block of `B`. The block at X+8K holds the
data of the older write. The OSD gets EIO from [`_verify_csum`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13447); with a single
OSD there is no replica to repair from, so the client read times out.

The restart is not needed to corrupt the data, only to see it. `B` lands
within seconds (#5). A single read 10 s after the writes, with no restart,
fails the same way. But a read before `B` lands returns the right data and,
with `bluestore_default_buffered_read=true`, caches it: the 0 s read fills
the cache, and the reads at 2, 7 and 17 s are served from it. The restart
drops the cache.

#### 8.2.2 Reproducing it

Two reproducers are attached to the ticket:

- `live-osd-repro.sh`: the five librados ops on a 1-OSD vstart cluster,
  then an OSD restart and a read. Exit 1 means reproduced.
- `test.cc`: gtests `StoreTestSpecificAUSize.DeferredReuseRaceV1/V2`, the
  same steps through [`queue_transaction()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/test/objectstore/store_test.cc#L133), with `min_alloc_size` 16K. V2
  fails with the same csum error; V1 is the control and passes.

The live run needs no tuning. The gtest raises
`bluestore_deferred_batch_ops` and `bluestore_max_defer_interval` only to
keep `B` queued for as long as possible.

### 8.3 Analysis

#### 8.3.1 Root cause, top to bottom

All lines are from `src/os/bluestore/Writer.cc` on main
[`986f3c892e7`](https://github.com/ceph/ceph/tree/986f3c892e759443a07b45f58d0287e71485394b); §8.6 lists every function and structure with a link.

**#2: released space becomes a deferred target.** [`_defer_or_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1312)
([`1312`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1312)) decides between a new allocation and reusing what this transaction
has just released:

```cpp
do_deferred = need_size <= released_size && released_size < bstore->prefer_deferred_size;
...
if (do_deferred) {
  disk_allocs.it = released.begin();   // write into the space just freed
```

**#3: the promise.** [`_blob_create_with_data()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L485) then creates the blob on
that space and, for any AU larger than a block, marks all of it unused
([`513`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L513)):

```cpp
if (min_alloc_size != block_size) {
  bblob.add_unused_all();
}
```

**#4: the promise is used.** A later write next to the blob's data reuses
the blob's allocated space ([`_try_reuse_allocated_l()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L825), or [`_r()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L897) on the
right), and
[`_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713) ([`713`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713)) splits it per chunk:

```cpp
if (chunk_is_unused) {
  bstore->bdev->aio_write(disk_position, ddata, &txc->ioc, false);  // direct
} else {
  bluestore_deferred_op_t *op = bstore->_get_deferred_op(txc, ddata.length());
```

The unused bit is the only thing that says "nothing else writes here". Here
it is false: the deferred record of `B`, from an earlier transaction, still
targets X+8K.

#### 8.3.2 Why the v1 write path is safe

v1 never reuses released space in the same transaction. It releases space to
the allocator in [`_txc_finish()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15141) ([`BlueStore.cc:15195`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15195)), and only after the
earlier transactions have finished their deferred writes:

```cpp
// release to allocator only after all preceding txc's have also
// finished any deferred writes that potentially land in these
// blocks
_txc_release_alloc(txc);
```

write_v2 skips that wait to save an allocation. That is fine as long as the
reused space is not also marked unused.

#### 8.3.3 Who is exposed

Both are needed:

- `bluestore_write_v2=true`. It is not the default, but recompression needs
  it. The code has been in main since PR #54504.
- `min_alloc_size` larger than the block size and smaller than
  `prefer_deferred_size`: a released AU is reused only while
  `released_size < prefer_deferred_size` ([`Writer.cc:1320`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1320)).

With default deferred settings (64K for HDD, 0 for SSD) that means an HDD
OSD with a 16K or 32K AU, set explicitly; the current default is 4K. The old
64K HDD default is exposed only if `prefer_deferred_size` is raised above
64K. SSD is safe while `prefer_deferred_size` stays 0.

### 8.4 Proposed solution

#### 8.4.1 The fix

Commit `os/bluestore/Writer: don't leave reused released space marked unused`
on the local branch `wip-bs-tier1-fixes`. It keeps the promise from §8.3.1
honest at both places where reused space can end up marked unused:

```cpp
// _blob_create_with_data()
if (min_alloc_size != block_size && !do_deferred) {
  bblob.add_unused_all();
}

// _blob_put_data_subau_allocate(): the blob may still carry unused bits
if (do_deferred) {
  bblob.mark_used(in_blob_alloc_offset, in_blob_alloc_end - in_blob_alloc_offset);
}
```

#### 8.4.2 Does the rest of the AU leak?

No. The unused bits decide only how a write is issued, never who owns the
space:

- The whole AU belongs to the blob ([`bblob.allocated()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.cc#L993)) with or without the
  fix. It returns to the allocator when the blob's last reference goes.
- [`_try_reuse_allocated_l()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L825)/[`_r()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L897) reuses any allocated part of the blob; the
  unused bits play no part in deciding whether to reuse. With the fix, `D` still lands in the same AU,
  at X+8K.
- The cost is one deferred write instead of a direct one, and only for the
  rest of an AU that was reused as a deferred target. Such writes are small
  by definition (below `prefer_deferred_size`).

#### 8.4.3 Validation

`live-osd-repro.sh` on c28, main `986f3c892e7` plus the unrelated #80951 fix:

| Tree | Result |
|---|---|
| without the fix | read after restart fails, `got 0x9042a7fd` (crc of `B`), exit 1 |
| with the fix | read returns `C`, zeros, `D`; exit 0 |

The gtest, renamed `DeferredReuseAfterReleaseV1/V2` on the branch, fails
without the fix and passes with it. The existing objectstore, allocator and
blob test suites pass with it.

### 8.5 Takeaways

- **An "unused" bit is also a safety promise.** It is a performance hint
  that says no pending IO targets this range. Clearing it too often costs
  an extra deferred write. Setting it wrongly loses data.
- **Immediate reuse is where write_v2 departs from v1.** Every assumption
  v1 made about freed space, here that its deferred writes have landed,
  has to be rechecked on that path.
- **The read cache can hide the corruption.** A reproducer must read only
  after the deferred flush, or drop the cache; a restart does both.

### 8.6 Code references

All links point at main `986f3c892e7`.

| Code | Role |
|---|---|
| [`BlueStore::Writer`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L21) | the write_v2 write path; holds [`released`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L95), [`do_deferred`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.h#L97) |
| [`Writer::_defer_or_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L1312) | reuse released space as a deferred target, or allocate (#2) |
| [`Writer::_blob_create_with_data()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L485) | new blob on that space; marks the rest of the AU unused (#3) |
| [`Writer::_blob_put_data_subau_allocate()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L447) | second place the fix clears the unused bits |
| [`Writer::_try_reuse_allocated_l()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L825) | later write reuses the blob's allocated space, left side (#4) |
| [`Writer::_try_reuse_allocated_r()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L897) | same, right side |
| [`Writer::_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713) | unused chunk -> direct aio, used chunk -> deferred op (#1, #4) |
| [`BlueStore::_get_deferred_op()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15785) | queues a deferred write on the transaction |
| [`BlueStore::_txc_finish()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L15141) | v1 releases space only after earlier deferred writes (§8.3.2) |
| [`BlueStore::_verify_csum()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/BlueStore.cc#L13447) | the read-side check that reports the lost write (#6) |
| [`bluestore_blob_t`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L544) | on-disk blob; its [`unused`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L563) bitmap is the promise |
| [`bluestore_blob_t::unused`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L563) | one bit per chunk that has never been written |
| [`bluestore_blob_t::add_unused_all()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L796) | marks the whole blob unused |
| [`bluestore_blob_t::mark_used()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L802) | clears unused bits for a range |
| [`bluestore_blob_t::get_unused_mask()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L827) | per-chunk unused mask handed to [`_schedule_io_masked()`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/Writer.cc#L713) |
| [`bluestore_deferred_op_t`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/os/bluestore/bluestore_types.h#L1377) | a deferred write record: disk extents + data, kept in RocksDB |
| [`bluestore_write_v2`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/common/options/global.yaml.in#L5385) | enables the Writer path (default false) |
| [`bluestore_min_alloc_size_hdd`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/common/options/global.yaml.in#L4767) | AU size on HDD (default 4K) |
| [`bluestore_prefer_deferred_size_hdd`](https://github.com/ceph/ceph/blob/986f3c892e759443a07b45f58d0287e71485394b/src/common/options/global.yaml.in#L4833) | deferred-write threshold on HDD (default 64K) |

## 9. PR #71122 — reaping write completions in the kv sync thread, and the ring it lets fill up

[PR](https://github.com/ceph/ceph/pull/71122) · my own series, v4 at
`a2518aac732` on `kv-committing-local` · affects: the BlueStore commit path
on linux/libaio · component: `KernelDevice` aio completion,
`BlueStore::_kv_sync_thread()` · Status: open. The ramdisk A/B that
justified it never filled the aio ring; a reviewer's IO500 run did, and
found 8.19 s submit stalls and a path to an OSD abort. Fix not yet posted.

§4 covered one commit of this series, the synchronous path for a lone
waited-on aio. This section is about the rest of it: what the series moves,
and the load it was not measured under.

### 9.1 The story in one view

The series removes one thread and one handoff from every write's commit
path by letting the kv sync thread collect the data device's write
completions itself. The same thread also runs the commit cycle, and nothing
drains the write ring while it does. At saturation the ring fills, and a
full ring puts every submitter into an exponential backoff that ends in an
assert.

```
          before: bstore_aio thread              after: direct mode (default)
          ---------------------------            ----------------------------------
submit    tp_osd_tp: io_submit(write)            tp_osd_tp: io_submit(write)
complete  bstore_aio: io_getevents loop     #1   kernel -> eventfd -> kv_sync wakes    #2
          -> txc_aio_finish -> kv_queue           kv_sync: reap <= 128, txc_aio_finish
          -> notify kv_sync
commit    kv_sync: fdatasync + rocksdb sync      kv_sync: fdatasync + rocksdb sync     #3
                                                  (ring not drained while in here)
ring      drained continuously                   <= 128 per commit cycle               #4
full      io_submit -> EAGAIN, sleep 125us*2^n   16 retries = 8.19 s                   #5
                                                  17th EAGAIN: ceph_assert, OSD aborts  #6
```

1. **Before.** Each `KernelDevice` had a thread, `bstore_aio`, that did
   nothing but call `io_getevents()` and run the completion callbacks. The
   callback for a data write (`txc_aio_finish`) pushed the transaction onto
   `kv_queue` under `kv_lock` and woke the kv sync thread if it was idle: a
   handoff per write.
2. **After.** The data device attaches the kv sync thread's eventfd to
   every write iocb. The kernel signals the fd on completion; the kv thread
   wakes, reaps a batch and runs the callbacks itself. One fewer thread and
   one fewer handoff; +10% iops at qd1 on a ramdisk.
3. **The coupling.** The thread that now drains the ring is the thread that
   runs `bdev->flush()` (an `fdatasync`) and the RocksDB sync, which take
   milliseconds under load. During that time the ring only grows.
4. **The bound.** The reap is one batch of `bdev_aio_reap_max` (128) per
   wakeup, and the loop runs a whole commit cycle before the next one. At
   17k writes/s a commit cycle longer than 7.5 ms cannot keep up, and the
   ring's 1024 slots stay full.
5. **The backoff.** A full ring makes `io_submit()` return `-EAGAIN`.
   `submit_batch()` sleeps 125 µs, doubles, and retries up to 16 times:
   125 µs × (2¹⁶ − 1) = 8.19 s. Every slow op in the report has exactly that
   length. The submitter is an OSD op shard thread, so the shard stalls with
   it (§12's amplifier).
6. **The cliff.** The submit after the 16th sleep gets no further retry: if
   it fails too, `submit_batch()` returns `-EAGAIN` and `aio_submit()` hits
   `ceph_assert(r == 0)`. One IO500 run reached the 16-retry limit three
   times, one failed submit short of that.

Map: §9.2 = the report, with the reviewer's A/B numbers (#4–#6) · §9.3.1 =
what each commit moves (#1–#2) · §9.3.2–§9.3.3 = the loop and the
arithmetic (#3–#5) · §9.3.4 = a case the report did not hit · §9.3.5 = why
my own A/B missed it · §9.4 = fix directions.

### 9.2 Report

Posted by Xiubo Li as a
[review comment](https://github.com/ceph/ceph/pull/71122#discussion_r4219753351)
on the kv-sync commit, 2026-10-08. Setup:

- tentacle plus a backport of this series, Release build, vstart.
- 2 BlueStore OSDs on Micron 7450 NVMe (PCIe Gen3 x4), pool size 2.
- libaio, default `bdev_aio_max_queue_depth=1024`, `bdev_aio_reap_max=16`.
  The backport reaps up to 8 passes × 16 per wakeup; this PR reaps one batch
  of 128. Both drain about 128 per commit cycle.
- Load: IO500, 16 ranks over 4 kernel CephFS mounts. During ior-easy-write
  each OSD sees about 17k write IOPS.
- A/B: the same build with only the kv-sync commit reverted.

Every slow op has the same length:

```
log_latency slow operation observed for submit_transact, latency = 8.194863319s
log_latency_fn slow operation observed for _txc_committed_kv, latency = 8.195657730s
```

The ring fills in both builds: at this load the drives are the bottleneck
and more than 1024 writes are in flight. What changes is how long a
submitter waits for a slot. `aio_submit()` logs its retry count, and the
histogram of those counts over one run per side:

| `aio_submit` retries | total backoff | with commit, osd.0 / osd.1 | reverted, osd.0 / osd.1 |
|---:|---:|---:|---:|
| 1–8 | ≤ 32 ms | 9,932 / 11,462 | 51,850 / 53,402 |
| 9–10 | 64–128 ms | 19,535 / 16,793 | 6,957 / 6,902 |
| 11–13 | 0.26–1 s | 2,367 / 2,139 | 1,359 / 1,299 |
| 14–15 | 2–4 s | 20 / 15 | 6 / 8 |
| 16 (limit) | 8.19 s | 3 / 0 | 0 / 0 |

| IO500 phase | with commit | reverted | change |
|---|---:|---:|---:|
| ior-easy-write (GiB/s) | 1.080 | 1.254 | +16% |
| ior-hard-write (GiB/s) | 0.215 | 0.202 | −6% |
| BlueStore slow ops (osd.0) | 2 | 0 | |

The ior-hard-write gain (47008-byte writes) may be the commit's latency
benefit or noise; one run per side so far, medians of three to follow. The
metadata and read phases are within a few percent.

### 9.3 Analysis

#### 9.3.1 What the series moves

| Commit | What it does |
|---|---|
| `os/bluestore: make kv_committing a local in _kv_sync_thread` · `os/bluestore: name the swap-or-append handoff idiom` | cleanups of the loop the series then changes |
| `blk: factor aio completion error checking into a helper` | prep: one `_aio_check_completion()` for every reaper |
| `blk: keep read and write aios on separate lanes` | `IOContext` tracks reads and writes on separate lists, so submission routes by lane |
| `blk: execute a lone waiter-style aio synchronously` | the §4 change in its final form: a device-side rule, not a BlueFS predicate. An `IOContext` with no callback and exactly one aio is run as a `preadv`/`pwritev` in the submitter |
| `blk: factor completion processing out of _aio_thread` · `blk: drive the aio completion machinery through an explicit queue` | prep: `_reap_completions(queue, timeout, max)` with the queue passed in |
| `blk: optional external completion reaping of write aio` | the device grows a second ring, `outer_io_queue`, when the owner installs an eventfd before `open()`. Writes go there with `io_set_eventfd()`; the owner drains it with `reap_completions()`. The device's own thread keeps the `inner_io_queue`, now reads only |
| `common: WakeupFd` | an eventfd with `notify()`/`consume()`; sticky, coalescing, and a real fd the kernel can signal |
| `os/bluestore: reap data-bdev write completions in the kv sync thread` | `kv_cond` becomes a `WakeupFd`; `_open_bdev()` lends its fd to the device; the kv thread's wait is a blocking read of that fd followed by one reap |
| `blk: raise bdev_aio_reap_max default to 128` | 16 was sized for a thread that polls continuously |

The important structural fact: in direct mode the kv sync thread is the
write ring's **only** reaper. The device enforces the consequence it can
see, that this thread must never submit write aio to the device (it would
sleep in the `EAGAIN` retry waiting for slots only it can free). It cannot
enforce the one that matters here: that the thread keeps reaping.

#### 9.3.2 Reading the loop

The reap lives in the idle branch of `_kv_sync_thread()`, the branch taken
only when `kv_queue` is empty:

```cpp
if (kv_queue.empty() && ...) {
  l.unlock();
  kv_wake.wait_and_consume();
  const int reap_max = std::clamp(int(cct->_conf->bdev_aio_reap_max),
                                  1, BlockDevice::REAP_BATCH_MAX);
  if (bdev->reap_completions(reap_max) == reap_max) {
    kv_wake.notify();          // the ring may hold more: come back
  }
  l.lock();
} else {
  // commit: swap kv_queue out, bdev->flush(), submit_transaction_sync ...
}
```

The self-notify only makes the next `wait_and_consume()` return at once.
But the 128 callbacks just reaped pushed 128 transactions onto `kv_queue`,
so the next iteration takes the commit branch. The reaper gets its next
turn after `fdatasync` plus the RocksDB sync. One batch per commit cycle,
exactly as the report says.

#### 9.3.3 The arithmetic

Three numbers decide whether the ring can stay drained:

```
completion rate      ~17,000 / s          (ior-easy-write, per OSD)
drain rate           128 / commit cycle
ring capacity        1024                  (bdev_aio_max_queue_depth)

break-even cycle     128 / 17,000  =  7.5 ms
```

An `fdatasync` on a saturated NVMe plus a RocksDB WAL sync is routinely
longer than 7.5 ms. Once the cycle exceeds it the backlog grows without
bound, the ring fills, and `io_submit()` returns `-EAGAIN`.

The retry loop in `aio_queue_t::submit_batch()`:

```cpp
if (r == -EAGAIN && attempts-- > 0) {
  usleep(delay);
  delay *= 2;
  (*retries)++;
  continue;
}
return r;
```

with `bdev_aio_submit_retry_initial_delay_us=125` and
`bdev_aio_submit_retry_max=16`: the sleeps sum to 125 µs × (2¹⁶ − 1) =
8,191,875 µs. The two log lines in §9.2 are 8.1949 s and 8.1957 s: the
backoff plus a few milliseconds of real work. Nothing on a Micron 7450
takes 8.19 s; an identical latency across every slow op is a software
limit, not a device.

The histogram says the same thing from the other side. Both builds fill the
ring (the reverted build has 1,359 submits in the 0.26–1 s bucket too). The
difference is the shape: the fast bucket (1–8 retries, ≤ 32 ms) shrinks
five-fold and the 9–10 bucket triples. A slot that the old `bstore_aio`
thread freed within a few hundred microseconds now frees when the commit
cycle ends. The whole distribution shifts right by about one commit cycle.

And the submitter that sleeps is not a background thread. `_txc_aio_submit()`
runs in `_txc_state_proc()` on the OSD op shard thread (`tp_osd_tp`). Eight
seconds asleep there is eight seconds during which every PG on that shard
is frozen, the mechanism §12 describes.

#### 9.3.4 A case the report did not hit: the reaper never runs

The idle branch is the only place that reaps. It is entered only when
`kv_queue` is empty. Transactions reach `kv_queue` two ways: after their
aio completes (which needs the reaper), or **directly**, when they have no
data aio at all: omap or xattr updates, and deferred-only writes on HDD. A
steady stream of those
keeps `kv_queue` non-empty across every loop iteration, the commit branch
runs back to back, and the write ring is never drained. Every data write's
submitter then backs off for the full 8.19 s and the 17th attempt aborts
the OSD.

The report's load does not produce this: on NVMe nothing is deferred
(`bluestore_prefer_deferred_size_ssd=0`), and during the ior phases every
transaction carries aio. A CephFS metadata phase, where the MDS updates
directory fragments through omap while clients write data through the same
OSDs, is the kind of mix that can. I have not reproduced it; it follows
from the loop structure.

#### 9.3.5 Why my own A/B missed it

The PR's numbers come from a ramdisk OSD at qd1 and qd16 × 4 jobs. The
ring held at most 64 in-flight writes against 1024 slots, and each
completed in microseconds. The commit cycle was never the slow part, so the
"one batch per cycle" bound was never binding. The test matrix measured the
handoff that was removed and never measured the drain that was slowed. The
load that exposes it needs the **device** to be the bottleneck, with more
writes in flight than the ring holds: a saturated NVMe, or any HDD.

### 9.4 Proposed solution

Not implemented yet. The constraint is that the reaper's drain rate must
not depend on the commit cycle's length. Three ways to get there, from
smallest to largest:

1. **Reap on every iteration, and drain to empty.** Move the
   `reap_completions()` call to the top of the loop, after `kv_lock` is
   dropped, and call it again after the commit before re-taking the lock.
   Both places already run without `kv_lock`, which the callbacks need
   (`txc_aio_finish` pushes onto `kv_queue` under it). Replace the count
   bound with a time budget: the 128 bound was there so a completion stream
   cannot starve the commit, but one batch of 1024 callbacks that only stage
   work is cheaper than one `fdatasync`. With this, the ring grows only for
   the duration of one `fdatasync`: at 17k/s and 5 ms, about 85 slots. This
   closes §9.3.4 as well, since the commit branch reaps too.
2. **A backstop in the submitter.** On `-EAGAIN`, let the submitting thread
   reap the outer ring instead of sleeping. Lock-wise it is clean: both
   submitters (`_txc_state_proc()` at `STATE_PREPARE`, and
   `_deferred_submit_unlock()`, which drops `deferred_lock` first) hold no
   BlueStore lock at `aio_submit()`, and the callbacks take `kv_lock`,
   `qlock` and `deferred_lock` themselves. The obstacle is the device's own
   rule: `reap_completions()` marks its caller as the ring's reaper for the
   thread's lifetime (`tl_outer_reaper_dev`), and `aio_submit()` then asserts
   if that thread submits writes, which an op thread does on every write.
   The marker would need a scoped form first.
3. **Default off.** Ship `bluestore_kv_sync_reap_write_completions=false`
   until the mode has numbers from a saturated device. The sync fast path of
   §4 stays in effect either way.

(1) is the one I will post, A/B'd on the reviewer's IO500 setup rather than
on a ramdisk, with the retry histogram as the primary metric: the fix is
right when the "with commit" column matches or beats the reverted one in
every bucket.

### 9.5 Takeaways

- **A reaper that shares a thread with millisecond work inherits that
  work's latency as its drain interval.** Fine at qd1, where the thread is
  mostly idle. Wrong at saturation, where commits are slowest exactly when
  completions arrive fastest.
- **A ramdisk A/B cannot fill a ring.** The matrix for any change to aio
  completion must include a run where the device is the bottleneck and
  in-flight exceeds `bdev_aio_max_queue_depth`; it is the only way the
  `EAGAIN` path executes at all.
- **An identical latency across every slow op is a limit, not a device.**
  8.19 s is `bdev_aio_submit_retry_initial_delay_us` × (2^`retry_max` − 1).
  Real device stalls scatter.
- **The `EAGAIN` budget ends in an assert.** Sixteen retries were sized for
  a reaper that polls continuously. Any change to who reaps has to re-derive
  that budget, or the budget becomes an OSD abort under load.

### 9.6 Code references

All links point at the PR head `a2518aac732`.

| Code | Role |
|---|---|
| [`BlueStore::_kv_sync_thread()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/os/bluestore/BlueStore.cc#L15451) | the loop; [idle branch reap](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/os/bluestore/BlueStore.cc#L15486) and [`bdev->flush()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/os/bluestore/BlueStore.cc#L15563) in the commit branch |
| [`BlueStore::_open_bdev()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/os/bluestore/BlueStore.cc#L7276) | lends `kv_wake.fd()` to the device; selects direct mode |
| [`BlueStore::_txc_state_proc()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/os/bluestore/BlueStore.cc#L14852) | `STATE_IO_DONE` pushes onto `kv_queue` and notifies; the no-aio entry of §9.3.4 |
| [`KernelDevice::reap_completions()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L862) | the owner's drain of `outer_io_queue`; marks the caller as the ring's reaper |
| [`KernelDevice::_reap_completions()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L774) | one `io_getevents()` pass, bounded by `REAP_BATCH_MAX` (1024); runs the callbacks |
| [`KernelDevice::set_completion_eventfd()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L834) | creates `outer_io_queue`; libaio only |
| [`KernelDevice::aio_submit()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L1180) | [asserts](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L1188) the reaper submits no writes; [`ceph_assert(r == 0)`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L1256) after the retries (#6) |
| [`KernelDevice::_aio_lone_waiter_sync()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L1137) | the §4 fast path in its final form |
| [`KernelDevice::_aio_thread()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/kernel/KernelDevice.cc#L874) | the continuous poller; serves only `inner_io_queue` in direct mode |
| [`aio_queue_t::submit_batch()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/aio/aio.cc#L18) | `io_submit()` with the [`EAGAIN` backoff](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/aio/aio.cc#L69) (#5) |
| [`aio_queue_t::set_notify_eventfd()`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/blk/aio/aio.h#L130) | the fd attached to every iocb with `io_set_eventfd()` |
| [`WakeupFd`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/common/WakeupFd.h#L53) | the eventfd both submitters and the kernel notify |
| [`bdev_aio_max_queue_depth`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/common/options/global.yaml.in#L4096) | ring size, 1024 |
| [`bdev_aio_reap_max`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/common/options/global.yaml.in#L4101) | completions per reap pass, 128 (was 16) |
| [`bdev_aio_submit_retry_max`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/common/options/global.yaml.in#L4107) | `EAGAIN` retries before the assert, 16 |
| [`bluestore_kv_sync_reap_write_completions`](https://github.com/ming1/ceph/blob/a2518aac732d4f4095caf97a593d485f4f4445b9/src/common/options/global.yaml.in#L5576) | selects direct mode; default true, read at start |

## 10. PR #72884 — reading object data through the Linux page cache

[PR #72884](https://github.com/ceph/ceph/pull/72884) · review of a
colleague's series, 3 commits at `37bcb733bc4` on `wip-lowmem-osd` (base
main `d42b95216c4`) · affects: the BlueStore read path and
`KernelDevice::aio_read()`, Linux with libaio only · adds one option,
`bluestore_page_cache_read` (default off) · Status: open; review posted as
[this comment](https://github.com/ceph/ceph/pull/72884#issuecomment-6316087346)
(2026-10-21), asking for the problem to be solved inside the existing cache
framework instead; the follow-up that did so is §10.8 (tracker #82021,
PR #73018). Ceph references are permalinks at the PR tip; kernel
references are `/home/ming/git/linux` at `v7.3-rc4-70-gfe2ec837`.

### 10.1 The story in one view

A small OSD has a small `osd_memory_target`, so BlueStore's data cache
shrinks to its floor and every miss is a disk read. The PR lets cacheable
reads go through the kernel page cache, which is sized by free host memory
and reclaimed under pressure, so the read cache no longer has to fit inside
the OSD's budget.

1. `O_DIRECT` bypasses the page cache, so object data has one cache,
   inside `osd_memory_target`. FileStore on XFS had the page cache for free.
2. With the option on, a cacheable read is a synchronous `pread()` on
   a second, non-`O_DIRECT` descriptor of the same device, as
   `bluefs_buffered_io` already does for RocksDB files.
3. The kernel invalidates before every `O_DIRECT` write; BlueStore
   never lets a reader go to disk under an in-flight write.
4. A stale page fails the per-blob checksum and is re-read `O_DIRECT`.

§10.2 shows step 2, §10.3 argues steps 3 and 4, §10.4 lists what review
found, §10.5 what the tests cover, §10.7 how to run an OSD small enough to
need it, §10.8 the run that shows a 1 GiB OSD dying at default limits.

### 10.2 What the PR changes

| Commit | Change |
|---|---|
| `blk: let aio_read go through the buffered descriptor` | `aio_read(..., bool buffered = false)`. When true: a synchronous `read()` on the buffered descriptor instead of a libaio request on the `O_DIRECT` one. SPDK ignores the flag. |
| `os/bluestore: add bluestore_page_cache_read` | `_do_read()` / `_do_readv()` decide per read; `_prepare_read_ioc()` applies it per blob, only for blobs with a checksum. A checksum failure calls `_drop_page_cache()` before the retry. Counters `page_cache_read_bytes`, `page_cache_csum_retries`. |
| `test/objectstore: cover buffered aio_read and page cache reads` | Five device-level and two store-level tests (§10.5). |

```mermaid
flowchart TD
    A["Read enters _do_read()"] --> B{"Client hint DONTNEED or NOCACHE?<br/>(or default_buffered_read off and no WILLNEED)"}
    B -- yes --> D["O_DIRECT read via libaio<br/>(bypasses page cache)"]
    B -- no --> C{"First attempt and<br/>bluestore_page_cache_read on?"}
    C -- no --> D
    C -- yes --> E{"Blob has a checksum?"}
    E -- no --> D
    E -- yes --> F["Synchronous pread() on the<br/>buffered descriptor (page cache)"]
    F --> G{"Checksum verifies?"}
    D --> G
    G -- yes --> H["Return data; also insert it<br/>into BlueStore's own cache"]
    G -- no --> I["_drop_page_cache():<br/>fadvise DONTNEED on the range"]
    I --> J["Retry the whole read O_DIRECT<br/>(up to bluestore_retry_disk_reads, then EIO)"]
```

Three facts the diagram leans on:

- **Who sends the hints.** Deep scrub sends `DONTNEED`
  (`ReplicatedBackend.h:518`), so scrub stays `O_DIRECT`. Recovery push
  reads do not (§10.4.5). The same `buffered` flag also decides whether the
  result enters BlueStore's own cache (§10.4.3).
- **Why the buffered read is synchronous.** libaio's `io_submit()` blocks on
  a non-`O_DIRECT` descriptor and would block the whole batch. So a buffered
  blob completes inside
  [`aio_read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L1493)
  in the op thread; direct blobs of the same read are queued and submitted
  together afterwards (cost: §10.4.4). io_uring could do this
  asynchronously; the PR leaves it alone.
- **No readahead.** The buffered descriptor is opened with
  `POSIX_FADV_RANDOM`
  ([`KernelDevice.cc:233`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L233)),
  so a read caches exactly what was asked for.

### 10.3 Why a stale page cannot reach a client

The rule the feature rests on: *a page served from the page cache holds
what is on disk.* Two layers enforce it, and the checksum is the net under
both.

```
  writer (txc)                      o->bc (buffer cache)         reader               kernel / disk
  ─────────────                     ────────────────────         ──────               ─────────────
  coll lock X  (:16608)
  insert WRITING buffer for the
  full on-disk range  (:17086/:17179/:17444)  ──►  [WRITING]
  release lock, commit to RocksDB
                                                                 coll lock shared (:13060)
                                                                 bc.read()  (:13141, :1886)
                                                   [WRITING] ──► served from memory,
                                                                 no pread, no aio          #A
  deferred aio_write O_DIRECT (:16129) ───────────────────────────────────────────►  invalidate pages
                                                                                     over the range (:692)
                                                                                     then DMA
  _txc_finish → finish_writing (:15365)  ──►  [CLEAN] or erased
                                                                 from here a reader may
                                                                 pread() the range          #B
```

- **#A BlueStore.** Every in-place overwrite (direct write into unused blob
  space, deferred small overwrite, deferred big write) inserts a writing
  buffer covering the whole on-disk range before the IO is queued.
  [`BufferSpace::read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L1886)
  serves it to every reader, deep scrub included. The buffer leaves
  `WRITING` only in `_txc_finish()`, after the aio completed.
  `_do_alloc_write()` touches only fresh extents nobody references yet, and
  a freed extent is reused by a later `O_DIRECT` write, which invalidates
  its pages first.
- **#B Kernel.** `blkdev_direct_write()` (`block/fops.c:686`, v7.3-rc4)
  drops cached pages before the DMA. For a synchronous write it also drops
  them after; for the libaio write BlueStore uses, `blkdev_bio_end_io()`
  does not. So a buffered read that reaches the disk between the
  invalidation and the DMA would cache stale bytes for good. #A keeps
  BlueStore out of that window. (A regular file is different: the
  file-system direct-IO code invalidates after the write too.)
- **Net.** The checksum retry of §10.2 catches whatever slips through, as it
  already did for the all-zero page bug (tracker #22464). The PR's runs show
  zero `page_cache_csum_retries` over about 125 GiB.

### 10.4 Review findings

No correctness bug. Five things worth fixing before merge:

| # | Finding | Suggested fix |
|---|---|---|
| 10.4.1 | The buffered error path is not the libaio one: `read()` returns at once, `_aio_thread()` applies a policy (edge table below). | Apply `allow_eio` / `is_expected_ioerr()` as `_aio_thread()` does, report through the `IOContext`, optionally retry the range `O_DIRECT`. |
| 10.4.2 | `buffer_miss_lat` is recorded only under `has_pending_aios()`; a read served wholly from the page cache records nothing. | Time the `_prepare_read_ioc()` + wait pair, or count the synchronous part separately. |
| 10.4.3 | Page-cache reads and BlueStore's own caching hang off the same `buffered` flag: on by default the bytes are cached twice; `bluestore_default_buffered_read = false` silently turns the page cache off too. | Insert nothing into BlueStore's cache for a blob served from the page cache, or at least document that the options are linked. |
| 10.4.4 | A cold N-blob read is N serial `pread()`s in the op thread. Fine on HDD (the target); on NVMe a 4 MiB object in 64 KiB blobs is 64 round trips. Not measured. | One cold large-object sequential read on NVMe, off and on. A size cap on the buffered path would bound it. `RWF_NOWAIT` does not help: `O_DIRECT` misses never warm the cache. |
| 10.4.5 | The PR says recovery reads stay `O_DIRECT`. Replicated: `build_push_op()` adds `DONTNEED` only when `RecoveryHandle::cache_dont_need` is set, and nothing sets it ([`ReplicatedBackend.cc:2367`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/osd/ReplicatedBackend.cc#L2367)); only pull replies via `handle_pull()` take the default `true`. EC: every shard read is built with `read_request_t::flags = 0` ([`ECCommon.h:123`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/osd/ECCommon.h#L123)) and `handle_sub_read()` passes those flags to `store->read()` ([`ECBackend.cc:529`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/osd/ECBackend.cc#L529)), so EC recovery reads are not excluded either. One backfill streams the working set out of the page cache. | Set the hint recovery already has a flag for, or exclude `FADVISE_SEQUENTIAL` reads; fix the description either way. |

The error-path edges of 10.4.1, since the default case hides them:

| Case | libaio read | buffered `pread()` |
|---|---|---|
| expected error, `bluestore_fail_eio = false` (default) | `-EIO` to client | `-EIO` to client |
| expected error, `bluestore_fail_eio = true` | `note_io_error_event()`, abort | `-EIO` to client, no event |
| unexpected errno | abort | `-errno` to client |
| mixed read, error on one blob | all aios complete, one error | direct aios queued for other blobs are never submitted (trips `bdev_debug_aio`) |

Smaller points: drop the repeated `bool buffered = false` default from the
virtual overrides; comment that `_drop_page_cache()` drops every checksummed
blob of the read on purpose; one line in `bluestore-config-ref.rst` that
this cache lives outside `osd_memory_target`. The PR's open question, 80 MiB
left in `bluestore_writing` after a recovery, is not this option's doing:
reads create only `CLEAN` buffers, and only `_buffer_cache_write()` creates
writing ones.

### 10.5 What the tests and numbers cover

| Test | Proves | Does not prove |
|---|---|---|
| `KernelDevice.BufferedAioReadIsSynchronous`, `...InOneIOContext` | A buffered read queues nothing on the `IOContext`; mixed reads work. | — |
| `KernelDevice.BufferedAioReadCoherentWithDirectWrite` ([test_bdev.cc:189](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/test/objectstore/test_bdev.cc#L189)) | After a completed, flushed `O_DIRECT` write, a buffered read sees the new bytes. | The §10.3 window: the write is waited for before the read, and a file invalidates after the write anyway. |
| `StoreTest.PageCacheReadTest` ([store_test.cc:1215](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/test/objectstore/store_test.cc#L1215)) | Write, remount, read; overwrite, remount, read; subrange hits. | No concurrency. |
| `StoreTest.PageCacheReadCsumRetryTest` ([store_test.cc:11666](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/test/objectstore/store_test.cc#L11666)) | With every checksum failing: exactly one retry, then `-EIO`. | A real stale page being dropped and re-read; the failure is injected. |

Nothing tests 10.4.1; it needs a device whose `pread()` fails. The §10.3
window is hard to test from user space, so the writing-buffer argument
should go into the commit message, which today says only "relies on an
O_DIRECT write invalidating the page cache".

Measurements in the PR: 4K random reads under cgroup `memory.max`, +7 to
+11 % at 1 to 1.5 GiB `osd_memory_target`, RSS unchanged, zero checksum
retries. Nothing on the serial-read cost or on a rotational disk.

### 10.6 Takeaways

- A new read path inherits the device's error policy only if it shares the
  completion code. Check the edges, not the default case.
- "O_DIRECT invalidates the page cache" needs a qualifier: before the write
  always, after it only for synchronous writes and files. Write down which
  one the design relies on, and the invariant that keeps you out of the gap.
- A hint a subsystem "already sets" is worth one grep.
- A test that waits for the write cannot test a race with it. A counter
  guarded by `has_pending_aios()` assumes every read is an aio.

### 10.7 Recipe: running small OSDs (1–2 GiB each)

Based on today's capped tests: 6 OSDs, 256 PGs per OSD, a hard memory cap.
At defaults a 1 GiB OSD gets OOM-killed; with the settings below it peaked
at about 600 MiB and lost no throughput.

#### 2 GiB per OSD

Only the target needs changing. Don't leave the default 4 GiB target on a
small box: in the test it grew past 2.3 GiB per OSD and was still growing.

```sh
ceph config set osd osd_memory_target 1610612736     # 1.5 GiB: leaves ~25% headroom under 2 GiB
```

In the test this peaked at about 1.36 GiB.

#### 1 GiB per OSD

```sh
ceph config set osd osd_memory_target 1073741824
# PG log and dups: saves ~135 MiB at 256 PGs/OSD
ceph config set osd osd_target_pg_log_entries_per_osd 50000   # default 300000
ceph config set osd osd_min_pg_log_entries 100                # default 250
ceph config set osd osd_pg_log_dups_tracked 500               # default 3000
# RocksDB memtables and WAL, plus the client in-flight cap: the biggest saving
ceph config set osd bluestore_rocksdb_options_annex \
  'max_write_buffer_number=16,write_buffer_size=8388608,max_total_wal_size=268435456'
ceph config set osd osd_client_message_size_cap 134217728     # default 500 MiB
```

Then **restart the OSDs**. The RocksDB options only apply when the DB is
opened. I haven't checked which of the other settings take effect without a
restart.

You need both groups at 1 GiB. With only the PG log settings the peak was
about 1,040 MiB, and with only the RocksDB settings about 830 MiB.

#### Also worth doing

- **Fewer PGs per OSD.** PG log memory grows with the PG count.
  `ceph config set global mon_target_pg_per_osd 100` (default 200) lowers
  the autoscaler's target.
- **tcmalloc thread cache.** cephadm and the packages set
  `TCMALLOC_MAX_TOTAL_THREAD_CACHE_BYTES` to 128 MiB, while my tests ran
  with tcmalloc's 32 MiB default. Going back to 32 MiB can save up to about
  96 MiB per OSD. On package installs, edit `/etc/sysconfig/ceph` or
  `/etc/default/ceph`. With cephadm the variable is hard-coded; overriding
  it through `extra_container_args` in the service spec is untested.
- **No swap.** It turns memory pressure into stalls.

#### Optional: page-cache reads (only on the #72884 branch, not in any release)

```sh
ceph config set osd bluestore_page_cache_read true
# hand the data cache to the kernel: BlueStore keeps onodes and RocksDB
ceph config set osd bluestore_cache_meta_ratio 0.5
ceph config set osd bluestore_cache_kv_ratio 0.45
ceph config set osd bluestore_cache_kv_onode_ratio 0.04
```

This gave 5–10% faster 4K random reads under a hard cap, with no growth in
OSD RSS. The page cache uses whatever host memory is free and gives it back
under pressure. Leave it off in production until the intermittent 80 MiB
`bluestore_writing` leftover is explained; the three debug runs going now
are aimed at that.

#### Trade-offs

- **Shorter PG logs:** an OSD that was down for even a short time recovers
  by backfill, which copies whole objects, rather than by log replay.
- **Fewer dups tracked:** retried client requests are only recognised within
  the last ~500 operations per PG.
- **Small cache:** at 1 GiB the cache is pinned at the 128 MiB minimum
  (`osd_memory_cache_min`), which made 4K writes about 8% slower in testing.
- **Testing:** check on your own workload, especially omap-heavy RGW, which
  needs more onode and RocksDB cache.

#### What the script changes

With the caches already at their floor, the 1 GiB script cuts memory the
cache tuner does not manage. Where the rest of the budget goes:
[the memory-management post]({% post_url 2026-10-21-ceph-memory-management %}).

```
osd_memory_target                   the budget the tuner sizes the caches against

PG log group                        per-PG in-memory log + dup records
  osd_target_pg_log_entries_per_osd   total entries across the OSD
  osd_min_pg_log_entries              floor per PG
  osd_pg_log_dups_tracked             retried-request records per PG

RocksDB group                       unflushed write data in memory
  write_buffer_size                   one memtable            (stock 16 MiB)
  max_write_buffer_number             memtables kept per CF   (stock 64)
  max_total_wal_size                  WAL cap before a forced flush (stock 1 GiB)
  (bluestore_rocksdb_options_annex is appended to the stock
   bluestore_rocksdb_options, so only these three are overridden)

osd_client_message_size_cap         client request payload held in flight
```

### 10.8 Reproducer: a 1 GiB OSD at default limits is OOM-killed

The claim at the top of 10.7 came from the PR author's runs. These are
independent runs on c28 (2026-10-21/22) with a build that carries neither
#72884 nor the limit-scaling PR
[#72964](https://github.com/ceph/ceph/pull/72964), so the kill is what
stock code does at a 1 GiB target. Two ways to get there:

| | Load | Time to first kill | What fills the budget |
|---|---|---|---|
| fast | four 4 MiB writers at 256 deep, clients allowed 1 GiB in flight | 6 to 12 s, 5 of 5 fresh runs | in-flight client messages, 500 MiB per OSD, plus unthrottled replica ops |
| slow | one 4 KiB writer at 128 deep | 12 min, 2 of 2 fresh runs | RocksDB memtables up to the 1 GiB WAL cap, plus 180 MiB of PG log |

Both are the limits #72964 scales. Neither one is touched by the cache
tuner, which sat at its 128 MiB floor the whole time.

#### Setup, shared by both

| | |
|---|---|
| Host | c28 VM, 8 vCPU, 31 GiB, Fedora 42, kernel 6.19.14 |
| Build | `wip-kvsync-v6` at `ba165903a5a` (main plus the kv-sync series, 21.3.0-2868), RelWithDebInfo, tcmalloc |
| Cluster | vstart: 1 mon, 1 mgr, 4 OSDs on raw QEMU disks of 8 to 12 GiB, `bluestore_debug_enforce_settings = hdd`; pool `rbd`, 512 PGs, size 2 |
| PGs per OSD | uneven, the disks differ in size: osd.0 45, osd.1 254, osd.2 362, osd.3 365 |
| Memory cap | one cgroup v2 per OSD: `memory.max` 1 GiB, `memory.swap.max` 0, `memory.oom.group` 1; host swap off |
| OSD config | `osd_memory_target` 1 GiB (1073741824); every other option at its default |

osd.3 sits on the one disk the VM flags as rotational and is the slowest
OSD. It died first in every run.

#### Fast: 6 to 12 seconds

Four `rados bench` writers at once with 4 MiB objects at 256 in flight,
started with `--objecter_inflight_op_bytes 1073741824 --objecter_inflight_ops 4096`.
That is a client-side setting: a stock client caps itself at 100 MiB in
flight, and the point is to offer the OSD as much as several clients would.
The OSDs stay at defaults.

| Fresh run | Kill | After |
|---|---|---|
| 1 | osd.3 | 6 s |
| 2 | osd.3 | 8 s |
| 3 | osd.3 | 6 s |
| 4 | osd.3 | 12 s |
| 5, 4 MiB writers only | osd.3 | 6 s |

Runs 1 to 4 also had a 60 KiB writer at 128 deep alongside; run 5 dropped
it and died just as fast, so in-flight client bytes alone are enough.

The kernel line for run 1:

```
[Thu Oct 22 12:41:09 2026] Memory cgroup out of memory: Killed process 110313 (ceph-osd) anon-rss:1002420kB
```

The three survivors at that moment, from their own perf counters
(`throttle-osd_client_bytes` and `bluestore-pricache`):

| OSD | mapped | client bytes in flight | throttle max | `buffer_anon` mempool |
|---|---|---|---|---|
| osd.0 | 836 MiB | 498 MiB | 500 MiB | 488 MiB |
| osd.1 | 560 MiB | 493 MiB | 500 MiB | 2 MiB |
| osd.2 | 538 MiB | 497 MiB | 500 MiB | 3 MiB |

Every OSD is at its 500 MiB client-message throttle a few seconds after
the writers start: half of a 1 GiB budget is gone before a single write is
processed. osd.3 holds the same 500 MiB as a primary and, on top, the
replica ops the other three primaries forward to it. Replica ops go over
the cluster messenger, which has no byte throttle, and the slowest OSD is
where they queue. That is the extra 500 MiB.

#### Slow: 12 minutes of 4 KiB writes

One writer: `rados bench -p rbd 900 write -b 4096 -t 128 --no-cleanup`
(435 IOPS, 392k objects over 900 s).

| Fresh run | Kill | After |
|---|---|---|
| Oct 21 | osd.3 | 12 min 06 s; in the read and recovery phases that followed, osd.2, osd.0 and osd.3 again |
| Oct 22 | osd.3 | 11 min 51 s; osd.2 1 min 48 s later |

One second before the Oct 22 kill, osd.3's log shows RocksDB hitting the
WAL cap:

```
11:41:33.822 rocksdb: Flushing all column families with data in WAL number 51.
             Total log size is 1073744350 while max_total_wal_size is 1073741824
11:41:34     oom-kill ... oom_memcg=/osdtest/osd3
```

On HDD settings every write of 64 KiB or less is deferred: the data goes
into RocksDB first and sits in a memtable until flushed. On a disk where
flushing cannot keep up with the deferred applies, memtables accumulate
until `max_total_wal_size` forces a flush, and that cap is 1 GiB.
Where osd.2's 949 MiB was at the end of the write phase on Oct 21:

| | MiB |
|---|---|
| tcmalloc, bytes in use by the application | 871 |
| all mempools | 270 |
| of which `osd_pglog` (517k entries and dups) | 182 |
| of which onode + meta cache | 52 |
| not in any mempool, most likely memtables (inferred) | ~600 |

#### What did not kill, and why

| Load | osd.3 peak | Why it stopped short |
|---|---|---|
| 60 KiB writes, 305 s | 819 MiB | WAL cap reached at 92 s, forced flushes, plateau; too few ops to grow the PG log |
| two 4 MiB writers, default client budget | 314 MiB | each client capped at 100 MiB in flight |
| the two above together | 469 MiB | the big writers starved the small one down to 1 MiB/s |

The lesson: memtables alone top out below the cap, so the fast path needs
the one consumer that fills in seconds, in-flight client bytes.

#### What is still open

- The 10.7 settings under either load (arm `m6`) were queued but not run,
  so the A/B for the recipe is not done. Under a lighter 4 KiB load that
  killed nothing in either configuration, defaults peaked at 754 MiB and
  the 10.7 settings at 573 MiB.

#### How to run it

Two scripts, kept in the same directory. Edit `DEVS` in the harness first;
vstart wipes those devices.

- [`osd-memcap-test.sh`]({{ site.baseurl }}/code/ceph/osd-memcap-test.sh):
  cluster, cgroups, arms and the phased slow run.
- [`osd-oom-fast-repro.sh`]({{ site.baseurl }}/code/ceph/osd-oom-fast-repro.sh):
  fresh cluster, concurrent writers, stop at the first kill.

```sh
# fast: 6 to 12 s
BENCH_EXTRA="--objecter_inflight_op_bytes 1073741824 --objecter_inflight_ops 4096" \
  ./osd-oom-fast-repro.sh fast 120 4194304:256 4194304:256 4194304:256 4194304:256

# slow: 12 min, write phase only
./osd-memcap-test.sh setup
NO_RBD=1 WRITE_ONLY=1 ./osd-memcap-test.sh arm m5
```

The fast runner prints time to kill, the kernel OOM line, and for each
surviving OSD its mapped bytes, in-flight client bytes against the throttle
max, PG log and mempool totals. The harness writes `samples.txt`,
`phases.txt` and `events.txt` under `~/pc-mem/results/<arm>/`.

### 10.8 Follow-up: the gap was the cache tuner, not the cache

I reproduced the PR's hot-read comparison on a 4-OSD vstart and traced the
difference to one line of the tuner, not to the page cache. The full story,
with the harness and pictures, is §14 of
[the memory-management post]({% post_url 2026-10-21-ceph-memory-management %});
this is the short version.

```
why the page cache won                      what BlueStore's cache does once the cap follows demand
──────────────────────                      ─────────────────────────────────────────────────────
data cache = 8 shards, equal limits         limit_i = 1/8 even share + rest * held_i / sum(held)
PG -> shard by pg seed % 8, uneven 1.3-1.6x
loaded shards evict on every insert         4K randread, 3 GiB hot set, 2 GiB target:
light shards never fill                       stock    5,643 IOPS   76% hit   77-253 MiB/OSD from disk
cache stops at ~70% of committed              patched  106,712      100%      0
hot set that fits still reads from disk       page cache (PR #72884)  96,196, hit 18 µs vs 4 µs
```

- Hit path: a BlueStore cache hit costs 4 µs of `read_lat` against 18 µs
  through the page cache, at the same OSD CPU per read. The PR's gain was
  hit rate, and the hit rate was capped by `_resize_shards()` splitting the
  committed budget equally over shards that are loaded unevenly.
- Writes do not change with the fix: a write inserts a `NOCACHE` writing
  buffer that is erased at `_txc_finish()`, so no write keeps or needs
  cache; on c28 the writes were disk-bound anyway (190 IOPS random,
  17 MiB/s sequential, ±12 % between passes).
- Onode shards keep the even split in the fix: their `num` includes onodes
  pinned by in-flight ops, which `_trim_to()` cannot evict, so weighting by
  it would credit demand a shard cannot give back. Weighting by the
  evictable count is the follow-up.
- Filed as [tracker #82021](https://tracker.ceph.com/issues/82021); fix in
  [PR #73018](https://github.com/ceph/ceph/pull/73018), buffer shards only,
  share computed in `double` and from one snapshot of the counters after
  review. Found on the way: `bluestore_cache_type = lru` aborts the OSD at
  start on main.

#### Code references

| Symbol | Role |
|---|---|
| [`KernelDevice::aio_read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L1493) | New `buffered` flag; routes to `read()` instead of libaio |
| [`KernelDevice::read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L1445) | Synchronous `pread()`; error path at L1472 returns, never aborts |
| [`KernelDevice::_aio_thread()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L726) | The libaio error policy: `allow_eio` or abort |
| [`KernelDevice::invalidate_cache()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/blk/kernel/KernelDevice.cc#L1648) | `posix_fadvise(DONTNEED)` on the buffered descriptor |
| [`BlueStore::_do_read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L13522) | `page_cache` decision; retry at L13594 |
| [`BlueStore::_prepare_read_ioc()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L13208) | Per-blob `has_csum()` gate; early return on error |
| [`BlueStore::_drop_page_cache()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L13286) | Drops the pages of every checksummed blob in the read |
| [`BlueStore::BufferSpace::read()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L1886) | Serves writing buffers to readers, even under `BYPASS_CLEAN_CACHE` |
| [`BlueStore::BufferSpace::_finish_write()`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/os/bluestore/BlueStore.cc#L1934) | Writing → clean or erased, only in `_txc_finish()` |
| [`bluestore_page_cache_read`](https://github.com/ceph/ceph/blob/37bcb733bc45b32e48e862ee91807c867ab4a0ae/src/common/options/global.yaml.in#L5802) | The option and its `long_desc` |
| `block/fops.c:686`, `:131` (v7.3-rc4) | `blkdev_direct_write()`: invalidate before; `blkdev_bio_end_io()`: nothing after |

#### Glossary

| Term | Meaning here |
|---|---|
| `O_DIRECT` | An open flag. Reads and writes go straight between disk and program memory; the kernel keeps no copy in its page cache. |
| page cache | The kernel's in-memory cache of file and device blocks. Sized by free memory, reclaimed under pressure. |
| libaio | The Linux asynchronous IO interface. BlueStore queues many reads, submits them together with `io_submit()`, and waits for completion. |
| `IOContext` | BlueStore's bookkeeping object for one batch of device requests: the queued requests, their return value, and the `allow_eio` policy. |
| blob | BlueStore's unit of on-disk allocation for part of an object. A blob may carry a checksum per chunk. |
| checksum (csum) | A per-chunk value stored with a blob and verified on every read; catches data that does not match what was written. |
| deferred write | A small overwrite that BlueStore first commits to its RocksDB write-ahead log and then applies to the data device later. |
| collection lock | A reader-writer lock per placement-group collection. Readers hold it shared; a transaction holds it exclusive while it changes metadata. |
| `fadvise` / `DONTNEED` / `NOCACHE` / `WILLNEED` | Hints a client sends with a read. `DONTNEED` and `NOCACHE` tell BlueStore not to cache the data; `WILLNEED` tells it to cache. `posix_fadvise(DONTNEED)` on a descriptor drops cached pages. |
| perf counter | A named statistic the OSD exposes; the PR adds `page_cache_read_bytes` and `page_cache_csum_retries`. |
| backfill / recovery push | Copying objects from a primary OSD to another OSD after a failure or a change in placement. |
| deep scrub | A background check that reads all object data and compares it across copies. |
| `EIO` / `errno` | `EIO` is the Unix error code for an IO failure; `errno` is whichever error code a system call returned. |
| cgroup `memory.max` | A Linux limit on the memory of a group of processes; the page cache counts against it, and the kernel reclaims it at the limit. |

# Part II — OSD

## 11. The zero-copy path that never ran — every replicated write memcpys its payload on the replica

Found by a bpftrace memory-copy census, not by a bug report · affects
every replicated client write · component OSD (ReplicatedBackend /
os/Transaction; BlueStore's throttle consumes the size) · fix: one line,
plus a size-estimate correction found in code review · open: the
aligned format assumes both ends have the same page size (§11.4.2) ·
Status: upstream [PR #71355](https://github.com/ceph/ceph/pull/71355)
open with the one-liner; the size-estimate commit sits before it on the
local branch, not yet pushed; both verified on a 2-OSD lab; the EC
sibling patch is local, A/B-verified on five OSDs (§11.6); tracker ticket
for tentacle + umbrella backports pending

### 11.1 The story in one view

The encoding that lets a replica write without a copy has been in the
tree since 2025-04. The classic OSD's client-write path never turned it on.

```
      primary OSD                  wire: MOSDRepOp         replica OSD
      ───────────                  ───────────────         ───────────
      submit_transaction()
 #5     Transaction op_t;          // features = 0
        generate_transaction()     // op_t.write(): one stream, attrs first
 #1     generate_subop(): encode
             │
 #2          └──────────────────→  DATA segment  ───────→  rx buffer, page-aligned
                                   ┌───────┬─────────┐     payload at +336
                                   │ attrs │ payload │          │
                                   │ 336 B │ 128 KiB │          ▼
 #3                                └───────┴─────────┘     KernelDevice::aio_write()
                                                           O_DIRECT, 336 % 4096 != 0
                                                           → memcpy 2 × 64 KiB blobs

 #4   Transaction op_t{peer_features} → DATA = [payload][attrs] → payload at +0
      PR #57740: wired into recovery's local txns, not into the one that is shipped
```

1. **#1** The primary encodes an `ObjectStore::Transaction` and sends it
   to each replica. Op metadata goes in the MIDDLE segment; xattrs and
   the write payload share one stream in the DATA segment.
2. **#2** The replica receives DATA into a page-aligned buffer. The
   payload sits behind ~336 B of attrs.
3. **#3** `O_DIRECT` needs aligned memory, so `KernelDevice::aio_write()`
   memcpys the whole payload. Once per replica, per write.
4. **#4** PR #57740 (`a0c9fec7f451`) already added an encoding that ships
   the page-multiple part of the payload first, at +0. It is used only when the Transaction is
   *constructed* with peer features.
5. **#5** `submit_transaction()` default-constructs `op_t`, the one
   Transaction that ships to replicas. PR #57740 wired the recovery
   transactions instead, which never cross the wire. The fix is one line.
6. **Twist.** `get_encoded_bytes()`, the byte term of BlueStore's throttle,
   never counted the aligned payload. With the one-liner, a 128 KiB write
   costs ~2 KB. Review caught it; the correction goes first.

```
#1–#5  the copy         §11.2 report → §11.3 analysis → §11.4 fix
#6     the accounting   §11.5
       the EC sibling   §11.6   same gap, same fix, A/B on five OSDs
       lessons          §11.7
```

### 11.2 Report

#### 9.2.1 The observation

Count real copies of I/O data inside `ceph-osd` with uprobes on
`buffer::ptr::copy_in` and `list::rebuild`; two-OSD vstart cluster;
`rados put` (method:
[§7 of the I/O-path post]({% post_url 2026-08-10-bluestore-io-analysis %})):

| 10 × 128 KiB replicated writes | payload copies |
|---|---|
| primary OSD | **0** — O_DIRECT aio straight from the network rx buffer |
| replica OSD | **10** — the full 128 KiB, once per write, in `tp_osd_tp` |

Deferred 4 KiB writes show the same at deferred-submit time. Data is
correct and scrubs are clean. The cost is one full-payload memcpy per
replica per write.

#### 9.2.2 Reproducing it

```bash
MON=1 MGR=1 OSD=2 ../src/vstart.sh -n --without-dashboard
bin/ceph osd pool create p1 32          # default size 3, 2 OSDs up -> 1 replica/write
dd if=/dev/urandom of=/tmp/o128k bs=128k count=1
```

**Signal 1 — a debug line.** The rebuild in `KernelDevice::aio_write`
logs at `debug_bdev 20`:

```bash
bin/ceph config set osd debug_bdev 20
for i in $(seq 1 10); do bin/rados -p p1 put rep-$i /tmp/o128k; done
bin/ceph config set osd debug_bdev 1/3
grep -c "rebuilding buffer to be aligned" out/osd.*.log
```

Unpatched: ~2 per write (one per 64 KiB blob) on the *replica* of each
object (`osd map p1 rep-N`), zero on the primary. Patched (§11.4.1): zero
everywhere.

**Signal 2 — v10 on the wire, and still a copy.** With `debug_ms 1`, the
replica's rep-op receive line shows `front+middle+data` =
`1196+375+131408`. A non-zero middle means the split encoding is active;
`131408 = 131072 + 336` means the payload still has 336 B in front of it.

**Signal 3 — the exact probe.** Print where each aio write's buffer points
inside its allocation. Bufferlist first node at `+0`, node's raw at `+8`,
ptr offset at `+16`, bl length at `+24`. Attach by address (`nm
bin/ceph-osd`); by name it fails on the `.cold` twins.

```
uprobe:/path/to/bin/ceph-osd:0xADDR_OF_aio_write
{
  $bl = arg2;
  if (*(uint32*)($bl+24) >= 65536) {
    $node = *(uint64*)($bl+0);
    printf("pid=%d off_in_raw=%d\n", pid, *(uint32*)($node+16));
  }
}
```

| | replica | primary |
|---|---|---|
| unpatched | `off_in_raw=336`, second blob `65872` | `0` / `65536` |
| patched | page multiples | page multiples |

### 11.3 Analysis

#### 9.3.1 Root cause, top to bottom

Each step was measured before going down: DWARF call stacks first, then
the buffer geometry at the probe.

```
replica memcpys every write payload
 └─ why?   KernelDevice::aio_write runs rebuild_aligned_size_and_memory
           and it "had to rebuild"            (KernelDevice.cc:1162)
           — O_DIRECT needs block-aligned memory
 └─ why misaligned?
           the payload sits at +336 of the received DATA segment
           (measured: bytes at raw+336 == file[0:4]); 336 % 4096 != 0
 └─ why at +336?
           the transaction shipped all data in one stream:
           [xattr blobs ~336 B][write payload]; its aligned part was empty
 └─ why empty?
           Transaction::write() routes payload into data_aligned_bl only
           when is_format_aligned()                     (Transaction.h:900)
 └─ why false?
           is_format_aligned() tests data_features, which is 0
 └─ why 0?
           ReplicatedBackend::submit_transaction   (ReplicatedBackend.cc:612)
               ObjectStore::Transaction op_t;          // features = 0
```

The messenger did its part: it receives DATA into a page-aligned buffer
([`ProtocolV2.cc:1234`](https://github.com/ceph/ceph/blob/v21.3.0/src/msg/async/ProtocolV2.cc#L1234),
[`frames_v2.h:816`](https://github.com/ceph/ceph/blob/v21.3.0/src/msg/async/frames_v2.h#L816)).
An aligned *buffer* does not help when the *payload* starts 336 B into
it. Only the encoder can fix the offset.

#### 9.3.2 What `a0c9fec7f451` built — and where it was wired

[a0c9fec7f451](https://github.com/ceph/ceph/commit/a0c9fec7f451)
("os/Transaction: page align write data buffers to improve
performance", Bill Scales, [PR #57740](https://github.com/ceph/ceph/pull/57740),
authored 2025-03, merged 2025-04) makes alignment a property of the
*encoding*: the sender lays out the payload so that it lands page-aligned
in the receiver's buffer.

```
a0c9fec7f451
  removed  header.data_off hint     Transaction tracked its largest chunk →
                                    generate_subop stamped header.data_off →
                                    only ProtocolV1 read it (unused on msgr2);
                                    fields renamed unused1/2/3, not deleted,
                                    to keep the packed TransactionData layout
  added    the split format         see below; + ~1100 lines of round-trip tests
  wired    _do_push,                recovery txns: built and applied on the
           _do_pull_response        receiving OSD, never encoded for the wire
                                    (ReplicatedBackend.cc:989, linked below)
  missed   op_t in                  the one Transaction generate_subop() ships
           submit_transaction
  ─────────────────────────────────────────────────────────────────────────
  result   the old hint is gone and the new format never engages
```

The split format has three layers that only work together:

```
sender: Transaction::write(off, len, data)     split at DESTINATION page bounds
  ├─ prefix up to next page boundary → data_misaligned_bl
  ├─ page-multiple middle           → data_aligned_bl
  └─ ragged suffix                  → data_misaligned_bl
  (len < PAGE + prefix → the whole write stays in data_misaligned_bl)

sender: encode(p, d, peer_features)
  p = ops + indexes + the two lengths → MIDDLE segment
  d = [aligned][misaligned]           → DATA segment, aligned bytes at +0

receiver: decode_bl() rebuilds each write as views [prefix][middle][suffix]
          → middle is page-aligned in memory → aio submits it as-is
```

Example, 4 KiB pages: 16 KiB at object offset 1 → prefix 4095 B, three
pages, suffix 1 B. The split follows the *object* offset, not the buffer
address. In the aligned format `write()` emits no length word;
`decode_bl()` recomputes the split from `op->off` and `op->len`.

The same commit did the same for EC: `ECSubWrite::encode` v5 splits its
embedded transaction, and `ECSubOpReadReply` aligns shard read data.

**Where the constructor was wired**, at v21.3.0:

| path | built with peer features? |
|---|---|
| crimson client writes (`ops_executer`) | yes — `txn(pg->min_peer_features())` |
| classic recovery (`_do_push`, `_do_pull_response`) | yes — but local, never encoded |
| classic replica-side local txn (`RepModify::localt`) | yes — local pg-log txn, never encoded |
| **classic replicated client writes** (`submit_transaction`) | **no — default ctor** |
| **classic EC client writes, optimized** (`ECCommon::RMWPipeline::cache_ready`) | **no — `trans[shard]`** |
| **classic EC client writes, legacy** (`ECCommonL::RMWPipeline::try_reads_to_commit`) | **no — `trans[i->shard]`** |

The three **no** rows have different histories:

```
PR #57740  a0c9fec7f451                replicated   not wired            ← omission
                                       optimized EC wired:
                                         trans.emplace(i->shard,
                                           get_parent()->min_peer_features())
   │ 5 days later
PR #62556  9e2841ab167                 optimized EC rewritten back to
("osd: Introduce optimized EC",          trans[shard];                   ← regression
 merged 2025-04-23)
   │
v20.1.0    both commits are in it → no release ever shipped the wired EC version

legacy EC pipeline (ECCommonL.cc:905, pools without allow_ec_optimizations):
never wired
```

([PR #62556](https://github.com/ceph/ceph/pull/62556); recovery constructor:
[`ReplicatedBackend.cc:989`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L989).) Both EC containers'
`operator[]` value-initialize, so every shard transaction has
`data_features` 0 and ECSubWrite v5 ships an empty aligned stream. §11.6
closes it.

So in the classic OSD no write path ships an aligned payload. Crimson
does, but its receiver does not page-align DATA yet
(`FrameAssemblerV2.cc:392`, "TODO: create aligned and contiguous buffer
from socket"). At v21.3.0 the payload lands aligned nowhere.

The tests did not catch it: they prove the format *round-trips*. None
checks that the production write path *builds* transactions with
features.

#### 9.3.3 The two encodings, byte by byte

Line numbers are
[`Transaction.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/Transaction.h)
at v21.3.0. Ops are fixed-size structs; every variable-length argument is
in a separate stream, read in op order, with no offset table. That is why
`setattrs` before `write` puts the attrs in front of the payload.

```
ObjectStore::Transaction
 ├─ op_bl                Op[]: op, cid, oid, off, len, …  (packed, fixed size)      :250
 ├─ coll_index           coll_t     → id   ┐ an Op names its collection and
 ├─ object_index         ghobject_t → id   ┘ object by id
 ├─ data                 TransactionData: ops count, fadvise_flags, unused1–3       :225
 ├─ data_misaligned_bl   every variable-length argument, in op order:               :244
 │                       attr names and maps, omap keys/values, write payloads
 ├─ data_aligned_bl      page-multiple write payload, nothing else        ← new     :243
 └─ data_features        0, or the peers' feature set                     ← new     :232
```

**Two switches.** The *format* is chosen at construction (where `write()`
puts the payload). The *wire version* is chosen at `encode()` (how many
streams come out):

```
                           encode(p, d, features)                                  :1350
                           no TENTACLE → v9           TENTACLE → v10               :1362
 Transaction()             one stream                 two streams, aligned part empty
   legacy format           (old peers, local use)     ← every client write today    #5
 Transaction(features)     ceph_assert(ver >= 10)     two streams, payload first
   aligned format   :258   :1365                      ← the fix
```

`encode(bl)` is `encode(bl, bl, 0)`, always v9 (`:1345`). `append()`
refuses to mix formats (`:535`).

```
v9 (one stream)                        v10 (two streams)
ENCODE_START(9)          6 B           p → MIDDLE                   d → DATA
data_misaligned_bl  u32 len + bytes    ENCODE_START(10)             data_aligned_bl     raw
op_bl               u32 len + Op[]     op_bl                        data_misaligned_bl  raw
coll_index, object_index               coll_index, object_index
data                TransactionData    data
                                       data_features           8 B
                                       data_aligned_bl.length  4 B
                                       data_misaligned_bl.len  4 B
```

v10 − v9 = 8 + 4 + 4 − 4 = 12 B. If `d` comes out empty, `generate_subop()`
puts everything in DATA
([`ReplicatedBackend.cc:1182`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L1182)).

**The measured 128 KiB write**, as the replica sees it. The middle row is
Signal 2 (`1196+375+131408`; attrs 332 = the measured 336 minus the
write's own length word); the others are derived from the code:

```
                       MIDDLE   DATA segment                                   payload at
v9, old peer           —        [hdr 6][u32][attrs 332][u32][payload]…[op_bl]…  +346
v10 legacy  (today)    375 B    [attrs 332][u32 len][payload 131072] = 131408   +336
v10 aligned (the fix)  375 B    [payload 131072][attrs 332]          = 131404   +0
```

**Receiver.** `do_repop` decodes `p` from MIDDLE and `d` from DATA
([`ReplicatedBackend.cc:1304`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L1304));
`decode_nohead(length, data_aligned_bl, d_bl)` (`:1410`) takes the first
`length` bytes of DATA as a view, no copy.

| what the receiver needs | on the wire? | how |
|---|---|---|
| format *choice* | yes | `data_features` travels in `p`; the iterator takes `new_format` from it (`:673`); a v9 decode forces `data_features = 0` (`:1397`) |
| split *unit* (page size) | **no** | `decode_bl()` (`:717`) splits with the receiver's own `CEPH_PAGE_SIZE` = `sysconf(_SC_PAGESIZE)` (`common/page.cc:28`) |

So both ends split the same way only when they have the same page size —
the open hazard in §11.4.2. EC wraps the same thing: `ECSubWrite` v5 calls
`t.encode(p_bl, d_bl, features)`, v4 uses one stream
([`ECMsgTypes.cc:35`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ECMsgTypes.cc#L35)).

### 11.4 Proposed solution

#### 9.4.1 The fix

```cpp
// ReplicatedBackend::submit_transaction
-  ObjectStore::Transaction op_t;
+  ObjectStore::Transaction op_t{get_parent()->min_peer_features()};
```

That is the whole change. `write()` now splits every payload with at least one
whole destination page (`len >= PAGE + prefix`), v10 ships the aligned part first
([`Transaction.h:1379`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/Transaction.h#L1379)),
the replica's `decode_bl()`
([`:717`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/Transaction.h#L717))
builds views into it, and `rebuild_aligned_size_and_memory` finds nothing
to rebuild.

#### 9.4.2 Why it is safe — and where it is not yet

| hazard | status | why |
|---|---|---|
| encode-version assert (`ceph_assert(ver >= 10)`) | closed | construction (`submit_transaction`) and encode (`generate_subop`) run in one synchronous chain under the PG lock; peering, the only writer of `peer_features`, takes the same lock |
| feature mixing in `append()` | closed | `ceph_assert(data_features == other.data_features)` ([`Transaction.h:535`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/Transaction.h#L535)); the only callers are the EC/peering rollback visitor, all default-constructed; replicated log entries are unrollbackable; `op_t` is never appended |
| no replicas / old peers | closed | `peer_features` starts at `CEPH_FEATURES_SUPPORTED_DEFAULT` and is only intersected. No peers → aligned format used locally (as recovery has since the format landed). An old peer → TENTACLE drops out → byte-for-byte today's behavior |
| sub-page and mixed writes | closed | sub-page writes stay in the misaligned stream; in mixed transactions metadata only moves *behind* the payload |
| mixed page sizes | **open** | below |

**Mixed page sizes.** The split is computed twice, each time with the
local page size: in `write()` on the primary
([`Transaction.h:904`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/Transaction.h#L904))
and in `decode_bl()` on the replica (`:727`). Simulated on x86 with a
standalone program linked against the lab build, flipping the mutable
`ceph::_page_size` / `_page_mask` between encode and decode (the §1.6
trick):

```
sender  4096 -> receiver  4096  write     0~8192   : ok             control
sender 16384 -> receiver 16384  write     0~8192   : ok             control
sender  4096 -> receiver 16384  write     0~131072 : ok             the 128 KiB lab write
sender  4096 -> receiver 16384  write     0~8192   : end_of_buffer
sender 16384 -> receiver  4096  write     0~8192   : end_of_buffer
sender  4096 -> receiver 16384  write     0~4096   : end_of_buffer  a 4 KiB RBD-style write
sender  4096 -> receiver 16384  write  4096~65536  : end_of_buffer
sender  4096 -> receiver 65536  write     0~69632  : end_of_buffer
```

How the 8 KiB `4096 → 16384` row fails:

```
primary, 4 KiB pages                      replica, 16 KiB pages
write 0~8192 → 2 whole pages
  data_aligned_bl    = 8192 B
  data_misaligned_bl = attrs ~332 B
        ──── v10, page size not on the wire ────→
                                          decode_bl(): 8192 < one 16 KiB page
                                            → treats it as a sub-page write
                                            → reads 8192 B from the misaligned
                                              stream, which holds ~332 B
                                          ├─ stream too short → throws
                                          │    OP_WRITE case of
                                          │    BlueStore::_txc_add_transaction
                                          │    nothing catches it
                                          │    → replica OSD terminates
                                          └─ stream long enough (large xattrs,
                                               omap values, several writes)
                                               → wrong bytes, no error; every
                                                 later argument is shifted
```

Throw site:
[`BlueStore.cc:16267`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L16267);
no catch on `_process` → `dequeue_op` → `do_request` → `do_repop` →
`queue_transactions`. From code reading, not run on a live mixed pair.
The silent shift is the worse outcome.

No measurement caught it: 128 KiB at offset 0 splits the same way under
4K, 16K and 64K pages, and both lab OSDs have the same page size.

- It is a design assumption of `a0c9fec7f451`, hidden because the classic
  OSD never shipped a non-empty aligned bufferlist. The one-liner (and
  its EC sibling) puts it on the wire.
- Crimson already ships one and decodes with the same iterator
  (`cyan_store.cc:602`): a crimson cluster with mixed page sizes is
  exposed at v21.3.0 today.
- Only clusters that mix page sizes are affected — x86 with 16K/64K
  arm64, the hosts of
  [§1](#1-tracker-79141--bluefs-assert-aborts-every-osd-on-16k-page-hosts).
  Elsewhere the alignment that matters is 4 KiB: msgr2 aligns DATA to a
  constant 4096
  ([`frames_v2.h:74`](https://github.com/ceph/ceph/blob/v21.3.0/src/msg/async/frames_v2.h#L74)),
  and `aio_write` needs `block_size`.
- Possible fixes, not evaluated: carry the split unit in the encoding, or
  always split on 4096. A v10 decoder would skip a trailing field and still
  split wrongly, so either needs a feature bit, not only a struct version.

Production history: the construction pattern, `write()` routing and local
`decode_bl` have run since `a0c9fec7f451` merged (recovery). A replica
decoding a v10 message with a *non-empty* aligned bufferlist has only the
round-trip unit tests and the lab runs below behind it.

#### 9.4.3 Validation

Same census, patched build, probes re-verified live:

| | before | after |
|---|---|---|
| replica submit offset in rx buffer | 336 | **0** |
| payload copies, 5 × 128 KiB direct writes | 5 × 131072 B (replica) | **0** on both OSDs |
| payload copies, 5 × 4 KiB deferred writes | 5 × 4096 B (replica, deferred submit) | **0** |
| `rebuild_aligned` calls | still run (2/op) | still run — but no longer copy |
| `rados get` md5, 10 objects | ok | ok |
| deep-scrub of both PGs | 0 errors | **0 errors** |
| `rados bench` 64 K, qd 8 | — | 1906 writes, healthy |

At pool `size=3` the line removes two full-payload memcpys, cluster-wide,
from every client write.

### 11.5 What review found — the throttle sees two kilobytes of a 128 KiB write

#### 9.5.1 The observation

Kefu Chai, reviewing the one-liner in PR #71355:

> a Transaction has two data members, `data_aligned_bl` and
> `data_misaligned_bl`, while `get_encoded_bytes()` adds up only the
> misaligned one. [...] BlueStore uses the return value of
> `get_encoded_bytes()` as the cost of the transaction. In other
> words, BlueStore undercharges the transactions with aligned-page
> payloads. This gets worse with SSD media.

Measured with the one-liner (two-OSD, `size 2`, BlueStore's
`_txc_calc_cost` debug line): a 128 KiB put is charged **2171 / 1262**
bytes on primary / replica. A 16 KiB write at offset 1 is charged for its
4095-byte prefix, 1-byte suffix and metadata, not the 12 KiB between (full
table in §11.5.8). Data and scrubs are fine; only the accounting is wrong.
Without the one-liner the same writes are charged in full.

#### 9.5.2 Reproducing it

**Signal 1 — a failing unit test:**

```cpp
auto a = ObjectStore::Transaction{CEPH_FEATUREMASK_SERVER_TENTACLE};
bufferlist bl; bl.append_zero(3 * CEPH_PAGE_SIZE);
a.write(cid, oid, 0, bl.length(), bl, 0);        // page-aligned: all of it → data_aligned_bl
ASSERT_GE(a.get_encoded_bytes(), bl.length());   // 221 vs 12288 before the fix
```

Use `FEATUREMASK`: `HAVE_FEATURE()` tests the feature bit *and* its
incarnation bit, so the bare `CEPH_FEATURE_SERVER_TENTACLE` builds a
legacy transaction and the test passes for the wrong reason. That cost
one build.

**Signal 2 — the cost line**, with the one-liner in the OSD:

```bash
bin/ceph tell 'osd.*' config set debug_bluestore 10/10
head -c 131072 /dev/urandom > /tmp/f128k
bin/rados -p p1 put o128k /tmp/f128k
grep -o "_txc_calc_cost .*bytes)" out/osd.*.log | tail -2
#   cost 14171 (3 ios * 4000 + 2171 bytes)      ← primary
#   cost 13262 (3 ios * 4000 + 1262 bytes)      ← replica
```

#### 9.5.3 Root cause

```
BlueStore admits far more payload bytes in flight than its throttle allows
 └─ why?   txc->cost = ios * cost_per_io + txc->bytes            (BlueStore.cc:14588)
           and throttle_bytes.get() charges that cost             (BlueStore.cc:19389)
 └─ why is txc->bytes small?
           queue_transactions() sums t.get_num_bytes()            (BlueStore.cc:16002)
 └─ what does get_num_bytes() return?
           get_encoded_bytes():  data_misaligned_bl.length()
                               + op_bl.length()
                               + index and header constants        (Transaction.h:605)
 └─ where did the payload go?
           aligned format: write() puts the page-multiple middle in
           data_aligned_bl, only head and tail in data_misaligned_bl (Transaction.h:921-931)
 └─ why does the counter not know?
           a0c9fec7f451 added the second bufferlist to encode and decode,
           never to the size estimate
```

```
legacy format (features = 0)             aligned format (features = peers)

data_misaligned_bl                       data_aligned_bl        data_misaligned_bl
┌─────────────────────────────┐          ┌────────────────────┐ ┌─────────────────┐
│ len │ payload (whole write) │          │ page-multiple body │ │ head │ tail     │
└─────────────────────────────┘          └────────────────────┘ └─────────────────┘
 counted ─────────────────────            NOT counted            counted ──────────
```

Nothing is lost on the wire or on disk. The bug is one arithmetic
expression, written when there was one payload buffer.

#### 9.5.4 Who consumes the number

`get_encoded_bytes()` is a fast estimate of the encoded size (its comment
still said "layout version 9"). `get_encoded_bytes_test()` is the slow
reference that really encodes the index maps; `unittest_transaction`
asserts the two agree. Two callers:

```
OSD::handle_osd_map                                         (OSD.cc:8352)
   monotonic-growth check while batching maps — legacy-format only, unaffected

BlueStore::queue_transactions                               (BlueStore.cc:16002)
   txc->bytes += t.get_num_bytes()
   _txc_calc_cost:  cost = (1 + aio count) * cost_per_io + bytes
        ▼
   BlueStoreThrottle::try_start_transaction                 (BlueStore.cc:19370)
        throttle_bytes.get(cost)                bluestore_throttle_bytes          64 MiB
        deferred? throttle_deferred_bytes.get_or_fail(cost)   ..._deferred_bytes  128 MiB
        ▼  ... I/O, kv commit ...
   complete_kv / complete: put(cost) back
```

| media | `bluestore_throttle_cost_per_io` | a 128 KiB write costs | payload share |
|---|---|---|---|
| HDD | 670000 | ~2.1 M | ~6 % |
| SSD | 4000 | ~145 K | ~90 % |

On SSD the payload *is* the cost. Without it the 64 MiB byte throttle
admits about five thousand transactions of any size.

#### 9.5.5 Why nobody saw it, and what "exact" means

```
1. only recovery built aligned-format transactions (§11.3.2), and recovery
   is paced by osd_recovery_max_active / osd_max_backfills long before the
   BlueStore throttle → nothing visible
   → the one-liner moves the undercount onto the hot path; fix this first

2. the test compared two copies of the same mistake
   get_encoded_bytes() == get_encoded_bytes_test(): both ignore
   data_aligned_bl, and the test only built a legacy transaction
```

Checked against a real `encode()`, the estimate was never exact, even for
the legacy layout:

```
old expression   + data_features             8 B   v9 has no such field
                 − ENCODE_START header       6 B   not counted
                 − two bufferlist length     8 B   not counted
                   words
                 ────────────────────────────────
                 6 B short for every legacy transaction:
                 harmless for a throttle, fatal for an equality assert
```

And a legacy transaction has two sizes: v9 locally, v10 to a TENTACLE peer
(12 B apart); an aligned one is always v10. The fix sizes the layout the
transaction's own `data_features` imply — unambiguous, and the one that
carries payload in `data_aligned_bl`.

#### 9.5.6 The fix — count both payload bufferlists

Ordered before the one-liner on the PR branch (local, not yet pushed to
#71355):

```cpp
// Transaction.h — everything encode() wraps around the streams, for the
// layout this transaction's own data_features selects. The index maps
// are left out: each size function sizes those its own way.
size_t _get_encoded_framing_bytes() const {
  size_t r = 0;
  r += sizeof(__u8);              // ENCODE_START: struct_v
  r += sizeof(__u8);              // ENCODE_START: struct_compat
  r += sizeof(ceph_le32);         // ENCODE_START: struct_len
  r += sizeof(__u32);             // length word ahead of op_bl
  r += sizeof(data);              // TransactionData, appended verbatim
  if (is_format_aligned()) {
    // version 10: the payload bufferlists go out raw, described here
    r += sizeof(data_features);   // data_features
    r += sizeof(__u32);           // data_aligned_bl.length()
    r += sizeof(__u32);           // data_misaligned_bl.length()
  } else {
    // version 9: data_misaligned_bl is encoded inline
    r += sizeof(__u32);           // length word ahead of data_misaligned_bl
  }
  return r;
}

// the fast path: index maps by per-entry encoded_size() arithmetic
uint64_t get_encoded_bytes() {
  size_t final_size = _get_encoded_framing_bytes() + sizeof(__u32) * 2;  // + the two map counts
  ... per-entry coll_index / object_index terms, as before ...
  return data_aligned_bl.length() + data_misaligned_bl.length() +
         op_bl.length() + final_size;
}

// the slow reference: index maps by really encoding them
uint64_t get_encoded_bytes_test() {
  bufferlist bl; encode(coll_index, bl); encode(object_index, bl);
  return data_aligned_bl.length() + data_misaligned_bl.length() +
         op_bl.length() + bl.length() + _get_encoded_framing_bytes();
}
```

The two functions now differ only in how they size the index maps, so
the old fast-vs-slow assert still checks the index arithmetic. The
constants fold at compile time; only the index-map walk runs per call.
The new comment states the contract:

```cpp
/// How big is the encoded Transaction buffer?
///
/// Sizes the layout that encode() emits for this transaction's own
/// data_features: version 9 for a legacy-format transaction, version 10
/// for an aligned-format one. Both payload bufferlists count; BlueStore
/// charges the result as the transaction's throttle cost.
```

The test now also compares against real encodes:

```cpp
// legacy transaction: fast path == real v9 encode
bufferlist legacy_bl; a.encode(legacy_bl);
ASSERT_EQ(a.get_encoded_bytes(), legacy_bl.length());

// aligned transaction: writes at offset 0 and offset 1 exercise the
// aligned, prefix and suffix branches; fast path == real v10 encode
bufferlist p_bl, d_bl;
a.encode(p_bl, d_bl, CEPH_FEATUREMASK_SERVER_TENTACLE);
ASSERT_EQ(a.get_encoded_bytes(), p_bl.length() + d_bl.length());
```

#### 9.5.7 Why it is safe

- **The cost only goes up, by real bytes.** Legacy: +6 B, noise against a
  64 MiB throttle. Aligned: the payload that should always have counted.
- **Wire and disk do not change.** `encode()`/`decode()` are untouched.
- **`OSD::handle_osd_map` keeps its invariant.** Every term is
  non-decreasing under `append()`/`write()`.
- **HDD is unchanged in practice**: the payload term is small next to
  `cost_per_io` 670000. It matters on SSD, as the review said.

#### 9.5.8 Validation

`unittest_transaction`: 20/20, including both new equality checks (before
the fix: `221 vs 12288`). Two-OSD lab, SSD-class virtio disks, pool
`size 2`, one-liner in both arms, only `Transaction.h` swapped. Costed
bytes, primary / replica:

| replicated client write | before | after |
|---|---|---|
| 128 KiB put | 2171 / 1262 | **133282 / 132355** |
| 16 KiB at offset 1, direct | 6280 / 5371 | **18607 / 17680** |
| 16 KiB at offset 1, deferred | 5377 / 5299 | **17704 / 17608** |
| 1 MiB put | — | 1050699 / 1050795 |
| deep scrub, 32 PGs | — | 0 errors |
| `rados get` vs source file | ok | ok |

The deferred rows show `1 ios` (only the kv commit) and the same bytes as
the direct rows: the accounting does not depend on the BlueStore path.

### 11.6 The EC sibling — same gap, same fix, measured

#### 9.6.1 The gap

The two EC **no** rows of §11.3.2:

```
optimized   RMWPipeline::cache_ready()           trans[shard];       ECCommon.cc:876
            wired by a0c9fec7f451, undone by 9e2841ab167
legacy      RMWPipeline::try_reads_to_commit()   trans[i->shard];    ECCommonL.cc:905
            never wired
                  │
                  ▼   one ECSubWrite per remote shard the write touches
            DATA segment = [ aligned: empty ][ misaligned: …, u32 len, chunk ]
                  │
                  ▼   chunk off the 4 KiB grid → aio_write rebuilds: memcpy per shard
```

Cost: one full-chunk memcpy on every remote shard (one not held by the
primary OSD) a client write touches.

#### 9.6.2 The fix

Same idea, once per pipeline (local, on top of §11.4.1 and §11.5.6, not yet
posted):

```cpp
// ECCommon.cc — RMWPipeline::cache_ready()
-    trans[shard];
+    trans.emplace(shard, get_parent()->min_peer_features());

// ECCommonL.cc — RMWPipeline::try_reads_to_commit()
-    trans[i->shard];
+    trans.try_emplace(i->shard, get_parent()->min_peer_features());
```

Both pipelines share `ECSubWrite` and `MOSDECSubOpWrite`, so the v5 split
serves legacy pools too.

#### 9.6.3 Why it is safe — and where it is not yet

**The encode-version assert is weaker than in §11.4.2.** EC reads two
*different* sources:

```
format    trans.emplace(shard, min_peer_features())    the PG's intersection over its peers
version   MOSDECSubOpWrite::encode_payload(features)   this connection's features
                                                                  MOSDECSubOpWrite.h:72
            → ECSubWrite::encode: ver = TENTACLE ? 5 : 4          ECMsgTypes.cc:35
            → ver 4: t.encode(p_bl, p_bl, features) → v9          ECMsgTypes.cc:45
                     → ceph_assert(ver >= 10)                     Transaction.h:1365
```

It fires only if a connection lacks TENTACLE while `min_peer_features()`
has it. `peer_features` is reset and re-intersected over the whole probe
set on every new interval (`PeeringState.cc:7546`, `:7570`, `:7632`);
every sub-write target is in that set, and a peer that changes version
forces a new interval. No reachable mismatch was found — an argument, not
a proof.

**Mixed page sizes — open, and EC is the worst case.** EC shard writes are
small multiples of the 4 KiB chunk, exactly the shape a 16K-page peer
splits differently. A 16 KiB object at k=3:

| pipeline | per-shard write |
|---|---|
| legacy | 8 KiB on every shard (padded to the 12 KiB stripe) |
| optimized | 8/4/4 KiB data, 8 KiB parity |

The rest of §11.4.2 carries over: `append()` never sees these transactions,
sub-page writes stay in the misaligned stream, and an old peer drops
TENTACLE and restores today's behavior.

#### 9.6.4 Validation

One host, five OSDs on real block devices, the legacy and the optimized
pipeline side by side:

```bash
MON=1 MGR=1 OSD=5 MDS=0 ../src/vstart.sh -n --without-dashboard \
    --bluestore --bluestore-devs /dev/sdX,/dev/sdY,…        # 5 devices
bin/ceph osd erasure-code-profile set p32 k=3 m=2 crush-failure-domain=osd
bin/ceph config set global osd_pool_default_flag_ec_optimizations false   # the default; pinned
for p in ecl eco; do
  bin/ceph osd pool create $p 16 16 erasure p32
  bin/ceph osd pool set $p allow_ec_overwrites true
done
bin/ceph osd pool set eco allow_ec_optimizations true
```

- Arms: A = the two commits of this section; B = A + the EC patch.
  `ceph-osd` is rebuilt per arm (the rebuilt EC plugins carry the git
  version, so a saved A binary refuses them).
- Signal: Signal 1 of §11.2.2, the rebuild line, counted per OSD.
- Workload per pool, 22 client writes (44 in all): puts of 4 × 16 KiB,
  4 × 64 KiB, 2 × 1 MiB; a 16 KiB overwrite at offset 1, 4095, 4097,
  12287 and 30000, each on its own 64 KiB object; a 5000-byte append to a
  16 KiB object.

| 44 client writes, both pools | A | B |
|---|---|---|
| `aio_write`s that had to rebuild / all `aio_write`s to the device, BlueFS included | 214 / 717 | **5** / 728 |
| read-back, byte-exact | 32 / 32 | 64 / 64 — A's objects included |
| deep scrub, 32 EC PGs | 0 inconsistent | 0 inconsistent |
| one OSD down — every object through EC decode | 32 / 32 | 64 / 64 |
| after its restart | 32 / 32 | 64 / 64 |

The count is rebuild *events*, not bytes. One write type at a time:

| one write, in isolation | A: OSDs that rebuild | B |
|---|---|---|
| put 16 KiB / 64 KiB / 1 MiB, either pool | every remote shard | none |
| append, either pool | every remote shard written | none |
| 16 KiB overwrite at an unaligned offset, optimized pool | every remote shard | none |
| same, legacy pool | every remote shard, **and the primary** | the primary |

B's five leftovers are the primaries of the five legacy-pool overwrite
objects (osd.1, osd.0 twice, osd.3, osd.4). The patch also switches the
primary's local transaction to the aligned format, and A's first five
isolated runs caught the primary only 4 times — so it had to be measured.
Twenty more overwrites per arm (offsets 1 and 12287, ten fresh objects
each):

| 20 legacy-pool unaligned overwrites | A | B |
|---|---|---|
| primary rebuilds | 20 / 20 | 20 / 20 |
| remote-shard rebuilds | 80 / 80 | **0** / 80 |

The primary rebuilds as often before as after (events counted, bytes not
compared): a second copy inside the legacy read-modify-write path, which
the patch neither causes nor removes. Not root-caused here.

Not covered: every peer here has TENTACLE and 4 KiB pages, so neither
§11.6.3 hazard is exercised.

### 11.7 Takeaways

- **A fix that ships but never runs looks exactly like a fix.** The aligned
  format was reviewed, merged and used daily — by recovery transactions
  that never leave the OSD. Counting copies at runtime found in one
  afternoon what code reading did not.
- **Feature-gated formats need the features at *construction*.** The
  encode call did get `min_peer_features()`; the routing was already
  decided when the transaction was built.
- **Alignment is end-to-end or nothing.** The copy showed in the device
  layer; the cause and the fix were two layers up. And `a0c9fec7f451`
  removed `header.data_off` in the same commit, so msgr2 rep ops never had
  *any* working alignment mechanism.
- **Attribute leftovers; do not subtract them.** 214 → 5 reads as "98 %
  fixed". One write type at a time put all five on primaries, and that
  copy is there with or without the patch (§11.6.4).
- **A reproducer can be the one input that cannot fail.** 128 KiB at
  offset 0 splits the same way under every page size. The mixed-page-size
  hazard appeared only when asking "what is *not* on the wire?".
- **A second buffer needs a second term everywhere the first was
  counted.** `a0c9fec7f451` updated every place that *moves* bytes —
  encode, decode, `swap`, `append`, the move constructor — and missed the
  one that *counts* them.
- **A fast path tested against a slow path proves agreement, not
  correctness.** The reference must be the thing estimated: `encode()`.
- **Review found what tracing did not.** The census measured everything
  about the bytes and nothing about their bookkeeping; a reviewer asking
  "who else reads this struct?" did.
- **Fix the dormant bug before waking the path that hits it.** The
  undercount was harmless for seventeen months; the correction is ordered
  before the one-liner.

## 12. One hot op-queue shard freezes the whole OSD — `osd_client_message_cap` as a cluster-wide stall amplifier

Found in two field diagnostics collections of a 4K random-read benchmark,
not a bug report · affects any replicated pool under a high-IOPS,
many-client workload · component OSD (AsyncMessenger throttle,
ShardedOpWQ, mClock) · fix: configuration today, a fairer admission
control upstream · Status: chain measured on two dates with two different
victim OSDs; mitigation not yet applied on the cluster; upstream ticket and
PR pending

Setup: 6-node ARM64 cluster, Ceph 20.2.2, 8 NVMe OSDs per node, 3×
replication. 6 fio hosts drive 4 KiB random reads over librbd at iodepth 256.
Expected 3.0 M read IOPS; got 2.1 M on day one, 1.9 M on day two.

The cluster is not busy. The drives answer a read in 120 µs, the shard
threads are about one third utilised, and the network is clean. One OSD at
a time is frozen, and every client waits for it.

Evidence: `ceph-collect` snapshots taken while fio ran (perf-counter deltas
between two snapshots, `dump_ops_in_flight`, `dump_historic_ops`,
`messenger dump --tcp-info`, `pg dump`). Source references are to the
`tentacle-dev` tree at `20a5b81442e`.

### 12.1 The story in one view

A slow shard keeps its message-throttle slots for a long time, so the
OSD-wide slots all drift to it. When they run out, the OSD stops reading
*all* client sockets — and every client in the cluster waits on that one OSD.

```
     fio clients              osd.32 messenger worker          ShardedOpWQ: 8 shards × 2 threads
     ───────────              ───────────────────────          ─────────────────────────────────
 #1  4 KiB read ────────────→ read preamble
                              take 1 slot of the OSD-wide
                              throttle (cap 256) ────────────→ shard = ps % 8
                                                               7 shards: read in ~150 µs,
                                                               slot returned at once
 #2                                                            shard 5: 13 of 43 primaries,
                                                               142 µs reads → 87 % busy
 #3                                                            shard-5 queue grows: 238 ops,
                                                               each holds its slot for ms
 #4                           no free slot: 90 of 91 conns
                              in THROTTLE_MESSAGE; each one
                              polls get_or_fail every 5 ms
 #5  ops for idle shards ←─── wait 1.5–2.2 s at the throttle
     iodepth parked at osd.32
 #6  cluster: 1.9 M IOPS, not 3.0 M; stop-and-go cycle
```

1. **Normal path.** A messenger worker reads the frame preamble and takes
   one slot of `osd_client_message_cap` (256, shared by all client
   connections). It hands the op to shard `ps % 8`. The slot is held until
   the op is finished.
2. **Where it breaks.** Shard 5 of osd.32 owns 13 of its 43 primary PGs.
   It has 2 threads, and each read blocks a thread for 142 µs on this
   drive model. Load is 87 % of the shard's capacity.
3. **Slots drift to the slow shard.** Ops on the other 7 shards return
   their slot in ~150 µs. Shard-5 ops keep theirs for tens of ms. At the
   snapshot, 238 of the 246 ops inside the OSD are queued on shard 5.
4. **Cost on this OSD.** No slot is free. 90 of 91 client connections stop
   reading their socket. Admission is `get_or_fail()` plus a 5 ms retry,
   with no queue, so a freed slot goes to whoever asks next.
5. **Cost on the cluster.** Ops for idle shards wait 1.5–2.2 s at the
   throttle, then finish in under 1 ms. Every fio session touches every
   OSD, and iodepth is fixed. Ops parked at osd.32 are queue depth the whole cluster
   loses: 1.9 M instead of 3.0 M, in a stop-and-go cycle.
6. **The gap.** The cap should only bound admission. But it is one pool for
   all shards, and it has no fairness, so one shard's backlog blocks the
   other seven. **Fix:** today, raise the cap (config). Upstream, make the
   wait fair, charge the cap per shard, or release it at enqueue.
   **Twist:** the hot shard is a property of the PG map. Mark the victim
   out and recreate the pool, and the freeze moves to another OSD
   (osd.38 on day one, osd.32 on day two).

```
#1–#4  the freeze on one OSD         §12.2 report → §12.3.1–§12.3.3
#2     why this OSD, this day        §12.3.4;  ruled out §12.3.5
#1–#6  checks on a live cluster      §12.3.6
#6     fix and validation plan       §12.4;    takeaways §12.5
```

### 12.2 Report

#### 11.2.1 The observation

Day two, snapshot at 15:41:17 while the reads ran (1.92 M op/s):

| | osd.32 | median of the other 46 OSDs |
|---|---|---|
| read latency (`op_r_latency`, window average) | **8,338 µs** | 130 µs |
| of which: preamble received → op enqueued (`op_before_queue_op_lat`) | 2,268 µs | 30–100 µs |
| of which: enqueued → dequeued with PG lock (`op_before_dequeue_op_lat` − above) | 5,984 µs | 20–60 µs |
| of which: processing incl. the NVMe read (`op_r_process_latency`) | 142 µs | 95 (drive A) / 144 (drive B) µs |
| device wait (`read_wait_aio_lat`) | 119 µs | 73 / 121 µs |
| ops inside the OSD at the snapshot | **246** | 8 |
| queued for PG | 238, **all on shard 5**, spread over all 13 of that shard's primary PGs | — |
| client connections in `THROTTLE_MESSAGE` | **90 of 91** | 0 |
| throttle waits > 1 s among the 20 slowest ops of the last 10 min | 20, each 1.5–2.2 s | 0 |

The drive is fast. The 8 ms is spent waiting *in front of* it.

Day one had the same shape on a different OSD: osd.38, 239 of 243
connections throttled, 251 ops queued on shard 0, waits of 2.6–3.9 s,
12 ms read latency. Between the two days osd.38 was marked `out` and the
pool was recreated. The freeze moved.

#### 11.2.2 How to catch it

There is no reproducer beyond "run enough 4 KiB reads from enough
clients". Look for the signature. On a live OSD:

```bash
# 1. where are the queued ops?  PG -> shard is  ps % osd_op_num_shards  (8)
ceph daemon osd.N dump_ops_in_flight | jq -r '.ops[] | select(.type_data.flag_point=="queued for pg")
   | .description' | sed -E 's/.* [0-9]+\.([0-9a-f]+) .*/\1/' | while read ps; do echo $((16#$ps % 8)); done | sort | uniq -c

# 2. is the client message throttle exhausted?
ceph daemon osd.N messenger dump client | jq '[.messenger.connections[].async_connection.protocol.v2.state]
   | group_by(.) | map({(.[0]): length}) | add'

# 3. how long did the slowest ops wait at the throttle?  (header_read -> throttled)
ceph daemon osd.N dump_historic_ops | jq -r '.ops[].type_data.events | map({(.event): .time}) | add
   | "\(.header_read) \(.throttled)"'

# 4. per-shard queue depth without parsing ops
ceph daemon osd.N perf dump | jq '. | with_entries(select(.key|startswith("mclock-shard-queue")))
   | map_values(.mclock_client_queue_len)'
```

A frozen OSD shows:

- one shard owns nearly all queued ops;
- nearly all connections are in `THROTTLE_MESSAGE`;
- the slowest ops spend their whole duration between `header_read` and
  `throttled`.

Offline, two scripts (`gen_cluster_report.py`, `gen_4k_randread_report.py`)
compute the tables above from any pair of `ceph-collect` snapshots.

### 12.3 Analysis

#### 11.3.1 Root cause, top to bottom

```
cluster delivers 1.9 M instead of 3.0 M read IOPS
 └─ why?   every fio session has ops parked at osd.32; with a fixed
           iodepth those ops are queue depth the whole cluster loses
 └─ why parked?
           osd.32 stopped reading its client sockets: 90 of 91
           connections in THROTTLE_MESSAGE, i.e. waiting for a slot of
           osd_client_message_cap = 256            (ProtocolV2.cc:1593)
 └─ why no slots?
           246 ops were inside the OSD, 238 of them queued on shard 5;
           a slot is held from admission until the op is finished
           (OpRequest::_unregistered -> release_message_throttle)
 └─ why does one shard hold all of them?
           ops for the other 7 shards finish in ~150 µs and hand their
           slot back at once; ops for shard 5 sit in its queue for tens
           of ms — the slots migrate to the slow shard by themselves
 └─ why is shard 5 slow?
           PG -> shard is  ps % 8  (osd_types.h:633).  13 of osd.32's 43
           primary PGs hash to shard 5: 30 % of its reads on 2 of its
           16 threads.  Reads are synchronous (objects_read_sync ->
           store->read), so capacity = 2 / 142 µs = 14.1 K/s against
           12.3 K/s offered: 87 % utilisation before any disturbance
 └─ why 142 µs?
           this drive model (B) answers in 121 µs vs 73 µs for the other
           model (A) in the same cluster; a model-A OSD with an even
           worse skew (osd.11, 14 of 44) runs at 69 % and never freezes
```

Each level was measured before going down: client idle times, messenger
connection states, in-flight ops by shard, the PG map, per-OSD process
latency, device wait per drive model.

#### 11.3.2 The two waits, in the code

A read passes two threads in the OSD: the messenger worker that owns the
socket, then a shard thread that runs the PG. The clock (`recv_stamp`)
starts when the worker has read the 32-byte frame preamble. Both counters
from §12.2.1 measure from that stamp. The second one ends only after the PG
lock is taken.

```
  thread              what happens                                              counters, all measured from recv_stamp
  ──────────────────  ────────────────────────────────────────────────────────  ──────────────────────────────────────
  messenger worker    preamble read -> recv_stamp        ProtocolV2.cc:1168     ┬ ┬
                      [A] get a slot of the message throttle                    │ │
                          get_or_fail; on failure sleep 5 ms and serve          │ │ op_before_queue_op_lat
                          the other connections          ProtocolV2.cc:1584     │ │   OSD.cc:9874
                      read body, decode, create tracked op                      │ │
                      enqueue_op: shard_lock, mClock push, wake a thread        │ ┴
                                │  hand-off: shard = ps % 8                     │
  shard thread        [B] wait in the shard's mClock queue for one              │ op_before_dequeue_op_lat
  (2 per shard)           of its two threads                                    │   OSD.cc:9924
                      dequeue, drop shard_lock, take pg->lock   OSD.cc:11217    ┴   (includes the PG lock)
                      do_read -> objects_read_sync -> store->read               ┬ op_r_process_latency
                          aio submit + wait, 119 µs                             │
                      reply; op destroyed; throttle slot released               ┴   OpRequest.cc:96
```

What can stretch each wait:

| wait | cause | detail | on osd.32? |
|---|---|---|---|
| [A] preamble → enqueue | message throttle | One `Throttle` per messenger, 256 slots, shared by all client connections. Admission is `get_or_fail()` (`Throttle.cc:187`): no waiting list, no order. A connection that fails sleeps 5 ms (`ms_client_throttle_retry_time_interval`); one that succeeds reads its next message and asks again at once. A throttled message body stays in the kernel socket buffer, so a long wait closes the client's TCP window. The slot is held until the op is finished. | yes — the freeze |
| | worker backlog | One worker is one event loop for ~30 client connections plus cluster and heartbeat sockets. 3 workers per OSD (5 configured, never restarted), 50–70 % busy during the read run, so a frame often waits behind other connections. | the 30–100 µs on healthy OSDs |
| | `shard_lock` at enqueue (`OSD.cc:11413`) | Workers and the shard's two threads take the same lock. Cheap with a short queue, less so at 250. | not measured; osd.32 ran at ~250 |
| [B] enqueue → dequeue (`ShardedOpWQ::_process`, `OSD.cc:11075`: take `shard_lock`, ask dmclock for the next item, drop the lock, take the PG lock, then stamp the counter) | arrivals > two synchronous threads | The read blocks the shard thread in `store->read()` until the NVMe answers, so a shard serves at most `threads / process_latency` reads/s. | yes — the whole story; the other 14 threads mostly idle |
| | both threads pick the same PG | The second waits the full read time on `pg->lock()`. Lands in this counter, not in `op_r_process_latency`. | a few percent with 13 PGs on the shard |
| | mClock returns a time, not an item | The thread sleeps until that time (`OSD.cc:11159`). Only a limited client class causes it; the `balanced` profile sets the client limit to unlimited (`mClockScheduler.cc:341`). First suspect when [B] grows on an OSD that is *not* saturated. | no |
| | thread runs late | Day one: the victim was pinned to a NUMA node that ran every thread late (155 µs process time on a drive model that takes 142 µs elsewhere). | no (day two) |

#### 11.3.3 How [B] on one shard becomes [A] for everyone

The message throttle does not know about shards. In steady state its 256
slots are spread over the 8 shards in proportion to how long each shard
keeps an op. Slow one shard down, and the slots flow to it:

```
   256 slots, 8 shards            shard 5 backs up             throttle exhausted
   ─────────────────────          ─────────────────            ──────────────────
   sh0 ▮▮                         sh0 ▮                        sh0
   sh1 ▮▮                         sh1 ▮                        sh1
   sh2 ▮▮▮        each op         sh2 ▮        shard-5 ops     sh2      238 of 246
   sh3 ▮▮         holds a slot    sh3 ▮        hold slots for  sh3      slots are
   sh4 ▮▮         ~150 µs         sh4 ▮        ~20 ms          sh4      shard-5 ops;
   sh5 ▮▮                         sh5 ▮▮▮▮▮▮▮▮▮▮▮▮             sh5 ▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮▮
   sh6 ▮▮                         sh6 ▮                        sh6      7 idle shards,
   sh7 ▮▮                         sh7 ▮                        sh7      91 sockets unread
```

Once the slots are gone, every connection polls every 5 ms, with no
queue order. The losers are not shard-5 ops. They are the ops that would
have been fast: the 20 slowest ops on osd.32 were all for shards 1 and 2,
waited 1.5–2.2 s at the throttle, and completed in under a millisecond
once admitted.

```
   connection A  ──get_or_fail── fail ── sleep 5 ms ── fail ── sleep ── fail ── …  (2 s)
   connection B  ──get_or_fail── ok ─ read ─ ok ─ read ─ ok ─ read ─ ok ─ …        (hogs)
                                   ▲ a slot freed by a finishing shard-5 op is taken by
                                     whichever connection happens to ask next
```

From the clients' side it becomes a cycle:

```
  every session has ops parked at osd.32 (fixed iodepth)
    → cluster offered load falls → shard 5 drains
    → clients refill in a burst  → shard 5 backs up again → …
```

Duration: on day two the 20 retained waits spanned 38 s. On day one the
victim had at least 58 s of freeze in a 508 s span (a lower bound — only
20 ops are kept).

#### 11.3.4 Why this OSD, and why a different one the next day

Rank every OSD by the utilisation of its busiest shard:
`per-OSD IOPS × primary share ÷ (2 ÷ op_r_process_latency)`. This
reproduces the straggler list exactly:

| OSD | drive | primaries on busiest shard | process µs | utilisation | read latency µs | connections throttled |
|---|---|---|---|---|---|---|
| 32 | B | 13 / 43 | 142 | **0.87** | 8,338 | 90 |
| 42 | B | 11 / 44 | 157 | 0.80 | 2,365 | 0 |
| 44 | B | 11 / 43 | 151 | 0.79 | 411 | 0 |
| 25 | B | 11 / 41 | 143 | 0.78 | 233 | 0 |
| 11 | A | **14 / 44** | 107 | 0.69 | 180 | 0 |
| median | | | | 0.44 | | |

- osd.11 is the control: worse skew, faster drive, no problem. Neither
  skew nor drive model freezes an OSD alone; their product does.
- Day one: osd.32 had 7 of 43 primaries on its busiest shard (51 %) and
  was healthy. osd.38 — same host, same drive model, same NUMA node for
  the drive — had 11 of 40 (94 %) and froze.
- Marking osd.38 out and recreating the pool re-rolled the PG map and
  gave the worst shard to osd.32. The hot spot follows the map, not the
  hardware.

#### 11.3.5 What was ruled out

| suspect | evidence against it |
|---|---|
| **Network** | Every socket of every OSD, both days: `tcpi_retransmits`, `tcpi_backoff`, `tcpi_lost`, `tcpi_retrans` all 0; RTO at the 200 ms floor; at most 3 unacked segments. The victim's client sockets match its neighbours' except that they hold fewer replies in flight. The cluster network does lose packets under replication load (§15), but reads never touch it. |
| **The drive** | 119 µs device wait on the victim, the same as every other model-B OSD. The 8 ms is queueing in front of it. |
| **Hot PG or object, scrub, recovery** | The 238 queued ops covered all 13 PGs of the shard evenly; all PGs `active+clean`. |
| **NUMA on day two** | The victim ran on the node its drive attaches to. |
| **The clients** | 35 sessions in the queue, at most 16 ops each. A balanced read policy was configured, but in the wrong section (`osd`), so no client used it. Reads went to primaries only, as the shard math assumes. |

#### 11.3.6 Confirming each link on a live cluster

Everything above came from snapshots. Before changing anything, each link
of §12.3.1 can be watched live while fio runs, top down. The first link
that does not confirm is where the story must change. No configuration is
touched in this sequence.

```
Link 0  name the victim                  ops in flight / rank_osds.py
Link 1  is the client the bottleneck?    mpstat, top -H, ss on a fio host
Link 2  frozen or just slow?             THROTTLE_MESSAGE count; historic-op event split
Link 3  where did the 256 slots go?      in-flight by flag point and by shard
Link 4  why is that shard over capacity? primaries per shard; busy tp_osd_tp threads
Link 5  why is the read slow here?       model A vs B; raw fio on the NVMe, local vs remote node
Link 6  does the cluster follow it?      ceph -s IOPS vs throttled count
```

**Link 0 — find the slowest OSD (and node) first.** Every later step runs
*on the victim*, so name it first, with a ranking that does not assume the
freeze mechanism. The cheapest live ranking is ops in flight. By Little's
law this is latency × throughput, so it finds the slow OSD in one pass:

```bash
for i in $(ceph osd ls); do echo "$(ceph tell osd.$i dump_ops_in_flight 2>/dev/null | jq .num_ops) osd.$i"; done | sort -rn | head
```

A frozen OSD shows ~250; the others ~10.

The fuller version is `rank_osds.py` (in the collection repo). Input: two
`perf dump`s of every OSD 30 s apart, plus one in-flight and one messenger
snapshot. Output, per OSD, sorted: window read latency, process and device
wait, in-flight count, queued-by-shard, throttled connections, primary
skew, busiest-shard utilisation. Then medians per host and per (host, NUMA
node). On the 09-07 data the victim is the first row:

```
  osd host     pin  reads/s  op_r µs proc µs aio µs  infl  q shard throttled max/prim  util
   32 ceph6      0   39,230    8,338     142    119   246    5:238     90/94    13/43  0.84
   42 ceph4   none   39,799    2,365     157    126    26      4:5      0/95    11/44  0.78
   44 ceph4   none   39,394      411     151    125    12      3:1      0/96    11/43  0.76

cluster median op_r 129 µs; slowest osd.32 at 8,338 µs (65×), 246 in flight,
90/94 connections throttled, queue on shard 5:238
```

- The per-node table below it shows the slow node of each host: the pair
  of OSDs whose process time and kv_sync are late against the same drive
  model elsewhere (ceph1 n3, ceph2 n1, ceph3 n1 on both dates).
- Run offline on the 09-03 pair, it puts osd.38 first: 263 in flight, 239
  of 246 connections throttled.
- *No* OSD stands out → the shortfall is not a straggler; go to Link 1.
- Several OSDs share the top, with a full host or node behind them → it is
  the node; do Link 5 before Links 3–4.

**Link 1 — where is the IO?** The snapshots could not see the fio hosts. A
busy client would explain the 96 % outside the OSDs as well as a convoy.
On one fio host during the run:

```bash
mpstat -P ALL 5 2                                   # any core near 100 %?  high %soft?
top -H -b -n 1 -p $(pgrep -d, fio) | head -40       # fio threads, librbd msgr-worker / io_context threads
ss -tino dst 192.168.120.188 | grep -B1 -E "notsent|unacked" | head    # the sockets to the suspect OSD
```

| sign | meaning |
|---|---|
| `notsent` bytes growing and `snd_wnd:0` on the sockets to one OSD | the client has data the OSD refuses to read: parked, not busy |
| a core, or the librbd messenger threads, at 100 % | client-bound; the rest of the chain does not set the number, true or not |
| `objecter_requests` per job (needs a client admin socket) | shows the pile directly: one OSD with hundreds of ops, the others with fewer than ten |

**Link 2 — is the slow OSD frozen, or just slow?** Once a minute, from
any admin node (`ceph tell` reaches the admin-socket commands):

```bash
for i in $(ceph osd ls); do
  t=$(ceph tell osd.$i messenger dump client 2>/dev/null \
      | jq '[.messenger.connections[].async_connection.protocol.v2.state | select(.=="THROTTLE_MESSAGE")] | length')
  [ "${t:-0}" -gt 0 ] && echo "$(date +%T) osd.$i throttled_conns=$t"
done
```

- The OSD from Link 0 at 80–90, every other at 0 → the mechanism is
  confirmed.
- The slowest OSD never throttles → the message cap is not what makes it
  slow; Links 3–4 will show a shard queue or a late thread instead.

On the victim, split the slowest ops by event. The interval that holds the
time is the broken link:

```bash
ceph daemon osd.N dump_historic_ops | jq -r '.ops[] | .duration as $d | .type_data.events
   | map({(.event): .time}) | add
   | "\($d) hdr=\(.header_read) thr=\(.throttled) q=\(.queued_for_pg) pg=\(.reached_pg) done=\(.done)"' | sort -rn | head
```

```
header_read   → throttled    slot wait
queued_for_pg → reached_pg   shard queue
started       → done         the read
```

A `ss -tin` grep for `retrans` and `backoff:[1-9]` on the OSD host should
return 0; that closes the network in one line.

**Link 3 — where did the 256 slots go?** On the victim, during a freeze,
three commands back to back:

```bash
ceph daemon osd.N dump_ops_in_flight | jq '[.ops[].type_data.flag_point] | group_by(.) | map({(.[0]): length}) | add'
ceph daemon osd.N dump_ops_in_flight | jq -r '.ops[] | select(.type_data.flag_point=="queued for pg") | .description' \
   | sed -E 's/.* [0-9]+\.([0-9a-f]+) .*/\1/' | while read ps; do echo $((16#$ps % 8)); done | sort | uniq -c
ceph daemon osd.N perf dump | jq 'with_entries(select(.key|startswith("mclock-shard-queue"))) | map_values(.mclock_client_queue_len)'
```

Expected: nearly every slot is an op *queued* for a PG, all on one shard,
and the scheduler's per-shard counter agrees. The same dump excludes two
other causes:

| check | expected | the alternative it rules out |
|---|---|---|
| queued ops per PG | spread evenly over the shard's ~13 PGs | one PG holding everything: PG lock, hot object, scrub |
| age of queued ops | oldest under 1 s, median tens of ms: a queue draining at capacity | ages all growing: a stuck thread |

**Link 4 — why that shard is over capacity.**

```bash
ceph pg dump pgs -f json | jq -r --argjson o N '.pg_stats[] | select(.acting_primary==$o) | .pgid' \
   | awk -F. '{print strtonum("0x"$2) % 8}' | sort | uniq -c                                  # gawk
pidstat -t -p $(pgrep -f "ceph-osd.* osd\.N( |$)") 5 2 | awk '$NF ~ /tp_osd_tp/ && $(NF-2)+0 > 50'
```

- One shard with ~13 of ~43 primaries, and exactly two `tp_osd_tp`
  threads near 100 % with fourteen idle → the capacity limit.
- Two *idle* threads above a deep queue → the scheduler is sleeping on an
  mClock limit; suspect `osd_mclock_*`.
- Control: the model-A OSD with the worst skew (osd.11 on 09-07). The same
  commands should show no queue and no throttling. That proves skew alone
  is not enough.

**Link 5 — why the read is slow on this OSD.** Compare a model-A and a
model-B OSD on the same host from their live counters
(`op_r_process_latency`, `read_wait_aio_lat`). Then take Ceph out of the
picture:

```bash
N0=$(cat /sys/class/nvme/nvme0/device/numa_node)
numactl --cpunodebind=$N0 fio --name=b --filename=/dev/nvme0n1 --rw=randread --bs=4k --direct=1 \
   --iodepth=1 --runtime=15 --time_based --ioengine=libaio | grep -E "clat|IOPS"
numactl --cpunodebind=$(( (N0+2) % 4 )) fio ...        # same drive, remote node; then both on a model-A drive
```

- B slower than A from both nodes → the drive or its firmware.
- B equal to A locally, slower remotely → the path.
- Slow-NUMA-node pattern: `mpstat -P ALL` during the run and a
  before/during diff of `/proc/interrupts` show whether NIC or NVMe
  interrupts sit on that node's cores.

**Link 6 — the cluster runs at the victim's pace.** The victim's
per-shard ceiling predicts the cluster number:
`N_osd × 2/process_latency × primaries/primaries_on_worst_shard` = 2.19 M
on 09-07, against 1.92 M measured. Watch the two together to see the
cycle:

```bash
watch -n1 'ceph -s | grep -E "rd,|op/s"; ceph tell osd.N messenger dump client \
   | jq "[.messenger.connections[].async_connection.protocol.v2.state|select(.==\"THROTTLE_MESSAGE\")]|length"'
```

IOPS dip each time the throttled count jumps, and recover when it returns
to zero. That is the stop-and-go cycle, seen live end to end. Only then do
the changes in §12.4 have a number they are expected to move.

### 12.4 Proposed solution

#### 11.4.1 Mitigations, in the order they act

Both apply at runtime, no restart:

```bash
ceph config set osd osd_client_message_cap 4096                 # or 0: uncapped
ceph config set osd ms_client_throttle_retry_time_interval 1000
```

- **Cap 4096.** A queue on one shard can no longer block the other seven.
  With the cap far above any one shard's plausible backlog, a slow shard
  costs 1/8 of one OSD, not a whole OSD and every client.
- **Retry 1000.** Shorter starvation rounds while any throttling remains.
- Memory stays bounded by the byte throttle
  (`osd_client_message_size_cap`, 500 MB), which is unchanged.

Then lower the utilisation of the shard that backs up:

| change | effect |
|---|---|
| `osd_op_num_threads_per_shard_ssd = 4` (restart) | halves the utilisation of every shard on every OSD: 87 % → 44 % on the worst one |
| larger `pg_num` | flattens the per-shard primary skew, which is the variance of a small sample (43 primaries into 8 buckets) |
| restart the OSDs anyway | the messenger gets the 5 workers already in the config, which lowers [A] everywhere |

#### 11.4.2 What a code fix would look like

The configuration hides the amplifier; it does not remove it. Three
candidate changes, cheapest first:

1. **Make the throttle wait fair.** Keep `get_or_fail()` non-blocking for
   the worker, but queue failed connections. Hand a freed slot to the head
   of that queue, not to whichever poll lands first. Result: bounded
   worst-case wait, and no 5 ms polling storm (90 connections × 200
   wakeups/s on 3 workers during a freeze).
2. **Charge the cap per shard.** Admission is at the messenger, but the
   destination shard is known at `enqueue_op`. A per-shard budget (cap / 8,
   or a cap that counts only ops *queued*, not ops *running*) stops one
   shard's backlog from using the others' admission.
3. **Release the message throttle at enqueue.** Once the op is in the
   shard queue, that queue already bounds it. Holding the messenger slot
   until completion mixes admission control with queue depth. The byte
   throttle would still cap memory.

Any of the three turns "one shard at 87 % stalls the cluster" into "one
shard at 87 % has 20 ms latency".

#### 11.4.3 Validation

Not yet done on the cluster: none of the settings were applied between the
two collections. Plan for the next run, so the outcome is measured, not
argued:

| signal | today | expected after §12.4.1 |
|---|---|---|
| connections in `THROTTLE_MESSAGE` at any snapshot | 90 of 91 on the victim | 0 |
| `header_read → throttled` among the 20 slowest ops | 1.5–3.9 s | < 5 ms |
| `op_before_queue_op_lat` on the victim | 2.3 ms | < 100 µs |
| `mclock_client_queue_len` of the hot shard | 252 | < 50 with 4 threads |
| cluster read IOPS | 1.9–2.1 M | to be measured; the arithmetic says the 30 % gap is this |

Collect twice *inside* the fio run (about 2 min after start and 1 min
before the end). Then the counter window holds only the workload, and
`dump_historic_ops` covers 600 s of it.

### 12.5 Takeaways

- **An OSD-wide cap on top of per-shard queues is a stall amplifier.**
  Slots migrate to the slowest shard on their own. An exhausted cap first
  blocks the shards that were idle.
- **Non-blocking admission needs its own fairness.** `get_or_fail` plus a
  timer is fine as a back-off. As an arbitration mechanism it starves
  whoever is asleep when a slot frees. The ops that waited 2 s would have
  taken 150 µs.
- **Look for the product, not the factor.** Skew alone (osd.11) and a slow
  drive alone (nine other model-B OSDs) were both harmless. Ranking by
  busiest-shard utilisation found the victim on both days from the
  collection alone.
- **The hot spot is a property of the PG map.** Replacing or removing the
  "bad" OSD re-rolls the map and moves the freeze. Only more shard
  capacity or a flatter map removes it.
- **`op_before_dequeue_op_lat` includes the PG lock**, and both `before_*`
  counters count every op type. For read-only conclusions, use
  `op_r_latency − op_r_process_latency` for the wait, and the historic-ops
  event stamps for the split between throttle and queue.

## 13. PR #70627 — bfq, a proportional-share op scheduler, and whether the OSD wants a `none` scheduler too

[PR #70627](https://github.com/ceph/ceph/pull/70627) · RFC by Kyle Bader,
12 commits at `f8aca6598dd` on `wip-bfq-scheduler` (base main
`6e2ec3160ce`), opened 2026-07-28, last push 2026-09-11, now
`needs-rebase`; the benchmark harness was split out as
[PR #70798](https://github.com/ceph/ceph/pull/70798) (open) · affects:
the classic OSD op queue only (`osd_op_queue = bfq`), plus an OSDMap
`qos_groups` table (content-conditional encoding bump to v13, gated on
`require_osd_release >= umbrella`), a `qos_group` pool option and 15
`osd_bfq_*` options · Status: open, no inline review threads on GitHub; eight review items
(addressed to mheler, not visible as threads) were folded into the tip on
2026-09-11. Ceph references are permalinks at the PR tip; `main` references are
`dc7b747c37c4` (v21.3.0-4849); kernel references are
`/home/ming/git/linux` at `6b4b543fa187` (v7.3-16411). §13.6 is my own
investigation, not part of the PR.

### 13.1 The story in one view

Both existing schedulers lose client isolation as the busier workload
opens more sessions, and mclock also needs an IOPS estimate of the device
to compute its tags. The PR ports the idea of the kernel's BFQ elevator:
give every workload *stream* (block, object, file, recovery, ...) a byte
budget and arbitrate streams with weighted fair queueing over whatever the
OSD actually delivers. Shares follow weights, not session counts, and no
capacity number is needed.

```
  enqueue (shard_lock held)                 dequeue (shard_lock held)
  ─────────────────────────                 ─────────────────────────
#1 immediate class or prio >= 196  ──────►  strict band, highest prio first
   (peering, replies, enqueue_front)        (same as mclock; never waits)
#2 else classify by pool:
   qos_group option → app tag → other       ┌─ leaf in service?  ──────────────┐
   rbd→block  rgw→object|object_meta        │  yes: items left, budget left,   │
   cephfs→file|file_meta  recovery/best_eff │       < 125 ms  → keep serving   │
#3 push on the leaf's FIFO;                 │  else end_round(): back-shift F  │
   idle leaf → activate on its group tree   │       to served bytes, adapt the │
   S = max(V, old F), F = S + budget/w      │       next budget, leave tree if │
   idle group → activate on root tree       │       empty                      │
                                            └──────────────────────────────────┘
#4                                          root tree: eligible group (S ≤ V)
                                                       with min F
                                            group tree: eligible leaf with min F
                                            → begin_round(leaf, next_budget)
#5                                          pop front; charge scaled bytes to
                                            both trees' V; return the item
#6 all of #1–#5 run under the shard lock: 55–455 ns per op (§13.6.3)
```

1. **The strict band is untouched (#1).** Peering and anything at or
   above `osd_op_queue_cut_off` bypass the fair queue exactly as in
   mclock, so the new policy only ever reorders ops that were already
   competing for the device.
2. **Classification is by pool, not by session (#2).** The leaf of the
   hierarchy is the workload stream the pool belongs to (or an
   operator-defined qos group). Sessions of one stream share one leaf, so
   opening more sessions cannot buy more share. That is the single
   property wpq and mclock lack (§13.2).
3. **Arbitration is WF2Q+ over byte budgets (#3–#4).** A backlogged leaf
   gets a virtual start/finish tag from its budget and weight; the
   eligible entity with the smallest finish tag runs next; it keeps the
   shard until the budget is spent, the queue empties or 125 ms pass.
   Unused budget is given back by moving the finish tag to the bytes
   really served, so a stream that sends little is not penalised (§13.3).
4. **Cost (#5).** Service is charged at dequeue, in scaled bytes, into
   two virtual clocks. Nothing in the path needs a device capacity; the
   only calibration-like knobs are a byte floor and an optional seek
   term. The per-op cost of the scheduler itself is measured in §13.6.3.
5. **The price of exclusivity.** While a leaf is in service, a small op
   on another leaf waits up to `max_budget / bandwidth` per competing
   stream. The PR sizes the default budget by medium (1 MiB flash,
   8 MiB rotational) to keep that bound in the low milliseconds (§13.3.4).
6. **The `none` question (#6, §13.6).** The kernel's `none` elevator is viable
   because fairness lives in a separate layer (rq_qos). The classic OSD
   has no such split for mclock, the scheduler costs 0.05–0.45 µs per op
   against ops that take ~150 µs to service, and the queue carries
   control traffic. A `none` for Ceph is a benchmark baseline, not a
   production scheduler.

Map: §13.2 proves #2 against the current code, §13.3 and §13.4 carry
#3–#5 with the PR's own source, §13.5 lists the PR's evidence and its
limits, §13.6 is the `none` investigation, §13.7 the takeaways.

### 13.2 Motivation: two gaps in wpq and mclock

**Gap 1 — no isolation between workloads.** Both current schedulers pick
an entity that scales with the number of sessions, not with the workload:

| Scheduler | Fair-queue entity | Where it is set | Effect of a 16-session aggressor on a 1-session victim |
|---|---|---|---|
| wpq | the op's *owner* (client session) | [`ClassedOpQueueScheduler::enqueue`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/scheduler/OpScheduler.h#L98) keys the queue on `item.get_owner()`; [`WeightedPriorityQueue::dequeue`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/common/WeightedPriorityQueue.h#L330) round-robins owners within a priority | victim gets 1/17 |
| mclock | the *scheduler class* only | [`mClockScheduler::get_scheduler_id`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/scheduler/mClockScheduler.h#L105) always builds `client_profile_id_t()`, so every client op of the OSD is one dmclock client | victim gets 1/17, FIFO inside the class |
| bfq (PR) | the *stream* of the op's pool | [`BfqScheduler::classify`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L316) | victim keeps its weight ratio |

Neither existing scheduler has a dial that says "protect RBD from RGW".

**Gap 2 — mclock is denominated in absolute IOPS.** Reservation and limit
tags need a capacity number, so the OSD runs a bench at boot
([`OSD::maybe_override_max_osd_capacity_for_qos`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/OSD.cc#L10328))
or trusts `osd_mclock_max_capacity_iops_{hdd,ssd}`. A wrong number
misdrives every tag. The PR's own vstart run shows the failure mode on
NVMe: mclock's aggregate throughput sat 2–3× below wpq and bfq in every
cell (§13.5), which is the limit tags throttling an OSD that could do
more. bfq is purely proportional: it divides what arrives, so there is
nothing to estimate.

### 13.3 Design

#### 13.3.1 Hierarchy and weights

Two levels of B-WF2Q+ (the WF2Q+ variant BFQ uses), weights in the
cgroups-v2 `io.bfq.weight` convention (1..1000, default 100, runtime
adjustable):

```
root
├── client group                      osd_bfq_client_group_weight       100
│   ├── block        rbd pools        osd_bfq_client_block_weight       100
│   ├── object       rgw data         osd_bfq_client_object_weight      100
│   ├── object_meta  rgw omap         osd_bfq_client_object_meta_weight 100
│   ├── file         cephfs data      osd_bfq_client_file_weight        100
│   ├── file_meta    cephfs metadata  osd_bfq_client_file_meta_weight   100
│   ├── other        untagged         osd_bfq_client_other_weight       100
│   └── <qos groups> from the OSDMap  ceph osd qos-group set NAME weight=W
└── background group                  osd_bfq_background_group_weight    25
    ├── recovery     SchedulerClass::background_recovery              100
    └── best_effort  scrub, snaptrim, pg delete                        50
```

With both groups backlogged, background gets 25/125 = 20 % of the shard's
service. Inside a group only the backlogged leaves share; an idle leaf
takes nothing and banks nothing.

The leaf of a client op is resolved from the pool at every OSDMap the
shard consumes, through a new default-no-op hook
[`OpScheduler::update_from_osdmap`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/OpScheduler.h#L71)
called from
[`OSDShard::consume_map`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/OSD.cc#L10751)
under the shard lock. The chain in
[`update_from_osdmap`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L454)
and
[`classify_pool_metadata`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L352):

```
pool.opts[qos_group] names a defined group  → that group's leaf
application tag rbd                          → block
application tag rgw    + traffic-class=metadata → object_meta, else object
application tag cephfs + traffic-class=metadata or the mon's "metadata"
                         key                 → file_meta, else file
two different tags, or none                  → other
```

Autoscaler hints (`bulk`, `pg_autoscale_bias`) are deliberately not
consulted: they are sizing hints, absent on pre-created pools, not policy.

#### 13.3.2 WF2Q+ in one picture

Each tree keeps a virtual time `V` and, per entity, a start tag `S`, a
finish tag `F`, a weight `w` and the service `allotted` for the current
round. All quantities are scaled bytes.

```
activate(e, budget, w)   S = max(V, F_old)      F = S + budget / w
                         (F_old is the finish memory: an entity that was
                          idle cannot bank service it did not ask for)

select()                 among active entities with S <= V (eligible)
                         pick the smallest F; if none is eligible,
                         V = max(V, min S) and pick again

charge(served)           V += served / total_active_weight

expire(e, served, next)  F = S + served / w          ← back-shift
                         backlogged: S = F, F = S + next / w, stay on tree
                         empty:      leave the tree; if the tree is now
                                     idle, V and all tags reset to 0
```

Source:
[`BfqServiceTree::activate`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L78),
[`charge`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L92),
[`expire`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L99),
[`select`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L132).
The kernel keeps augmented rb-trees because a cgroup hierarchy may hold
thousands of entities; here a tree holds at most a handful of leaves, so
`select()` is a linear scan.

The round, in
[`dequeue_fair`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L649)
and
[`end_round`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L533):

| Round ends because | Next budget | Tree update |
|---|---|---|
| budget exhausted while still backlogged | `min(max_budget, 2 × budget)` | re-tag with the new budget |
| queue emptied | `clamp(served, min_budget, max_budget)` | leave the group tree; group leaves the root tree if it has no other active leaf |
| 125 ms (`osd_bfq_budget_timeout`) elapsed | `clamp(served, ...)` | re-tag |

Expiry is lazy: it is evaluated on the next fair dequeue. Only
[`update_qos_groups`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L399)
closes a drained round eagerly, so a slot can be recycled while the fair
queue is idle.

#### 13.3.3 What is charged, and when

[`calc_scaled_cost`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L300):

```
default:               cost = max(item bytes, osd_bfq_min_cost = 64 KiB)
either constant set:   cost = osd_bfq_cost_per_op + osd_bfq_cost_per_seek + bytes
                       (cost_per_seek is charged on rotational media only,
                        refresh_config() zeroes it on flash)
```

Both constants default to 0, so the default stays calibration-free; the
two-constant model is opt-in and meant to be set from fio numbers, not a
boot-time bench. Service is charged at **dequeue** (dispatch to a shard
worker), the same accounting mclock uses. The kernel charges at
completion and knows the device is exclusively occupied; the OSD does
not. Two consequences the PR states openly: fairness is over dispatched
bytes, and with `osd_op_num_threads_per_shard > 1` budget exclusivity is
*selection* exclusivity, not device occupancy. Once dispatched, ops of
every scheduler FIFO through the shared BlueStore window, which caps the
isolation any op scheduler can express.

#### 13.3.4 The latency bound of budget exclusivity

```
max wait for an op on an idle stream ≈ max_budget / device bandwidth, per competing stream
                                          + budget timeout as the backstop (125 ms)

osd_bfq_max_budget = 0 (auto):  1 MiB on flash   (~0.3 ms at 3 GB/s)
                                8 MiB on rotational (~53 ms at 150 MB/s, kernel default)
```

Rotation between streams costs nothing on flash, so a small budget buys
latency for free there; on rust a longer exclusive round preserves
sequentiality. The data/metadata split of §13.3.1 is the second
mitigation: a metadata stream's budget self-tunes down to its tiny-op
demand, so an MDS journal flush or a bucket listing gets its own short
rounds instead of queueing inside a bulk stream. The kernel's answer to
the same trade-off, weight raising for latency-sensitive queues, is
deliberately left out, as is device idling: an emptied stream expires at
once, and `dequeue()` never returns a future time.

#### 13.3.5 Cross-cutting changes

| Change | Where | Why |
|---|---|---|
| `op_queue_type_uses_qos_cost()` replaces eight literal `osd_op_queue == "mclock_scheduler"` compares and three `op_queue_type_t::mClockScheduler` enum compares | [`osd_types.cc`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/osd_types.cc#L7759); callers in `OSD.cc`, `PrimaryLogPG.cc`, `PeeringState.h`, `osd_types.cc`, `ECMsgTypes.cc` | byte-denominated recovery costs and the recovery-priority-to-class encoding now apply to both QoS schedulers; wpq keeps its legacy values |
| scrub cost check inverted to *mclock-only* | `pg_scrubber.cc` | only mclock derives a per-IO cost from a capacity model; wpq and bfq use `osd_scrub_cost`, and bfq never reaches the `get_cost_per_io()` abort |
| `OpScheduler::update_from_osdmap()` hook | `OpScheduler.h`, `OSDShard::consume_map` | pool-property classification without a classifier injected through `make_scheduler` |
| `qos_groups` table in the OSDMap, `ceph osd qos-group set / get / ls / rm`, pool option `qos_group` | `OSDMap.{h,cc}`, `OSDMonitor.cc`, `MonCommands.h` | tenant-level isolation: one command reweights every OSD; removal is refused while a pool references the group |
| `debug_random` excludes bfq | `OSD.cc` | experimental status |

No behaviour change for wpq or mclock; `unittest_mclock_scheduler` still
passes per the PR.

### 13.4 Implementation notes from reading the tip

Points a reviewer should hold in mind; none is a bug I could prove.

- **Group-level allotment is a placeholder.** When a group goes from idle
  to active, [`activate_stream`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L507)
  puts it on the root tree with `max_budget` as its allotment whatever the
  leaf's own budget is; `end_round` back-shifts the group's `F` to the
  bytes really served, so the error lasts one round. Correct, but a
  reader looking for "the group's budget" will not find one.
- **Budget floors.** `min_budget = max(1, fixed_cost or min_cost,
  max_budget / 32)` in [`refresh_config`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L213).
  With the flash default (1 MiB budget, 64 KiB cost floor) a round of
  4 KiB ops is at most 16 ops, so streams rotate often; cheap on flash,
  but it means the "budget" of a small-op stream is really an op count.
- **Per-epoch pool map rebuild.** `update_from_osdmap()` rebuilds the
  pool → leaf map for the whole map, per shard, under the shard lock, on
  every epoch. O(pools) each time; the author lists change detection as a
  follow-up. On a cluster with thousands of pools and a busy map this is
  the one place the PR adds work to a hot lock.
- **Lazy expiry.** A leaf in service with an empty queue keeps its tree
  entity active until the next fair dequeue. Harmless for scheduling
  (nothing else is backlogged, or the next dequeue expires it first), and
  `update_qos_groups` handles the only case where it matters.
- **Config refresh is lazy too.** `handle_conf_change` only sets a flag;
  the new weights are folded in on the next enqueue/dequeue under the
  shard lock, and an active entity keeps its weight until it is re-tagged.
- **Classification asserts.** `classify()` asserts that anything not
  recovery/best-effort is `SchedulerClass::client`; `immediate` never
  reaches it because `enqueue` routes it to the strict band first.
- **Tests.** 25 `TEST`s in `TestBfqScheduler.cc` (service-tree
  eligibility, back-shift, V jump, budget rotation, oversized item
  overrun, timeout expiry, runtime weight change, pool classification,
  qos group retention/recycling), `TestOSDMap.QosGroups`, a dencoder
  round-trip of `qos_group_t`, a cephtool workunit for the mon commands,
  and the isolation bounds test which skips unless
  `CEPH_TEST_SCHEDULER_ISOLATION` is set (it paces in wall time).

### 13.5 The PR's evidence, and its limits

All numbers below are the author's; I did not rerun them (the harness is
in the unmerged PR #70798 and paces dequeues in wall time, so it is a
multi-minute run per cell).

**In-process microbenchmark**, identical synthetic workloads through all
three schedulers against a simulated 100 MB/s device, mclock calibrated
to that rate. Backlogged rbd-pool victim vs rgw-pool aggressor:

| Aggressor sessions | wpq victim share | mclock victim share | bfq victim share |
|---|---|---|---|
| 1 | 50.0 % | 50.3 % | 49.7 % |
| 4 | 20.0 % | 20.1 % | 49.7 % |
| 16 | 5.9 % | 6.7 % | **49.7 %** |

A paced victim (20 % of the device) under an 8-session aggressor: bfq
delivers the offered rate at p99 83 ms (bounded by budget rotation);
mclock at p99 419 ms (FIFO behind the aggressor backlog); wpq caps the
victim below its offered rate.

**Single-OSD vstart**, real `rados bench` clients,
`bluestore_throttle_bytes = 4M` so that contention reaches the op queue
at all:

| Cell | wpq | mclock | bfq |
|---|---|---|---|
| victim QD64 vs 16 aggressor sessions, victim MB/s / avg latency | 45.4 / 87.9 ms | 261.3 / 15.3 ms | **272.5 / 14.7 ms** |
| QD1 probe vs 8 saturating sessions, victim avg/max latency | 6.3 / 17.8 ms | 14.7 / 57.1 ms | **4.0 / 13.4 ms** |
| same, aggregate aggressor MB/s | 632 | 281 | **952** |

Limits the author states and that matter for reading these numbers:

- the tier-1 device model is a token bucket with no seek penalty, which
  is exactly where a budget-by-bytes scheduler looks better than it
  deserves; real HDD runs are requested;
- on fast devices contention never reaches the op queue unless
  `bluestore_throttle_bytes` is constrained, and the victim needs enough
  queue depth not to self-cap below its share;
- mclock's 2–3× lower aggregate in the vstart cells is its capacity
  estimate throttling the OSD, which is the design point bfq avoids, but
  it also means the vstart comparison is partly a comparison against a
  misconfigured mclock.

### 13.6 Thinking aloud: should the OSD get a `none` scheduler like the block layer?

The block layer ships `none`: no elevator at all. On a multi-queue device
it is the default. The question is whether the same move makes sense for
the OSD op queue. Short answer: as a benchmark baseline yes, as a
production scheduler for the classic OSD no; the reasons the kernel has
for `none` do not transfer, and the numbers below say what it would buy.

#### 13.6.1 What `none` is in the kernel, and why it is viable there

```
elevator_set_default()                              block/elevator.c:729
   single hw queue or shared tags  → mq-deadline
   else                            → none (no elevator)        :752-753

blk_mq_submit_bio()                                 block/blk-mq.c:3105
   RQF_USE_SCHED or hctx busy     → blk_mq_insert_request()                :3215-3219
   else                           → blk_mq_try_issue_directly()  (straight to ->queue_rq)

blk_mq_insert_request()                             block/blk-mq.c:2606
   q->elevator                     → elevator->ops.insert_requests()  :2653
   none                            → list_add_tail(ctx->rq_lists)     :2659-2661
```

Three facts make `none` reasonable in the kernel:

| Fact | Consequence |
|---|---|
| **Fairness and throttling live outside the elevator.** `rq_qos` (`block/blk-rq-qos.h`) chains `wbt`, `iolatency` and `iocost` in front of the elevator, and `blk-throttle` hooks even earlier, in `submit_bio` (`block/blk-core.c:927`); `iocost` implements weight-proportional sharing with no elevator at all (`block/blk-iocost.c`). | removing the elevator removes ordering heuristics, not QoS |
| **The hardware has many queues and does its own arbitration.** A per-CPU software queue feeding a hardware queue has no cross-CPU lock; an elevator adds one. | `none` removes a serialisation point at millions of IOPS |
| **The elevator only sees data requests.** Flush and passthrough bypass it (`blk_mq_request_bypass_insert`, `:2623`, `:2646`). | no control traffic can starve behind data when the elevator is gone |

#### 13.6.2 What the OSD op queue is, compared to that

```
OSD::ShardedOpWQ::_enqueue()  OSD.cc:11493   OSD::ShardedOpWQ::_process()  OSD.cc:11156
  shard = hash(pg) % num_shards                 shard_lock.lock()
  shard_lock { scheduler->enqueue }             work_item = scheduler->dequeue()    :11219
    :11509-11511                                mclock may answer "not before t"    :11231
  notify a shard worker                         shard_lock.unlock(); run the item

one scheduler instance per shard  OSD.cc:11115  (8 shards × 2 threads on SSD, 1 × 5 HDD)
strict band for prio >= osd_op_queue_cut_off (196 = CEPH_MSG_PRIO_HIGH, msgr.h:227) and
for SchedulerClass::immediate: peering events, replies, requeues
enqueue_front(): requeue after a map change   OSD.cc:10878, PG::requeue_op PG.cc:1239
```

Mapping the kernel's three facts onto this:

| Kernel fact | Classic OSD today |
|---|---|
| QoS outside the elevator | **Split by scheduler.** With wpq, QoS is the throttles outside the queue: `osd_recovery_max_active` / `osd_max_backfills` (concurrency), the recovery/snaptrim/delete/scrub sleeps (rate), `bluestore_throttle_bytes` (store back-pressure), `osd_client_message_cap` (admission, §12). With mclock the scheduler *is* the QoS layer: it zeroes every sleep ([`maybe_override_sleep_options_for_qos`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/OSD.cc#L10515)) and takes over the recovery limits ([`maybe_override_options_for_qos`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/OSD.cc#L10425)). bfq sits on the wpq side: it keeps the sleeps and limits. |
| many hardware queues, no cross-queue lock | **Already true.** The scheduler is per shard and runs under that shard's lock, contended by the shard's workers (2 on SSD, 5 on HDD by default) and by every enqueuer (messenger workers, finishers). There is no OSD-wide scheduler lock to remove. |
| elevator sees data only | **False.** Peering events, replies and requeues go through the same `OpScheduler` and are kept ahead of data only by the strict band. A `none` that drops the band would put peering behind a client backlog; the band must stay. |

So the kernel's structural argument is absent on two counts out of three,
and the third says what a Ceph `none` has to keep. What remains is the
cost argument: how much CPU does the scheduler burn per op?

#### 13.6.3 Measurement: per-op cost of wpq, mclock and a `none` prototype

[`sched_overhead_bench.cc`]({{ site.baseurl }}/code/ceph/sched_overhead_bench.cc)
drives one `OpSchedulerItem` at a time through `enqueue()` + `dequeue()`
of a real scheduler instance from `make_scheduler()`, single thread, no
device model; the `none` prototype inside it is a strict band plus one
FIFO, 45 lines. mclock's capacity is set to 10⁸ IOPS so its limit tags
never park the loop (the `futures` column stays 0). Built with
[`sched_overhead_build.sh`]({{ site.baseurl }}/code/ceph/sched_overhead_build.sh)
against the RelWithDebInfo archives of a ceph build (it reuses the
`ceph-osd` link line, no CMake change); results in
[`sched_overhead_results.txt`]({{ site.baseurl }}/code/ceph/sched_overhead_results.txt).
Run on c28 (KVM guest, Core Ultra 9 285H, pinned to one vCPU), tree
`b6c6b62037e2` (merge-base with main `d78578929f9d`, 2026-09-03, i.e.
mclock without the requeued-band change of `cf5e5db41db`); 10⁶ pairs
per cell, median of 5; a first run with 3×10⁵ pairs (also in the results
file) agrees within 30 ns on every cell.

| Cell (queue depth, sessions, class mix) | none | wpq | mclock |
|---|---|---|---|
| depth 1, 1 session, client only | 55 ns | 85 ns | 328 ns |
| depth 1, 16 sessions, client only | 56 ns | 88 ns | 330 ns |
| depth 64, 16 sessions, client only | 59 ns | 70 ns | 326 ns |
| depth 64, 16 sessions, 20 % recovery class | 57 ns | 443 ns | 345 ns |
| depth 512, 16 sessions, 20 % recovery class | 61 ns | 455 ns | 335 ns |

Reading the table:

- **wpq is within 30 ns of a FIFO** while only one priority is live, and
  jumps to ~450 ns as soon as a second priority band exists (its
  per-priority token round-robin).
- **mclock costs a flat ~330 ns**: two dmclock heap operations, a clock
  read and the perf-counter updates per op, independent of depth and of
  session count.
- **Against the op itself** these are noise. §12 measured ~150 µs of
  service time for a client read on the §12 cluster; 0.33 µs is 0.2 % of it.
  At 100 k IOPS per OSD, mclock spends 33 ms of CPU per second on
  scheduling, spread over 16 shard threads: 0.2 % of each.
- **Lock hold time** is the only other place the cost shows: the
  scheduler runs under the shard lock that enqueuers and the shard's
  workers share. It is still a per-shard lock, and 0.33 µs of hold time
  per op is small next to the slot bookkeeping done under the same lock.
- **These are floors.** Mock items are tiny and the queues stay in cache;
  real items at depth 512 cost more, not less, which only strengthens the
  case for `none` as a baseline rather than a scheduler.

The kernel's `none` was worth having at millions of IOPS per core through
a single scheduler lock. Neither condition holds here, and the saving on
offer is 30 ns against wpq with one priority band live, ~390 ns against
wpq with two, and ~270 ns against mclock.

#### 13.6.4 When `none` would still be the right choice

- **As the baseline in the scheduler benchmark.** PR #70798's harness
  compares wpq, mclock and bfq with each other; none of them is "no
  policy". A FIFO cell is what tells a reader what each scheduler *buys*
  on a workload (share, latency bound, recovery pacing) rather than how
  the three differ. This is exactly the role `none` plays in block layer
  benchmarking, and it costs 45 lines in the harness, not an
  `osd_op_queue` value.
- **When the queue is empty anyway.** The PR author had to constrain
  `bluestore_throttle_bytes` to 4 MiB on NVMe to make contention reach
  the op queue at all. With an empty queue every scheduler is a
  pass-through and only its per-op cost is visible, which §13.6.3 bounds.
  That is an argument for not worrying about the scheduler on flash, not
  for adding one.
- **When the policy itself does harm.** The vstart numbers in §13.5 show
  mclock's capacity estimate costing 2–3× aggregate throughput. The
  remedy already exists and is called `wpq`: no capacity model, no limit
  tags, no future-time answers, and per-session fairness for free. A
  `none` would avoid the same harm while giving up that fairness.
- **Crimson.** A per-core reactor with no shard lock, targeting an order
  of magnitude more IOPS per core, is where the kernel's cost argument
  starts to apply. Crimson has its own `make_scheduler()` with wpq and
  mclock (`src/crimson/osd/scheduler/scheduler.cc`); a `none` there is a
  separate discussion.

#### 13.6.5 If someone adds it anyway: the shape

```
class NoneScheduler final : public OpScheduler {
  std::map<unsigned, std::deque<OpSchedulerItem>, std::greater<>> strict;
                                            // immediate class, prio >= cutoff
  std::deque<OpSchedulerItem> fifo;         // everything else
  enqueue:       band(item) ? strict[p].push_back : fifo.push_back
  enqueue_front: band(item) ? strict[p].push_front : fifo.push_front  // real head
  dequeue:       strict first (highest band, FIFO inside), else fifo.front
};
```

It must keep: the strict band (peering), honest `enqueue_front` (requeue
after a map change), the wpq cost conventions (`op_queue_type_uses_qos_cost()`
false, so recovery messages keep their legacy priorities and the sleeps
and `osd_recovery_max_active` stay in force), and `empty()`/`dequeue()`
never returning a future time. It must be excluded from `debug_random`
and from any suite that asserts recovery/client ratios. A per-session
fairness regression against wpq is the behaviour change a release note
would have to carry.

**Verdict.** Add the FIFO baseline to the benchmark harness; do not add
`osd_op_queue = none` to the classic OSD. The structural reason the
kernel can run without an elevator, fairness in a separate layer, is the
thing the OSD lacks, and bfq's own "completion-based charging" follow-up
points the same way: charging at completion is an `rq_qos` idea, not an
elevator one. If the OSD ever grows that layer, `none` becomes the
natural default for flash, as it is in the kernel.

### 13.7 Takeaways

- **Isolation needs the right entity.** wpq keys on the session and
  mclock on the class, so both dilute a victim as 1/(sessions+1). Keying
  on the pool's stream is what makes the share independent of session
  count; everything else in bfq is arithmetic.
- **Proportional share removes the capacity estimate, and with it the
  absolute guarantees.** bfq cannot reserve "500 IOPS for recovery"; it
  can only promise a ratio of whatever arrives. mclock's limit tags are
  what throttled it 2–3× in the PR's vstart cells; the price of not having
  them is that recovery pacing goes back to sleeps and `max_active`.
- **Budget exclusivity is a latency bound you choose by medium.**
  `max_budget / bandwidth` per competing stream: 1 MiB on flash, 8 MiB
  on rust, and a separate metadata stream so tiny ops never sit behind a
  bulk round.
- **Charging at dequeue gives selection fairness, not device fairness.**
  With two threads per shard and a shared BlueStore window after
  dispatch, no op scheduler can express more than that; the honest fix is
  completion-based charging, which is a different layer.
- **The kernel's `none` works because QoS lives in `rq_qos`.** Ceph has
  no such split: with mclock the scheduler is the QoS layer, with wpq the
  throttles are. A Ceph `none` would save 30–390 ns per op against ops
  that cost ~150 µs, and must keep the strict band anyway. Measure it as
  a benchmark baseline; do not ship it.
- **Measure scheduler cost in the scheduler's own terms.** One instance,
  one thread, enqueue+dequeue pairs, real `make_scheduler()`: 20 minutes
  of harness gives numbers that end a design argument.

#### Code references

| Symbol | Role |
|---|---|
| [`BfqScheduler::enqueue`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L585) | strict band vs classify + leaf FIFO + activate |
| [`BfqScheduler::dequeue`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L630) / [`dequeue_fair`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L649) | strict band first; round expiry; two-level select; charge |
| [`BfqScheduler::end_round`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L533) | budget feedback and back-shift on both trees |
| [`BfqServiceTree`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.h#L152) | WF2Q+ over a small fixed entity set, linear scan |
| [`classify_pool_metadata`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L352) | application tag → stream, traffic-class → data/metadata |
| [`update_qos_groups`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/scheduler/BfqScheduler.cc#L396) | OSDMap qos groups → extra client leaves, slot recycling |
| [`OSDShard::consume_map`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/OSD.cc#L10751) | calls `update_from_osdmap()` under the shard lock |
| [`op_queue_type_uses_qos_cost`](https://github.com/ceph/ceph/blob/f8aca6598dde6a885a4e10beaf29965f7bf90816/src/osd/osd_types.cc#L7759) | the predicate that replaced eleven mclock-only compares |
| [`mClockScheduler::get_scheduler_id`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/scheduler/mClockScheduler.h#L105) (main) | why all client ops are one dmclock client |
| [`ClassedOpQueueScheduler::enqueue`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/scheduler/OpScheduler.h#L98) (main) | why wpq fairness is per session |
| [`OSD::ShardedOpWQ::_process`](https://github.com/ceph/ceph/blob/dc7b747c37c466b46bfd90bd7b940b8cdf3c8478/src/osd/OSD.cc#L11156) (main) | the dequeue under the shard lock, the future-time wait |
| `block/elevator.c:729`, `block/blk-mq.c:2606`, `block/blk-iocost.c` (kernel) | `none` default rule, no-elevator insert path, QoS without an elevator |

## 14. PriorityCache — memory granted at the last priority is taken from the pool but credited to no cache

Found while reviewing [PR #73018](https://github.com/ceph/ceph/pull/73018)
(tracker [#82021](https://tracker.ceph.com/issues/82021)), not from a bug
report · affects Quincy v17.1.0 and later: the overwriting line is from
`75ed3b09cad` "common/PriorityCache: Implement a Cache Manager" (2019) but
was harmless until `56351838337` "common/PriorityCache: Implement Cache Age
Binning" (2020-10-13, first in v17.1.0) made BlueStore and RocksDB ask at
`LAST` · component: the memory autotuner in `src/common/PriorityCache.cc`,
used by OSD, mon and rbd-mirror · fix: one hunk, `set_cache_bytes` →
`add_cache_bytes` with a zero guard · status: tracker
[#82836](https://tracker.ceph.com/issues/82836) filed 2026-11-05 with the
fix and the unit test attached; fix
[PR #73570](https://github.com/ceph/ceph/pull/73570) (one hunk, A/B-verified
on a 4-OSD vstart; the unit test is kept out of the PR and lives in the
patch linked in §14.4) · code base: ceph/ceph main
`c2158f46763` (v21.3.0-4869); every `file:line` below refers to it.

### 14.1 The story in one view

At the last priority the autotuner first grants each cache what it asked
for, then overwrites that grant with the ratio split. The memory has left
the pool, but no cache may use it. On an OSD with millions of onodes, 12 to
18 % of the pool goes to nobody.

```
      pool (mem_avail)                         meta cache, bytes[LAST]
      ------------------------------------     ------------------------------
 #1   PRI1..PRI6 (age bins, 0..720 s), per round:
      add_cache_bytes(pri, grant),
      mem_avail -= grant                       bins hold what is < 12 min old
 #2   LAST loop: meta asks 391 MiB for its
      content older than 12 min; 88 MiB left
      round 0: 26 MiB  -> mem_avail 62         bytes[LAST] += 26
      round 1: 62 MiB  -> mem_avail 0          bytes[LAST] += 62   -> 88
 #3   ratio split of what is left (0):
      set_cache_bytes(LAST, 0 * 0.30)          bytes[LAST]  = 0    <- erased
      mem_avail stays 0: 88 MiB charged to
      the pool, owned by none
 #4   commit = get_chunk(sum of bytes[]):      meta holds 545 MiB, is committed
      the OSD maps 1546 of its 2048 MiB        368, trims onodes it was granted
 #5   fix: add_cache_bytes(LAST, share)        bytes[LAST] = 88 + share
```

1. **Normal path (#1).** Each round adds the grant to the cache's bytes
   for that priority and takes it from the pool. BlueStore asks by age, and
   at `LAST` for everything older than its last bin.
2. **Where it breaks (#2–#3).** At `LAST` the loop adds the grants, then
   the ratio split *sets* the `LAST` bytes to the share. The grant is
   erased; the pool was already charged.
3. **Cost (#4).** The commit is the sum of the bytes, so the onode cache
   is trimmed to a size without its old content: 368 instead of 792 MiB,
   371k instead of 510k onodes, 93 instead of 99 % hits, and the OSD stays
   200 to 500 MiB under its target.
4. **The gap.** Nothing checks pool = reserve + Σ commits, and the Manager
   had no unit test. A small onode cache passes for a ratio choice.
5. **Fix (#5).** Add the share on top of the grant. Skip a zero share,
   because rbd-mirror's cache asserts on a priority it did not ask at.

§14.2 shows the log of #2–#3 and the dump arithmetic of #4; §14.3 the
code; §14.4 the fix and why it is safe; §14.5 the A/B run and the unit
test that fails on the parent.

### 14.2 Report

**How it was found.** PR #73018 v5 moved part of the data cache's request
to `LAST`. On the tracker's hot-set test it then committed *less* than
stock (584 vs 688 MiB), which a sound tuner cannot do.

**The log.** c28, osd.1, `debug_prioritycache = 10`, one balance at
2026-11-05T06:22:48Z:

```
balance_priority(LAST):                              meta asked 391 MiB, 88 MiB left
  loop  round 0: wanted 410122013 fair_share 26435441 mem_avail 88118138 -> add
        round 1: wanted 383686891 fair_share 61682697 mem_avail 61682697 -> add
  split:         set_cache_bytes(LAST, 0 * 0.30 = 0)         <- the 88 MiB are gone
```

**The dump.** The pool minus the four grants should equal the reserve the
tuner holds back on purpose: `get_chunk(1, cache_bytes) * 4` = 4 × 72 =
288 MiB at a 1484 MiB pool (`get_chunk()` is usage + 64 MiB, rounded up to
an 8 MiB unit). Anything above that is this bug:

```sh
ceph daemon osd.N perf dump | jq '."bluestore-pricache".cache_bytes,
  ([."bluestore-pricache:data", ."bluestore-pricache:meta", ."bluestore-pricache:kv",
    ."bluestore-pricache:kv_onode"] | map(.committed_bytes - .reserved_bytes) | add)'
```

4-OSD vstart on NVMe, `osd_memory_target` 2 GiB, `osd_memory_base`
256 MiB, meta and kv ratios 0.30, 2 M small objects plus a 4 GiB RBD image
under 4K random reads, last dump of a 6-minute steady state (MiB):

| OSD | pool | granted | lost | meta used − its age bins | onodes | onode hit |
|---|---|---|---|---|---|---|
| osd.0 | 1484 | 966 | 230 | 460 − 230 = 230 | 312k | 90 % |
| osd.1 | 1484 | 924 | 272 | 545 − 272 = 273 | 371k | 93 % |
| osd.2 | 1484 | 1024 | 171 | 344 − 172 = 172 | 231k | 97 % |
| osd.3 | 1484 | 992 | 204 | 409 − 204 = 205 | 276k | 92 % |

"lost" is `cache_bytes − granted − 288`. The next column is the onode
cache's `LAST` request, `_get_used_bytes() − Σbins` (from the
`_resize_shards` log and the dump). The two match to the MiB on every OSD,
and no other cache asks at `LAST` (data, kv, kv_onode log `wanted: 0`). On
the hot-set test of #82021 (300 onodes per OSD) the loss is 9 to 15 MiB,
under 1 % of the pool, which is why the bug hides on small or young stores.

**Reproducer.** Any stock OSD: load enough small objects that the onode
cache holds more than 12 minutes of content (2 M 4 KiB objects at a 2 GiB
target did it), read from it for 15 minutes, run the `jq` line.

### 14.3 Analysis

```
OSD maps 1546 of 2048 MiB; onode cache 371k onodes at 93 % hits
 why?  meta holds 545 MiB, committed 368: the bins hold 272, it asks 273 at LAST,
       and 272 is what the pool lost; pri11_bytes shows only the 24 MiB ratio
       share                                               [perf dump, tuner log]
 why?  balance_priority(LAST) runs the request loop (add_cache_bytes, :374/:381),
       then the ratio split set_cache_bytes(LAST, fair_share) (:403) replaces the
       loop's bytes; *mem_avail was already reduced (:390)                  [code]
 why?  the split was written when nobody asked at LAST: in 75ed3b09cad BlueStore
       asked all at PRI1, RocksDB at PRI0/PRI1. 56351838337 (age binning, v17.1.0)
       made both ask at LAST for used - sum(bins) (BlueStore.h:1172-1175) and left
       the split as it was                                 [git blame, git show]
 why unseen?  pool - sum(commits) is not a counter; no Manager unit test
```

**Why the RocksDB block cache shrinks too (288 → 184 MiB).** It is not
squeezed: its request was granted in full in both runs and its usage never
reached capacity. Two things changed:

| kv (RocksDB block cache) | stock | fixed |
|---|---|---|
| PRI0 floor | 64 | 64 |
| asked by age = bytes in use | 130 | 49 |
| ratio share of the unspent remainder | 24 | 0 |
| committed (grants + 64 MiB chunk headroom, rounded) | 288 | 184 |
| RocksDB lookups in the window | 74k | 16k |

The larger onode cache stops most onode misses before RocksDB, so a fifth
of the lookups reach it. The 24 MiB share is gone because meta now keeps
what it asked for at `LAST`.

**Code references** (ceph/ceph `c2158f46763`):

| Symbol | Role in this bug |
|---|---|
| [`Manager::balance()`](https://github.com/ceph/ceph/blob/c2158f46763/src/common/PriorityCache.cc#L275-L296) | holds back `get_chunk(1, tuned_mem) * caches` (:281), then calls `balance_priority()` for PRI0..LAST (:292-:296) |
| [`Manager::balance_priority()`](https://github.com/ceph/ceph/blob/c2158f46763/src/common/PriorityCache.cc#L332-L407) | the request loop (:348-:390) and, at LAST, the ratio split that overwrites it (:398-:406) |
| [`get_chunk()`](https://github.com/ceph/ceph/blob/c2158f46763/src/common/PriorityCache.cc#L33-L67) | usage + 64 MiB rounded up to a unit of pool/256 (8 MiB here); sets the reserve and every cache's commit |
| [`MempoolCache::request_cache_bytes()`](https://github.com/ceph/ceph/blob/c2158f46763/src/os/bluestore/BlueStore.h#L1162-L1190) | BlueStore's onode and buffer caches ask at LAST for `used − sum(bins)` (:1172-:1175) |
| [rbd-mirror `PriCache::add_cache_bytes()`](https://github.com/ceph/ceph/blob/c2158f46763/src/tools/rbd_mirror/Mirror.cc#L214-L216) | asserts on any priority it did not ask at; its ratio is 0 (:139), so the fix must skip a zero share |

### 14.4 Proposed solution

One hunk in `balance_priority()`: the loop's grants stay and the ratio
share is added on top. Patch with the unit test:
[`pricache-last-credit.patch`]({{ site.baseurl }}/code/ceph/pricache-last-credit.patch).

```diff
     if (pri == Priority::LAST) {
       uint64_t total_assigned = 0;
       for (auto it = caches.begin(); it != caches.end(); it++) {
         double ratio = it->second->get_cache_ratio();
         int64_t fair_share = static_cast<int64_t>(*mem_avail * ratio);
-        it->second->set_cache_bytes(Priority::LAST, fair_share);
-        total_assigned += fair_share;
+        if (fair_share > 0) {
+          it->second->add_cache_bytes(Priority::LAST, fair_share);
+          total_assigned += fair_share;
+        }
       }
       *mem_avail -= total_assigned;
```

**Why it is safe.** The ratios never applied to requested memory; they
split what nobody asked for, and that split is unchanged.

| Case | Before | After |
|---|---|---|
| nothing asked at LAST (mon, hot-set OSD) | `LAST` = share | `LAST` = 0 + share, byte-identical |
| a cache asked at LAST and was served | grant erased | grant kept, share on top |
| several asked more than is left | loop splits the remainder by ratio, then erased | kept; the ratios still govern only the unrequested remainder |
| ratio-0 cache with strict asserts (rbd-mirror) | `set_cache_bytes(LAST, 0)` has a `bytes == 0` escape | `add_cache_bytes()` has none, so the zero guard skips the call |

**Alternatives rejected.** Stop BlueStore asking at `LAST`: drops the old
content on purpose and fixes the symptom in the wrong layer. Make every
`PriCache` implementation tolerate the overwrite: four copies of a fix for
one line.

**Side effect to state in the PR.** The OSD now uses its target (osd.1:
1546 → 1745 MiB mapped of 2048), and a cache that asks a lot at `LAST`
leaves a smaller remainder for the ratios to split. PR #73018 asks for the
data cache's surplus at `LAST` and depends on this fix to be credited.

### 14.5 Validation

**A/B, same load, only this hunk changed.** The 4-OSD vstart of §14.2 (MiB):

| OSD | lost, stock → fixed | meta committed / used | onodes | onode hit | mapped of 2048 |
|---|---|---|---|---|---|
| osd.0 | 230 → 0 | 320 / 460 → 744 / 835 | 312k → 569k | 90 → 98 % | 1531 → 1945 |
| osd.1 | 272 → 0 | 368 / 545 → 792 / 748 | 371k → 510k | 93 → 99 % | 1546 → 1745 |
| osd.2 | 171 → 0 | 344 / 344 → 592 / 407 | 231k → 275k | 97 → 98 % | 1165 → 1151 |
| osd.3 | 204 → 0 | 312 / 409 → 760 / 689 | 276k → 468k | 92 → 98 % | 1446 → 1713 |

"used" is the onode cache's mempool (`meta_used` in the `_resize_shards`
log). On stock it sits above the commit on three OSDs: the trimmer chases
a commit that leaves out content it does not age out. That is observed,
not explained here. With the fix the cache keeps 30 to 80 % more onodes.
The hot-set test of #82021 is unchanged (105k IOPS on both), as expected
from a 1 % loss there.

**Unit test.** `unittest_prioritycache` drives the real `Manager::balance()`
with fake caches at a 1484 MiB pool and 0.36 / 0.30 / 0.30 / 0.04 ratios;
every test also asserts pool − reserve = Σ grants:

| Test | Parent | Fixed |
|---|---|---|
| `pool_is_handed_out_in_full` (nothing asked at LAST; shares exact) | OK | OK |
| `request_at_last_is_credited` (meta asks 300 MiB at LAST) | FAILED: LAST 194657587, expected 509230387 | OK |
| `requests_at_last_share_by_ratio` (two caches over-ask at LAST) | FAILED | OK |
| `zero_ratio_cache_sees_no_grant_at_last` (rbd-mirror's shape) | OK | OK |

### 14.6 Takeaways

- **Assert the accounting identity.** Pool = reserve + Σ commits is one
  line in a test and would have caught this in 2020.
- **`set` after `add` on the same bucket is a smell.** Two writers in one
  pass must compose; here the second silently undid the first.
- **A commit is a grant, not demand.** Judge a cache by committed next to
  used. The RocksDB block cache looked squeezed and was not.
- **A target the daemon never reaches is a bug, not a safety margin.**
- **An impossible result in a dependent change points at the base.** PR
  #73018 v5 committed less than stock; following that found this.

# Part III — Messenger and the cluster network

## 15. OSDs that froze for minutes — TCP retransmits, PG read leases, and where they meet

Found in a field diagnostics collection, not a bug report · affects any
cluster whose cluster network drops packets · component OSD
(PeeringState / AsyncMessenger) plus the fabric under it · fix: none
upstream — configuration and topology · Status: chain measured end to
end; fabric-vs-host localisation still open

### The story in one view

A packet-loss burst on the cluster network silenced one OSD-to-OSD
socket for longer than the PG read lease. The PG went laggy, its parked
ops filled the OSD's client throttle, and the whole OSD froze for
minutes. The heartbeats never noticed.

```
      clients              primary OSD                    cluster network              peer OSD
      -------              -----------                    ---------------              --------
 #1   4 MiB writefull ---> do_op_impl()
                           check_laggy(): lease valid
                           repops, lease ---------------> shared cluster ------------> repops, lease
                           lease acks <------------------ messenger sockets <--------- lease acks
 #2                                                       ~0.5% loss; one OSD pair in
                                                          RTO backoff, both directions
                           repops, lease -------X-------> osd.16 -> osd.28:
                                                          nothing sent for 24.3 s
 #3                        lease (16 s) expires
                           -> PG LAGGY; every op parked
                              on waiting_for_readable
 #4   ~125 ops in flight   500 MiB throttle full
      OSD stops reading    -> OSD frozen 1.5-16 min,
      every client socket     then all ops release at once
 #5                        heartbeats ------------------> own sockets, --------------> peer alive
                                                          never in backoff
                           -> no mark-down, no slow-ping warning
 #6   fix: osd_heartbeat_grace 20 -> 40: lease 0.8 x 40 = 32 s > 24.3 s silence
```

1. **A primary serves ops only while it holds a PG read lease.** The
   lease is the minimum across the acting set, so the slowest replica
   sets it. Lease messages ride the shared cluster messenger.
   `check_laggy()` tests the lease on every op, writes included.
2. **The cluster network loses packets.** ~0.5% loss: 598,550
   retransmits per TB, against 51 on the public network. Both directions
   of one OSD pair (osd.16 ↔ osd.28) sat in RTO backoff; osd.16 → osd.28
   sent nothing for 24.3 s. The
   lease is 0.8 × 20 = 16 s.
3. **The lease expires and the PG goes `LAGGY`.** Every op on that PG is
   parked on `waiting_for_readable`.
4. **One laggy PG freezes the whole OSD.** 4 MiB ops against a 500 MiB
   client throttle leave ~125 ops in flight. Parked on one PG, they fill
   the throttle, and the OSD stops reading any client socket. Stalls last
   1.5–16 minutes. A lease stall ends all at once.
5. **Heartbeats should have caught it.** They did not: they use their
   own sockets, send tiny messages, and never enter backoff. No OSD was
   marked down. No slow-ping warning fired. `ceph health detail` showed
   only cosmetic warnings.
6. **The fix is configuration.** Double `osd_heartbeat_grace`, keep the
   lease ratio at 0.8: the lease becomes 32 s and outlives the silence.
   Loss continues. Where the loss happens — the fabric or the host — is
   still open.

```
#1-#4  the stall        §15.1 report -> §15.2.1-§15.2.3
#5     the blind spot   §15.2.4
#6     the fix          §15.3.1-§15.3.2;  loss location still open: §15.2.5, §15.3.3-§15.3.4
```

### 15.1 Report

#### 12.1.1 The observation

The cluster: 4 ARM64 nodes (2 sockets × 64 cores/node, 100 GbE), 32
NVMe OSDs, 3× replication. Load: an RBD benchmark, 18 GiB/s of 4 MiB
`writefull`. Health looked almost clean. It was not.

Every figure in this section comes from the collection, **except** three
environment facts from outside it: the core count, the link speed, and
that both VLANs share one bond. A standard Ceph collection has no usable
CPU or interface detail: `orch host ls --detail` reports CPU as `N/A` and
the NIC column as a bare count. This matters in §15.2.5. The ~40
bluestore/kv/finisher threads in §15.2.5 are also an estimate.

`ceph health detail` reported three warnings, all cosmetic: a failed
prometheus placement, four dead node-exporters, one old crash. The real
fault was not latched at collection time. It showed only in the history:

```
SLOW_OPS   first 10:05   last 17:11   count 26   active Yes
```

`ceph pg dump` had 2 of 1025 PGs in `active+clean+laggy`. Individual
OSDs froze solid for **1.5 to 16 minutes**, one or two at a time. The
stalls moved across all four hosts every few minutes.

#### 12.1.2 Reproducing it

No live cluster is needed. Every figure comes from a `ceph_diagnostics`
collection captured with `--tcp-info` (the collector passes it by
default):

```bash
cds ceph healthcheck history ls                 # the SLOW_OPS health detail misses
cds ceph pg dump | grep laggy                   # PGs whose read lease has expired
cds historic_ops group-by-event-intervals -s    # where op time actually goes
cds historic_ops show -s -T -d osd.N            # per-op event timelines
```

The TCP side is one `getsockopt` per connection. The collector stores it
as `osd_info-osd.N-messenger_dump_<msgr>`. A short script summarises it
per network: retransmits normalised by bytes moved, plus any socket
currently in RTO backoff:

```bash
./ceph-net-retrans.py <collection-dir> --pairs --backoff
```

### 15.2 Analysis

#### 12.2.1 Root cause, top to bottom

All the time is lost in queueing above the object store.
`cds historic_ops group-by-event-intervals -s` shows it. It aggregates
every daemon's op tracker by pipeline stage, and it is the most useful
command here:

```
AVG_DURATION  TOTAL_DURATION  COUNT  INTERVAL
     247.783       14619.170     59  waiting for readable -> reached_pg
      88.622       36512.229    412  header_read -> throttled
      37.485       25002.702    667  sub_op_commit_rec -> sub_op_commit_rec
```

Every layer below the PG was fast:

| Counter | Value |
|---|---|
| `txc_commit_lat` | 1.1–1.9 ms |
| `kv_sync_lat` | 0.13–0.44 ms |
| device commit | 2–4 ms |
| `op_w_prepare_latency` | 0.9 ms |
| client-visible `op_w_latency` | **20–275 ms** |

#### 12.2.2 What "waiting for readable" means

Two op-tracker marks bracket the stall:

```
OSD::dequeue_op()                 mark "reached_pg"   (shard worker pulls op off the scheduler)
  do_op_impl()
    PrimaryLogPG::check_laggy()   lease expired?
      mark_delayed()              mark "waiting for readable"
                                  op parked on PG's waiting_for_readable list;
                                  worker thread moves on
  ... lease valid again: release path re-queues the op
OSD::dequeue_op()                 mark "reached_pg"   (second time)
```

"Readable" is the Octopus-era **PG read lease**, not object I/O. A
primary may serve only while it can prove it is still primary. Its lease
is the minimum across the acting set:

```c
/* PeeringState::recalc_readable_until() */
ceph::signedspan min = readable_until_ub_sent;
for (unsigned i = 0; i < acting.size(); ++i)
    if (acting_readable_until_ub[i] < min) min = acting_readable_until_ub[i];
readable_until = min;          /* the slowest replica sets the lease */
```

`do_op_impl()` calls `check_laggy()` for **every** op, just before the
caps check — writes included, despite the name. One slow replica revokes
the lease for the whole PG.

The amplification turns a lease blip into an outage:

```
4 MiB objects, osd_client_message_size_cap = 500 MiB
  -> only ~125 client ops fit in flight        observed: 124, 126, 123
  -> all parked on one laggy PG
  -> throttle full: OSD stops reading ANY client message off its sockets
  -> lease back: all parked ops release at once
```

The all-at-once release separates a lease stall from normal congestion:

| OSD | Stall | Ops (of 20 tracked) with `waiting for readable` | Release spread |
|---|---|---|---|
| osd.28 | 15m42s | 11 | all 20 done within **1.09 s** — lease stall |
| osd.5 | 9m42s | 1 | 6.7 s — mostly throttle backlog |

#### 12.2.3 The socket that killed the lease

The collector captures per-connection `getsockopt(SOL_TCP, TCP_INFO)`
via `ceph daemon <d> messenger dump <msgr> --tcp-info` (field reference:
[the TCP_INFO section of the network post]({% post_url 2026-05-09-network-diagnostics %})).
Per network:

| Network | Conns | Total retrans | Bytes moved | Retrans / TB |
|---|---|---|---|---|
| cluster | 764 | 166,361,880 | 277.9 TB | **598,550** |
| public | 2,006 | 7,084 | 138.9 TB | 51 |
| same-host (lo) | 65 | 0 | — | — |

Same hosts, same 21-hour window, same workload: an 11,700× difference.
Exactly two sockets in the whole cluster were in RTO backoff. They are
the two directions between the acting pair of both laggy PGs:

```
osd.16 -> osd.28    retransmits=11  backoff=6  rto=13.056s
                    unacked=471     last_data_sent=24,256 ms
osd.28 -> osd.16    retransmits=3   backoff=3  rto=1.632s
                    unacked=1       last_ack_recv=10,820 ms
```

Nothing left that socket for **24.3 seconds**. The read lease is
`osd_pool_default_read_lease_ratio` × `osd_heartbeat_grace` = 0.8 × 20 =
**16 seconds**. So lease renewal could not get through, `readable_until`
expired, and the PG went `LAGGY`.

Two numbers tie this together. MTU is 9000 and `snd_mss` is 8948 on
both VLANs:

- 598,550 retrans/TB at that MSS is a loss rate of **~0.5%**.
- `unacked=471` is almost exactly one 4 MiB message
  (4 MiB / 8948 = 469). The stalled socket held a single outstanding repop.

**`retransmits` > `backoff` is a separate signal.** In
`tcp_retransmit_timer()` the kernel bumps `icsk_retransmits` on the RTO
path, but skips the `icsk_backoff` bump when the retry is dropped
locally. Shown for v6.18; the 6.6 kernel these hosts run has an
open-coded `icsk->icsk_retransmits++` with the same behaviour:

```
tcp_update_rto_stats()        icsk_retransmits++
if (tcp_retransmit_skb() > 0)          /* NET_XMIT_DROP */
        /* "Retransmission failed because of local congestion" */
        goto out                       /* skips the backoff bump */
```

11 against 6 means ~5 retries never left the host. So at least one
sender was also dropping locally. Limits of this evidence:

- Both counters are instantaneous and reset on an ACK of new data. This
  is one snapshot of one socket.
- The 166 M cumulative retransmits say nothing about fabric vs. local.

#### 12.2.4 Why every built-in check stayed silent

Heartbeats and leases take different paths inside the OSD:

```
MSG_OSD_PING       -> heartbeat_dispatch() -> handle_osd_ping()
                      dedicated messengers, own sockets, handled inline,
                      no PG lock, tiny packets -> never enters backoff

MSG_OSD_PG_LEASE   -> enqueue_peering_evt() -> op scheduler -> PG lock
                      shared cluster messenger, over the backed-off sockets
```

Heartbeats are not loss-free: the heartbeat messengers took ~8,800
retransmits between them. But each has a dedicated socket, sends one
small message per ping, and has 20 s of grace. So they never lose
enough in a row to enter backoff. Healthy heartbeats prove the *wire* is
up. They say nothing about whether leases arrive. **Every built-in
network health check is blind to this failure mode:**

| Check | Result |
|---|---|
| OSD map | unchanged for 21 hours — no OSD marked down in the window |
| `OSD_SLOW_PING_TIME_*` | never fired |
| `dump_osd_network` | zero peers above its 1 s threshold, on all 32 OSDs |

`dump_osd_network` averages over at most 15 minutes (`OSD.cc` compares
the 1/5/15-minute means). So its window did contain stalls, and it still
saw nothing.

Over the whole tracked span:

- **26 of 32 OSDs** recorded slow ops.
- More than a dozen stall episodes lasted over 100 s.
- The longest single op took **15m42s**.
- The episode count is 35 to 85, depending on how ops are grouped into
  episodes. Treat it as a range; the per-op durations are the hard numbers.

One more measured item: `tcpi_options` shows `sack, timestamps, wscale`
on all 4,391 connections, and `ecn` on none. A switch cannot ECN-mark a
packet that was not ECT-marked. So under congestion it can only drop —
which is what the retransmit counters record. Linux defaults to
`net.ipv4.tcp_ecn=2` ("accept if asked, never ask"), so two default
hosts never negotiate ECN.

#### 12.2.5 What the evidence cannot separate

A sender's `tcp_info` records that a segment was lost, never *where*. A
switch buffer, a NIC receive ring and the receiver's socket queue all
leave the same signature. The VLAN split removes one of three candidates:

```
                         load-independent     switch buffer        host-side drain
                         shared fault         exhaustion (incast)  (softirq starvation)
                         (bad optic, dead
                         switch queue)
11,700x VLAN split       ruled out            not ruled out        not ruled out
```

**Why the VLAN split rules out only the first.** Both VLANs are believed
to share the bond, so a load-independent fault would hit both. But the
two VLANs do not carry comparable load:

- per socket: cluster moves 364 GB, public 69 GB;
- cluster traffic is synchronous fan-out: each client write emits two
  4 MiB messages at once.

Switch-buffer loss grows strongly superlinearly with per-flow burst
rate. So incast alone can explain the loss.

**Why host-side drain is the leading host-side candidate** (alongside
incast, not instead of it) — the thread budget:

| Per node | Threads | Source |
|---|---|---|
| OSD op threads | 128 | 8 shards × 2, × 8 OSDs |
| messenger workers | **24** | `ms_async_op_threads=3` — all TCP rides these |
| bluestore / kv / finishers | ~40 | kv_sync, kv_finalize, aio |
| **total vs 128 cores** | **~192** | **1.5× oversubscribed** |

Those 24 workers carry 155 Gbps of cluster traffic alone: 6.4 Gbps
each, and every byte is also `crc32c`'d (`ms_crc_data=true`). With
public ingress it is nearer 8 Gbps per worker.

Which host-side mechanism:

- **Not a full socket receive queue.** That gives a zero window, i.e.
  flow control, not loss. The zero-window branch of
  `tcp_retransmit_timer()` never bumps `icsk_retransmits`, so this
  socket's `retransmits=11` proves the window was open and the segments
  were really lost.
- **Softirq starvation remains:** NIC ring overflow, `softnet` backlog
  drops, or the qdisc. The four commands in §15.3.4 probe these.

NUMA auto-affinity is not in effect. `osd_numa_auto_affinity` is `true` but
inert: the metadata lists `network_numa_unknown_ifaces`. Ceph never
resolved the interface (a bond defeats its `/sys/class/net` walk), so
`osd_numa_node` stays `-1`.

### 15.3 Proposed solution

#### 12.3.1 The fix

The outage came from loss lasting longer than a 16-second lease, not
from loss itself. So make the lease longer — but not by raising
`osd_pool_default_read_lease_ratio`. Upstream is explicit:

> This should be <= 1.0 so that the read lease will have expired by the
> time we decide to mark a peer OSD down.
> — `src/common/options/global.yaml.in`

With a ratio above 1.0, a dead OSD's lease outlives the decision to mark
it down. That is the exact hazard leases exist to prevent. Widen the
grace instead, and leave the ratio alone:

```bash
ceph config set global osd_heartbeat_grace 40          # lease 0.8 x 40 = 32s
ceph config set global mon_warn_on_slow_ping_time 1000  # pin, see 12.3.2
```

A 32-second lease survives a 24.3-second silent socket. Loss continues
and costs throughput, but the OSD does not freeze.

#### 12.3.2 Why it is safe

- **The lease invariant holds.** The ratio stays 0.8, so the lease still
  expires before the mark-down decision, as upstream requires.
- **The cost is bounded.** A really dead peer takes 40 s instead of 20 s
  to be declared down.
- **The second command closes a hidden coupling.** `osd_heartbeat_grace`
  is also the base of the slow-ping warning: the threshold is
  `mon_warn_on_slow_ping_ratio` (0.05) × grace = the 1000 ms that
  `dump_osd_network` reports. Doubling the grace silently doubles that
  threshold to 2 s, making the check §15.2.4 showed blind even blinder.
  A non-zero `mon_warn_on_slow_ping_time` overrides the ratio and pins
  the threshold.
- **Both settings go in `global`, not `osd`.** Upstream requires the
  grace to be readable by the mon as well as the OSDs, and `OSDMonitor`
  does read it.

#### 12.3.3 Cutting the load instead

Topology can cut offered load and CPU pressure. It cannot make an
oversubscribed fabric stop dropping. At ~0.5% loss the cluster is just
past the cliff, not far past it, so extra headroom may be enough.

**Cut bytes on the cluster network.** Per-node cluster egress at 18 GiB/s
of client writes:

| Scheme | Cluster egress | Raw used | Note |
|---|---|---|---|
| replication size=3 | 77.3 Gbps | 3.0× | current |
| replication size=2 | 38.7 Gbps | 2.0× | −50% network |
| EC 2+2 | 58.0 Gbps | 2.0× | −25% network, 2 MiB chunks |

`writefull` is the ideal EC case: full-object overwrite, no
read-modify-write. But the failure-domain count is a hard wall:

```
EC 4+2 needs 6 domains -> impossible on 4 hosts
EC 3+2 needs 5         -> impossible
EC 2+2 needs 4         -> exactly fits
```

EC caveats:

- RBD on an EC data pool needs `allow_ec_overwrites`.
- With 4 hosts, EC 2+2 uses every failure domain. With one host down the
  pool is degraded and has nowhere to recover into until the host returns.
- EC halves the per-*message* size (may help incast), but raises fan-out
  from 2 peers to 3. Whether incast improves depends on per-port
  buffering: plausible, not shown.
- EC costs CPU — the resource already suspected.

**EC is a bet on the fabric hypothesis; cutting CRC and op shards is a
bet on the host one.** They pull against each other, so run §15.2.5's
localisation first.

**A test pool that takes the fabric out of the path.** A CRUSH rule that
puts all three replicas on the *same host* moves replication onto
loopback. Two conditions decide whether the test means anything:

- The pool must carry comparable per-OSD load. A quiet pool will not
  reproduce a load-driven failure.
- Three co-located replicas triple that host's NVMe and CPU load. So
  "stalls persist" does not cleanly point at CPU; it may be the new I/O
  load.

Read a *negative* result (stalls vanish) as strong, and a positive one
as inconclusive. The existing loopback sockets prove nothing here: the
CRUSH rule is `chooseleaf firstn 0 type host`, so replicas are never
co-resident and those sockets carry no replication traffic.

#### 12.3.4 Validation

The fix is not validated on this cluster. As the Status line says,
nothing here separates a fabric drop from a host-side drop, and the two
need different work. Localise first, on a node **while** `SLOW_OPS` is
firing:

```bash
nstat -az | grep -iE 'TCPRcvQDrop|PruneCalled|RcvPruned|TCPBacklogDrop'
awk '{print NR-1, $2, $3}' /proc/net/softnet_stat   # dropped, time_squeeze
ethtool -S <if> | grep -iE 'rx_no_buffer|rx_missed|rx_fifo|tx_dropped'
tc -s qdisc show dev <bond>
```

| Host counters | Switch discards | Verdict |
|---|---|---|
| clean | high | the fabric — §15.3.3's ranking applies |
| high | clean | drops never left the node — no switch work will help |

Then confirm rather than assume:

- re-run `ceph-net-retrans.py --backoff` and watch the per-TB
  retransmit rate;
- re-check `healthcheck history ls` for `SLOW_OPS`.

The §15.3.1 lease change should stop the freezes while loss continues.
So the two signals move independently: retransmits flat while
`SLOW_OPS` goes quiet is the expected outcome, not a contradiction.

#### 12.3.5 Takeaways

- **`ceph health detail` reported three cosmetic warnings and missed a
  cluster freezing for minutes.** The real signal was in
  `healthcheck history ls` — active, 26 occurrences — and in two PGs
  with a `laggy` flag that nothing else surfaced.
- **Healthy heartbeats do not mean a healthy path.** Heartbeats run on
  dedicated sockets with no PG lock and never entered backoff. So no OSD
  was marked down and no ping-time warning fired, while the sockets
  carrying leases were silent for 24 seconds. "No OSD flapped, so the
  network is fine" reasons from the wrong evidence.
- **One laggy PG takes an entire OSD offline for clients.** 4 MiB
  objects against a 500 MiB throttle means ~125 ops in flight. Parked on
  one PG, they pin the throttle and the OSD stops reading its sockets.
  The blast radius is throttle ÷ object size, not the PG.
- **`tcp_info` localises loss to a connection, never to a hop.** Switch,
  NIC ring and socket queue look the same from the sender. A second VLAN
  on the same wire narrows it for free — but only if both carry
  comparable per-socket load, which here they did not.
- **`retransmits > backoff` is a host-side drop detector**, and plain
  `ss -i` prints it. With enough samples it separates "the fabric
  dropped it" from "we never got it out of the box", with no switch
  access at all.

## 16. Tracker #80404 / PR #71663 — dead cluster sockets, parked ops, and the laggy latch that never lets go

Found live in a `ceph_diagnostics` collection
(`ceph-collect_20260909_140230`, captured mid-incident) and reported
upstream from an independent cluster:
[Issue 80404](https://tracker.ceph.com/issues/80404) ·
[PR #71663](https://github.com/ceph/ceph/pull/71663) by Dan van der
Ster · collection cluster: 48 OSDs, tentacle 20.2.2, 6 hosts × 8
NVMe, 3× replication, 4 MiB RBD writes · component OSD
(PeeringState / PrimaryLogPG) plus the fabric under the cluster
network — the §15 disease with the §12 amplifier · fix: PR #71663
upstream (reviewed below against main `5e757b85eaa`: correct),
configuration and fabric work on the cluster · Status: PR under
review; fabric localisation (§15.3.4) still to run on the hosts

**The story in one view.** One issue, seen from two sides. The
collection shows the wedge *while it happens*: replication sockets
are dead in TCP backoff, ops park behind them, and health says almost
nothing. The tracker shows what can happen *after* the network
recovers: the PG has latched `PG_STATE_LAGGY`, and on one code path
nothing ever clears it. The PG stays wedged until someone restarts an
OSD.

```
     cluster network (TCP)       primary OSD / PG              what health shows
     ---------------------       ----------------              -----------------
 #1  sub-op to replica  ------>
     <------  commit ack         (normal: ack in ~10 ms)
 #2  broad loss on the VLAN;
     3 socket pairs, all on
     ceph4, in RTO backoff  --X  acks stop, both directions
 #3                              ops park: "waiting for sub ops"
                                 1 GiB client throttle full
                                 -> OSD stops reading ALL      397 MiB/s wr,
                                    client sockets             786 slow ops
 #4  heartbeats fine (own        osd_heartbeat_grace = 600:    active+clean,
     sockets): no mark-down      lease 480 s, no laggy flag    ping warn only >30 s
 #5                              (16 s lease, tracker cluster)
                                 lease expires -> LAGGY latched
 ---------------------------------- network heals ----------------------------
 #6                              one RenewLease event was lost
                                 -> nothing re-arms renewal
                                 -> LAGGY stays forever
 #7                              PR #71663: while LAGGY, a
                                 CheckReadable watchdog
                                 restarts the renewal chain
```

1. **Normal path.** The primary commits a write locally, sends a
   sub-op to each replica over the cluster network, and waits for
   every commit ack.
2. **Where it breaks.** The cluster VLAN drops packets broadly. Three
   inter-host connections, all with one end on ceph4, fall into deep
   TCP retransmit (RTO) backoff at the same time. Acks stop in both
   directions of each pair.
3. **Cost.** Six primaries park ops at `waiting for sub ops`. Four of
   them fill the 1 GiB client throttle (255 × 4 MiB). Those OSDs stop
   reading every client socket, and cluster write throughput
   collapses.
4. **What should have caught it — and why it did not.** Mark-down,
   the laggy flag and the slow-ping warning. Heartbeats use their own
   healthy sockets, and `osd_heartbeat_grace = 600` pushed all three
   out: 10 minutes to mark-down, a 480 s lease, a 30 s ping
   threshold. Health shows `active+clean`.
5. **Next stage, with a default 16 s lease.** `readable_until`
   expires and the first client op latches `PG_STATE_LAGGY`.
6. **The gap.** Only a lease-ack can clear the latch, and lease
   renewal is a timer chain that only re-arms itself. Lose one
   `RenewLease` event and the chain is dead. The OSD is never marked
   down, so no interval change clears the flag either.
7. **The fix.** PR #71663 adds a per-PG watchdog that runs only while
   the PG is laggy and restarts a provably dead renewal chain. On the
   cluster: localise the fault on ceph4, undo the grace tuning, stop
   inflating the client throttle.

```
#1–#4  the live wedge        §16.1 report → §16.2.1–§16.2.3
#5–#6  the latch             §16.2.4
#7     the fix               §16.2.5 (PR review) → §16.3.1 upstream, §16.3.2 cluster
```

### 16.1 Report

#### 14.1.1 The observation

`ceph -s` during a 4 MiB write benchmark: every PG `active+clean`,
48/48 OSDs up, and

```
health: HEALTH_WARN
        ...
        34 slow ops, oldest one blocked for 50 sec,
        daemons [osd.27,osd.32,osd.35,osd.41,osd.43,osd.46] have slow ops.
io:
        client: 408 B/s rd, 397 MiB/s wr, 99 op/s wr
```

- 397 MiB/s from 48 NVMe OSDs is a small fraction of what the same
  benchmark did before.
- Seconds later, `ceph health detail` showed **786 slow ops, oldest
  55 s**. The wedge grew while the collector walked the cluster.
- The same six OSDs appear in every sample.
- It is not the first time. `healthcheck history ls`: `SLOW_OPS` seen
  68 times since 08-27 and active at capture; `OSD_DOWN` 32 times, the
  last one three minutes before the capture (`ceph -s` shows
  `48 up (since 3m)`). Someone or something keeps restarting OSDs to
  clear it.

The tracker cluster shows the next stage. Tentacle, 4 MiB writes at
~24 GB/s. Four OSDs stopped making progress with every client op
parked, and stayed that way after the load dropped. Raising
`osd_client_message_size_cap` only made the wedge bigger: 124 stuck
ops at 500M, 255 at 1024M. Only restarting the OSDs recovered them.

#### 14.1.2 Reproducing it

From the collection, no live cluster needed:

```bash
cds ceph -s ; cds ceph health detail            # the six OSDs
cds ceph healthcheck history ls                 # 68 x SLOW_OPS, 32 x OSD_DOWN
ops_in_flight summary                           # §16.2.1 - flag points per OSD
./ceph-net-retrans.py <dir> --pairs --backoff   # §16.2.2 - the smoking gun
cds ceph config dump | grep -E 'grace|message_size_cap|objecter'
```

The upstream bug reproduces deterministically. PR #71663 ships a
dev-only option, `osd_debug_drop_pg_lease_renewals`: it makes
`PG::schedule_renew_lease()` silently skip arming the timer. It also
adds a standalone test, `qa/standalone/osd/osd-lease-laggy.sh`. A
write issued after lease expiry blocks forever without the fix, and
completes ~2 s after the latch with it.

### 16.2 Analysis

#### 14.2.1 What the parked ops are waiting for

All parked ops wait for a replica's commit ack, and four OSDs have
exactly 255 of them — a full client throttle.

`dump_ops_in_flight` across all 48 OSDs: **1428 in-flight ops, and
every one has flag point `waiting for sub ops`** (the primary
committed locally and waits for a replica's ack). Per OSD:

```
osd.27: 255   osd.32: 255   osd.43: 255   osd.46: 255
osd.35: 233   osd.41: 175
```

Why 255:

```
osd_client_message_size_cap = 1 GiB
object size                 = 4 MiB
1 GiB / 4 MiB               = 256 message slots  -> 255 parked = throttle full
```

This is the §12 amplifier. Parked ops never return their throttle
bytes. The messenger then stops reading *every* client socket on the
OSD, so one slow peer freezes all clients of the daemon. The tracker
cluster counted the same number: 255 stuck ops at the same 1 GiB cap.

#### 14.2.2 Three mutual pairs, six dead sockets

Six dead TCP sockets — three pairs, each with one end on ceph4 —
explain all 1,428 parked ops.

Grouping each stuck op by the peer whose ack is missing:

```
primary osd.27 (ceph5)  waits on  43 (ceph4)     255 ops
primary osd.43 (ceph4)  waits on  27 (ceph5)     255 ops
primary osd.32 (ceph6)  waits on  41 (ceph4)     255 ops
primary osd.41 (ceph4)  waits on  32 (ceph6)     175 ops
primary osd.35 (ceph6)  waits on  46 (ceph4)     233 ops
primary osd.46 (ceph4)  waits on  35 (ceph6)     255 ops
```

These are three **mutual pairs** — 27↔43, 32↔41, 35↔46. Each OSD
waits on the other one, and each pair has one end on **ceph4**. The
third replica is never the problem. A 76-second op on osd.43:

```
14:01:38.081812  waiting for subops from 21,27
14:01:38.086705  op_commit                       local commit:   5 ms
14:01:38.092117  sub_op_commit_rec               ack from osd.21: 10 ms
                                                 ack from osd.27: never
```

Everything is fast except the one peer that is this OSD's backoff
partner. Mutual waiting is what a dead *connection* looks like: the
two peers share one cluster-network TCP path. When it stops
delivering, A's sub-ops to B and B's sub-ops to A strand together.

The `--tcp-info` messenger dumps prove it. The §15 collection did not
have them. Cluster-wide:

```
Network     Conns   Total retrans   RTT p50
cluster     1,902       8,035,207   7.78 ms
client      4,442             242   3.43 ms
```

- 8 million retransmits on the cluster VLAN, 242 on the client VLAN.
- The retransmits are spread over *every* host pair (3.7–5.4 k per
  connection). The fabric under the cluster network drops broadly, as
  in §12.
- Only six sockets were in RTO backoff at capture time. They are
  exactly the three pairs, both directions:

```
osd.27(ceph5) -> osd.43(ceph4)  backoff=8 rto=52.2s unacked=32  no ack for 96.4s
osd.43(ceph4) -> osd.27(ceph5)  backoff=8 rto=52.2s unacked=25  no ack for 80.5s
osd.32(ceph6) -> osd.41(ceph4)  backoff=8 rto=52.2s unacked=49  no ack for 86.0s
osd.41(ceph4) -> osd.32(ceph6)  backoff=8 rto=52.2s unacked=16  no ack for 77.1s
osd.35(ceph6) -> osd.46(ceph4)  backoff=8 rto=52.2s unacked=8   no ack for 78.0s
osd.46(ceph4) -> osd.35(ceph6)  backoff=8 rto=52.2s unacked=51  no ack for 67.2s
```

`backoff=8` means eight RTO doublings in a row: these connections
delivered nothing for over a minute. That matches the oldest op age
(76 s) within collection skew. Six sockets out of 1,902 explain all
1,428 parked ops. All six end on ceph4, so that host's NIC, cabling
and switch port are the first place to look (§16.3.2).

#### 14.2.3 Why the cluster's safety nets were off

No Ceph self-healing reacted. Part of the reason is the §15 story:
heartbeats ride their own healthy sockets. The other part is one
setting. The cluster runs `osd_heartbeat_grace = 600` (probably a past
attempt to stop flapping), and that one value weakens three
protections:

| Protection | Derived from grace | Default (grace 20) | Here (grace 600) | Effect here |
|---|---|---|---|---|
| Mark-down | grace | 20 s | 600 s = 10 min | Heartbeats flow anyway. But even a truly dead OSD would now stall its PGs 10 min before peering moves on. |
| Read lease → `laggy` | 0.8 × grace | 16 s | 480 s = 8 min | A PG goes `laggy` only when `mnow > readable_until`. These wedges never live that long, so this collection has *zero* laggy PGs; §15's cluster (16 s lease) showed them. Same disease, different look. |
| Slow-ping health check (§15.3.2 coupling) | `mon_warn_on_slow_ping_ratio` 0.05 × grace | 1 s | 30 s | All 48 `dump_osd_network` files say `"threshold": 30000, "entries": []`. `OSD_SLOW_PING_TIME_*` still fired 13 times through 09-04 — remarkable at this threshold. |

The lease still expires *before* mark-down (ratio 0.8 < 1.0), so
correctness holds. What is lost is every early warning on the way to a
10-minute stall. The result is steps #1–#4 of the story: throughput
collapses while health shows `active+clean`, no laggy flag, no
slow-ping warning, and nothing times out for 10 minutes.

#### 14.2.4 The latch that outlives the outage

With a default 16 s lease — as on the tracker cluster — the same dead
sockets go one step further: `readable_until` expires, the first
client op latches `PG_STATE_LAGGY`, and tracker #80404 found that
this latch can hold *forever*, long after TCP recovers. The cause:
lease renewal is a loop, and nothing outside the loop restarts it.

**Background.** A PG primary may serve reads only while it holds a
valid lease from every replica. The newest time covered by acks is
`readable_until`. The primary renews every `readable_interval / 2`:
default grace 20 × ratio 0.8 = 16 s lease, renewed every 8 s. Renewal
is one self-re-arming timer chain:

```
schedule_renew_lease()           arms a timer
  -> timer fires                 queues a RenewLease peering event
    -> Active::react(RenewLease)
      -> proc_renew_lease()      sends lease; arms the next timer
                                 (via schedule_renew_lease())
```

In a healthy PG this is a closed loop:

```
        HEALTHY: a closed loop, runs every 8 seconds

  +--> RenewLease timer fires
  |        |
  |        v
  |    primary sends lease to replicas          readable_until
  |        |                                    keeps moving
  |        v                                    forward -->
  |    replicas send lease-ack back
  |        |
  |        v
  +--- primary re-arms the timer
       (proc_renew_lease -> schedule_renew_lease)
```

Lose one timer event, and the loop is dead:

```
        BROKEN: one lost event, and every arrow after it dies

       RenewLease timer event LOST   x
           |
           v
       no lease is sent  ------------->  readable_until stops,
           |                             then expires
           v
       no lease-ack arrives
           |
           v
       timer is never re-armed        <-- nothing else re-arms it
           |
           v
       client op arrives, finds  mnow > readable_until
           |
           v
       PG_STATE_LAGGY is latched; op parks in waiting_for_readable
           |
           v
       ... forever.  Heartbeats still run (separate sockets),
       so the OSD is never marked down, so the interval never
       changes, so the flags are never cleared.
```

Two pieces of code turn "lease briefly expired" into "stuck forever".

**Door 1 — `check_laggy()` stops looking at the clock.** The first op
that finds the lease expired latches the flag. Every later op takes
the `else` branch and parks with no time check
(`src/osd/PrimaryLogPG.cc:857`):

```cpp
  if (state_test(PG_STATE_WAIT)) {
    ...
  } else if (!state_test(PG_STATE_LAGGY)) {
    // only THIS branch compares mnow with readable_until
    ...
    state_set(PG_STATE_LAGGY);          // one-way latch
  }
  // already LAGGY?  fall through: park the op, ask no questions
  waiting_for_readable.push_back(op);
```

**Door 2 — only a lease-ack can open the latch.** The flag is cleared
only in `recheck_readable()`. Its four callers, for an acting set
larger than one:

| Caller of `recheck_readable()` | Can clear LAGGY? | Why |
|---|---|---|
| `proc_lease_ack()` | **yes** | the only one |
| `proc_renew_lease()` | no | re-checks only when `actingset.size() == 1`; and it *is* the stalled chain |
| `CheckReadable` event | no | queued from one place (`AllReplicasActivated`), once, only for the `PG_STATE_WAIT` case |
| `Active::react(AdvMap)` | no | re-checks only when a prior-interval OSD is marked dead |

So clearing the flag depends on a chain whose last link depends on
itself:

```
  clear LAGGY  <--needs--  lease-ack  <--needs--  lease sent
               <--needs--  RenewLease timer  <--re-armed only by-- itself
```

Any one-time loss of a `RenewLease` event — a stale
`last_peering_reset` in a race, delivery outside `Active` — and the PG
can never renew again. The only other exit is `Started::exit()`
(`src/osd/PeeringState.cc:5482`), which clears `WAIT | LAGGY` on an
interval change. That never comes, because the OSD's heartbeats are
fine.

#### 14.2.5 The fix in PR #71663 — and is it correct?

Verdict: the diagnosis is accurate and the fix is correct.

The PR adds a second, independent loop that runs only while the PG is
laggy. It re-checks readability periodically. The part that actually
fixes the wedge: it restarts the renewal chain when it can prove the
chain is dead.

```
   check_laggy() latches LAGGY
       |
       v
   schedule_laggy_recheck():  queue CheckReadable in interval/2
       |
       v                                (8 s at defaults)
   Active::react(CheckReadable)
       |
       +--> recheck_lease_renewal():
       |        mnow >= readable_until_ub_sent ?
       |        ("the newest bound I ever SENT has expired,
       |          so nobody has renewed for a full interval")
       |        yes -> proc_renew_lease()   <-- restarts the chain
       |
       +--> recheck_readable():
                still laggy -> schedule_laggy_recheck() again --+
                not laggy   -> requeue parked ops, loop ends    |
       ^                                                        |
       +--------------------------------------------------------+
```

The stall detector compares against `readable_until_ub_sent`: the
upper bound the primary itself last *sent*, not what was acked. A
healthy chain renews every `interval/2`, so the sent bound is always
at least `interval/2` in the future. If it has expired, no renewal ran
for a full interval: the chain is dead, not slow.

Every claim in the PR text, checked against main `5e757b85eaa`:

| Claim | Where verified |
|---|---|
| Once LAGGY, `check_laggy()` skips the time test | `PrimaryLogPG.cc:857` — the `else if (!state_test(PG_STATE_LAGGY))` shape above |
| For acting > 1, only `proc_lease_ack()` clears it | all four `recheck_readable()` callers, table in §16.2.4 |
| The renewal chain re-arms only itself | chain start is `all_activated_and_committed()`, once per interval; after that only `proc_renew_lease()` → `schedule_renew_lease()` |
| Only an interval change clears the flag otherwise | `Started::exit()`, `PeeringState.cc:5482` |
| The OSD is never marked down meanwhile | heartbeats use dedicated sockets, no PG lock — the §15 takeaway |

The watchdog itself is safe:

- **No leak across intervals.** Every `CheckReadable` carries
  `last_peering_reset`. `PG::do_peering_event()` drops stale events
  via `old_peering_evt()`. After an interval change the old chain dies,
  and `Started::exit()` has cleared the flags anyway.
- **The loop ends by itself.** Once the PG is neither wait nor laggy,
  `recheck_readable()` returns at the top and nothing re-arms.
- **The detector cannot fire on a healthy chain.**
  `readable_until <= readable_until_ub_sent` always
  (`recalc_readable_until()` takes the min *including* the sent
  bound), and a live chain keeps the sent bound at least `interval/2`
  ahead. When replicas simply stop acking — the §16.2.2 sockets — the
  sent bound stays fresh. The watchdog then correctly does *not* spam
  renewals; it keeps re-checking until acks return.
- **A restart is idempotent enough.** `proc_renew_lease()` moves
  `readable_until_ub_sent` a full interval forward, so back-to-back
  watchdog checks become no-ops. Leases and acks are monotonic (peers
  and `proc_lease_ack()` keep the max), so a duplicate renewal is
  harmless.
- **Guards are right.** `schedule_laggy_recheck()` checks
  `is_primary()`. `recheck_lease_renewal()` also checks the
  `SERVER_OCTOPUS` feature before reaching the `ceph_assert` inside
  `proc_renew_lease()`. Only a primary can latch LAGGY at all
  (non-primaries get `-EAGAIN` before the latch).
- **The test is honest.** The injection is active everywhere, so each
  restart's own re-arm is also dropped. The test therefore exercises
  latch → watchdog → restart repeatedly (the later `rados get` wedges
  and recovers a second time), not just once.

### 16.3 Proposed solution

#### 14.3.1 Upstream — the PR, plus four review comments

PR #71663 has the right shape. The two obvious alternatives are worse:

| Alternative | Why worse |
|---|---|
| Remove the latch from `check_laggy()` | re-tests the clock per op, but can never restart a dead chain |
| OSD-level periodic sweep over all PGs | constant cost for a rare condition |
| **Per-PG event that exists only while laggy (the PR)** | cheap and local |

Four things could be tighter. Items 1 and 3 are worth posting as
review comments:

1. **Restart latency is up to ~2 lease periods, not one check.** The
   first recheck fires `interval/2` after the latch (8 s at
   defaults). But at latch time `mnow` may still be *below*
   `readable_until_ub_sent`: `readable_until` (min over acks) expires
   up to one renewal period before the sent bound does. So the first
   check can find "not provably stalled", and the restart waits for
   the second — ~16 s of parked I/O at defaults. Scheduling the first
   check at `max(readable_until_ub_sent - mnow, small)` instead of a
   flat `interval/2` would fire the restart as soon as the stall is
   provable.
2. **Nothing dedups outstanding rechecks.** `proc_lease_ack()` and
   `AdvMap` also call `recheck_readable()`, and each still-laggy call
   schedules another `CheckReadable`. Several self-re-arming chains
   can coexist until laggy clears. They are bounded and end by
   themselves, so this is cosmetic. A `bool laggy_recheck_scheduled`
   would keep it at exactly one.
3. **`PG_STATE_WAIT` has the same disease and is not treated.** WAIT
   relies on a *single* `CheckReadable` queued at activation. The
   "still wait" branch of `recheck_readable()` re-arms nothing. That
   event rides the same mono-timer + peering-event machinery whose
   one-time loss this PR demonstrates. WAIT is bounded by
   `prior_readable_until_ub`, so the stakes are lower. One more
   `schedule_laggy_recheck()` call in the still-wait branch would
   close the twin gap for free.
4. **Crimson is not covered.** `src/crimson/osd/pg.cc` has its own
   `recheck_readable()` with the same latch-and-clear structure. Same
   trap, separate fix needed — worth a note on the tracker.

#### 14.3.2 On the cluster

**First, localise on ceph4 while it is happening.** Every backoff
socket has one end there. The §15 collection never gave such a strong
lead. The §15.3.4 commands apply unchanged on ceph4: host counters vs
switch discards decide fabric vs host. With switch access, the port
counters of ceph4's cluster-VLAN uplink are the single most valuable
read.

**Second, undo the grace tuning.** `osd_heartbeat_grace = 600` is the
§15.3.1 fix overshot by 15×, and §16.2.3 shows the cost. It does not
prevent the wedge (the mechanism is TCP backoff, not heartbeats). It
only hides the wedge and slows recovery. The §15.3.1 values — grace
40–60 with `mon_warn_on_slow_ping_time 1000` pinned — keep the
freeze-survival margin and restore mark-down, laggy visibility and
ping warnings. With a sane lease these wedges *would* latch `laggy`.
That makes the §16.2.5 watchdog directly relevant here: without it,
any lost renewal event turns a network event of a few minutes into a
permanent wedge.

**Third, stop feeding the amplifier.** The 1 GiB
`osd_client_message_size_cap` (with `osd_client_message_cap = 0`, so
bytes are the only limit) allows 256 parked messages per OSD — §12's
arithmetic. The tracker cluster already showed that a bigger cap only
means more stuck ops (124 → 255). The default (500 MiB) bounds the
same wedge at about half the parked bytes. The client-side override
`objecter_inflight_op_bytes = 1 GiB / objecter_inflight_ops = 10000`,
the same as on the tracker cluster, deserves the same review.

None of this fixes the drops. 8 M retransmits say the cluster VLAN is
oversubscribed or broken, whichever OSDs sit in backoff right now. But
with the fabric repaired, the tunings reverted and PR #71663 merged,
the same event lowers throughput instead of freezing six OSDs behind
three dead sockets. And it can no longer leave a PG laggy forever
after the network heals.

# Part IV — RGW

## 17. PR #71209 — S3 over RDMA served directly from the OSDs

[PR #71209](https://github.com/ceph/ceph/pull/71209) · RFC against `main`
(Umbrella) · 30 commits, ~4,000 added lines across rgw/osdc/osd/common ·
extends [PR #70458](https://github.com/ceph/ceph/pull/70458) (gateway-staged
S3-over-RDMA), which rides along as the first commit.

This note explains the PR as one end-to-end architecture: RGW →
librados/Objecter → OSD → RDMA NIC → client memory. Commits and source are
used only to show how that architecture is built. It is written from the
code at the branch tip (`wip-rgw-cuobj-osd`), not from the PR description.

### 17.1 The story in one view

RGW stops carrying GET data. It forwards the client's RDMA token to the
OSDs, and each OSD RDMA-writes its stripe straight into the client's memory.
Any OSD that cannot do this replies with a normal read, and RGW falls back.

```text
      Client                     RGW                           OSD (one per stripe)
      ------                     ---                           --------------------
 #1   GET + x-amz-rdma-token --> auth, metadata,
                                 manifest walk
 #2                              N stripe reads, each with
                                 a delivery descriptor ------> read stripe (unchanged)
 #3   client window <========= RDMA_WRITE ==================== push, wait until done
 #4                              reply: byte counts, CRC64 <-- then send reply
 #5   <-- HTTP 200,              drain all stripes, sum bytes,
          Content-Length: 0      verify CRC
 #6                              reply with data inline <----- cannot / may not push
 #7   <== staged RDMA or         fence wait, restart the
          HTTP body (501)        whole GET in fallback mode
```

1. **The client names its memory.** An S3 client that speaks the NVIDIA
   cuObject protocol sends an opaque RDMA descriptor (`x-amz-rdma-token`)
   with its GET. The token names a registered memory window in host RAM or
   GPU memory.
2. **RGW does only the control plane.** Before, RGW read the object into
   gateway memory and RDMA-wrote it from there. Now every RADOS stripe read
   carries a small **advisory delivery descriptor**: a new versioned field
   on `MOSDOp`.
3. **The OSD pushes.** Each OSD that can honor the descriptor RDMA-writes
   its stripe directly into the client window, at the stripe's logical
   offset. The push finishes before the reply is sent.
4. **The reply carries no data.** It carries only byte counts and optional
   CRC64-NVME checksums.
5. **RGW answers.** After all stripes drain, RGW checks the byte total and
   the checksum and sends an empty HTTP 200. The bytes crossed the fabric
   once; RGW touched none of them.
6. **Refusal is a normal read.** Any OSD that cannot push — older release,
   built without cuObject, feature disabled, lease expired, retransmitted
   request — replies with the data inline, as if the descriptor were not
   there. There is no protocol error anywhere.
7. **One inline stripe restarts the whole GET** in a fallback mode. The
   twist: one-sided RDMA lets an OSD that RGW gave up on still write client
   memory later. So RGW waits a fence (lease + drain) before the fallback
   rewrites the window.

```text
#1–#5  the path           §17.2 old vs new → §17.3 terms → §17.4 flow
                          per layer: §17.5 RGW · §17.6 Objecter · §17.7 wire
                          §17.8 OSD · §17.9 placement · §17.10–17.11 pools
#6–#7  when it cannot     §17.12 lease/fence · §17.13 failures · §17.14 CRC
                          §17.15 mixed versions · §17.16 fallback ladder
       worked example     §17.17 · performance §17.18 · commits §17.19
```

### 17.2 Old path vs new path

RGW is a proxy on the data path. For a GET, every object byte crosses the
fabric twice and is staged in gateway memory in between.

```text
old                                   new

S3 Client                             S3 Client
   | S3 GET                              | S3 GET + RDMA token
   v                                     v
 RGW                                   RGW          (control plane only)
   | RADOS READ                          | RADOS READ + RDMA delivery descriptor
   v                                     v
 OSD                                   OSD
   |                                     | RDMA_WRITE
   v                                     v
 RGW memory  <- staging buffer,        Client memory / GPU memory
   |            per request
   | TCP / RDMA
   v
Client

old:   OSD ----data----> RGW ----data----> Client        2 fabric crossings,
                                                          1 gateway staging copy
new:   OSD ------------data (RDMA)-------> Client        1 fabric crossing,
       OSD ----reply: byte counts, CRCs--> RGW            0 gateway data bytes
```

Costs of the old path:

* **2x fabric traffic per GET**: OSD→RGW, then RGW→client.
* **Gateway CPU and memory scale with data volume**, not request count. The
  staged RDMA mode from #70458 is worse in one way: it collects the *whole
  object* in a pre-registered gateway buffer before it issues one
  `RDMA_WRITE`.
* **Aggregate GET bandwidth is capped by the number of gateways**, but the
  data already lives on every OSD in the cluster.

For GPU-direct workloads (training clusters reading from S3 into GPU
memory), the gateway hop is pure overhead. The client window is already
registered with its NIC, and the OSDs already hold the bytes.

What stays in RGW: authentication, bucket/object metadata, the manifest
walk that turns one S3 object into N RADOS stripe reads, throttling, the
HTTP response, accounting, and end-to-end checksum verification.

What moves: the object bytes. They travel OSD → client NIC once. In this
mode the gateway needs **no RDMA NIC and no cuObject library** — only the
OSDs do (and `cuobjserver` needs no GPU).

Why it scales: the OSD that holds a stripe pushes it. So aggregate GET
bandwidth grows with the number of OSDs, and per-GET fabric traffic halves.
This is the "gateway instructs data nodes, data nodes push via RDMA_WRITE"
reference flow in NVIDIA's cuObject documentation (§1.3.3).

### 17.3 Terms

```text
Term               What it is                             Why it is needed
----               ----------                             ----------------
cuObject           NVIDIA library pair (libcuobjclient /  The RDMA transport. Server side
                   cuobjserver) implementing S3-over-     runs on OSDs; no GPU required.
                   RDMA over a DC (Dynamically
                   Connected) transport.

RDMA token         Opaque string the client sends per     Names the client's registered
                   request: "raddr:rsize:rkey:lid:qp:     memory window. Any node holding
                   has_gid:gid" (hex, colon-separated).   the token + cluster dc_key can
                                                          write into it — no per-OSD
                                                          connection setup.

OOB delivery       Data leaves the RADOS reply and is     The whole point: reply carries
(out-of-band)      DMA-written into client memory; the    metadata, fabric carries data
                   reply reports byte counts only.        once.

Advisory delivery  The descriptor is a *hint* on the      Any OSD that can't push replies
descriptor         request, never a demand.               inline as a normal read. No
                                                          protocol error, no probing, no
                                                          ceremony in mixed clusters.

CEPH_OSD_OP_       The first design: a dedicated op       Dropped mid-series. An unknown
READ_RDMA          code (RD|DATA slot 34).                op code *fails* on old OSDs —
                                                          a protocol error to handle.
                                                          Slot 34 is now reserved-unused
                                                          (src/include/rados.h).

MOSDOp delivery    delivery_t {token, base_offset,        The replacement: rides on the
descriptor         flags}, one per op, trailing in        message next to its read, so
                   MOSDOp v10.                            *any* read shape gets OOB
                                                          delivery and old OSDs never
                                                          see it.

oob_results        Per-op vector on MOSDOpReply v9:       How the client learns what went
(PR text calls     bytes pushed, optional CRC64-NVME,     out of band (0 bytes = inline =
it oob_bytes)      flags, per-range CRCs.                 fallback signal). Trailing and
                                                          downgrade-safe.

lease              Pool option rdma_delivery_lease        Bounds how long an *unreachable*
                   (default 5 s): an OSD may not          OSD can still write into the
                   *initiate* a push later than this      window. An abandoned window
                   after it received the op.              goes quiet by wall clock.

fencing            RGW waits lease + rgw_cuobj_fence_     A write started within the
                   drain_ms (3 s) before a fallback       lease can still sit in a NIC
                   rewrites client ranges.                retry queue; the fence outlasts
                                                          lease + transport drain.

inline fallback    Refusal == normal read reply.          One degradation path for every
                                                          failure mode, carrying the
                                                          bytes the client asked for.
```

### 17.4 End-to-end GET flow

The `#N` gutter matches §17.1.

```text
    Client
      |
 #1   | HTTP GET + x-amz-rdma-token
      v
    RGW  RGWGetObj_ObjStore_S3::get_params()      rgw_rest_s3.cc: capture token
      |  RGWGetObj::execute()                     rgw_op.cc: eligibility,
      |  select_rdma_mode()                       PASSTHROUGH/STAGED/NONE
      |
 #2   |  manifest / stripe walk
      |  RGWRados::Object::Read::iterate()        rgw_rados.cc
      |  get_obj_iterate_cb(): per stripe:
      |     op.read(read_ofs, len)
      |     op.set_rdma_delivery(token,
      |         stripe_ofs - range_start, ...)
      v
    Objecter / librados
      |  ObjectOperation::set_rdma_delivery()     osdc/Objecter.h
      |  Objecter::_prepare_osd_op()              osdc/Objecter.cc: attach
      |     gate: require_osd_release>=umbrella   descriptors to MOSDOp v10
      |                                           (messages/MOSDOp.h)
      |  (SplitOp::create() fans out to           osdc/SplitOp.cc, EC-direct /
      |   sub-reads when reads are split)         balanced replica reads only
      v
    Primary OSD (or shard OSD for EC direct)
      |  dispatch -> do_osd_ops -> do_read        normal read machinery, unchanged
      |  complete_read_ctx()                      PrimaryLogPG.cc: the one reply-
      |    deliver_oob() / deliver_op_oob()       time chokepoint
 #6   |      refusal checks (retry, lease,
      |      readable_until, flags, op type)
      |      build placement plan                 osd/oob_placement.cc
 #3   |      OSDCuObj::execute_plan()             osd/osd_cuobj.cc
      |        stage copy -> batched async
      |        RDMA_WRITEs -> poll to drain
      |    strip outdata, set oob_results
 #4   |  send MOSDOpReply v9                      messages/MOSDOpReply.h
      v
    Client memory (already written by the NIC before the reply left the OSD)
      |
    RGW  Objecter::handle_osd_op_reply()          copy results to slots
 #7   |  get_obj_data::flush_rdma()               inline data? -> -EOPNOTSUPP
 #5   |  drain all stripes; sum bytes; fold CRCs
      |  verify against stored crc64nvme
      |  RGWGetObj_ObjStore_S3::send_response_data()   x-amz-rdma-reply header
      v
    HTTP 200, Content-Length: 0,
    x-amz-rdma-reply: 200, x-amz-rdma-bytes-transferred: N
```

The push completes before the reply leaves the OSD. That is the completion
interlock (§17.12, mechanism 1).

### 17.5 RGW changes

`src/rgw/rgw_op.{h,cc}`, `src/rgw/rgw_rest_s3.cc`,
`src/rgw/driver/rados/rgw_rados.{h,cc}`, `src/rgw/rgw_sal.h`.

Per-request state on `RGWGetObj` (rgw_op.h):

```cpp
enum class RdmaMode { NONE, STAGED, PASSTHROUGH };
std::string rdma_token;       // x-amz-rdma-token, empty if absent
uint64_t rdma_bytes = 0;      // bytes delivered out of band
std::optional<uint64_t> rdma_crc64;
```

`RGWGetObj::select_rdma_mode(bool plain_chain)` picks the mode right before
`iterate()`. The eligibility rules are in §17.16.

**SAL contract** (`rgw_sal.h`, `rgw::sal::Object::ReadOp::params`). When
`params.rdma_token` is non-empty, `iterate()` must deliver all data out of
band, and the callback receives no bytes. A store that cannot must fail
with `-EOPNOTSUPP` *before* it delivers anything. Two guards enforce this
against stores and filters that predate the field:

* `RGWGetObj::get_data_cb()` rejects any inline data in passthrough mode.
* Head-object prefetch is disabled whenever a token is present
  (`prefetch_data()`, plus a check in `get_obj_iterate_cb()`). Prefetched
  head data would have to be served from RGW memory.

**Per-stripe descriptor** (`rgw_rados.cc`). `get_obj_iterate_cb()` is the
manifest walk's per-stripe callback. It attaches the descriptor to each
stripe read:

```cpp
op.read(read_ofs, len, nullptr, nullptr);
d->rdma_slots.emplace_back();
op.set_rdma_delivery(d->rdma_token,
                     uint64_t(obj_ofs) - d->rdma_range_start,  // client offset
                     d->rdma_flags, &d->rdma_slots.back());
```

`obj_ofs - rdma_range_start` is the stripe's logical offset inside the
requested range. So range GETs and multipart objects need nothing special:
every stripe lands at its place in the window. The existing 16 MiB aio
window (`rgw_get_obj_window_size`) now also limits how much RDMA traffic the
OSDs aim at one client NIC.

**Fallback detector.** `get_obj_data::flush_rdma()`: a stripe reply that
still carries data means some OSD could not push. It returns `-EOPNOTSUPP`,
and `execute()` restarts the GET.

**Response** (rgw_rest_s3.cc):

| Case | Headers |
|---|---|
| success | `x-amz-rdma-reply: 200`, `x-amz-rdma-bytes-transferred: N`, `Content-Length: 0` |
| token arrived, data went over HTTP | `x-amz-rdma-reply: 501` (the cuObject protocol's "fall back to HTTP" signal) |

RDMA bytes are accounted in the beast access log, ops log and usage log
(`rgw_log.cc`, `s->rdma_bytes_transferred`).

### 17.6 librados / Objecter changes

`src/include/rados/librados.hpp`, `src/librados/librados_cxx.cc`,
`src/osdc/Objecter.{h,cc}`.

The public API is one method on `ObjectReadOperation` (C++ only, following
the `omap_rm_range` precedent):

```cpp
void set_rdma_delivery(const std::string& token, uint64_t base_offset,
                       uint32_t flags, rdma_delivery_result *result);
```

It applies to the **most recently added** read (the `out_rval`/`out_bl`
convention). So each read in a compound op can carry its own descriptor and
get its own result. `rdma_delivery_result` returns `bytes` (0 = inline),
`crc64`, `flags`, and per-range CRCs.

`ObjectOperation` and `Op` grow two vectors aligned with `ops`:
`rdma_delivery` (the descriptors) and `rdma_oob_result` (result
out-pointers). Two places use them:

* `Objecter::_prepare_osd_op()` stamps the descriptors onto the `MOSDOp`,
  **only** when `osdmap->require_osd_release >= umbrella`. This check runs
  on *every* send, resends included. The OSD refuses to push a
  retransmission (§17.12), so re-stamped descriptors do no harm.
* `Objecter::handle_osd_op_reply()` copies `oob_results[i]` from the reply
  into each registered result slot. An inline reply (no vector) reads back
  as all-zero results.

`IoCtx::pool_rdma_delivery_lease(double*)` reads the pool's lease from the
client's own OSDMap. It is the same value the OSDs enforce — that is the
point (§17.12).

### 17.7 MOSDOp protocol changes

`src/messages/MOSDOp.h` (v9 → **v10**), `src/messages/MOSDOpReply.h`
(v8 → **v9**), `src/common/rdma_token.h` (the encoded types).

```text
MOSDOp v10
 ├── everything from v9 (unchanged, byte-identical prefix)
 └── rdma_deliveries: vector<delivery_t>        <- trailing, decoded in the
       delivery_t (versioned ENCODE_START(1,1)):   finish_decode() tail, so
         token        opaque cuObject descriptor   fast dispatch never
         base_offset  client-window offset of      touches it
                      this op's first byte
         flags        FLAG_CRC64NVME; unknown
                      bits => deliver inline

MOSDOpReply v9
 ├── everything from v8
 └── oob_results: vector<oob_result_t>          <- trailing
       oob_result_t:
         bytes   pushed out of band (0 = inline)
         crc64   CRC64-NVME of exactly those bytes
         flags   CRC64NVME | CRC64_COMBINABLE | CRC64_RANGES
         ranges  vector<crc_range_t> (ofs, len, crc64) per placed extent
```

The descriptor vector is either empty or aligned 1:1 with `ops`, like the
reply's `oob_results`. An empty token means "inline for this op". This
symmetry is commit `3d04739da77`. The first version carried *one*
request-level descriptor. That silently made compound reads inline, because
one `base_offset` cannot place two reads with different origins.

Why the descriptor is a field on `MOSDOp` and not an op:

* An unknown *op* is an error on an old OSD. An unknown trailing *message
  field* is never decoded, so the fallback comes for free.
* It reuses every existing read shape (READ, SYNC_READ, SPARSE_READ, EC
  direct sub-reads). No read semantics are cloned into a new op.
* Packing a token into per-op `indata` (the interim READ_RDMA design) had
  wire-format hazards; the commit message of `59a1146c2d0` names them.

Version downgrade on the wire (v10 → v9, reply v9 → v8) is in §17.15.

The lease is deliberately **not** on the wire. It is the pool option
`rdma_delivery_lease`. The OSD that enforces it and the client that sizes
its fence from it read the same OSDMap value, so they cannot disagree.

### 17.8 The OSD delivery path

`src/osd/PrimaryLogPG.{h,cc}`, `src/osd/osd_cuobj.{h,cc}`, `src/osd/OSD.cc`.

Dispatch, `do_osd_ops()` and `do_read()` do not change. The read runs as
before, into `OSDOp::outdata`. The delivery hook sits in
`PrimaryLogPG::complete_read_ctx()`: every successful data-bearing read
reply passes through it.

```cpp
if (result >= 0 && osd->cuobj && m->has_rdma_delivery()) {
  std::vector<OSDOp> rops;
  reply->claim_ops(rops);                    // swap the reply's own op copies
  std::vector<ceph::rdma::oob_result_t> oob(rops.size());
  if (deliver_oob(ctx, rops, oob))
    reply->set_oob_results(std::move(oob));
  reply->claim_ops(rops);                    // swap back, outdata now stripped
}
```

One shim covers plain reads, EC sync/direct reads, the EC async-read
re-entry, and cache-tier proxy reads (commit `e07b3f8d7d7`).

Refusals. Each one returns the data inline:

```text
deliver_oob()                                    request level -> all ops inline
 +- descriptor vector doesn't mirror ops         malformed
 +- m->get_retry_attempt() > 0                   retransmit (§17.12, #2)
 +- osd->get_mnow() >                            PG read lease lapsed after
 |    recovery_state.get_readable_until()        dispatch (§17.12, #4;
 |                                               commit 4043ee33b7c)
 +- op age (now - recv_stamp) >                  delivery lease (§17.12, #3)
 |    pool rdma_delivery_lease
 +- per op: deliver_op_oob()                     op level -> this op inline
     +- unknown flag bits
     +- not READ / SYNC_READ / SPARSE_READ       descriptors on guards or
     |                                           stat ops are ignored
     +- failed or empty read
     +- else: placement plan (§17.9)
              -> OSDCuObj::execute_plan()
              ok: clear outdata, fill oob_results[i]
                  (sparse read keeps its extent map inline,
                   with an empty data blob)
```

**`OSDCuObj`** (osd_cuobj.cc) is the per-OSD cuObject endpoint:

* one `cuObjServer` bound to `osd_cuobj_rdma_ip`. It defaults to the public
  address; it **must** be set when the RDMA NIC is a different interface;
* a pool of `osd_cuobj_buffer_count` × `osd_cuobj_buffer_size`
  pre-registered staging buffers (32 × 8 MiB default);
* DC initiator channels, one per op worker thread, allocated lazily.

It is created in `OSD::init()` when `osd_cuobj_enabled`. If the RDMA
session fails to start, the OSD logs a warning and serves everything
inline. `ceph daemon osd.N cuobj status` dumps plans
started/completed/failed, bytes pushed, writes in flight, and buffers
leaked.

`execute_plan()` is all-or-nothing:

```text
validate every triple against the token window and the data length
split triples into <=1 GiB work items
claim a pooled staging buffer (or a transient registration if too large)
copy the reply bufferlist into it                <- the one staging memcpy
loop: keep <=16 async handleGetObject() submissions in flight
      poll completions on this thread's channel (5 us naps when idle)
on poll error: the library reset the QP, flushing the rest -> whole plan fails
on 60 s deadline: leak the staging buffer deliberately
      (the HCA may still read it; recycling would corrupt a future request)
return total bytes only if every write completed, else negative errno
      -> caller delivers inline
```

### 17.9 Placement planning

`src/osd/oob_placement.{h,cc}` holds pure functions with no OSD or RDMA
dependencies, so the layout math is unit-tested standalone
(`src/test/osd/test_oob_placement.cc`).

The OSD cannot just "send this buffer to client offset X". Where each byte
belongs in the client window depends on the object offset, the requested
range, sparse holes, and — for EC direct reads — which chunks of which
stripes this shard holds. A plan makes that explicit:

```cpp
struct placement_triple {
  uint64_t local_ofs;   // offset into the OSD-side reply buffer
  uint64_t client_ofs;  // offset into the client's memory window
  uint64_t len;
};
using placement_plan = std::vector<placement_triple>;
```

A plan is a *correspondence, not a direction* (commit `7fa7cc2b2b1`). The
same geometry would let an OSD RDMA-*read* its share of a write payload out
of client memory. The executor decides the direction.

Three builders:

```text
READ / SYNC_READ (and EC primary reads)
  linear_plan(base_offset, data_len)
  one triple: local [0, len) -> client [base_offset, base_offset+len)

     OSD reply buffer            client window
     [==============]   ---->    ....[==============]....
                                     ^base_offset

SPARSE_READ
  sparse_plan(base_offset, read_ofs, extent_map, data_len)
  the reply blob packs extents back-to-back; each extent goes to
  base_offset + (extent_ofs - read_ofs). Extent map stays inline.

     blob  [AAA][BBBB]           client window
                        ---->    ..[AAA]......[BBBB]..
                                   holes are never written

EC direct read (client split-read path)
  ec_direct_plan(base_offset, ro_off, ro_len, chunk_size, k, raw_shard, len)
  this shard's reply holds its chunks in ascending stripe order; chunk c
  (owned when c % k == raw_shard) goes to
  base_offset + (c*chunk_size - ro_off), clipped to the range.
```

The EC interleave for k=3 (one cell = one chunk; shard i owns the chunks
where chunk_no % 3 == i):

```text
logical object:   | c0 | c1 | c2 | c3 | c4 | c5 | c6 | c7 | c8 |
owner shard:        0    1    2    0    1    2    0    1    2

shard 0 reply: [c0][c3][c6] --RDMA--> client ofs of c0, c3, c6
shard 1 reply: [c1][c4][c7] --RDMA--> client ofs of c1, c4, c7
shard 2 reply: [c2][c5][c8] --RDMA--> client ofs of c2, c5, c8

               three OSDs write at the same time; their scattered writes
               form one contiguous logical view. Client-side reassembly
               becomes NIC address arithmetic.
```

The builders are tested against the client-side stripe walk
(`ECStripeIterator`) as the oracle, across randomized geometries. The two
independent implementations of the same layout math must agree.

### 17.10 Replicated pools

The common case is simple on purpose. RGW reads go to the primary. The
whole stripe read gives one contiguous reply, and `linear_plan()` becomes a
single `RDMA_WRITE`:

```text
Primary OSD
   |
   | read stripe from BlueStore
   | RDMA_WRITE [stripe] -> client window @ base_offset
   v
Client
```

Replica *split* reads exist only under `rados_replica_read_policy=balance`
with pool `split_reads` (replicated pools carry the flag unconditionally).
`ReplicaSplitOp` cuts one big read into page-rounded chunks, round-robined
across the acting set. The descriptor fan-out (`SplitOp::create()`,
osdc/SplitOp.cc) gives each sub-read the window **shifted to its own
origin**:

```cpp
auto d = op->rdma_delivery[parent];
d.base_offset += sub_op->ops[j].op.extent.offset -
                 op->ops[parent].op.extent.offset;   // zero for EC-direct subs
```

So each replica pushes its own disjoint slice to the right client offset.

**Pre-existing bug fixed on the way** (commit `84a605bf48f`, standalone;
it matters even without RDMA):

```text
slice size = floor division, rounded up to page size
  -> chunk count can reach slice_count + 1
  -> round-robin wraps: one sub-read gets two READ ops in the same ops_index
  -> their out_bl / out_ec slots alias the same Details entry
  -> second reply silently overwrites the first chunk's data
fix: ceiling division for the count
```

### 17.11 EC pools

There are two EC read paths. Which one runs depends on the pool and the
read policy, not on this PR.

**Primary (reconstructing) reads — the default.** The primary gathers
shards, reconstructs, and replies with logical data. The delivery shim
cannot tell this reply from a replicated read: `linear_plan()`, one write.
**So plain EC pools work with zero client changes.** This follows from
hooking `complete_read_ctx()` instead of adding a special op.

**Shard-direct (split) reads.** They need `allow_ec_optimizations` on the
pool *and* `rados_replica_read_policy=balance` on the gateway. The pool
flag grants permission; the balanced-read flag on the request decides.
`ECSplitOp` sends each shard OSD a sub-read in shard-offset space. The
sub-read carries the parent descriptor with the *original* extent (zero
shift). The shard OSD knows `chunk_size`, `k`, and its own raw shard index
(via `ctx->op->ec_direct_read()`), and runs `ec_direct_plan()` to scatter
its chunks to their logical positions:

```text
        EC object, k=3
       /      |      \
   OSD.s0   OSD.s1   OSD.s2        each reads only its own shard
      \       |       /
       \      |      /             concurrent chunk-interleaved
        v     v     v              RDMA_WRITEs
     [c0..][c1..][c2..]  -> one contiguous client buffer
```

Offsets: the *request* to a shard is in shard space (the shard's j-th chunk
is logical chunk `raw_shard + j*k`). The *placement* converts back to
logical space. The reconstruct-and-reassemble step disappears, and with it
its memory traffic on both primary and client.

Unsupported EC cases degrade; they never break:

* EC-direct **sparse** reads deliver inline. Their extent maps are in shard
  space; interleaving them is a listed follow-up.
* Any pool whose `sinfo` lacks `supports_direct_reads()` delivers inline.
* When a gateway stripe does not span several EC stripes
  (`rgw_obj_stripe_size == stripe_width`), each shard holds one contiguous
  range, and the "interleave" is a single write anyway.

### 17.12 Correctness: lease, fencing, interlock

One-sided RDMA breaks an assumption the RADOS retry machinery relies on: a
request the client gave up on can still have *side effects in client
memory* later.

```text
RGW                          OSD X                       Client window
 |  stripe read + token  ->   | (op queued, OSD wedged)
 |  ... X marked down ...     |
 |  restart GET in fallback   |
 |  HTTP body rewrites the    |
 |  same client ranges        |
 |                            | wakes up, pushes stale   ####### corrupted
 |                            | stripe via RDMA_WRITE -> ####### after the
 |                            |                          ####### fact
```

Four mechanisms close this, one per failure mode:

```text
#  failure mode                   mechanism                          where
-  ------------                   ---------                          -----
1  OSD still in contact           push completes before reply;       execute_plan(),
                                  RGW drains all ops before HTTP     RGW drain
2  peering change -> resend       retry_attempt > 0 -> inline        deliver_oob()
3  OSD vanished                   delivery lease + RGW fence         deliver_oob(),
                                                                     RGWGetObj::execute()
4  split brain (primary lost      PG readable_until re-check         deliver_oob()
   its peers)                     right before the push
```

**1. The drained reply is the interlock.** `execute_plan()` blocks until
the batch drains, so the push completes *before* the op reply is sent. RGW
drains every stripe op before any HTTP response. So for every OSD that
answered, the write has landed before the client hears anything. The HTTP
response is the client's only completion signal.

**2. Retransmitted requests deliver inline.** RADOS re-sends reads after
peering. The resend carries `retry_attempt > 0`, and the OSD refuses to
push it. So at most one attempt of an op ever writes the window. (The
superseded attempt's write may still be in flight on another OSD; two
writers to one range would race.) This also makes the Objecter's re-stamped
descriptors (§17.6) harmless.

**3. Lease + fence.** The pool's `rdma_delivery_lease` (default 5 s,
`ceph osd pool set <pool> rdma_delivery_lease <s>`) bounds how long after
*receipt* an OSD may still **initiate** a push. `deliver_oob()` compares
against `m->get_recv_stamp()`. On fallback, if descriptor-bearing ops
already reached OSDs (`params.rdma_submitted`), RGW waits:

```text
fence = pool rdma_delivery_lease            (may a write still START?)
      + rgw_cuobj_fence_drain_ms (3 s)      (may a started write still LAND?
                                             sized to the RDMA transport's
                                             retry budget)
```

Only then does the fallback rewrite the same ranges (`RGWGetObj::execute()`,
async timer on the beast yield context). The lease is wall-clock and is
documented as *best-effort across clock steps*: size it with slack.

**4. PG read lease re-check.** This is separate from the delivery lease.
The readability check at dispatch does not cover a read that stalled
afterward (between `check_laggy` and the reply). So a primary re-checks
`readable_until` right before it pushes. Past it, a new acting set may be
serving the object, and the client may be re-driving the request into the
same window. The old primary then delivers inline, the same way a laggy PG
stops serving reads.

This is why the mechanism is called **advisory**: the OSD promises nothing.
Every "no", and every crash, ends in an outcome the client always handles:
inline data, or no reply and a fenced retry.

### 17.13 Failure handling, case by case

```text
event                              what happens
-----                              ------------
one OSD lacks the feature          its stripe arrives inline -> flush_rdma() returns
                                   -EOPNOTSUPP -> RGW cancels/drains the other stripe
                                   ops, fences (§17.12), restarts the GET staged or
                                   plain-HTTP
OSD crashes mid-request            Objecter resends after peering; resend refused
                                   (retry_attempt > 0), comes back inline -> same
                                   fallback; the fence covers the crashed OSD's
                                   possible late write
mixed sub-replies under SplitOp    SplitOp::complete() detects it, returns -EAGAIN,
(some pushed, some inline, e.g.    retries to the primary, where the resend is
one replica is an old OSD)         guaranteed inline by rule 2; a half-pushed
                                   op is never reported as success
RDMA transport failure on OSD      execute_plan() fails the whole plan -> that op
(QP reset, timeout)                inline; a wedged transport leaks the staging
                                   buffer deliberately (the HCA may still read it)
byte-count mismatch at RGW         -EIO, request fails; a should-never-happen
(rdma_bytes != total_len after a   consistency check, not a fallback
passthrough that claimed success)
```

In the first case, client ranges already RDMA-written are rewritten with
the same bytes. No HTTP byte was committed, so the restart is invisible.

### 17.14 Integrity: CRC64-NVME end to end

The gateway never touches passthrough data, so verification moves to where
the data is. With `rgw_cuobj_crc64nvme` (default on), each OSD checksums
the exact bytes it pushed, after the read, per placement triple. The reply
carries the checksums in `oob_results` (commits `62d6ff9fbc3` →
`1a87a64b95b`). The CRC tables were hoisted from rgw's vendored madler/spdk
sources into `src/common/crc64nvme.{h,cc}`.

The hard part is *combinability* (commit `a1901149c4f`). A CRC over "every
third chunk" is valid for what one shard moved, but it cannot be
concatenated with its neighbours. So the result separates three properties:

```text
FLAG_CRC64NVME        crc64 covers the bytes this OSD moved      (validity)
FLAG_CRC64_COMBINABLE ...and they are one contiguous logical
                      extent, so crc64 concatenate-combines      (foldability)
FLAG_CRC64_RANGES     ranges[] carries one (ofs, len, crc64)
                      per placed extent                          (the general case)
```

Any set of ranges that tiles a window without gaps folds in offset order
(`fold_crc64_ranges()`, using the standard carry-less
`crc64nvme_combine()`), *no matter which OSD moved which chunk*. So
interleaved EC-direct stripes verify the same way as contiguous ones:

```text
per-range CRCs from OSDs
  -> SplitOp::complete()     fold per op
  -> Read::iterate()         fold across stripes
  -> RGWGetObj::execute()    compare with stored crc64nvme, before any
                             response byte is committed; mismatch -> -EIO
```

The compare applies to a whole-object GET of an object with a stored
non-composite `crc64nvme` attribute (the AWS `x-amz-checksum-crc64nvme`
type). Corruption in client memory, the fabric, or the storage node is
caught before it reaches the application.

Doc nit: in `doc/radosgw/s3-rdma.rst`, the *Erasure-coded pools* and
*Integrity* paragraphs still say shard-direct and sparse reads "skip
verification". That text predates the final per-range CRC commit. The
*Configuration* section correctly describes the range-fold, and the code
implements the range-fold.

### 17.15 Mixed-version compatibility

```text
New RGW (umbrella librados)
   |
   +----------------------------+
   |                            |
require_osd_release             require_osd_release
>= umbrella                     <  umbrella
   |                            |
Objecter attaches               Objecter refuses to attach
descriptors                     (descriptors never hit the wire)
   |                            |
per-connection:                 plain v9 MOSDOp, normal READ
SERVER_UMBRELLA peer -> v10     |
older peer -> encode as v9      |
   |                            |
   +-------------+--------------+
                 |
        any inline stripe -> RGW fallback ladder (§17.16)
```

Two gates. Both are needed, because they guard different failure modes:

* **`require_osd_release >= umbrella`** (checked in `_prepare_osd_op()`).
  Old OSDs do not reject unknown `MOSDOp` versions — they *garbage-decode*
  them. This gate guarantees no pre-umbrella OSD is ever sent v10.
* **`HAVE_FEATURE(features, SERVER_UMBRELLA)`** (checked at encode time,
  per connection). Belt-and-suspenders for any peer that negotiated without
  the feature: the encoder emits the v9 layout and silently drops the
  descriptors. This is safe *only because they are advisory*: the data
  comes back inline and RGW falls back.

Reply: `oob_results` is trailing and encodes only to umbrella peers;
otherwise the encoder downgrades `header.version` 9 → 8. This is
downgrade-safe by construction: a client that never sent descriptors never
looks for results, and a pre-umbrella client never receives the field.

Old RGW / new OSD needs nothing: no token, no descriptor, no change.
`CEPH_OSD_OP_READ_RDMA` survives only as a reserved-unused op slot
(`src/include/rados.h`, RD|DATA 34), so nothing ever reuses those bytes
against a build of the interim series.

### 17.16 RGW fallback ladder

```text
S3 GET
  |
  v
x-amz-rdma-token present? -- no --> normal HTTP/RADOS path
  |
 yes
  |
eligible for passthrough?
  (rgw_cuobj_osd_passthrough on,
   plain filter chain, no DLO/SLO,
   no d3n, response fits window)   -- no --+
  |                                        |
 yes                                       |
  |                                        v
iterate() with descriptors          gateway cuObjServer up?
  |                                   |            |
  | any stripe inline                yes           no
  | (-EOPNOTSUPP)                     |            |
  +----> fence wait ---------------> STAGED     HTTP body +
  |      (lease + drain,            (stage in   x-amz-rdma-reply: 501
  |       only if ops reached OSDs)  RGW buffer,
  |                                  one RDMA_WRITE)
  | all stripes pushed
  v
HTTP 200, Content-Length: 0, x-amz-rdma-reply: 200
```

Why each eligibility rule exists:

| Rule | Reason |
|---|---|
| plain filter chain (no compression / encryption / Lua / Arrow Flight) | A chained data filter must transform the bytes, so they must flow through RGW. `select_rdma_mode(plain_chain)` gets `plain_chain = (filter == &cb)`: filter-chain identity, not a list of cases, so future filters are safe automatically. |
| no DLO/SLO | `handle_user_manifest()`/`handle_slo_manifest()` return from `execute()` before a mode is selected; Swift manifests stitch several objects with their own iteration. Ordinary S3 multipart is *not* excluded — it is just a manifest walk. |
| no d3n cache | d3n substitutes local cached stripe sources for RADOS reads; there is no OSD to push from. Checked in `Read::iterate()`. |
| response fits the client window | `total_len <= rsize`, parsed from the token. Scatter writes beyond the registered window would each be refused at the NIC — wasted work. |
| `rgw_cuobj_osd_passthrough=true` | the feature switch |

Range GETs and multipart are **supported**, because `base_offset` is
relative to the requested range start, not the object start.

Fallback is *per request and whole-GET*. RGW never mixes pushed and
streamed stripes in one response; the restart rewrites everything. So the
client contract is binary: either `x-amz-rdma-reply: 200` and all bytes are
in the window, or the body has everything.

### 17.17 Worked example: a 64 MiB GET, replicated pool

The client registers a 64 MiB window and sends `GET /bucket/model.bin` +
`x-amz-rdma-token`. RGW's manifest walk yields 16 stripe reads of 4 MiB
(`rgw_obj_stripe_size`), throttled 4 at a time by the 16 MiB aio window.

```text
Client
  |  GET + token (window: 64 MiB)
  v
RGW: eligible -> PASSTHROUGH
  |  16 stripe reads, each: op.read(0, 4M)
  |                         op.set_rdma_delivery(token, stripe_index*4M, CRC)
  v
Objecter: 16 MOSDOp v10 -> primaries of 16 PGs (spread over the cluster)

OSD a (stripe 0):  BlueStore read 4M -> linear_plan(0*4M, 4M)
                   -> RDMA_WRITE ---------------> Client[ 0M.. 4M)
OSD b (stripe 1):  BlueStore read 4M -> linear_plan(1*4M, 4M)
                   -> RDMA_WRITE ---------------> Client[ 4M.. 8M)
OSD c (stripe 2):  ...          -> RDMA_WRITE --> Client[ 8M..12M)
  ...                                    (up to 4 stripes in flight)
OSD p (stripe 15): ...          -> RDMA_WRITE --> Client[60M..64M)
```

Reply path, per stripe:

```text
MOSDOpReply    outdata empty, oob_results[0] = (bytes=4M, crc64, CRC64NVME|COMBINABLE)
Objecter       copies it into the stripe's rdma_slots entry
flush_rdma()   no inline data
after drain    16 x 4 MiB = 64 MiB = total_len; fold 16 combinable CRCs in
               stripe order; compare with stored crc64nvme attribute
```

```text
HTTP/1.1 200 OK
Content-Length: 0
x-amz-rdma-reply: 200
x-amz-rdma-bytes-transferred: 67108864
```

By the interlock (§17.12), every byte was in the window before this
response was formed.

**Now OSD c cannot push** — built without `WITH_OSD_CUOBJ`,
`osd_cuobj_enabled` off, or `rdma_ucm` missing so its RDMA session never
started. (A single *pre-Umbrella* OSD cannot cause this: an OSD older than
`require_osd_release` cannot join, and below umbrella the Objecter never
attaches descriptors at all — then *every* stripe arrives inline and the
same fallback runs.)

```text
stripe 2 returns as a normal inline read
  -> flush_rdma() returns -EOPNOTSUPP
  -> RGW drains the other stripes
  -> descriptors did reach OSDs: wait the fence (5 s lease + 3 s drain at defaults)
  -> clear the descriptor params, re-run the same iterate():
       staged (one gateway RDMA_WRITE of the re-read 64 MiB)
       or plain HTTP with x-amz-rdma-reply: 501
  -> stripes 0 and 1, already in client memory, are rewritten with the same bytes
```

The client sees one slower GET, nothing else.

### 17.18 Performance implications

The PR reports **no benchmark numbers**. Everything below is expected, not
measured. The traffic picture is in §17.2.

* Per-GET fabric traffic halves; the OSD→RGW hop disappears.
* Gateway memory: no per-request full-object staging buffer. Staged mode
  needs `total_len` of registered memory per in-flight GET; passthrough
  needs zero.
* Gateway CPU: no data-path memcpy; the checksum is offloaded to the OSDs.
* Aggregate GET bandwidth scales with OSD count; gateways are sized for the
  control plane.
* GPU-direct: client windows can be GPU memory (GPUDirect), so an S3 GET
  lands in the accelerator with no bounce through host memory anywhere.

Current costs:

* **The OSD op worker blocks** in `execute_plan()` until the batch drains
  (bounded by the transport's retry budget; worst case 60 s). Submissions
  are already batched and async; moving the wait off the reply path is
  planned follow-up work. Until then, RDMA pushes occupy op threads the way
  slow disks would.
* **One staging memcpy per stripe** on the OSD (reply bufferlist →
  pre-registered buffer). **The current implementation is not zero-copy.**
  The planned fix registers the BlueStore hugepage read-buffer pool
  (#43849's `ExplicitHugePagePool`) with the NIC, so BlueStore reads land in
  NIC-registered memory and the copy disappears:

```text
today:    NVMe --DMA--> BlueStore buffer --memcpy--> registered staging
              buffer --NIC DMA--> fabric --> client memory
planned:  NVMe --DMA--> registered hugepage pool --NIC DMA--> client memory
```

* **Multi-initiator writes into one client window** (several OSDs, one
  token) are supported by the DC transport's architecture and validated per
  op against the token's range. But NVIDIA's docs never state this in one
  sentence, so the PR wants a 2-OSD hardware PoC before it leaves RFC.

### 17.19 Commits and data structures

The 30 commits, grouped by architectural layer (not in order). The
critical-path symbols and files are in the §17.4 flow.

```text
Layer                     Commits          Files / what
-----                     -------          ------------
1 cuObject foundation     39b629512d0      rgw_cuobj.{h,cc}: RGWCuObjServer
  (staged mode, #70458)   380e4965606      singleton, staged GET/PUT,
                          5249f35695d      buffer pool; host-prereq docs

2 token parsing           c6e84042dfd      common/rdma_token.{h,cc}:
                                           parse_rdma_token(), 512-byte cap

3 client API              a783aaa0833      READ_RDMA op (interim, later
                          59a1146c2d0      removed); delivery_t on MOSDOp
                          3d04739da77      v10; set_rdma_delivery(); per-op
                                           descriptor vector

4 OSD execution           1c134229c6c      osd_cuobj.{h,cc}: OSDCuObj,
                          e07b3f8d7d7      execute_plan(); oob_placement:
                          7fa7cc2b2b1      the 3 plan builders; the
                                           complete_read_ctx() shim

5 RGW passthrough         ba5581dbb95      rgw_op/rgw_rados/rgw_sal:
                          15d3ad0d215      mode ladder, SAL contract,
                          73da85bb4e4      fence, fallback restart

6 split-read fan-out      4160c0e70f4      SplitOp descriptor fan-out;
                          84a605bf48f      standalone replica-wrap
                                           aliasing bug fix

7 correctness + CRC       0000b837eb2      pool rdma_delivery_lease
                          80411d18b35      option (mon + osd_types);
                          b00e063bc28      lease-by-initiation semantics;
                          4043ee33b7c      readable_until re-check;
                          62d6ff9fbc3      CRC64-NVME: common/crc64nvme,
                          dc122831b48      wire results, OSD compute,
                          5dc6c526024      RGW verify, validity vs
                          4d692571a4d      combinability, per-range
                          a1901149c4f      fold for interleaves
                          1a87a64b95b
                          96e4384b03b      direction-neutral descriptor

8 docs / tests / build    51968f85187      doc/radosgw/s3-rdma.rst;
                          0ea269fec0a      unittest_rdma_delivery (pins
                          2c428782d38      wire bytes), unittest_oob_
                          6f56bc418d1      placement (ECStripeIterator
                                           oracle), unittest_rdma_token,
                                           RdmaDeliveryInlineFallbackPP
```

Data structures:

```text
Structure                  Layer          Purpose
---------                  -----          -------
RDMA token (opaque str)    client/RGW     names the registered client window
                                          (raddr:rsize:rkey:... + dc_key auth)
delivery_t                 MOSDOp v10     tells the OSD where the op's bytes
                                          go: token + base_offset + flags
placement_plan             OSD            (local_ofs, client_ofs, len) triples
                                          mapping reply bytes to the window
oob_result_t               MOSDOpReply v9 bytes pushed + crc64 + flags +
                                          per-range CRCs (0 bytes = inline)
crc_range_t                reply/client   (ofs, len, crc64) — the foldable
                                          unit for interleaved layouts
rdma_delivery_lease        pool option    OSD-enforced initiation bound;
                                          clients size the fence from it
dc_key                     cuObject       cluster-wide DC auth key
                                          (osd_cuobj_dc_key = client's
                                          rdma_dc_key); token+key = write
                                          access to the window
rdma_delivery_result       librados       public mirror of oob_result_t
get_obj_data.rdma_slots    RGW            per-stripe results, logical order
```

### 17.20 Key takeaways

1. **RGW leaves the GET data path.** It keeps the control plane (auth,
   manifest, HTTP, accounting). Bytes go OSD→client once; GET bandwidth
   scales with OSDs, not gateways. A passthrough gateway needs no RDMA
   hardware.
2. **The descriptor is a message field, not an op.** The interim
   `CEPH_OSD_OP_READ_RDMA` was dropped on purpose: an unknown op fails, an
   ignored advisory field becomes a normal read. This choice is why
   mixed-version clusters need "no ceremony".
3. **Every refusal ends in inline data** — old OSD, disabled feature,
   expired lease, retransmit, unknown flags, RDMA failure, laggy PG. RGW
   runs one fallback ladder off it.
4. **The hook is at the reply chokepoint (`complete_read_ctx`), not in the
   op table.** That is why plain EC pools work with zero client changes.
5. **Placement plans separate layout math from transport.** Pure
   `(local_ofs, client_ofs, len)` builders — linear, sparse,
   EC-chunk-interleaved — are tested against `ECStripeIterator`; EC
   client-side reassembly becomes NIC address arithmetic.
6. **One-sided RDMA + at-least-once RPC needs explicit fencing:**
   push-before-reply, inline retransmits, a pool-level initiation lease,
   and an RGW fence of lease + transport drain before any fallback rewrite.
7. **Integrity moves to where the data is:** OSDs CRC64-NVME each pushed
   range; RGW folds ranges in window order and checks the stored
   full-object checksum before the HTTP response commits, even for
   interleaved EC-direct layouts.
8. **Not zero-copy and not async on the OSD yet:** one staging memcpy per
   stripe, and an op worker parked until the batch drains. The follow-ups
   (NIC-registered BlueStore hugepage read buffers, off-worker completion)
   would make it a true fast path.
9. **New knobs:** pool `rdma_delivery_lease`;
   `rgw_cuobj_osd_passthrough`, `rgw_cuobj_crc64nvme`,
   `rgw_cuobj_fence_drain_ms`; `osd_cuobj_enabled`, `osd_cuobj_rdma_ip`
   (must name the RDMA interface), buffer pool sizing, `osd_cuobj_dc_key`;
   and `ceph daemon osd.N cuobj status` for the interlock counters.
10. **Still an RFC:** no benchmark numbers, crimson out of scope, EC-direct
    sparse reads inline, and the multi-initiator single-window pattern
    awaits a 2-OSD hardware PoC on ConnectX-5+.

# Part V — Crimson OSD

## 18. PR #75473 — `crimson_cpu_placement`: a Crimson OSD that pins its own reactors

[PR #75473](https://github.com/ceph/ceph/pull/75473) · by Dan van der Ster,
3 commits at `c56436dd4de` (base main `ceea1fd2cfd`), tracker
[#84567](https://tracker.ceph.com/issues/84567) · affects: Crimson OSDs with
`crimson_cpu_placement` set to `auto` or `auto_whole_cores` (default `none`
changes nothing) · component: `src/common/cpu_placement.cc`,
`src/crimson/osd` · Status: open; I reviewed it and ran it on a 2-socket
EPYC 9124 box (8 L3 domains, SMT) on 2026-12-17. Findings below are mine and
are not posted on the PR yet.

### 18.1 The story in one view

A Crimson OSD runs one reactor thread per CPU. Today the reactors float
unless the admin writes a `crimson_cpu_set` for every OSD. The PR lets each
OSD pick its own CPUs from the host topology and claim them with lock
files. The idea works. Three things hold it back: OSDs that start together
can pick the same cores, BlueStore threads all land on one CPU, and the
default fill order did not win in my runs.

```
    early-config child             parent crimson-osd             run_dir
    ------------------             ------------------             -------
#1  read config from mon
    crimson_cpu_num = N
    placement = auto      ──────►  auto_cpu_num = N
#2                                 read /sys: core, L3, NUMA
                                   of every allowed cpu
#3                                 flock EVERY free core   ────►  cpu-core-<n>.lock
#4                                 choose N cpus:
                                   emptiest L3 first,
                                   cores, then SMT siblings
#5                                 unlock cores not chosen ────►  (kept locks live
                                                                   as long as the OSD)
#6                                 "--smp N"  becomes
                                   "--cpuset a,b,.. --thread-affinity 1"
#7                                 seastar pins reactor i to cpu i
                                   BlueStore threads inherit
                                   reactor 0's single cpu   ✗
#8  fix: one host lock around #3–#5; give alien threads their own cpus
```

1. **Normal path (#1–#6).** The child only reports the reactor count. The
   parent picks the CPUs, so the locks live as long as the OSD. A crashed
   OSD frees its cores because `flock` dies with the process.
2. **Where it breaks, part 1 (#3, #5).** Between #3 and #5 one OSD holds
   the lock of every free core. A second OSD starting in that window sees
   no free core and falls back to sharing (§18.4).
3. **Where it breaks, part 2 (#7).** `--thread-affinity 1` pins reactor 0
   to one CPU. The BlueStore thread pool is created from that reactor and
   inherits its mask (§18.5).
4. **Cost.** Two OSDs on four cores with twelve cores idle; BlueStore random
   reads down 43% against no pinning at all.
5. **The fix (#8).** Serialize the claim with one host-wide lock, and place
   the alien threads on purpose (§18.7).

Map: §18.2 shows what the PR adds, §18.3 shows it working, §18.4 and §18.5
prove the two breaks, §18.6 measures the gain.

### 18.2 What the PR adds

| Commit | What | Size |
|---|---|---|
| `5792df459cb` | `src/script/placebench`: microbenchmark behind the fill order | +488 |
| `935435c6f69` | `common/cpu_placement`: read topology, choose, claim; 7 unit tests | +523 |
| `c56436dd4de` | `crimson_cpu_placement` option, wired into `crimson-osd` startup | +111 |

Two fill orders, shown for 8 reactors on a host where one L3 has 4 cores
with SMT (cpu `n` and `n+32` are siblings):

```
  L3 domain A                    L3 domain B
  core:    0    1    2    3      4    5    6    7
  sibling: 32   33   34   35     36   37   38   39

  auto              [0 1 2 3] + [32 33 34 35]      one L3, cores then siblings
  auto_whole_cores  [0 1 2 3] + [4 5 6 7]          two L3s, no siblings
```

`auto` keeps reactors close (cheap hand-off, shared cache). `auto_whole_cores`
gives every reactor a full core. With 4 reactors or fewer both give the same
CPUs here.

Other rules: the affinity mask from `sched_getaffinity` is respected, an OSD
prefers the L3 with the most free cores, and when no core is free it shares
one instead of failing to start.

### 18.3 It works when OSDs start one by one

Four OSDs, 4 reactors each, allowed CPUs 0-15,32-47 (socket 0), started by
`vstart.sh` one after another:

| OSD | `none` | `auto` |
|---|---|---|
| osd.0 | 0-15,32-47 (floating) | 0 1 2 3 |
| osd.1 | 0-15,32-47 | 4 5 6 7 |
| osd.2 | 0-15,32-47 | 8 9 10 11 |
| osd.3 | 0-15,32-47 | 12 13 14 15 |

Each OSD gets one L3 for itself, and logs
`cpu placement: reactors on cpus 12,13,14,15 (4 core lock(s) held)`. The 7
unit tests pass.

### 18.4 Break 1: OSDs that start together share cores

`claim()` locks every free core first and gives back the unused ones later:

```
   osd.0                                osd.1
   -----                                -----
   lock core 0..15  (all free)
                                        try core 0..15: all "taken"
   choose 0-3                           no free core -> share: take 0-3
   unlock 4..15                         (holds 0 locks)
   pinned to 0-3                        pinned to 0-3      12 cores idle
```

Same four OSDs as §18.3, but started at the same moment (three rounds):

| Round | osd.0 | osd.1 | osd.2 | osd.3 |
|---|---|---|---|---|
| 1 | 12-15 | 4-7 | 8-11 | 0-3 |
| 2 | **0-3** | 4-7 | **0-3** (0 locks) | 14,15,46,47 |
| 3 | **0-3** (0 locks) | **0-3** | 4-7 | 8-11 |

Two rounds out of three end with two OSDs on the same four CPUs. This is the
normal case at host boot, when systemd starts all OSDs together. An OSD that
shares holds no lock, so later OSDs cannot see it either.

A standalone build of `cpu_placement.cc` shows the same with 8 processes of 4
CPUs: every one of 5 rounds had three or four processes on CPUs 0-3.

### 18.5 Break 2: BlueStore threads all land on one CPU

Thread affinity of one OSD with BlueStore (alienstore), 4 reactors:

| Threads | `none` | `auto` |
|---|---|---|
| `reactor-0..3` | 0-15,32-47 | 0, 1, 2, 3 (one each) |
| 7 × `alien-store-tp` | 0-15,32-47 | **0** |
| 4 × `bstore_aio` | 0-15,32-47 | **0** |
| 4 × `rocksdb:low/high` | 0-15,32-47 | **0** |

The alien thread pool pins itself only when `crimson_bluestore_cpu_set` is
set. Otherwise its threads inherit the mask of the thread that creates them.
Before the PR that mask was "all allowed CPUs". With `auto` it is reactor 0's
single CPU, so 15 BlueStore threads and reactor 0 fight for one CPU.

This is a design gap, not a typo: the PR has to decide where these threads
go.

### 18.6 Is it effective?

Box: 2 × EPYC 9124 (16 cores, SMT, 4 cores per L3, every L3 is its own NUMA
node). OSDs on socket 0, four `rados bench` clients (4K, 32 threads each,
10 s) on socket 1. IOPS are the sum of the four clients.

| Setup | Metric | `none` | `auto` | `auto_whole_cores` |
|---|---|---|---|---|
| cyanstore, 4 OSD × 4 reactors (mean of 2) | write | 79.9k | 86.2k (+8%) | 85.4k |
| | rand read | 277.7k | 319.3k (+15%) | 319.6k |
| cyanstore, 2 OSD × 8 reactors (median of 5) | write | 80.0k | 78.4k (−2%) | 84.6k (+6%) |
| | rand read | 238.1k | 223.9k (−6%) | 243.6k (+2%) |
| BlueStore, 2 OSD × 4 reactors (mean of 2) | write | 10.6k | 9.5k (−10%) | not run |
| | rand read | 120.8k | 69.1k (−43%) | not run |

Reading the table:

- **Reactors fit in one L3's cores: a real gain**, +8% to +15%.
- **Reactors need SMT siblings: no gain from `auto`.** It used 4 cores plus
  their siblings and left 8 of the 16 allowed cores idle. `auto_whole_cores`
  was slightly ahead. These runs are noisy (one setting swung between 114k
  and 248k), so the ranking is weak.
- **BlueStore: worse than doing nothing**, because of §18.5.

The fill order comes from the PR's `placebench`. I reran it on this box:

| placebench cell | Result here | Says |
|---|---|---|
| two SMT threads / two cores | 0.92x | siblings are almost as good as cores |
| hand-off to another L3 / same L3 | 196 ns vs 42 ns | crossing an L3 costs 4.6x |
| two daemons in one L3 / split | 0.90x | sharing an L3 costs 10% |
| ring over two L3s / one L3 with SMT | 0.78x | packing wins |

So the microbenchmark says "pack", but `crimson-osd` did not get faster from
packing. A synthetic hand-off ring is not an OSD. The PR itself lists
"`crimson-osd` throughput on multi-L3 hardware" as not measured.

Limits of my numbers: cyanstore is in-memory, BlueStore ran on file-backed
devices, runs were 10 s, and the clients shared the host.

### 18.7 Review points

Ordered by weight. "Shown" means I reproduced it.

| # | Problem | Suggested fix | Shown |
|---|---|---|---|
| 1 | Simultaneous start: OSDs share cores (§18.4) | one host-wide lock around the claim, or choose first and lock only what is kept | real OSD |
| 2 | BlueStore threads pinned to reactor 0's CPU (§18.5) | choose CPUs for alien threads too, or refuse `auto` when `crimson_bluestore_cpu_set` is unset | real OSD |
| 3 | Default fill order not backed by OSD numbers (§18.6) | measure `crimson-osd`, or make `auto_whole_cores` the default | real OSD, noisy |
| 4 | Lock file cannot be opened: all OSDs silently pick the same first CPUs | warn and stay unpinned | standalone |
| 5 | Root-created lock files (0644, opened `O_RDWR`) give `EACCES` to a non-root OSD, which then hits #4 | open with `O_RDONLY` and `O_CREAT` | standalone |
| 6 | Claim fails (`-ERANGE`): OSD runs unpinned but keeps the core locks | close the fds on the error path | standalone |
| 7 | Host full: every extra OSD lands on the same lowest cores | spread the fallback, or leave it unpinned | standalone |
| 8 | Lock named after the first *allowed* thread, so OSDs with different masks both claim one physical core | name the lock after the core id | standalone |
| 9 | A sysfs error while iterating throws and aborts startup | iterate with `increment(ec)` | code reading |

`vstart.sh --crimson-balance-cpu` already computes a `crimson_cpu_set` per OSD
from outside. The PR moves that choice into the OSD, which is what cephadm
hosts need; the cover letter could say so.

### 18.8 Takeaways

1. **The approach is doable.** Reading `/sys`, choosing by L3 and SMT, and
   rewriting `--smp` into `--cpuset` all work in a real `crimson-osd`.
2. **"Lock everything, then release" is not a claim protocol.** A try-lock
   that briefly over-locks makes every concurrent starter see a full host.
3. **Pinning the reactors pins everything created from them.** Any thread
   pool that inherits affinity must be placed on purpose.
4. **A failure path that still pins is worse than no pinning.** When the
   lock dir is missing or the host is full, all OSDs pile onto the same
   lowest CPUs.
5. **A microbenchmark picks a hypothesis, not a default.** `placebench`
   favours packing; the OSD on the same box did not.
6. **Test the boot case.** "Two OSDs started by hand" hides the race that
   "all OSDs started by systemd" hits most of the time.

#### Code references

At the PR tip `c56436dd4de`:

- `src/common/cpu_placement.cc:49` `load_topology()`, `:91`
  `group_domains()`, `:117` `choose()`
- `src/common/cpu_placement.cc:158` `try_lock_core()` (`:164` the
  `O_RDWR | O_CREAT` open), `:178` `claim()` (`:196` locks every free core,
  `:208` sorts domains by free cores, `:257` returns `-ERANGE`)
- `src/crimson/osd/main_config_bootstrap_helpers.cc:265` child reports
  `auto_cpu_num`, `:403` `apply_cpu_placement()`, `:434` the `--cpuset`
  rewrite
- `src/crimson/osd/main.cc:93` the call in the parent
- `src/crimson/os/alienstore/thread_pool.cc:27` alien threads pin only when
  a cpuset is given

{% include mermaid.html %}
