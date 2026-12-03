---
title: "Ceph OSD Memory: Keep Read-Once Data Out of the Caches"
description: "Why a Ceph OSD runs up to its memory target under scrub, recovery and RGW writes although almost nothing it caches is used again, and three changes, measured A/B with each workload on a new cluster, that cut the peak RSS by up to 70%: recovery pushes read with DONTNEED, and admission control for the onode cache and the RocksDB block caches."
category: storage
tags: [ceph, memory, memtop, osd, bluestore, rocksdb, onode, cache, scrub, recovery, rgw, prioritycache, tcmalloc, patch]
---

* TOC
{:toc}

The [previous post]({% post_url 2026-10-28-ceph-memory-under-load %}) measured
a two-NVMe Ceph cluster under twelve workloads and found the OSD at or over
its 4 GiB `osd_memory_target` in RGW small-object writes, RGW reads, recovery
and deep scrub. This post explains why, and tests three changes to Ceph on the
same machine, A/B against the unchanged build, with everything else equal.

The short version: the OSD's caches fill up with things that are used once
and never again. Deep scrub and backfill touch every object once; RGW writes
create objects that are not read back in the same phase. Every onode they
touch goes to the front of the onode cache, every RocksDB block they read goes
to the front of the block cache, and the memory tuner, which only looks at how
recently something was used, hands them the whole budget. Keeping read-once
data out of the caches until it proves useful cuts the deep-scrub peak from
4.30 to 1.28 GiB, the recovery source's from 3.72 to 2.58 GiB and the RGW
4 KiB PUT peak from 4.74 to 2.08 GiB. Client throughput, recovery time and
scrub time are unchanged within 3%, or better.

Background on the caches and the tuner:
[Explaining Ceph's memory management]({% post_url 2026-10-21-ceph-memory-management %}).

## 1. The results in one view

**Motivation.** This work is for RGW deployments of the Dropbox kind:
dense object-storage hosts running many OSDs, where memory per OSD is a
direct cost and the workload is RGW writes and reads. An OSD that sits at
its `osd_memory_target` through every such phase leaves nothing to lower,
so the aim is a lower peak under RGW load, with deep scrub and recovery,
which run on the same hosts, in scope too. With the changes the OSD's peak
under RGW writes is about half the target at the same throughput, and its
reads hit the data cache as well or better (§1, §6), so it becomes possible
to lower `osd_memory_target` for RGW workloads without hurting performance.
Such deployments keep the data pool erasure coded; §4.6 repeats the
measurements on a 4+2 pool, where the changes hold up and recovery shows
one gap.

Peak RSS (GiB; osd.0 unless noted), the unchanged build against the final
patches of §3. Every run starts on a new cluster (`vstart -n`, both NVMe
drives discarded, then formatted) and the two runs of a pair were made back
to back; §4.5 has the details and a second set of pairs.
`osd_memory_target` is 4 GiB.

| Workload | Before | After | Change | Throughput before → after |
|---|---:|---:|---:|---|
| Deep scrub, all PGs, osd.0 / osd.1 | 4.30 / 4.34 | **1.28 / 1.28** | −70% | 420 s → 404 s for all PGs |
| Recovery, source OSD (osd.0) | 3.72 | **2.58** | −31% | clean after 287 s → 292 s |
| Recovery, target OSD (osd.1) | 1.97 | **1.61** | −18% | degraded 4K writes 88.2k → 87.0k IOPS |
| RGW PUT 4 MiB | 2.12 | **1.57** | −26% | 1152 → 1177 MiB/s |
| RGW PUT 4 KiB | 4.74 | **2.08** | −56% | 8472 → 8459 obj/s |
| RGW GET 4 MiB | 4.37 | 4.09 | −6% | 2187 → 2408 MiB/s |
| RGW GET 4 KiB | 3.62 | 2.81 | −22% | 3091 → 3091 obj/s |
| RBD write 4 MiB | 1.61 | 1.60 | −1% | 1374 → 1406 MiB/s |
| RBD write 4 KiB | 2.34 | 2.23 | −5% | 33.9k → 32.8k IOPS |
| RBD read 4 KiB | 3.55 | 3.57 | +1% | 174k → 169k IOPS |
| RBD read 4 MiB | 4.35 | 4.53 | +4% | 4320 → 4407 MiB/s |

RBD is not one of the workloads the changes aim at; it is the check that a
hot set is still cached and that throughput holds. No throughput figure moved
by more than 3%, except where the patches made it faster.

![peak RSS per workload, unchanged build against the final patches, each run on a new cluster, with the time or throughput of each run]({{ site.baseurl }}/assets/images/ceph-osd-mem-admission-peaks-load.png)

§4.1–§4.4 measured the first version of the patches on one cluster that was
restarted, not recreated, before each run, on a data set that grew to about
6 million small objects; a code review then led to a stricter onode rule and
fixes in the block cache (§3.2, §3.3). Those runs explain the mechanisms
step by step; their numbers are close to these (deep scrub 4.35 → 1.57 GiB,
RGW PUT 4 KiB 4.65 → 2.09 GiB).

## 2. Why the OSD fills its target

### 2.1 The tuner gives the caches whatever has demand

The OSD's memory tuner (PriorityCache) splits a budget between four caches:
the BlueStore data and meta (onode) caches and the two RocksDB block caches.
It measures how much memory tcmalloc has mapped, and when that is below the
target it raises the budget; when above, it cuts it. Each cache asks for bytes
by how recently its entries were used: an entry used in the last second ranks
higher than one used a minute ago. Nothing in this asks whether an entry was
used *twice*. So any workload that keeps touching new objects has unbounded,
top-ranked demand, and RSS goes to the target and stays there.

```
 scrub / backfill / RGW PUT touch object after object, each one once
        │
        ▼
 every onode → front of the onode cache        every block read → front of the block cache
        │                                                │
        ▼                                                ▼
 "used in the last second" → highest priority in the tuner's age bins
        │
        ▼
 tuner: mapped < target → give them more ──► RSS climbs to the target (and over it:
                                             the tuner's budget counts only half of
                                             what a small object's onode really costs)
```

### 2.2 A cached onode costs twice what the tuner counts

memtop's "heap, not in any mempool" row tracked the onode cache one for one in
every run: when the tuner trimmed onodes from 1.20 to 0.77 GiB during the
scrub of the previous post, the untracked heap fell from 1.35 to 0.92 GiB, the
same 0.43 GiB. The mempools count `sizeof` of the onode structures; the
object names (two copies, one in the onode and one in the lookup map), the
`std::map` nodes and the allocator's size-class rounding are outside them.
For RGW-sized objects the real cost is about 2× the counted bytes.

This is what the RGW 4 KiB PUT peak was made of, in the unchanged build, at
the sample where osd.0 reached 4.72 GiB (RGW PUT 4K run alone after a
restart):

| Part of osd.0 at its peak | GiB | Note |
|---|---:|---|
| onode cache, as the mempools count it | 1.34 | onodes of objects written in this phase, never read back |
| heap not in any mempool, the onodes' untracked twin | 1.64 | |
| RocksDB memtables | 0.74 | not under the tuner |
| RocksDB block caches | 0.27 | |
| PG log | 0.19 | |
| tcmalloc free lists (holes) | 0.35 | |
| everything else | 0.19 | |
| **RSS** | **4.72** | heap in use 4.34 |

63% of the peak is onodes that nothing will use again. The tuner budgeted
them as 1.34 GiB and got 2.98.

### 2.3 The same thing one level down: scanned blocks

Once the onode cache stopped taking read-once onodes (§3.2), the recovery
peak barely moved: the source OSD went from 4.12 to 3.94 GiB. Its RocksDB
onode block cache had grown from 0.12 to 0.89 GiB (values at the RSS-peak
sample). Backfill lists each PG's objects (an iterator over the onode keys)
and then loads each onode (a single-key read): every block it reads is put
into the block cache (RocksDB's `fill_cache`, on by default), is "recent",
and the tuner, with the onode cache no longer asking, hands the
block cache the freed room. The same happened in deep scrub, where the block
cache for omap reached 2.00 GiB.

### 2.4 What the tcmalloc holes are, and are not

The previous post's largest single consumer was tcmalloc's central free list,
up to 2.19 GiB. That memory appears when the tuner *cuts* a cache under churn:
the evicted onodes leave holes in spans that still hold live objects of the
same size class, so the memory is freed by Ceph but not returned by the
allocator. The holes are a symptom of filling and then cutting, not the cause
of the peak: at the RGW PUT 4K peak above, the heap in use was 4.34 GiB and
the holes 0.35 GiB. Stop the filling and the holes shrink too (§4: 1.99 →
0.22 GiB in RGW PUT 4K, 2.13 → 0.20 GiB in scrub).

## 3. The changes

Three patches, together about 300 lines. They are listed in §7.

### 3.1 Recovery reads with `FADVISE_DONTNEED`

`RecoveryHandle::cache_dont_need` exists to make recovery reads bypass the
data cache. It defaults to false, and nothing in the tree ever sets it true,
so the first chunk of every push (the whole object up to
`osd_recovery_max_chunk`, 8 MiB) is read without any fadvise flag and
BlueStore keeps it in its buffer cache. During backfill the source OSD's data
cache grew from 0 to 1.05 GiB this way, and the tuner trimmed onodes to make
room for it.

The patch makes the flag default to true and clears it only in
`maybe_kick_recovery`, where a client op is waiting for the object and will
read it next. Data cache during recovery: 1.05 → 0.00 GiB.

Only the replicated backend reads the flag. Both erasure-code backends issue
their recovery reads with no fadvise flag at all: `ECBackendL`, the backend
new EC pools get by default, passes 0 for them, and the new `ECCommon` read
request leaves its default, also 0. So on an EC pool the OSDs that serve a
shard reconstruction still cache what they read for it. §4.6 measures this
and the fix, the same flag in those two places, as a fourth patch, the
second commit of the PR (§7).

### 3.2 Onode cache: admit on the second use

The onode cache is one LRU per shard. The patch gives each shard a second
list, *probation*, a first-in-first-out queue bounded to
`bluestore_onode_cache_probation_ratio` of the shard (default 0.1):

```
 onode cache shard                       newest ◄──────────────────── oldest
 ┌─────────────────────────────────────────┬────────────────────────────────┐
 │ main LRU: onodes used again later       │ probation FIFO: used once so far│
 │ (trimmed by the tuner's budget)         │ (≤ 10% of the shard, trimmed   │
 │                                         │  first, even under the budget) │
 └─────────────────────────────────────────┴────────────────────────────────┘
      ▲                                           │
      │ promoted: used in two LATER age bins       │ not promoted: used once, or
      └───────────────────────────────────────────┘ only again within the same second
```

An onode enters probation when its first use ends. The touches of one op
sequence (stat, getattrs, read, omap, all within milliseconds) fall into the
same one-second age bin and do not count. Uses in two later bins promote it
to the main LRU, which behaves as before; a single later use does not,
because a scan that lists objects and then reads them (backfill), or reads a
large object in several strides (scrub), gives each object exactly one. One
pass over many objects — scrub, backfill, RGW writes — therefore recycles the
probation segment instead of filling the cache, while an object touched again
over a few seconds is kept. Probation holds at least what came in during the
last four age bins, so every onode gets a few seconds to be used again
however small the tuner has made the shard: under a scan the tuner's budget
for the onode cache follows the binned onodes, which are then probation
itself, and a fixed share of that would shrink toward nothing. It also holds
at least 1024 onodes per shard: a backfill scan reads up to 512 objects of
one PG, which all land in one shard, and pushes them over the next seconds. A
new perf counter, `onodes_probation`, shows the split; the age bins now also
rotate when the autotuner is off, since promotion needs them.

The first version of this patch promoted on the first later use. It was
measured in §4.1–§4.4; the final rule is re-tested in §4.5.

A review of the PR found that the four-bin guarantee is measured with the
shard's age bins, which count the hot set's touches as well as arrivals, so
beside a hot set a scan can still push the hot set out; §10 has the
mechanism and the fix.

### 3.3 RocksDB block caches: admit on the second later use

Ceph's `binned_lru` block cache gets the same treatment: new blocks go to a
probation tail bounded to `rocksdb_cache_probation_ratio` of the capacity
(default 0.1), and their bytes are left out of the tuner's age bins, so the
tuner sees them at its lowest priority and does not grow the cache for them.

A block, too, is promoted only when it has been used in two *different*
later age bins. The first version of the patch promoted a block on its first
later use; the onode block cache then still grew to 1.15 GiB in scrub. The
reason is geometry: an onode block holds about eight onodes and a scrub chunk
is fifteen objects, so nearly every block is touched once by one chunk and
once more, seconds later, by the next. That single later use is not reuse. A
block that is really hot — a bucket index, a PG's metadata — is used in many
bins and is promoted within a few seconds either way.

Two details keep probation useful at the edges. It is trimmed on every
insert, including blocks that RocksDB inserts through a handle (most of
them), not only at the tuner's five-second balance. And when the main pool
fills the whole capacity, eviction takes the main pool's oldest block while
probation is below half its share, so new blocks keep getting their chance;
otherwise a full main pool would evict every newcomer before its second use
and never follow a change in the working set. The kv caches' age bins rotate
without the autotuner too.

### 3.4 What each change removed

Deep scrub, osd.0 at its peak, GiB (same 6 million objects; the unchanged
column is the clean repeat of §4.1):

| Consumer | Unchanged | + onode admission | + block admission |
|---|---:|---:|---:|
| onode cache (counted) | 1.48 | 0.13 | 0.21 |
| heap not in any mempool (onodes' twin) | 1.77 | 0.48 | 0.42 |
| RocksDB block cache (omap, the default column family) | 1.72 | 2.00 | 0.12 |
| RocksDB onode block cache | 0.58 | 0.69 | 0.23 |
| tcmalloc free lists | 2.13 | 0.29 | 0.20 |
| **RSS peak** | **4.35** | **3.34** | **1.57** |

With the onode cache out of the way, the tuner moved the room to the block
caches (1.72 → 2.00). Only when the block caches also refuse read-once blocks
does the OSD stop at what the workload really needs.

## 4. Per workload

### 4.1 Deep scrub

Five runs on the same data, each after a cluster restart:

| Run | osd.0 | osd.1 | Duration | Note |
|---|---:|---:|---:|---|
| unchanged | 4.59 | 4.52 | 639 s | this run also wrote digest fixes (memtables 0.64) |
| onode admission (§3.2) | 3.34 | 3.14 | 622 s | |
| + block admission, first version | 3.60 | 3.27 | 627 s | onode block cache 1.15 GiB of straddling blocks; also digest fixes |
| unchanged, repeated | 4.35 | 4.46 | 616 s | digests present: the clean baseline |
| + block admission, second use (§3.3) | **1.57** | **1.58** | 633 s | |

A deep scrub writes digests for objects older than two hours that have
none, so the first scrub after a bulk write also writes: that is the
0.55–0.64 GiB of memtables in two runs. The clean pair is the last two rows.

### 4.2 Recovery

osd.1 is stopped, 32 GiB of 4 MiB writes and 90 s of 4 KiB random writes
land on osd.0 alone, then osd.1 returns and 177 PGs recover (113 from their
logs, 64 by backfill). osd.0 is the source, osd.1 the target.

| Run | osd.0 (source) | osd.1 (target) | Clean after | Note |
|---|---:|---:|---:|---|
| unchanged | 4.12 | 2.63 | 363 s | data cache 1.05 (push reads), onode block cache 0.12 at the peak sample |
| §3.1 + §3.2 | 3.94 | 2.00 | 347 s | data cache 0.00, onode block cache 0.89 at the peak sample: the room moved |
| §3.1 + §3.2 + §3.3 | **3.10** | **1.33** | 333 s | onode block cache 0.16, data cache 0.00 |

The degraded write phase before it went from 4.13 to 3.30 GiB at 86.0k →
84.1k IOPS. What stays on the source is real: 1.3 GiB of onodes and extent
maps of the 32 thousand RBD objects that the random writes fragmented and
touched again and again, kept, correctly, in the main LRU.

### 4.3 RGW

Four phases on fresh buckets, 180 s each: PUT 4 MiB, PUT 4 KiB, GET 4 MiB,
GET 4 KiB. The buckets of the first two runs were removed afterwards; the
last run kept its, as nothing followed it.

| Phase | Unchanged | §3.1 + §3.2 | all three | Throughput, unchanged → §3.2 → all |
|---|---:|---:|---:|---|
| PUT 4 MiB | 2.96 | 1.59 | **1.38** | 1182 → 1069 → 1170 MiB/s |
| PUT 4 KiB | 4.65 | 2.26 | **2.09** | 8043 → 8361 → 8411 obj/s |
| GET 4 MiB | 4.30 | 4.00 | 4.19 | 2245 → 2332 → 2834 MiB/s |
| GET 4 KiB | 4.01 | 3.76 | 3.50 | 3091 → 3091 → 3091 obj/s |

- **PUT 4 KiB.** The written objects' onodes were 2.76 GiB of the 4.65 GiB
  peak (2.98 of 4.72 in §2.2's run); with admission they are 0.11 GiB
  counted and 0.34 untracked, and what remains is RocksDB's memtables
  (0.71 GiB), outside the tuner.
- **The GETs** stay near the target for a legitimate reason: the data cache
  (2.14 GiB in both phases) holds a working set the benchmark reads again
  and again (2,500 objects, 10 GiB; §6) and serves about 30% of the read
  bytes over the phase, 40% once it is full. The free lists are smaller too
  (1.69 → 0.36 GiB in GET 4 MiB), because the onode cache no longer churns.
- **The PUT 4 MiB dip** in the middle column (1069 MiB/s) was measured right
  after a 23-minute deletion of 1.5 million objects, with RocksDB compacting
  the tombstones; the run with all three changes, with no such neighbour, is
  back at 1170 MiB/s.

### 4.4 RBD: the hot-set check

RBD has a hot set: fio touches the same 32 thousand 4 MiB objects over and
over, so their onodes must be promoted and kept, or every op would miss. It
is also the throughput check. Four images; a 4 MiB sequential fill (about
105 s), then 4 KiB random writes, 4 KiB random reads and 4 MiB reads, 180 s
each; five runs on the same images after restarts (the unchanged build
twice, §3.1 + §3.2 once, all three twice), so the change can be read
against the run-to-run spread.

Peak RSS of osd.0, GiB:

| Phase | Unchanged | Unchanged, again | §3.1 + §3.2 | All three | All three, again |
|---|---:|---:|---:|---:|---:|
| write 4 MiB | 2.72 | 2.47 | 2.03 | **1.36** | **1.38** |
| write 4 KiB | 3.50 | 3.41 | 3.87 | **2.85** | **2.92** |
| read 4 KiB | 4.07 | 3.88 | 4.11 | 4.12 | 4.09 |
| read 4 MiB | 4.89 | 4.72 | 4.69 | 4.44 | 4.68 |

Throughput, fio over the four images:

| Phase | Unchanged | Unchanged, again | §3.1 + §3.2 | All three | All three, again |
|---|---:|---:|---:|---:|---:|
| write 4 MiB, MiB/s | 1247 | 1181 | 1344 | 1267 | 1234 |
| write 4 KiB, IOPS | 34.5k | 34.7k | 34.4k | 33.7k | 33.3k |
| read 4 KiB, IOPS | 175k | 156k | 150k | 167k | 155k |
| read 4 MiB, MiB/s | 4599 | 4524 | 4505 | 4576 | 4390 |

- **The hot set is kept.** The onode cache holds 0.92–0.93 GiB in read 4 KiB
  on every build: each object is touched several times a second and is
  promoted within its first second on probation.
- **Memory.** Write 4 MiB loses half its peak (32 thousand onodes written
  once, in sequence, never touched again in the phase); write 4 KiB loses
  16%; the reads stay at the target, since the data cache fills as before.
  With §3.1 and §3.2 alone, write 4 KiB *rose* to 3.87 GiB: the block caches
  took the room the onode cache gave back, as in recovery (§2.3), until §3.3
  bounded them.
- **Throughput.** The two unchanged runs differ by 11% in read 4 KiB (175k
  against 156k IOPS) and 5% in write 4 MiB. Every number of the changed
  builds falls inside that spread, except write 4 KiB, 2–4% below.

### 4.5 Re-test of the final patches, each workload on a new cluster

A review of the three patches changed four things: onodes are promoted
after two later uses, not one, and probation has a floor (§3.2); the block
cache trims probation on every insert, keeps it at least half full when the
main pool is evicted, and rotates its age bins without the autotuner
(§3.3); and `maybe_unpin` works on the shard an onode was moved to during a
PG split (a pre-existing race). Three re-tests went into the floor, on the
data set as it had grown by the end of §4.3 (about 7.5 million small
objects, 1.5 million more after each RGW run):

| Probation floor | Memory | Cost |
|---|---|---|
| 1024 onodes per shard | RGW PUT 4 MiB peak 2.13 GiB instead of 1.38: 32 thousand onodes of 4 MiB objects, each with about 12 KiB of extents and blobs, are 0.6 GiB | none |
| 256 per shard | scrub 1.40 GiB, recovery 1.56 GiB | recovery clean after 484 s instead of 358, degraded 4K writes −16%; RBD read 4 KiB 130k IOPS instead of 156–175k |
| time only: the last four age bins of arrivals | as above | recovery 537 s; RBD read 4 KiB 140k IOPS |
| **final: last four bins, and at least 1024 per shard** | tables below | none measured |

The 256 floor cost time because a backfill scan reads up to 512 objects of
one PG into one shard and pushes them over the next seconds: half were
evicted before their push, and the RBD hot set lost onodes before their
second use the same way. The time rule alone shrank to nothing under a
scan, since the tuner's budget follows the binned onodes, which under a
scan are probation itself. The scrub times of these re-tests (1162, 1366,
1617 s) tracked the growing object count, not the patch; an earlier draft
blamed the patch and was wrong.

The final build was then measured against the unchanged one with every
workload on a cluster created from scratch (`vstart -n`), twice: once with
the drives only formatted, once with both discarded (`blkdiscard`) and left
alone for 30 s first, so the SSDs' garbage collection is the same within a
pair. Scrub and recovery get their data unrecorded first (the four RBD
images filled, 128 GiB; for scrub also 180 s of RGW PUT 4 MiB and of PUT
4 KiB, about 52 thousand big and 1.6 million small objects), then a daemon
restart and the recorded phase; RBD and RGW run their four phases on the
empty cluster, as in §4.3 and §4.4.

The pairs on discarded drives:

| Workload | Unchanged | Final patches | Change | Load, unchanged → final |
|---|---:|---:|---:|---|
| Deep scrub, osd.0 / osd.1 | 4.30 / 4.34 | **1.28 / 1.28** | −70% / −70% | 420 s → 404 s |
| Recovery, source / target | 3.72 / 1.97 | **2.58 / 1.61** | −31% / −18% | clean after 287 s → 292 s; degraded 4K writes 88.2k → 87.0k IOPS |
| RGW PUT 4 MiB | 2.12 | **1.57** | −26% | 1152 → 1177 MiB/s |
| RGW PUT 4 KiB | 4.74 | **2.08** | −56% | 8472 → 8459 obj/s |
| RGW GET 4 MiB | 4.37 | 4.09 | −6% | 2187 → 2408 MiB/s |
| RGW GET 4 KiB | 3.62 | 2.81 | −22% | 3091 → 3091 obj/s |
| RBD write 4 MiB | 1.61 | 1.60 | −1% | 1374 → 1406 MiB/s |
| RBD write 4 KiB | 2.34 | 2.23 | −5% | 33.9k → 32.8k IOPS |
| RBD read 4 KiB | 3.55 | 3.57 | +1% | 174k → 169k IOPS |
| RBD read 4 MiB | 4.35 | 4.53 | +4% | 4320 → 4407 MiB/s |

The first pairs, drives formatted but not discarded, as a check on the
spread:

| Workload | Unchanged | Final patches | Load, unchanged → final |
|---|---:|---:|---|
| Deep scrub, osd.0 / osd.1 | 4.33 / 4.35 | 1.27 / 1.27 | 410 s → 430 s |
| Recovery, source / target | 3.92 / 1.96 | 2.63 / 1.61 | clean after 271 s → 303 s; degraded 4K writes 85.2k → 87.9k IOPS |
| RGW PUT 4 MiB / 4 KiB | 2.15 / 4.74 | 1.56 / 2.09 | 1171 → 1158 MiB/s; 8374 → 8728 obj/s |
| RGW GET 4 MiB / 4 KiB | 4.31 / 3.91 | 4.08 / 3.57 | 2264 → 2361 MiB/s; 3091 → 3091 obj/s |
| RBD write 4 MiB / 4 KiB | 1.62 / 2.29 | 1.62 / 2.30 | 1255 → 1223 MiB/s; 33.7k → 32.9k IOPS |
| RBD read 4 KiB / 4 MiB | 3.77 / 4.73 | 3.84 / 4.66 | 170k → 171k IOPS; 4457 → 4644 MiB/s |

Against the first version in §1:

- **Scrub and recovery save more**, because the final rule promotes almost
  nothing during a scan. Discarded-drive scrub, osd.0: onodes and their
  untracked twin (§2.2) 1.70 + 1.81 → 0.38 + 0.35 GiB, the two block caches
  0.69 + 0.79 → 0.11 + 0.21, free lists 1.73 → 0.40. The smaller block
  cache hit more (19.1 M hits, 0.92 M misses on the onode column family
  against 12.4 M and 1.09 M), since scan blocks no longer evict the reused
  ones; the scrub was 4% faster. Recovery: the source's data cache 1.16 →
  0.00, its onode block cache 0.62 → 0.06, the RBD extent maps 1.09 GiB in
  both.
- **The first pair's +12% recovery time was the drives.** That cluster's
  unrecorded fill ran 1125 MiB/s against 1309, before any patched code
  ran. With the drives discarded: 287 s unchanged, 292 s with the patches.
- **RGW PUT 4 KiB lands where the first version did**, 2.08 GiB: onodes and
  twin 2.03 + 1.81 → 0.69 + 0.34, free lists 2.63 → 0.74, memtables 0.72
  remain. **PUT 4 MiB is 1.57 against 1.38**: the 1024 floor keeps 0.69 GiB
  of just-written 4 MiB-object onodes (0.11 before), the price of keeping
  backfill and the RBD hot set whole. GET 4 MiB: §6.
- **RBD**: throughput within 3%, and nothing moved in memory, as it should
  not: the floor holds 32,768 onodes, as many as the images have objects,
  and the random I/O promotes them anyway. §4.4's savings came from the stale
  onodes of a grown data set; an empty cluster has none.

### 4.6 An erasure-coded data pool

RGW deployments of the Dropbox kind keep the data pool erasure coded, so the
final patches were run once more with `default.rgw.buckets.data` as an EC
pool, k=4 m=2, failure domain OSD. The box has two NVMe drives, so each was
split in three and the cluster has six OSDs, `osd_memory_target` 4 GiB each
as before; the index and RBD pools stay replicated (size 3). Every run is on
a new cluster with both drives discarded first, as in §4.5. Each OSD holds a
1 MiB shard of every 4 MiB object and a 4 KiB shard of every small one
(three of the four data shards all zeros), so per byte stored an EC OSD has more onodes than a replicated one.

What the code says before measuring: the onode and block probation (§3.2,
§3.3) sit below the pool type and apply to every shard; the recovery flag
(§3.1) is read by the replicated backend only, and EC recovery reads carry
no fadvise flag at all. EC writes already send parity shards with
`FADVISE_DONTNEED` when the PG is not undersized; data shards are cached as
on a replicated pool.

Peak RSS, GiB, the highest of the six OSDs (osd.1 for the recovering OSD):

| Workload on the EC pool | Unchanged | Final patches | Change | Load, unchanged → final |
|---|---:|---:|---:|---|
| RGW PUT 4 MiB | 1.15 | **0.95** | −17% | 1079 → 1079 MiB/s |
| RGW PUT 4 KiB | 4.57 | **1.63** | −64% | 6210 → 7039 obj/s |
| RGW GET 4 MiB | 4.46 | **3.49** | −22% | 2058 → 2260 MiB/s |
| RGW GET 4 KiB | 4.14 | **2.99** | −28% | 3075 → 3076 obj/s |
| Deep scrub | 4.44 | **1.24** | −72% | 340 s → 325 s |
| Recovery of EC shards, source OSDs / osd.1 | 3.05 / 1.11 | 3.07 / 1.09 | +1% / −2% | clean after 158 s → 168 s |
| … with the fourth patch, EC recovery reads with `FADVISE_DONTNEED` | 3.02 / 1.09 | **1.16** / 1.09 | −62% / 0% | clean after 164 s → 156 s |
| Recovery of RBD writes (replicated), source / osd.1 | 2.71 / 1.41 | 1.78 / 1.34 | −34% / −5% | clean after 80 s → 81 s |

RGW: under 4 KiB PUTs all six OSDs of the unchanged build ran past the
target, onodes and their untracked twin at about 3.5 GiB each; with the
patches the onode cache stays at 0.23 GiB and the phase writes 13% more
objects per second. GET 4 MiB
drops 22% here against 6% in §4.5: the per-OSD working set is a quarter of
the replicated one (1 MiB shards), so the data cache settles further under
the budget.

Recovery: the gap of §3.1, measured. osd.1 was down for 120 s of 4 MiB
PUTs to the EC pool, 33–34 thousand objects, then rebuilt its shards from
the other five OSDs. For each object the primary reads four of the five
remaining shards, one from each source, with no fadvise flag, and every
source's data cache grew from zero to 1.8–2.0 GiB in both builds: the
patches do not reach EC recovery reads, and the sources' peak is the same
with and without them. The patched run wrote 2% more objects while degraded
and took 6% longer to recover, within the spread of the §4.5 recovery pairs.
The replicated recovery on the same six-OSD layout, RBD writes while osd.1
was down, behaves as in §4.2: the sources' data cache at zero, −34%. The
fourth patch puts the flag on the EC recovery reads of both backends; run
back to back against the three-patch build on the same recipe, the sources'
data cache stays at zero, their peak is the pre-recovery 1.16 GiB, and the
rebuild finishes 5% sooner (164 s → 156 s; the earlier three-patch run took
168 s). It is the PR's second commit (§7).

Scrub: the same picture as §4.1 on all six OSDs. Unchanged, each sits at
4.4 GiB with 1.5 GiB of onodes, 1.9 GiB of their untracked twin and a 0.9 GiB
onode block cache; with the patches 73–76 thousand onodes are resident per
OSD instead of 390–560 thousand, almost all on probation, and the scrub is
4% faster.

## 5. How it was measured

- The cluster, build and tools are those of the previous post: vstart, two
  NVMe OSDs with their write cache set to write-through, RelWithDebInfo,
  memtop at one sample per second.
- Every run starts with `stop.sh`, a page-cache drop and `vstart.sh` on the
  same data, then waits for all PGs to be clean plus 30 s. The binary under
  test is copied over `build/bin/ceph-osd` before the restart; the mon, mgr
  and RGW are unchanged. The "before" and "after" runs of a pair see the same
  data set; the scrub and RBD pairs were run back to back, the recovery and
  RGW "after" runs a few runs later, on the same objects.
- The pairs of §4.5 instead start every run from a new cluster (`vstart -n`,
  both OSDs formatted), fill it the same way for both builds, restart the
  daemons, and record; `memtop-exp-fresh.sh` in §7 does this. The second
  set of pairs also ran `blkdiscard` on both NVMe devices and waited 30 s
  before creating the cluster: without it the two clusters of a pair saw
  different SSD garbage collection, and a fill of the same 128 GiB varied
  by 14% between them.
- All builds are made at the same commit with the patches applied to the
  working tree, so the version string stays the same: Ceph refuses to load an
  erasure-code plugin whose version differs from the daemon's, and a rebuild
  at a new commit broke the first attempt.
- Peaks are RSS as sampled; the parts are the highest value held for three
  samples in a row, as in the previous post.
- Watching the new counters live: `ceph tell osd.0 perf dump` shows
  `bluestore.onodes_probation` and `rocksdb-cache-O.probation`,
  `rocksdb-cache-default.probation`.

## 6. What is left

- **Memtables.** 0.72 GiB in RGW PUT 4 KiB, outside the tuner: the largest
  consumer left in that workload.
- **The data cache under RGW GETs is doing its job.** GET 4 MiB moves least
  in §1 (4.37 → 4.09 GiB), and not because of read-once data. warp's
  `--list-existing` keeps the first `--objects` keys of the bucket, 2,500 by
  default, and reads them at random: the RGW log of one run shows 2,501
  distinct keys requested out of 53,774 written, 112 thousand times in
  180 s, 45 reads per object. osd.0 holds the primary copy of 55% of them,
  a 5.4 GiB set; its data cache at the end of the phase, 2.15 GiB, is 40% of
  that, and 40% of the read bytes hit it in the last ten seconds (31% over
  the phase, while the cache grew from nothing). Uniformly random reads hit
  exactly the resident fraction, whatever the policy. A trace of the 2Q
  shards (uprobes on add, touch and remove) shows the re-reads: a third of
  the inserts are objects evicted seconds earlier and read again, promoted
  from the ghost list to the hot list, which stays full. The two peaks are
  different events:

  | osd.0 at its peak | Unchanged, 47 s in | Final patches, 179 s in |
  |---|---:|---:|
  | RSS | 4.37 | 3.85 |
  | data cache | 0.86 | 2.13 |
  | onodes + untracked heap | 0.32 + 0.42 | 0.11 + 0.19 |
  | allocator free lists | 2.00 | 0.73 |

  The unchanged build's peak is PUT 4 KiB residue, free lists above all,
  holding mapped memory over the target until tcmalloc releases it 15 s
  later. The final build's is the data cache filled to the tuner's budget
  (0.85 × target − 768 MiB = 2.65 GiB, of which the kv and onode caches keep
  about 0.4 GiB; the data cache takes the rest, round by round) at the end
  of the phase, under the target; the §1 figure of 4.09
  includes the 15 s after warp stops. The patches removed the cause of the
  old peak; what is left is the working set at the budget, which is what the
  tuner is for. The gain shows as throughput: with the residue over the
  target, the unchanged build's tuner cuts its budget twice during the
  phase, its data cache grows slower, and GET 4 MiB runs 10–12% slower
  (2187 → 2408 MiB/s in §4.5, 2225 → 2485 in the traced pair) from the same
  number of drive reads. Admission control for the data cache would not
  help here; it would cost drive reads. An earlier version of this section
  called the GET data read-once and named data-cache probation as the next
  change; that was wrong about the benchmark. The read-once case was then
  tested on its own: GET 4 MiB over the first 50,000 keys of the bucket,
  each object read about twice in 180 s, about one percent of the bytes
  served from the cache. The data cache takes it all the same, in both
  builds, up to the budget the tuner has left (the unchanged build's is cut
  by the PUT residue, as above):

  | osd.0, GET 4 MiB over 50,000 keys | Unchanged | Final patches |
  |---|---:|---:|
  | data cache hit share, bytes | 0.6% | 1.3% |
  | data cache at the end of the phase, GiB | 1.18 | 1.97 |
  | RSS peak, GiB | 4.48, 28 s in | 3.67, 169 s in |

  The 2Q warm-in bound does not hold for a scan: the hot list's unused share
  is lent to warm-in, and warm-in bytes count as fresh for the tuner, so the
  cache grows round by round to the budget and holds data no one reads
  again. Admission control for the data cache, or warm-in bytes at the
  tuner's lowest priority, would be a fourth change; it is not in this set.
  In this pair warp ran 8% slower on the patched build (2312 → 2125 MiB/s);
  with one percent of the bytes from the cache, the cache cannot explain it
  either way. One pair, not pursued.
- **Counting the onodes' real cost.** The tuner still budgets the onode
  cache from mempool bytes, half the real heap for small objects. With
  admission the cache is small enough that this matters less, but a large
  hot set of small objects would still overshoot.
- **A ghost list.** An onode or block reused with a period longer than its
  stay on probation is never promoted. 2Q's answer is a small list of
  recently evicted keys; neither patch has one.
- **A scan beside a hot set.** Probation's four-bin guarantee is measured
  with the age bins, which count the hot set too, so with a hot set and a
  scan at once the scan's residue is protected and the hot set is evicted.
  Found in review, fixed by counting arrivals instead, measured on a small
  box; §10.
- **EC recovery reads.** Both erasure-code backends read for a shard
  reconstruction with no fadvise flag, so the sources cache what they read
  (§4.6: 1.9 GiB per source OSD). Patch 1 does not reach them. The fourth
  patch of §7 puts `FADVISE_DONTNEED` on those reads and takes the sources
  back to 1.16 GiB (§4.6); it is the PR's second commit (§7).
- **Ratios.** Both probation ratios were swept on new clusters with the final
  patches (§4.5's recipe), scrub as the scan and RBD as the hot set:

  | ratio | scrub peak, osd.0, GiB | scrub time, s | RBD read 4 KiB, IOPS | onode block cache misses in the RBD run |
  |---|---:|---:|---:|---:|
  | unchanged | 4.30 | 420 | 174k | 0.94M |
  | 0.05 | 1.03 | 410 | 163k | 1.97M |
  | 0.1, two runs | 1.28 | 404 | 169k, 170k | 1.13M, 1.59M |
  | 0.25 | 1.87 | 393 | 166k | 0.88M |
  | 0.5 | 3.04 | 394 | 177k | 0.89M |

  Half the probation saves a quarter GiB in the scan and costs misses on the
  hot set, twice the unchanged build's. A quarter gets the misses back to the
  unchanged build's for 0.6 GiB more in the scan, where onodes and their
  untracked twin grow from 0.38 + 0.35 to 0.46 + 0.59; a half takes the
  scan's peak to 3.04 for no further gain in time. 0.1 stays. The two runs
  at 0.1 differ by 1% in IOPS and by a third in misses, so only the ends of
  the sweep are clear: 0.05 costs the hot set, 0.5 costs the scan.

## 7. Reproduce

| File | What it does |
|---|---|
| [`0001-osd-read-recovery-push-data-with-FADVISE_DONTNEED.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0001-osd-read-recovery-push-data-with-FADVISE_DONTNEED.patch) | §3.1 |
| [`0002-os-bluestore-admit-an-onode-to-the-cache-on-its-seco.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0002-os-bluestore-admit-an-onode-to-the-cache-on-its-seco.patch) | §3.2 |
| [`0003-kv-rocksdb_cache-put-new-blocks-on-probation-before-.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0003-kv-rocksdb_cache-put-new-blocks-on-probation-before-.patch) | §3.3 |
| [`0004-osd-read-EC-recovery-data-with-FADVISE_DONTNEED.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0004-osd-read-EC-recovery-data-with-FADVISE_DONTNEED.patch) | §3.1, §4.6: EC recovery reads; the PR's second commit |
| [`memtop-exp.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp.sh) | one A/B run: optional config, pick the `ceph-osd` binary, restart the cluster, run the phases under memtop. A wrapper over the previous post's [`memtop-workloads.sh`]({{ site.baseurl }}/code/ceph/memtop-workloads.sh), whose functions it sources (edit the path at the top) |
| [`memtop-exp-fresh.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-fresh.sh) | the same for a new cluster (§4.5): `vstart -n`, unrecorded fill steps, then the recorded phases; `-o key=value` sets an OSD option (the §6 ratio sweep), the step `get4m-scan` is the §6 read-once GET |
| [`memtop-exp-ec.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-ec.sh) | §4.6: the same on six OSDs (three partitions per NVMe) with the RGW data pool erasure coded 4+2, and the step `recovery-ec` (osd.1 down during 4 MiB PUTs to the EC pool, then back) |
| [`memtop-quick-peaks.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-quick-peaks.py) | per phase and OSD: RSS peak and the held peaks of the main rows |
| [`memtop-ab.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-ab.py) | the A/B tables of this post from two runs |
| [`memtop-rbd-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-rbd-table.py) | the five-run RBD tables of §4.4: `memtop-rbd-table.py LABEL=RUN...` |
| [`memtop-exp-int.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-int.sh), [`memtop-series-int.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-int.sh) | §8: one RGW run on six OSDs with a replicated or EC data pool, and the series of four runs |
| [`memtop-int-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-int-table.py) | §8: the peak RSS and IO tables from two runs |
| [`read_fadvise_dontneed.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/read_fadvise_dontneed.patch) | §9: the pool flag, on top of the §8 integration branch |
| [`memtop-series-rdn.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-rdn.sh) | §9: the six runs (read caching off on the §8 build, then the flag on and off), with `memtop-exp-int.sh`, which now takes `EXTRA_OPTS` (an OSD option) and `POOL_FLAGS` (flags set on the data pool) |
| [`memtop-peak-rows.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-peak-rows.py) | §9: the rows of the highest OSD at its peak, several runs side by side |
| [`memtop-exp-rbd.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-rbd.sh), [`memtop-series-rbd.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-rbd.sh) | §9.5: the RBD phases on the six-OSD cluster; `RBD_FLAGS` sets flags on the `rbd` pool; the series of four runs |
| [`memtop-rbd6-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-rbd6-table.py) | §9.5: per phase, the highest and mean OSD peak and fio's throughput and latency, runs side by side |

```
cp build/bin/ceph-osd bin/ceph-osd.base      # before building the patched one
memtop-exp.sh scrub-base -b base scrub       # restart, deep scrub under memtop
memtop-exp.sh scrub-new  -b new  scrub
memtop-ab.py scrub-base scrub-new

# the same on a new cluster, drives discarded first (§4.5)
for b in base new; do
    ../src/stop.sh; blkdiscard /dev/nvme1n1; blkdiscard /dev/nvme2n1; sleep 30
    memtop-exp-fresh.sh scrub-$b -b $b fill-rbd fill-rgw restart scrub
done
```

The four patches are upstream as PR
[#73273](https://github.com/ceph/ceph/pull/73273), in the order 0001, 0004,
0002, 0003 on main at 0a9180fb4e6. They apply on Ceph main at f8f6ac2a1c1
(October 2026) plus the open PRs
[#73203](https://github.com/ceph/ceph/pull/73203) and
[#73018](https://github.com/ceph/ceph/pull/73018), which the test build
included.

## 8. Integration test: seven open PRs together

Patches tested alone can still interact badly. This test merges seven open
OSD memory and IO PRs into one branch and runs RGW writes and reads on it, on
a replicated and on an erasure-coded data pool.

The result: every phase has a lower peak RSS, by 8% to 65% on the highest OSD,
though part of that is memory carried over from an earlier phase (§8.3). In
this one pair of runs per pool, no phase lost more than 1% of its throughput.
GET 4 KiB, and perhaps PUT 4 MiB, are limited outside the OSD and could not
show a small loss. All four runs ended `HEALTH_OK` with no signal or failed
assert in the daemon logs, no OSD restart and no client error.

### 8.1 What was tested

The branch is
[`wip-osd-mem-integration`](https://github.com/ming1/ceph/tree/wip-osd-mem-integration),
commit `3e6cd5f4e58`. It is Ceph main at `0f8fa6b9ce7` with the seven PRs
merged in this order, without a conflict. The baseline is `0f8fa6b9ce7` itself.

| PR | Change | Exercised by this test? |
|---|---|---|
| [#73018](https://github.com/ceph/ceph/pull/73018) | BlueStore buffer cache shard limits weighted by occupancy | Yes, on the GET phases; the data cache stays at zero under PUT |
| [#73203](https://github.com/ceph/ceph/pull/73203) | Memtable memory reported for all column families | Reporting only |
| [#73273](https://github.com/ceph/ceph/pull/73273) | This post's four patches | Onode and RocksDB patches yes, the two recovery patches no |
| [#73282](https://github.com/ceph/ceph/pull/73282) | EC read replies drop their data in `clear_buffers()` | Reached on EC reads, but frees almost nothing: the legacy backend already moves the data out. The case it fixes, `allow_ec_optimizations`, did not run |
| [#73286](https://github.com/ceph/ceph/pull/73286) | Pushed data sent in the message's data segment | No, there was no recovery |
| [#72045](https://github.com/ceph/ceph/pull/72045) | Aligned transaction format for EC sub-writes | EC writes only, its alignment not checked directly |
| [#72964](https://github.com/ceph/ceph/pull/72964) | Uncached limits scaled below a 4 GiB target | No, it changes nothing at the 4 GiB target used here |

Both builds used the same setup:

| Item | Value |
|---|---|
| OSDs | six, on three partitions per NVMe, `osd_memory_target` 4 GiB |
| RGW data pool | replicated size 3, or EC 4+2 on the default (legacy) EC backend |
| Cluster | new for each run, both NVMes discarded first |
| Phases | PUT 4 MiB, PUT 4 KiB, GET 4 MiB, GET 4 KiB, 180 s each, in this order |

All four phases run on one cluster with no restart, so a phase starts with the
memory the last one left.

The runs use six OSDs for both pools, so the replicated numbers here cannot be
compared directly with the two-OSD numbers of §4.5. Each cell comes from one
pair of runs.

### 8.2 Results

"Highest" is the largest peak of any of the six OSDs. "Mean" is the mean of
their six peaks. Peaks include about 15 s after warp stops, as in §6.

Replicated data pool, size 3:

| Phase | Highest peak RSS, GiB | Change | Mean peak RSS, GiB | Change | Objects/s | Change | Mean latency, ms | p99 latency, ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| PUT 4 MiB | 1.25 → 1.16 | −7.6% | 1.17 → 1.08 | −7.5% | 265 → 271 | +2.3% | 241.5 → 235.7 | 370.5 → 340.1 |
| PUT 4 KiB | 4.32 → **1.65** | **−61.6%** | 4.01 → 1.51 | −62.4% | 8505 → 8427 | −0.9% | 14.9 → 15.2 | 32.3 → 35.8 |
| GET 4 MiB | 4.30 → 3.22 | −25.2% | 4.10 → 2.67 | −34.8% | 656 → 727 | +10.8% | 97.4 → 88.0 | 169.5 → 157.7 |
| GET 4 KiB | 3.94 → 2.80 | −28.8% | 3.80 → 2.45 | −35.4% | 3090 → 3090 | 0.0% | 41.4 → 41.4 | 43.0 → 43.2 |

EC 4+2 data pool:

| Phase | Highest peak RSS, GiB | Change | Mean peak RSS, GiB | Change | Objects/s | Change | Mean latency, ms | p99 latency, ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| PUT 4 MiB | 1.15 → 0.96 | −16.4% | 1.09 → 0.93 | −14.6% | 268 → 272 | +1.7% | 238.8 → 235.1 | 352.7 → 333.6 |
| PUT 4 KiB | 4.62 → **1.60** | **−65.3%** | 4.52 → 1.57 | −65.3% | 6243 → 6952 | +11.3% | 20.6 → 18.4 | 63.0 → 48.7 |
| GET 4 MiB | 4.48 → 3.41 | −23.9% | 4.40 → 3.15 | −28.4% | 560 → 562 | +0.4% | 114.3 → 113.7 | 185.3 → 181.6 |
| GET 4 KiB | 4.26 → 3.26 | −23.4% | 4.16 → 2.89 | −30.5% | 3076 → 3075 | 0.0% | 41.7 → 41.6 | 43.8 → 43.1 |

Stability, in all four runs:

| Check | Result |
|---|---|
| Cluster health at the end | `HEALTH_OK`, all 177 PGs `active+clean` |
| OSD restarts | none, all six up since the start of the run |
| Signals or failed asserts in daemon logs | none |
| Errors in the warp reports | none |

### 8.3 What the numbers say

- **Memory.** The largest cut is again PUT 4 KiB, which falls by about 2.5 to
  3 GiB per OSD on both pools. The EC changes are close to §4.6, which ran the
  same onode and RocksDB patches on an older main, with #73018 and #73203 in
  both builds: −16%, −65%, −24% here against −17%, −64%, −22% there. This test
  merges all the PRs at once, so it cannot split the gain between them.
- **Carried-over memory.** The GET 4 KiB peak is memory left by GET 4 MiB: in
  all four runs the first sample is already the peak, so this phase adds nothing
  of its own. Its −23% differs from §4.6's −28% for the same reason. The
  replicated baseline's GET 4 MiB peak is also PUT 4 KiB residue, at the first
  sample, as in §6. These rows repeat part of the PUT 4 KiB saving.
- **Throughput.** The worst change is −0.9%. EC PUT 4 KiB gained 11.3%, close
  to the 13% of §4.6. Replicated GET 4 MiB gained 10.8%, the size §6 explains.
  But EC GET 4 MiB gained 9.8% in §4.6 and only 0.4% here, although its data
  cache doubled. So a gain on this phase is not reliable from one pair.
- **Latency.** The one p99 increase beyond 1% is replicated PUT 4 KiB, from
  32.3 to 35.8 ms (+11%), with its mean up 2%. It is one pair of runs, and it
  needs a repeat before it means anything.
- **GET 4 KiB hides small IO changes.** Its latency sits at about 41 ms on both
  pools and both builds, with a standard deviation under 1 ms, while the fastest
  request takes 2 to 5 ms. The OSDs' own mean read latency over the whole run is
  0.5 to 1.9 ms. With 128 clients the fixed wait sets the rate near 3,080
  objects/s. The wait does not look like OSD work, but its cause was not
  investigated.

### 8.4 What this test does not cover

- No recovery or scrub ran on the integration builds, by the perf counters
  (one baseline run recovered 4 objects). So the recovery commits of #73273 and
  all of #73286 are compile-tested only here.
- The memory saving of #73282 was not tested, because no pool used
  `allow_ec_optimizations`.
- Each run lasts about 15 minutes, so this is a smoke test, not a soak test.
- #72964 acts below a 4 GiB target, and every OSD here ran at 4 GiB.
- RGW only. RBD did not run.

## 9. RGW GETs under 3 GiB: a pool flag for read-once data

After §8 the RGW GET phases were the only ones still near 3 GiB: 3.22 and
2.80 GiB on the replicated pool, 3.41 and 3.26 GiB on the EC pool, at a 4 GiB
target. Half to 60% of that is the BlueStore data cache, filled by the reads
themselves (§6); the rest is RocksDB memtables, tcmalloc free lists and heap
outside the mempools (table in §9.2). The goal of this section was to get every
RGW phase under 3 GiB on both pools without losing throughput.

The result: a new pool flag, `read_fadvise_dontneed`, set on the RGW data
pool, cuts the highest GET peak to 1.29 to 1.69 GiB (−44% to −59%), and no RGW
phase on either pool goes above 1.7 GiB. GET throughput and latency stayed
within the run-to-run spread. The flag does give something up. In this
benchmark the data cache was serving 63% to 86% of the read bytes, and the
OSD's mean read latency rose from 0.3 to 0.8 ms on the replicated pool and
from 0.1 to 0.4 ms on EC. An RGW GET takes 84 to 116 ms here, so the client
did not see it. The same memory cut comes from turning
`bluestore_default_buffered_read` off for every pool. In one pair of runs per
pool that gave 4% to 5% less GET 4 MiB throughput, which is within the spread
of this harness; the pool flag is the finer tool, not a measured win.

The same flag on an RBD pool (§9.5) cuts the read peaks by 42% to 48% and
likely makes 4 KiB random reads about 14% faster, because over 128 GiB of
images the data cache was serving under 1% of the read bytes.

### 9.1 The change

A pool flag already exists for the write side: `write_fadvise_dontneed` makes
the primary add `FADVISE_DONTNEED` to every write of the pool, so BlueStore
does not keep the written data in its cache. This change adds the read side.
With `read_fadvise_dontneed` set, `PrimaryLogPG::do_osd_ops` adds
`FADVISE_DONTNEED` to the client's read, sync read, sparse read, checksum,
cmpext and copy-get ops. The flag then travels the existing path: the
replicated backend passes the op flags to the store, both EC backends carry
them in the shard reads, and `BlueStore::_do_read` serves the read without
inserting the data into the buffer cache. Two things stay as they were: a
client that hints `FADVISE_WILLNEED` is still cached, because BlueStore checks
that hint first, and data already in the cache is still served from it.

```
ceph osd pool set default.rgw.buckets.data read_fadvise_dontneed true
```

The patch is
[`read_fadvise_dontneed.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/read_fadvise_dontneed.patch)
(nine files, 57 lines added: the flag, the monitor's get and set, docs, release note,
and the two test-suite flag lists), on branch
[`wip-read-fadvise-dontneed`](https://github.com/ming1/ceph/tree/wip-read-fadvise-dontneed)
on top of the §8 integration branch. It is a per-pool operator choice, off by
default. Nothing changes for a pool that does not set it.

The six ops are the client reads of `do_osd_ops`, so the reads an object
class method makes are covered too, as are replica reads and the local reads
of EC direct reads, which all pass through the same code. Setting the flag on
a running pool does not evict anything: what is cached stays until the tuner
drops it, and only new reads stop filling the cache.

Why a pool flag and not a change to the policy: the §6 trace showed that the
GET 4 MiB cache is not read-once. A third of its inserts are re-reads. A
heuristic that keeps read-once data out would have to guess which pool is which.
The operator knows: an RGW data pool behind a backup or file-sharing service is
read once, an RBD pool whose hot set fits the cache is not. §9.5 shows an RBD
pool that is read once in effect, because its working set is far larger than
the cache.

### 9.2 Results

Same harness as §8: six OSDs, 4 GiB target, a new cluster on discarded drives
for every run, the four RGW phases in order on one cluster. All four runs use
the §8 integration branch plus the patch, so the only difference within a pair
is the flag on the data pool. Each cell is one pair of runs.

Replicated data pool, size 3, flag off → on:

| Phase | Highest peak RSS, GiB | Change | Mean peak RSS, GiB | Change | Objects/s | Change | Mean latency, ms | p99 latency, ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| PUT 4 MiB | 1.12 → 1.11 | −0.4% | 1.05 → 1.02 | −2.7% | 258 → 250 | −3.0% | 245.9 → 255.4 | 365.0 → 389.4 |
| PUT 4 KiB | 1.57 → 1.68 | +6.8% | 1.51 → 1.55 | +2.7% | 7709 → 8320 | +7.9% | 16.7 → 15.4 | 49.4 → 38.2 |
| GET 4 MiB | 2.81 → **1.57** | **−44.2%** | 2.60 → 1.40 | −46.1% | 655 → 767 | +17.0% | 97.1 → 83.7 | 173.0 → 147.9 |
| GET 4 KiB | 2.81 → **1.33** | **−52.4%** | 2.46 → 1.23 | −50.2% | 3090 → 3077 | −0.4% | 41.5 → 41.6 | 43.5 → 43.4 |

EC 4+2 data pool, flag off → on:

| Phase | Highest peak RSS, GiB | Change | Mean peak RSS, GiB | Change | Objects/s | Change | Mean latency, ms | p99 latency, ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| PUT 4 MiB | 0.96 → 0.99 | +3.3% | 0.92 → 0.94 | +2.2% | 267 → 277 | +3.5% | 239.0 → 231.1 | 354.0 → 338.3 |
| PUT 4 KiB | 1.61 → 1.59 | −1.7% | 1.56 → 1.57 | +0.5% | 6362 → 6486 | +2.0% | 20.2 → 19.8 | 59.7 → 58.0 |
| GET 4 MiB | 3.16 → **1.69** | **−46.4%** | 2.98 → 1.41 | −52.8% | 549 → 561 | +2.2% | 116.4 → 114.2 | 186.0 → 179.2 |
| GET 4 KiB | 3.13 → **1.29** | **−58.8%** | 2.90 → 1.25 | −57.0% | 3075 → 3056 | −0.6% | 41.6 → 42.0 | 43.1 → 43.7 |

What the highest OSD holds at its GET 4 MiB peak, GiB:

| Row | Replicated, off | Replicated, on | EC, off | EC, on |
|---|---:|---:|---:|---:|
| RSS | 2.81 | 1.57 | 3.16 | 1.69 |
| data cache | 1.49 | 0.00 | 1.88 | 0.00 |
| RocksDB memtables | 0.39 | 0.63 | 0.29 | 0.34 |
| allocator free lists | 0.49 | 0.49 | 0.46 | 0.74 |
| heap outside the mempools | 0.15 | 0.19 | 0.20 | 0.25 |
| onode, kv and kv_onode caches | 0.14 | 0.14 | 0.16 | 0.18 |
| PG log | 0.07 | 0.07 | 0.12 | 0.12 |

The control: read caching off for every pool with
`bluestore_default_buffered_read = false` on the §8 integration build, which
has no such flag, so this is the global option alone:

| Pool | Phase | Highest peak RSS, GiB | Change | Objects/s | Change |
|---|---|---:|---:|---:|---:|
| replicated | GET 4 MiB | 3.22 → 1.49 | −53.9% | 727 → 696 | −4.2% |
| replicated | GET 4 KiB | 2.80 → 1.41 | −49.7% | 3090 → 3036 | −1.7% |
| EC | GET 4 MiB | 3.41 → 1.54 | −54.7% | 562 → 532 | −5.4% |
| EC | GET 4 KiB | 3.26 → 1.43 | −56.3% | 3075 → 3054 | −0.7% |

Stability, in all six runs of this section: `HEALTH_OK` with all 177 PGs
`active+clean` at the end, no OSD restart, no signal or failed assert in the
daemon logs, no error in the warp reports.

### 9.3 What the numbers say

- **The goal is met.** With the flag on, the highest peak of any RGW phase is
  1.69 GiB (EC GET 4 MiB); the PUT 4 KiB peaks, 1.59 and 1.68 GiB, are now
  about as high. Every phase on both pools is under half of the 4 GiB target.
- **The data cache goes to zero, not down.** In the GET phases the data cache
  no longer takes anything: PUT does not fill it
  (`bluestore_default_buffered_write` is off) and GET no longer does. What is
  left at the GET 4 MiB peaks in the table is the §6 list: idle RocksDB
  memtables from the PUT phases (0.3 to 0.6 GiB), tcmalloc free lists (0.5 to
  0.7 GiB) and heap outside the mempools (0.2 to 0.25 GiB). Those are the next
  targets if the peak has to go lower.
- **Throughput and latency are within the spread.** GET 4 MiB on the
  replicated pool shows +17%, but one pair cannot tell the flag's effect from
  the spread: the same code with the flag off gave 655 objects/s here and 727
  in §8, 11% apart, and the flag-on run gave 767, 5.5% above the better of
  the two. On the EC pool the change is +2.2%, and the §8 run of the
  integration build gave the same 562. GET 4 KiB sits at its fixed
  3,080 objects/s on both pools, as in §8.3. The PUT phases, which the flag
  does not touch, move by −3% to +8%, and that is the pair-to-pair spread of
  this harness.
- **The cache the flag gives up was in use.** By the OSDs' counters, the
  buffer cache served 63% of the read bytes on the replicated pool and 86% on
  the EC pool with the flag off, and nothing with it on. The mean BlueStore
  read latency per OSD over the run rose on the replicated pool from a range of
  0.07 to 0.58 ms to one of 0.51 to 1.06 ms, and on EC from 0.07 to 0.13 ms
  to 0.34 to 0.55 ms. So this benchmark is not a read-once workload: warp
  re-reads a 2,500-object set, the cache was hit most of the time, and the
  flag made the mean OSD read 2.5 to 5 times slower. The client did not see
  it because an RGW GET takes 84 to 116 ms end to end here, and the OSD read
  is about 1% of that. On slower media, or with a client that is bound by OSD
  read latency, the loss would show. This is why it is a per-pool flag and
  not a default.
- **Pool flag or global option.** Both remove the GET peak. The global option
  gave 4% to 5% less GET 4 MiB throughput than the flag in one pair of runs per
  pool, on different builds, and that is within the spread of this harness.
  Caching of the other pools cannot explain it: with the flag on, the buffer
  cache served under 0.5 MiB of reads in the whole run, about the same as with
  the global option. The flag's advantage is scope. It changes one pool, and
  the operator chooses which.

### 9.4 What this does not cover

- One pair of runs per cell, as in §8. The replicated GET 4 MiB spread shows
  what one pair cannot tell apart.
- Only RGW GETs of 4 MiB and 4 KiB objects by 64 or 128 clients on NVMe.
  A workload that re-reads a hot set and is bound by OSD read latency would
  lose from the flag; it is for the operator to set on pools that are read
  once.
- The flag is applied to client reads in `do_osd_ops`. Recovery and scrub
  reads are separate paths; §3.1 covers recovery.
- RBD ran with the flag on its own pool (§9.5), on one working set that is
  much larger than the cache. An RBD pool whose hot data fits in the cache
  would lose from the flag, and that case was not measured.
- No functional test of the flag beyond the two flag-list loops in the test
  suite; a `ceph_test_rados` run with the flag set is the next step before
  this goes upstream. It is not posted upstream yet.

### 9.5 RBD with the flag on its pool

The flag is per pool, so the RGW runs above say nothing about RBD. This is the
§4.4 RBD check again, with the §9.2 build and harness on the §8.1 layout: six
OSDs on two NVMes at the default 4 GiB target, the `rbd` pool replicated
size 3, four 32 GiB images, fio on librbd. The phases are a 4 MiB sequential
fill (128 GiB, about 80 s), then 4 KiB random writes, 4 KiB random reads and
4 MiB sequential reads, 180 s each. Four runs on new clusters: two with the
flag off and two with it on the `rbd` pool, in the order off, on, off, on, so
a change can be read against the spread of two identical runs.

Highest peak RSS of the six OSDs, GiB:

| Phase | Off | Off, again | On | On, again | Highest on vs highest off |
|---|---:|---:|---:|---:|---:|
| write 4 MiB (fill) | 0.99 | 0.97 | 0.97 | 0.95 | −2% |
| write 4 KiB | 1.52 | 1.51 | 1.55 | 1.48 | +2% |
| read 4 KiB | 2.52 | 2.51 | **1.41** | **1.47** | **−42%** |
| read 4 MiB | 2.98 | 3.05 | **1.50** | **1.58** | **−48%** |

Throughput and latency, fio over the four images:

| Phase | Off | Off, again | On | On, again |
|---|---:|---:|---:|---:|
| write 4 MiB, MiB/s | 1668 | 1617 | 1631 | 1633 |
| write 4 KiB, IOPS | 53.1k | 53.6k | 53.9k | 51.5k |
| read 4 KiB, IOPS | 171k | 166k | **195k** | **190k** |
| read 4 KiB, mean / p99 latency, ms | 1.49 / 13.6 | 1.54 / 15.5 | 1.31 / 10.0 | 1.34 / 10.9 |
| read 4 MiB, MiB/s | 4391 | 4434 | 4554 | 4487 |
| read 4 MiB, mean / p99 latency, ms | 58.3 / 232 | 57.7 / 234 | 56.2 / 249 | 57.0 / 241 |

What the highest OSD holds at its read 4 MiB peak, GiB:

| Row | Off | Off, again | On | On, again |
|---|---:|---:|---:|---:|
| RSS | 2.98 | 3.05 | 1.50 | 1.58 |
| data cache | 1.08 | 1.10 | 0.00 | 0.00 |
| onode cache | 0.46 | 0.41 | 0.50 | 0.50 |
| RocksDB memtables | 0.39 | 0.36 | 0.44 | 0.51 |
| allocator free lists | 0.66 | 0.75 | 0.12 | 0.18 |
| heap outside the mempools | 0.21 | 0.20 | 0.19 | 0.18 |

All four runs ended `HEALTH_OK` with 177 PGs `active+clean`, no OSD restart,
no signal or failed assert in the daemon logs, and fio reported no error.

- **The cache was not helping.** The four images hold 128 GiB, 64 GiB of
  replicas per OSD, and the data cache held 1.1 GiB of it, 1.7%. By the
  OSDs' counters, the buffer cache served 0.6% to 0.7% of the read bytes with
  the flag off. A random 4 KiB read can only hit the 1.7% that is in the
  cache, and the 4 MiB phase sweeps the 128 GiB six times in 180 s, so almost
  nothing is left in the cache when it comes round again. In effect this
  workload is read once, the opposite of the §9.2 RGW benchmark with its 63%
  to 86% hits. With the flag on, the cache still served 0.03% of the bytes:
  what was cached before the flag's reads is still used.
- **Memory.** Read 4 KiB loses 1.1 GiB, the data cache itself. Read 4 MiB
  loses 1.5 GiB: the data cache plus the 0.5 to 0.6 GiB of allocator free
  lists it churned. The write phases do not change, as the flag touches reads
  only and writes are not cached by default. The onode cache keeps its hot
  set, 0.4 to 0.5 GiB, in every run (§4.4 saw 0.92 GiB, but there two OSDs
  each held every object; here six OSDs hold a third as many each). So the
  §4.4 result stands: the hot set is kept, and the flag changes data only.
- **4 KiB reads got faster, likely.** 195k and 190k IOPS with the flag
  against 171k and 166k without, and the p99 latency fell from 13.6 and
  15.5 ms to 10.0 and 10.9 ms (the mean latency follows the IOPS at a fixed
  queue depth of 256 and adds nothing). Both flag-on runs beat both flag-off
  runs. The worst pair differs by 11%, which is also the gap §4.4 saw between
  two identical runs, though those were restarts on the same images and these
  are new clusters on discarded drives. So the gain is likely, not proven.
  The OSDs' mean read latency over the whole run fell from 0.186 to 0.157 ms,
  which fits the explanation that inserting and evicting 28 thousand 4 KiB
  buffers per OSD per second in the 2Q cache costs time and buys nothing. The
  size of such a gain depends on the host: six OSDs share one CPU and two
  NVMes here, and a cache-churn cost shows most where the CPU is the limit.
  The 4 MiB reads changed by +1% to +4%, within the spread; the writes by −4%
  to +2%.
- **Not measured.** An RBD pool whose hot data fits in the cache. There the
  flag would cost hits, as the RGW benchmark shows, and the operator should
  measure the hit rate (`buffer_hit_bytes` against `buffer_miss_bytes` in
  the OSD's perf counters) before setting it. The hit share also depends on
  the phase order: the 4 KiB random writes ran before the reads here, as in
  §4.4.

## 10. Review: beside a hot set, a scan can still push the hot set out

Dan van der Ster reviewed PR #73273 on 2 November 2026 and found a gap in the
§3.2 rule that none of the tests above could show, because every test ran one
workload at a time. This section documents it: what goes wrong, why the tests
missed it, how big it is, the fix, and the test that will decide it. The fix
and the test are not done yet; their numbers will be added here.

**The problem in plain words.** Probation promises every new onode a few
seconds on the shelf before it can be evicted: "at least what came in during
the last four age bins" (§3.2). The code measures "what came in" with the
age bins, and the age bins count every onode stamped in the last four
seconds, hot onodes touched in the main LRU as much as newcomers on
probation. So with a hot set being read while a scrub or backfill runs,
probation's guaranteed size is the hot set *plus* four seconds of scan, and
probation fills up to that with scan onodes nobody will use again. When the
tuner's budget is tight the shard is over budget, probation is within its
guarantee, and the only place the trim can take from is the main LRU: the
hot set. The scan's leftovers are protected and the hot set is not, which is
the opposite of what the patch is for.

**Why the tests did not show it.** Each of §4's workloads ran alone, and the
§6 ratio sweep ran scrub and RBD as separate phases of one run, not at the
same time. Alone, a scan has no hot set to displace and a hot set has no scan
to compete with. The lab's hot set is also small per shard: RBD's 32 thousand
objects over the OSD's 32 onode cache shards (`osd_num_cache_shards`) are a
thousand onodes per shard, the probation floor, so even a concurrent run
here would understate it. The dense RGW hosts this work is for carry hot
sets of millions of objects beside their scrubs and backfills.

### 10.1 The mechanism

```
 shard over budget, probation within pmax: _trim_to takes the LRU's tail

 ┌───────────── main LRU: the hot set, H ─────────────┬───── probation, ≤ pmax ──────┐
 │ hot  hot  hot  hot  hot  hot  hot  hot ◄── evicted │ scan scan scan scan scan     │
 └────────────────────────────────────────────────────┴──────────────────────────────┘

 pmax = max(1024,  ratio × budget,  sum of the newest four age bins)
                                    └── stamps: the H hot onodes count too, not only arrivals
```

The code is `LruOnodeCacheShard` in `src/os/bluestore/BlueStore_components.cc`:

- `_probation_max()` returns the largest of three terms: the floor of 1024,
  the ratio's share of the tuner's budget, and `recent`, the sum of the four
  newest entries of `age_bins`.
- `age_bins` is one ring per shard (`CacheShard` in `BlueStore.h`), rotated
  every `bluestore_cache_age_bin_interval` (1 s). `_link_front()` stamps an
  onode into the newest bin whichever list it joins, and `_touch()` re-stamps
  a main-LRU onode that is touched again in a later bin. The bins exist for
  the tuner, which ranks the shard's memory by age with them
  (`bluestore_cache_age_bins_meta`, `"1 2 6 24 120 720 ..."`: the newest
  second at the top priority, the next two at the second, the next six at the
  third, and so on). They count what is in the cache by the time of its last
  touch; they were never a count of arrivals.
- `_trim_to()` takes from probation only while probation is above `pmax` (or
  the LRU is empty); otherwise it pops the LRU's tail. It runs ten steps per
  new onode (`_trim_some()`, `bluestore_cache_meta_evict_limit`) and ten more
  every 50 ms from the tuner's thread (`bluestore_cache_trim_interval`, with
  `bluestore_cache_meta_evict_in_autotune` on, the default).

Take one shard with H hot onodes, each touched at least once in four
seconds; a scan bringing R new onodes per second; and M, the budget in onodes
the tuner gives the shard:

| | Intended | As written |
|---|---|---|
| Probation may hold | max(1024, M/10, 4R) | max(1024, M/10, **H + 4R**) |
| Shard when the budget is tight (M ≈ H + 4R, below) | H + 4R = M: fits | H + (H + 4R) = M + H: over by H |
| What `_trim_to()` evicts | nothing | H onodes from the LRU's tail: the hot set |

Why M is about H + 4R when memory is tight: the tuner budgets the shard from
the age bins. The hot onodes, re-stamped whenever they are touched, and the
newest four seconds of arrivals share the top three priorities; the older
scan onodes on probation sit at the fourth and below and get memory only
when nothing else asks for it. With the OSD at its target the data cache and
the block caches do ask, so the budget shrinks to about the top bins, and the
shard is over budget by the size of its hot set.

What that does to a hot onode: its next read misses (`onode_misses` + 1, one
RocksDB get), it is loaded and enters probation at the front, and it needs
uses in two more bins, about two seconds, before it is promoted again. On
probation it is still in the map, so its reads in those two seconds hit.
Then it is back at the LRU's front, the LRU grows toward H again, the shard
is over budget by H again, and the tail goes again. The steady state is a
hot set that is never out for long but misses once every few seconds, an LRU
that holds a rotating part of it, and a probation list that holds a hot
set's worth of scan onodes beside the four seconds it was meant to keep.

How big H + 4R is against 4R: in this lab, with deep scrub's 6 million
objects in 404 s over 32 shards, R is about 470 onodes per shard per second,
4R about 1,900, and H a thousand, so probation may hold 2,900 onodes instead
of 1,900, and the shard overshoots by a thousand. For a host with a hot set
of 2 million objects, H is 62 thousand per shard: probation may hold 64
thousand onodes of scan residue instead of 1,900, and the hot set is what
pays for them.

### 10.2 The fix

Count arrivals, not stamps. Each shard keeps a second ring of four counters
that counts only entries into probation and rotates with the age bins, and
`recent` sums those. The age bins stay as they are, so the tuner's view does
not change. Arrivals are not decremented when an onode is promoted or
evicted: the bound is "what came in during the last four seconds", as §3.2
says, and it is generous by at most what left early.

After the fix, probation may hold max(1024, M/10, 4R), the shard holds
H + 4R, and nothing is evicted while the tuner's budget covers the hot set
and the last four seconds of the scan. If the budget is below that, the
LRU's tail still goes: then the budget is short of the working set, which is
the tuner's call, and the hot set and the newest arrivals are at the same
priority in its eyes anyway. The floor and the ratio's share are unchanged,
so the §4.5 re-tests of the floor stand.

The change is in the PR now: a ring of four arrival counters per shard,
rotated by a `shift_bins()` override, so `CacheShard::shift_bins()` became
virtual. A unit test drives the case directly: a thousand promoted onodes
touched in every bin while a scan brings in 400 per bin for six bins, then a
budget of the hot set plus four bins. Without the fix probation holds 2,400
onodes, the first hot onode is gone and the oldest scan onode is kept; with
it probation holds 1,600 and the hot set is intact.

Nine review passes over the series then settled the rest of the ordering.
Over budget the promoted onodes come first: probation is capped at what the
budget leaves after the LRU, so the hot set goes only when it does not fit
by itself; but newcomers keep half of probation's share all the same, so a
working set that shifts can still prove itself against a stale LRU, as it
would in a plain LRU. Only linked onodes count against the budget when
trimming: the arriving onode is pinned while its own add's trim runs, and
counting it drained one promoted onode per two arrivals at budget, which
was the residual churn of §10.3. And both admissions are on only while the
mempool thread rotates the age bins, because the block cache's rule needs
them and only BlueStore rotates them: a mon's `binned_lru` cache, or a
tool that opens the store without the thread, would otherwise never promote
anything. The same series splits the `maybe_unpin` fix out (§4.5's
"pre-existing race", tracker 82605) and adds unit tests for both caches'
probation, which had none.

### 10.3 The test, scaled to a small box

The blog's lab was busy, so the first run was on an 8-core VM with two 8 GiB
virtio disks: two OSDs, `osd_num_cache_shards` 8 so that the per-shard hot
set is well above the 1024 floor, two 1536 MiB RBD images with 64 KiB
objects as the hot set (about 21 and 30 thousand primary onodes per OSD),
and a pool of 250 to 320 thousand 4 KiB objects as the scan. Each run: 4 KiB
random reads over both images to promote the hot set, the same reads alone,
the same reads during a deep scrub of the scan pool, then alone again, with
the onode counters of both OSDs taken between phases. Three builds, stock
main, the PR as reviewed and the PR with the fix, at two memory targets.
The hot set's misses during the scrub are the scan phase's onode misses
less the scrub's own loads, one per object per OSD.

| Target | Build | Hot-set misses during the scrub, osd.0 / osd.1 | Onodes held, reads alone → end of scrub (on probation), osd.0 |
|---|---|---:|---:|
| 1 GiB | stock main | 22.7k / 43.4k | 52.2k → 82.8k (0) |
| 1 GiB | PR as reviewed | 41.9k / 75.1k | 21.4k → 27.8k (7.8k) |
| 1 GiB | PR with the fix | **13.7k / 52.3k** | 21.1k → 23.8k (3.8k) |
| 1.25 GiB | stock main | 5.0k / 24.6k | 52.4k → 82.5k (0) |
| 1.25 GiB | PR as reviewed | 43.9k / 88.7k | 21.3k → 26.8k (6.8k) |
| 1.25 GiB | PR with the fix | **30.7k / 84.0k** | 21.3k → 24.5k (4.4k) |

Reads alone, before and after the scrub, missed between two and seven times
in every run: the hot set fits at both targets on every build.

- **The fix does what it should.** Against the reviewed build it cuts the
  hot set's misses in all four comparisons, by two thirds and a third on
  osd.0 and by a third and a twentieth on osd.1, and probation at the end of
  the scrub is half the size.
- **The hot set still misses with the fix.** On this box the tuner's budget
  dips below the hot set plus four bins of arrivals while the scrub also
  fills the data and block caches, and then the LRU's tail goes; no bound
  helps there (§10.2). Stock misses least because it keeps three times the
  onodes: the replica onodes of the fill and the scan's residue are all
  admitted, 82 thousand at the end of the scrub against 24 to 28, and the
  tuner grants that cache the memory it is using. That is the trade the
  series makes, a cache a third the size for a few thousand extra misses
  under a scan when memory is this tight. Whether it shows on the blog's
  hardware at a 4 GiB target is §10.4's question.
- **Not usable from this box: throughput.** The same code's reads-alone
  phase varied between 15 and 30 thousand IOPS from run to run, and the
  scrub's per-PG durations summed to anywhere from 347 to 1354 s, so the
  IOPS columns are left out. One trap cost a round: `blkdiscard` on these
  virtio disks leaves them writing at 3 ops/s until the host reallocates
  them, two hours for one fill.

### 10.4 The blog's pairs, re-run with the final series

The §4.5 pairs again on the blog's host, the unchanged build against the
series as it stands after the review passes of §10.2 (the tests do not
reach the daemon), each workload on a new cluster, drives discarded first,
`osd_memory_target` 4 GiB. Peak RSS, GiB, osd.0 / osd.1:

| Workload | Before | After | Change | Time or throughput, before → after |
|---|---:|---:|---:|---|
| Deep scrub, all PGs | 4.31 / 4.31 | **1.29 / 1.29** | −70% | 393 s → 414 s |
| Recovery, source / target OSD | 4.07 / 1.97 | **2.60 / 1.58** | −36% / −20% | clean after 326 s → 266 s |
| RGW PUT 4 MiB | 2.07 / 2.07 | **1.58 / 1.57** | −24% | 1130 → 1208 MiB/s |
| RGW PUT 4 KiB | 4.60 / 4.56 | **2.09 / 2.05** | −55% | 7885 → 8516 obj/s |
| RGW GET 4 MiB | 4.30 / 4.33 | 4.11 / 3.67 | −4% / −15% | 2293 → 2324 MiB/s |
| RGW GET 4 KiB | 3.75 / 3.80 | 3.71 / 3.40 | −1% / −11% | 3092 → 3092 obj/s |
| RBD write 4 MiB | 1.62 / 1.62 | 1.61 / 1.63 | 0% | 1298 → 1255 MiB/s |
| RBD write 4 KiB | 2.31 / 2.32 | 2.27 / 2.24 | −2% / −4% | 34.0k → 32.7k IOPS |
| RBD read 4 KiB | 3.53 / 3.70 | 3.50 / 3.68 | −1% | 170k → 177k IOPS |
| RBD read 4 MiB | 4.42 / 4.61 | 4.38 / 4.56 | −1% | 4374 → 4637 MiB/s |

The same picture as §1, row for row, which is what the review's changes
were meant to leave alone: on this host the hot set and the scan never meet
in the same phase, so the budget rules have nothing to do here, and nothing
to break. Recovery is 18% faster on this pair and the RBD reads 4% to 6%,
the RBD writes 3% to 4% slower and the scrub 5% longer; all inside the
spread §4.4 measured between identical runs. A first run of these pairs,
with the arrival count alone, gave the same table within that spread (scrub
4.36 → 1.30, RGW PUT 4 KiB 4.61 → 2.08). One number moved against the
series: RBD onode misses over the whole run, 320 thousand before and 640
thousand after per OSD, where the arrival-count build had 231 thousand;
1% of the run's 60 million onode lookups, with the read phases faster, but
a doubling that the next section runs down.

### 10.5 Where the RBD misses come from

The same `rbd` step again with the onode counters of osd.0 taken between
its phases, the unchanged build against the final series. Misses in each
phase, and onodes resident at its end:

| Phase | Unchanged: misses | resident | Final series: misses | resident |
|---|---:|---:|---:|---:|
| write 4 MiB (the fill, 32 thousand objects) | 49.2k | 33.4k | 49.2k | 32.6k |
| write 4 KiB random | 4 | 33.4k | 424 | 33.0k |
| read 4 KiB random | 197.9k | 29.7k | 624.6k | 21.2k |
| read 4 MiB | 65.4k | 8.8k | 55.1k | 11.9k |

The writes are a wash: every object's onode is created in the fill, and
the random 4 KiB writes find all 33 thousand of them cached on both builds
(four misses in 17 million lookups; 424 with the series, whose probation
promotes each onode on its second later use). The sequential 4 MiB reads
are a wash too. The difference is the random 4 KiB reads, where the data
cache fills with 4 KiB buffers and the tuner squeezes the onode cache below
the hot set on both builds. The unchanged build keeps 29.7 thousand of the
33 thousand resident and misses 198 thousand times in 180 s; the series
keeps 21.2 thousand and misses 625 thousand times, three times as often,
although its reads were 4% faster (the onode is found in the block cache).

What happens with the series: once the budget is below the hot set, every
miss brings an onode back onto probation, where it has half of probation's
share to wait for its second later use; at 3,500 misses a second that is a
fraction of a second, so it is gone before the next use, and the promoted
LRU shrinks by the reserve and never regains. The unchanged build admits
the missed onode into the LRU at once, so its cache holds whatever the
tuner grants. A re-missed onode that was in the LRU moments ago is a case
for a ghost list, §6's open item: remember what was evicted, and admit it
back to the LRU on the miss instead of to probation. The experiment that
pins it on the onode admission: the same run with
`bluestore_onode_cache_probation_ratio` set to 0 just before the read 4 KiB
phase, everything else of the series in place, misses 172 thousand times
there with 29.3 thousand onodes resident, the unchanged build's numbers.
The ghost list is the next change; until then the series trades, in this
one case, three onode-cache misses for one on a hot set the tuner has
squeezed, at no cost in read throughput here.

## 11. The series as it stands, commit by commit

PR #73273 as of 3 December 2026 (head `fd5095dc642`): twelve commits. §3
was the design, §10 the review; this is the code, in short.

| # | Commit | What it is |
|---|---|---|
| 1 | `osd: read recovery push data with FADVISE_DONTNEED` | recovery reads (§3.1) |
| 2 | `osd: read EC recovery data with FADVISE_DONTNEED` | the same for EC pools (§3.1) |
| 3 | `os/bluestore: drop the level argument of OnodeCacheShard::_add()` | preparation, no change in behaviour |
| 4 | `os/bluestore: factor _touch() out of LruOnodeCacheShard::maybe_unpin()` | preparation, no change in behaviour |
| 5 | `os/bluestore: admit an onode to the cache on its second use` | **onode probation** (§11.2) |
| 6 | `test/objectstore: unit tests for onode cache admission` | 12 tests (§11.5) |
| 7 | `kv/rocksdb_cache: factor EvictEntry() and LRU_InsertAfter() out` | refactor + stat fix (§11.3) |
| 8 | `kv/rocksdb_cache: put new blocks on probation before the LRU` | **block probation** (§11.3) |
| 9 | `test/objectstore: unit tests for binned LRU cache probation` | 16 tests, the cache's first (§11.5) |
| 10 | `os/bluestore: admit a re-missed onode back to the LRU` | **ghost list** (§11.4) |
| 11 | `test/objectstore: unit tests for the onode cache ghost list` | 5 tests (§11.5) |
| 12 | `doc/rados: describe BlueStore cache admission` | docs, release note (§11.6) |

Two things changed since the review of §10:

- The `maybe_unpin` fix (§10.2) left the series. It is
  [PR #73664](https://github.com/ceph/ceph/pull/73664), merged on
  24 November 2026.
- Commits 3 and 4 are new. They only move code, so that commit 5 changes one
  function, `_touch()`.

**One picture.** Both caches get a waiting room, *probation*, in front of the
main list. Nothing enters the main list by being used once. The onode cache
also remembers what it evicted from the main list, so a squeezed-out hot
onode comes straight back.

```
 an op (client read, scrub, backfill, RGW write) looks an object up
                         │
                         ▼
 ┌─ onode cache shard (one of 32) ───────────────────────────────────────┐
 │                                                                        │
 │  miss: load from RocksDB ──► first use ends ──► evicted from the LRU   │
 │                                   │              lately? (ghost list)  │
 │                                   │ no                   │ yes         │
 │                                   ▼                      ▼             │
 │                         PROBATION (FIFO) ──────────► MAIN LRU ──► out  │
 │                         used once so far  used in     used again  (key │
 │                         ≤ its share       two later               kept)│
 │                                           age bins                     │
 └────────────────────────────────────────────────────────────────────────┘
                         │ an onode miss is one RocksDB get
                         ▼
 ┌─ RocksDB block cache (binned_lru; BlueStore has two, see §11.3) ──────┐
 │                                                                        │
 │  block read from disk ──► reader lets go ──► PROBATION (list tail)     │
 │                                                  │ used in two         │
 │                                                  ▼ later age bins      │
 │                                             LOW-PRI POOL (main)        │
 │  index and filter blocks ─────────────────► HIGH-PRI POOL              │
 └────────────────────────────────────────────────────────────────────────┘
```

### 11.1 Why, why it works, and the words

**The problem.** An OSD at a 4 GiB target ran to 4.3 GiB in deep scrub and
4.7 GiB in RGW 4 KiB PUTs, and almost nothing it cached was used again
(§1, §2). Three things add up:

| Cause | Detail |
|---|---|
| Everything enters at the front | A plain LRU cannot tell a scan's object from a hot one when it comes in; it learns only by evicting. |
| The tuner budgets by recency | A scan puts everything in the newest age bins, so the tuner hands it the whole budget (§2.1). |
| The real cost is higher | A cached onode costs twice what the tuner counts (§2.2), and the freed heap stays in tcmalloc's lists (§2.4). |

```
 plain LRU, a scan over many objects:
   ┌──────────────────── LRU (budget) ───────────────────┐
   │ scan scan scan scan scan scan scan scan scan scan   │ ◄─ hot set pushed out,
   └─────────────────────────────────────────────────────┘    cache grown to the target

 admission, the same scan:
   ┌──────── LRU: hot set ─────────┬── probation ≤ 10% ──┐
   │ hot hot hot hot hot hot hot   │ scan scan scan      │ ◄─ scan residue cycles
   └───────────────────────────────┴─────────────────────┘    through a bounded segment
```

The hosts this is for carry hot sets of millions of objects beside their
scrubs and backfills (§10). The constraints: no new per-workload tuning, the
tuner untouched, the scan not slowed, and the client not slowed.

**The idea: admit on proof of reuse, not on arrival.** The only thing that
separates a scan's object from a hot one is a second use *later*. So every
newcomer waits in a bounded queue, and only a later use lets it in. This is
2Q (§11.4), the simplest of the scan-resistant designs, with Ceph's age bins
as its clock.

**Why "two later bins" is the right test.** The patterns Ceph has:

| Pattern | Uses, by age bin | Verdict |
|---|---|---|
| one client op: stat, read, getattr | all in one bin | one use |
| backfill: list, then push seconds later | two bins | one later use |
| scrub: a large object in strides | two bins | one later use |
| a block that straddles two scrub chunks (8 onodes per block, 15 objects per chunk) | two bins | one later use |
| a hot object | three or more bins within seconds | two later uses |

- **One later use is noise.** Every scan produces it.
- **Two later uses, in different seconds, is signal.** A hot object earns it
  within seconds anyway.
- The first version used one later use, and scrub refilled the block cache
  to 1.15 GiB (§3.3).

**Why it holds up.** Each way the idea could fail has one guard:

| Could go wrong | Guard |
|---|---|
| A fast scan flushes a newcomer before its second use | under budget, probation keeps at least the last four bins of arrivals, and 1024 per shard (two backfill scan batches) |
| The scan's residue is protected over the hot set (§10) | arrivals are counted in their own ring, not the age bins; over budget the promoted onodes come first, and probation keeps only what they leave |
| A stale LRU keeps a shifted working set out | half of probation's share is reserved for newcomers, over budget too |
| A hot set larger than the budget churns through probation (§10.5) | the ghost list sends a re-missed onode straight back to the LRU, as a plain LRU would |
| The tuner grows the cache for probation anyway | block probation is not binned, so the tuner ranks it last; onode probation is trimmed first, under budget too |
| Nothing is ever promoted (no bin rotation) | admission is off unless the mempool thread rotates the bins |
| An operator wants the old behaviour | ratio 0 gives one list again: every onode and block is admitted on its first use |

**What it bought.** A/B on the same host, each workload on a new cluster
(§10.4):

| Workload | Peak before | Peak after |
|---|---:|---:|
| deep scrub | 4.31 GiB | 1.29 GiB |
| RGW PUT 4 KiB | 4.60 GiB | 2.09 GiB |
| recovery source | 4.07 GiB | 2.60 GiB |

- Scrub time, recovery time and client throughput stayed inside the
  run-to-run spread.
- Where there is no scan (RBD, RGW GET) nothing changes. That is the point:
  the hot set is never the thing evicted to make room for read-once data.

**The words.**

| Term | Meaning |
|---|---|
| **Onode** | The in-memory record of one object (size, extents, attrs). Loaded from RocksDB on first lookup, kept in the onode cache. |
| **Shard** | The onode cache is `osd_num_cache_shards` (32) independent pieces, each with its own lock and lists. Everything below is per shard. |
| **LRU** | Least-recently-used list. Front = last used, tail = evicted first. Before the series, each shard was one LRU. |
| **Use** | An op *pins* the onode while it holds it. A use ends when the last op lets go (`maybe_unpin`). The cache decides then, not at lookup. |
| **Age bin** | One counter per second (`bluestore_cache_age_bin_interval`), in a ring the mempool thread rotates. Each cached onode points at the bin of its last touch. The tuner ranks memory by age with them (§2.1). |
| **Later use** | A use that ends in a newer bin than the onode's stamp. All touches of one op sequence fall in one bin: one use. |
| **Budget** | Onodes the tuner lets the shard hold, `max` in the code. |
| **Probation, promotion** | The new FIFO for onodes used once so far; moving to the main LRU is promotion. |
| **Ghost list** | Keys of entries evicted lately, kept without data. A miss on one means "this was cached a moment ago". |
| **2Q** | Johnson and Shasha, 1994: a FIFO for newcomers (*A1in*), a ghost list (*A1out*), an LRU for proven entries (*Am*). This series is 2Q with the age bins as the reuse clock. |
| **binned_lru, block, handle** | Ceph's RocksDB block cache, same age bins. A block is ~4 KiB of a table file (about eight onodes). RocksDB hands a block to a reader through a handle; the block is in the list only while no reader holds it. |

### 11.2 Commit 5: used in two later bins, or not cached for good

**The rule:** an onode enters probation when its first use ends, and is
promoted only after uses in two *different later* bins.

```
 age bin (1 s each):   bin 0        bin 1        bin 2        bin 3
                       ├────────────┼────────────┼────────────┼───────────►
 one client op         s r g a                                  one use: enters probation
 scrub, two strides    r                        r               one later use: stays
 backfill              list                     push            one later use: stays
 a hot object          r            r           r               two later uses: promoted
```

What an onode goes through:

```
                        load (miss) or create, pinned by the op
                                │
                ┌──── first use ends: maybe_unpin → _touch ────┐
                │                                              │
       key on the ghost list (§11.4)                    not remembered
                ▼                                              ▼
          ┌───────────┐                               ┌──────────────────┐
          │ MAIN LRU  │◄──── 2nd later use ───────────│ PROBATION (FIFO) │
          │ promoted  │                               │ later_hit 0 → 1  │
          └─────┬─────┘                               └────────┬─────────┘
                │ tail goes when over budget                   │ tail goes when over
                ▼                                              ▼ its share
        out; key remembered                           out; nothing remembered
```

The three new flags on `Onode`:

| Flag | Meaning |
|---|---|
| `cache_promoted` | in the main LRU |
| `cache_later_hit` | on probation, used once in a later bin already |
| `cache_popped` | a trim unlinked it while pinned; it returns to its list when the op lets go, not as a new arrival |

**`_touch()`** runs when a use ends:

| State of the onode | What `_touch()` does |
|---|---|
| promoted | moves it to the LRU's front, as before |
| on probation, same bin as its stamp | nothing; it keeps its FIFO place |
| on probation, first later bin | sets `cache_later_hit`, re-stamps; still in place |
| on probation, second later bin | unlinks it and links it to the LRU's front |

**How big probation may be:**

```
 pmax = max( floor,                        bluestore_onode_cache_probation_floor, 1024
             ratio × budget,               bluestore_onode_cache_probation_ratio, 0.1
             arrivals in the last 4 bins ) a ring of 4 counters, probation_arrivals
```

| Term | Why |
|---|---|
| floor | Holds a backfill scan: `osd_backfill_scan_max` (512) objects of one PG, read into one shard, pushed over the next seconds. |
| arrivals | While the shard is under budget, gives every onode a few seconds however fast a scan runs and however small the shard is. |

Arrivals are counted in the shard's own ring, rotated by a `shift_bins()`
override (now virtual). §10 showed the age bins would count the hot set's
touches too. The age bins are unchanged; the tuner budgets for probation.

**Who goes first when there is too much** (`_trim_to()`, at most
`bluestore_cache_meta_evict_limit` (10) steps per new onode, and as many
again every 50 ms from the mempool thread):

```
 newest on the left
 ┌──── MAIN LRU: promoted ───────────────────┬──── PROBATION: ≤ pmax ───────┐
 │ hot hot hot hot hot hot hot hot hot ◄─ (2) │ new new new new new ◄─ (1)   │
 └────────────────────────────────────────────┴──────────────────────────────┘

 over budget: pmax = min(pmax, max(budget − lru.size, ratio × budget / 2))

 (1) probation above pmax?  pop its tail, even when the shard fits
 (2) lists above budget?    pop probation's tail while it is above pmax,
                            else the LRU's tail
```

| Rule | Reason |
|---|---|
| Probation over its bound goes first, even under budget | a scan must not grow the cache |
| Over budget, the promoted onodes come first: probation gets what the budget leaves after the LRU, **below the floor and the arrivals term if need be** | the hot set goes only when it does not fit by itself |
| Probation still keeps half its share | a shifted working set can prove itself against a stale LRU |
| Only *linked* onodes count against the budget | the onode being added is pinned while its own add's trim runs; counting it drained one promoted onode per two arrivals (§10.2) |

**When admission is on:**

```
 mempool thread starts  ──► cache_bins_rotate = true  ──► ratio, floor applied to shards
 an option changes      ──► config_changed++          ──► the thread re-applies
 mempool thread stops   ──► cache_bins_rotate = false ──► ratio 0 applied
 bluestore_cache_age_bin_interval = 0                 ──► ratio reads as 0
```

- **Promotion needs the bins to move**, and only the mempool thread moves
  them. A tool without the thread admits at once, as before. Bins now rotate
  without the autotuner too.
- **Ratio 0** gives one LRU per shard: every onode is admitted on its first
  use. It is not the old code line for line: the trim still counts only
  linked onodes, where the old one also evicted for the pinned ones.
- **Ratio set to 0 at run time:** what is on probation stays until used and
  is admitted then, as long as the shard is under budget. Over budget,
  probation's tail goes before the LRU's. The ghost list is cleared.
- **Counters:** new `onodes_probation`; `onodes_pinned` no longer counts
  probation onodes.

### 11.3 Commits 7 and 8: the block caches

BlueStore has two `binned_lru` caches: the default one, shared by every
column family but `O`, and the onode column family's own. An onode miss is a
RocksDB get, which is block cache lookups. Same rule, two commits.

**Commit 7, refactor.** `EvictFromLRU()` and `EraseUnRefEntries()` each
carried a copy of the eviction sequence. The second copy did not decrement
the element count, so `elems` kept what it dropped. Now there is one
`EvictEntry()` and one `LRU_InsertAfter()`, with no other change.

**Commit 8, probation.** A shard is one ring list with a sentinel: oldest at
`lru_.next`, evicted first; newest at `lru_.prev`. Probation is a third
segment at the old end:

```
 lru_.next (evicted first)                                        lru_.prev
 ┌─────────────────────┬─────────────────────────────┬─────────────────────┐
 │ PROBATION           │ LOW-PRI POOL (main)         │ HIGH-PRI POOL       │
 │ used once so far    │ used in two later bins      │ index, filter       │
 │ ≤ 10% of capacity   │                             │ blocks              │
 │ NOT in the age bins │ in the age bins             │ counted at PRI0,    │
 │                     │                             │ not in the age bins │
 └─────────────────────┴─────────────────────────────┴─────────────────────┘
                     ▲                             ▲
              lru_probation_                 lru_low_pri_
         (newest on probation;            (newest low-pri entry)
          ->next = oldest main)
```

**Probation's bytes are not in the age bins.** The tuner sees them at its
lowest priority and does not grow the cache for them: 1.72 → 0.12 GiB in
scrub (§3.4).

A block's life:

```
 Insert(key, block) ──► room made (EvictFromLRU) ──► handle to the reader
                                                          │ Release
                                                          ▼
                                             LRU_Insert, first time (IsNew)
                                                          │
                                                          ▼
                                                  PROBATION, newest end
                                                          │
                       Lookup takes the block out of the list; Release puts it back:
                         same bin as its stamp   ──► probation, unchanged
                         first later bin         ──► probation, later_hit = 1, re-stamped
                         second later bin        ──► LOW-PRI POOL: promoted
```

| Flag bit on the handle | Meaning |
|---|---|
| `InProbation` | at the old end, not yet proven |
| `HasLaterHit` | one later use already |
| `IsNew` | inserted, never in the list yet; a lookup while the inserter holds it is not a use |

`LRU_Insert()` is the one place the rule runs: every return to the list
follows a use, with the bin of the moment. The rules around it:

| Rule | What happens |
|---|---|
| **Some blocks skip probation** | High-priority blocks, blocks larger than the share, and everything at ratio 0. A held block that the share shrank under joins the main pool on release. |
| **Trimmed outside the tuner's balance** | `MaintainProbationSize()` evicts probation's oldest while it is over its share: on every release, on an insert without a handle, and on a capacity cut. |
| **Newcomers keep half the share** | Cache full, room needed for a probation block, probation below half its share: the main pool's oldest goes instead. Otherwise a full main pool would evict every newcomer before its second use. |
| **One eviction on overflow** | If the new block overflows the share anyway, the oldest probation block goes, once. |
| **Other evictions take probation first** | Room for a block that skips probation, and a capacity cut, take the oldest blocks, probation's first. |
| **A smaller share throws nothing away** | `SetProbationRatio()` moves the newest probation blocks into the main pool as its oldest (oldest bin) until probation fits. |
| **Off until BlueStore turns it on** | `PriorityCache::PriCache` gets `set_probation_ratio()`, a no-op that `BinnedLRUCache` overrides. The mempool thread sets `rocksdb_cache_probation_ratio` on both caches at start and on change, and 0 before it stops and the DB closes. The mon's cache is untouched. |

Two more changes:

- The mempool thread rotates all four caches' bins itself (meta, data, kv,
  kv onode), autotuner or not.
- New stat `probation` (bytes) in each `rocksdb-cache-*` group.

### 11.4 Commit 10: a squeezed-out hot onode comes straight back

§10.5's case: a hot set bigger than the tuner's budget. A plain LRU holds
whatever the budget allows. With probation in the way it does not:

```
 without the ghost list (§10.5):

   hot onode in the LRU ──over budget: tail evicted──► gone
          ▲                                             │ next read: miss
          │                                             ▼
   evicted again from probation ◄──────────── PROBATION: needs two later bins,
   before its second later use                 pushed out in a fraction of a
          │                                    second at 3,500 misses/s
          ▼
   the LRU shrinks by probation's reserve and never grows back: 3× the misses

 with the ghost list:

   hot onode in the LRU ──tail evicted──► gone, its KEY on the ghost list
                                                │ next read: miss
                                                ▼
                                   key found ──► straight to the LRU's front
```

This is 2Q's *A1out*. Per shard:

| Part | How it works |
|---|---|
| **Containers** | `ghosts`, a list of 64-bit keys, oldest first; `ghost_pos`, key → place. Both are in the `bluestore_cache_other` mempool, so the tuner charges them to the meta cache. Tens of bytes per key. |
| **Remember on eviction** | When `_trim_to()` pops an onode from the LRU (not from probation), the object exists and admission is on, `_ghost_add()` puts the key at the back. A key evicted again moves to the back. |
| **Bound** | Capped at the shard's budget; up to four of the oldest keys are dropped per add. |
| **Take on arrival** | In `_touch()`, for an arrival (first use ended, not linked, not popped), `_ghost_take()` looks the key up. Found: the key is forgotten and the onode goes to the LRU's front, promoted. Not found: probation. |
| **The key** | A 64-bit hash of the whole id: name, namespace, locator key, pool, snap, placement hash, generation, shard. `std::hash<ghobject_t>` would not do: it is built only from the 32-bit placement hash, snap, generation and shard, so same-named objects of two pools share it. A collision promotes a stranger; the LRU ages it out. |
| **Not remembered** | Probation's residue (a scan), deleted objects (name reuse), and evictions with admission off. Turning admission off clears the list. |

The §10.5 RBD read phase has not been re-run with the ghost list yet; its
numbers belong here when it has.

### 11.5 Commits 6, 9 and 11: the tests

Each test drives one shard directly and rotates the bins by hand, so none
depends on the RocksDB version's Cache API or the mempool thread.

**Onode admission (12 tests, commit 6):**

- promotion after two later bins
- a shard starts with probation off; ratio 0 admits at once
- a scan beside a hot set evicts the scan, not the hot set
- a short budget squeezes probation, not the hot set
- arrivals at budget do not drain the hot set
- a shifted working set is promoted at budget
- the floor is an option and keeps the newest arrivals
- a popped pinned onode starts over but keeps its later use
- ratio set to 0 keeps probation's onodes

**Block probation (16 tests, commit 9):**

- promotion after two later bins
- a block shared before first release starts on probation
- ratio 0; off until a ratio is set; lowering the ratio keeps the blocks
- trimmed to its share under capacity
- eviction spares probation below half its share, takes it at or above
- list pointers after removing the newest entries
- `EraseUnRefEntries` keeps the count
- high-priority and oversized blocks are admitted at once
- a held block too big returns to the main pool
- no double eviction on overflow
- a capacity cut takes probation first
- no main-pool eviction for a block that skips probation

**Ghost list (5 tests, commit 11):**

- a re-missed LRU onode skips probation, an unknown one does not
- bounded by the budget
- a key records its latest eviction
- nothing remembered with admission off
- turning it off forgets

**The hot-set test is §10's:**

| Step | Value |
|---|---|
| Hot set | 1,000 promoted onodes, touched every bin |
| Scan | 400 new onodes per bin, for six bins |
| Budget | hot set plus four bins of arrivals |
| Without the arrival ring | probation holds 2,400 and the first hot onode is gone |
| With it | probation holds 1,600 and the hot set is intact |

### 11.6 Commit 12: the knobs

A *Cache Admission* section in the BlueStore configuration reference, and a
release note.

| Option | Default | 0 means |
|---|---:|---|
| `bluestore_onode_cache_probation_ratio` | 0.1 | one LRU per shard: every onode admitted on first use |
| `bluestore_onode_cache_probation_floor` | 1024 | no floor; raise with `osd_backfill_scan_max` |
| `rocksdb_cache_probation_ratio` | 0.1 | every block to the main pool at once |

- **All three change at run time;** the mempool thread applies them.
- **Both admissions are on only while that thread rotates the bins:** not in
  tools without it, not in the mon, not with
  `bluestore_cache_age_bin_interval` 0.
- **Counters:** `onodes_probation` (bluestore), `probation` (each
  `rocksdb-cache-*`). §10.5's method, onode counters between phases, shows
  what the ghost list does on a workload.
