---
title: "Ceph OSD Memory: Keep Read-Once Data Out of the Caches"
description: "Why a Ceph OSD runs up to its memory target under scrub, recovery and RGW writes although almost nothing it caches is used again, and the fix: recovery reads with DONTNEED, and admission control for the onode cache and the RocksDB block caches. Peak RSS drops by up to 70% at the same throughput."
category: storage
tags: [ceph, memory, memtop, osd, bluestore, rocksdb, onode, cache, scrub, recovery, rgw, prioritycache, tcmalloc, patch]
---

* TOC
{:toc}

The [previous post]({% post_url 2026-10-28-ceph-memory-under-load %}) ran a
two-NVMe Ceph cluster under twelve workloads. The OSD sat at or over its
4 GiB `osd_memory_target` in RGW writes, RGW reads, recovery and deep scrub.
This post explains why, and fixes it.

```
 problem   scrub, backfill and RGW PUT touch each object once
           → each onode and RocksDB block goes to the front of its cache
           → the tuner ranks memory by recency, so it gives them the whole budget
           → RSS reaches the target, full of data nobody reads again

 fix       admit to a cache only on proof of reuse (2Q-style probation)
           + recovery reads with FADVISE_DONTNEED

 result    deep scrub        4.30 → 1.28 GiB   (−70%)
           RGW PUT 4 KiB     4.74 → 2.08 GiB   (−56%)
           recovery source   3.72 → 2.58 GiB   (−31%)
           throughput, recovery and scrub time: unchanged within 3%, or better
```

Background on the caches and the tuner:
[Explaining Ceph's memory management]({% post_url 2026-10-21-ceph-memory-management %}).
The code is PR [#73273](https://github.com/ceph/ceph/pull/73273) (§10).

## 1. Results in one view

The target is dense RGW hosts: many OSDs per host, so memory per OSD is a
direct cost. An OSD that sits at its target in every phase leaves nothing to
lower. With the patches, the peak under RGW writes is about half the target
at the same throughput, so `osd_memory_target` can go down.

Peak RSS, GiB, osd.0 unless noted. `osd_memory_target` is 4 GiB. Each run is
on a new cluster with both NVMe drives discarded first, and the two runs of a
pair ran back to back (§5.1).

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

![peak RSS per workload, unchanged build against the final patches, each run on a new cluster, with the time or throughput of each run]({{ site.baseurl }}/assets/images/ceph-osd-mem-admission-peaks-load.png)

- Scrub, recovery and RGW PUT are the targets. They drop 18% to 70%.
- RGW GETs drop less. The data cache holds a working set that the benchmark
  really reads again (§5.4).
- RBD is the control. Its hot set must stay cached, and it does.
- No throughput figure moved by more than 3%, except where it got faster.
- On an erasure-coded 4+2 data pool: RGW PUT 4 KiB −64%, deep scrub −72%
  (§5.7).
- A pool flag for read-once RGW data takes every RGW phase under 1.7 GiB
  (§8).
- A working set that shifts to new objects is admitted as fast as by a plain
  LRU; an earlier version of the series kept it out (§6.6).

## 2. Terms

| Term | Meaning |
|---|---|
| onode | The in-memory record of one object: size, extents, attrs. Loaded from RocksDB on first lookup and kept in the onode cache. |
| shard | The onode cache is split into `osd_num_cache_shards` (32) pieces, each with its own lock and lists. All onode rules below are per shard. |
| tuner | PriorityCache. Splits the OSD's memory budget between the caches, by age. |
| budget | What the tuner lets a cache or shard hold (`max` in the code). |
| age bin | A per-second counter in a ring that the mempool thread rotates (`bluestore_cache_age_bin_interval`, 1 s). Each cached entry points at the bin of its last touch. The tuner ranks memory by these bins. |
| use | An op *pins* an onode while it holds it. The use ends when the last op lets go (`maybe_unpin`). The cache decides at that point, not at lookup. |
| later use | A use that ends in a newer bin than the entry's stamp. All touches of one op sequence fall in one bin and count as one use. |
| probation | The new FIFO for entries used once so far. Moving from it to the main list is *promotion*. |
| ghost list | Keys of entries lately evicted from the main LRU, kept without data. |
| hot set, scan | Objects used again and again; objects touched once in a pass (scrub, backfill, RGW PUT). |
| twin | memtop's "heap, not in any mempool" row: the onode memory the mempools do not count (§3.2). |
| binned_lru, block, handle | Ceph's RocksDB block cache, with the same age bins. A block is ~4 KiB of a table file, about eight onodes. A reader holds a block through a handle; the block is in the LRU list only while no reader holds it. |
| 2Q | Johnson and Shasha, 1994: a FIFO for newcomers (*A1in*), a ghost list (*A1out*), an LRU for proven entries (*Am*). |

## 3. Why the OSD fills its target

### 3.1 The tuner rewards recency

The tuner splits one budget between four caches: BlueStore's data and onode
caches, and the two RocksDB block caches. Below the target it grows the
budget; above it, it cuts. Each cache asks for memory by age: bytes used in
the last second rank first. Nothing asks whether an entry was used *twice*.
So a workload that keeps touching new objects has unlimited top-priority
demand.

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
                                             the tuner counts only half of what a
                                             small object's onode really costs, §3.2)
```

### 3.2 A cached onode costs twice what the tuner counts

The mempools count `sizeof` of the onode structures. They miss the object
names (two copies: one in the onode, one in the lookup map), the `std::map`
nodes and the allocator's size-class rounding. memtop's untracked heap moves
one for one with the onode cache: when the tuner trimmed onodes from 1.20 to
0.77 GiB, the untracked heap fell from 1.35 to 0.92 GiB. For RGW-sized objects
the real cost is about 2× the counted bytes.

osd.0 at its RGW 4 KiB PUT peak, unchanged build:

| Part | GiB | Note |
|---|---:|---|
| onode cache, as the mempools count it | 1.34 | objects written in this phase, never read back |
| heap not in any mempool (the twin) | 1.64 | |
| RocksDB memtables | 0.74 | not under the tuner |
| RocksDB block caches | 0.27 | |
| PG log | 0.19 | |
| tcmalloc free lists | 0.35 | |
| everything else | 0.19 | |
| **RSS** | **4.72** | heap in use 4.34 |

63% of the peak is onodes nobody will use again. The tuner budgeted them as
1.34 GiB; they cost 2.98.

### 3.3 Fix only the onodes, and the block caches take the room

Backfill lists a PG's objects with an iterator, then loads each onode with a
single-key read. Every block read goes into the block cache (RocksDB's
`fill_cache`, on by default) as "recent". With onode admission alone, the
tuner gave the freed room to the block caches:

- recovery source: 4.12 → only 3.94 GiB; its onode block cache grew 0.12 →
  0.89 GiB
- deep scrub: the omap block cache grew to 2.00 GiB

So both caches need admission (§5.2).

### 3.4 tcmalloc holes are a symptom

The previous post's biggest single consumer was tcmalloc's central free
list, up to 2.19 GiB. Holes appear when the tuner *cuts* a cache under churn.
The evicted onodes leave free slots in spans that still hold live objects of
the same size class. Ceph has freed the memory, but tcmalloc cannot return
it. Stop the filling and the holes shrink too: 1.99 → 0.22 GiB in RGW PUT
4 KiB, 2.13 → 0.20 GiB in scrub.

## 4. The fix

### 4.1 The idea: admit on proof of reuse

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

A plain LRU cannot tell a scan's object from a hot one when it arrives. The
only difference is a second use, *later*. So each newcomer waits in a small
FIFO, *probation*, and only later uses move it to the main list. This is 2Q,
with Ceph's age bins as the clock.

Why the rule is "used in two different later bins":

| Pattern | Uses, by age bin | Verdict |
|---|---|---|
| one client op: stat, read, getattr | all in one bin | one use |
| backfill: list, then push seconds later | two bins | one later use |
| scrub: a large object read in strides | two bins | one later use |
| a block that straddles two scrub chunks (8 onodes per block, 15 objects per chunk) | two bins | one later use |
| a hot object | three or more bins within seconds | two later uses |

One later use is noise: every scan makes one. The first block-cache version
promoted on one later use, and scrub then filled the onode block cache with
1.15 GiB of straddling blocks. Two later uses in different seconds is signal, and a hot
object earns them within seconds.

Design limits: no new per-workload tuning, no change to the tuner, and
neither the scan nor the client may slow down.

The whole design in one picture:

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
 ┌─ RocksDB block cache (binned_lru; BlueStore has two, §4.4) ───────────┐
 │                                                                        │
 │  block read from disk ──► reader lets go ──► PROBATION (list tail)     │
 │                                                  │ used in two         │
 │                                                  ▼ later age bins      │
 │                                             LOW-PRI POOL (main)        │
 │  Priority::HIGH blocks (opt-in, §4.4) ────► HIGH-PRI POOL              │
 └────────────────────────────────────────────────────────────────────────┘
```

**Why full 2Q for onodes, but only probation for blocks.** Both caches get
probation for the same reason: a scan must not win the tuner's budget (§3).
Only the onode cache also gets 2Q's ghost list:

```
 classic 2Q, and Ceph's data cache (TwoQBufferCacheShard)
   new ─► A1in (FIFO) ─evict─► A1out (keys) ─re-miss─► Am (LRU)
          hits in A1in do not promote; reuse is proven only by coming back

 onode cache shard (commits 5, 10)
   new ─► probation ─2 later bins─► main LRU ─evict─► ghost (keys)
              │                                          │ re-miss
              └─ evict: forgotten                        └──► main LRU front

 block cache shard (commit 8)
   new ─► probation ─2 later bins─► low-pri pool ─evict─► gone
```

| Reason | Onode cache | Block cache |
|---|---|---|
| Measured failure | §6.5: RBD 4 KiB random reads, budget below the hot set: 3× the misses (625k vs 198k). The ghost list was added for this | none clear: onode-column-family block misses in the RBD run went 0.94M → 1.13–1.59M at ratio 0.1, too noisy to act on (§5.6) |
| Reuse density | one entry per object: a hot onode must earn two later bins by itself | about 8 onodes per block: a hot block is touched through any of them and reaches two later bins sooner |
| Key lifetime | the object id is stable, and BlueStore knows whether the object still exists | SST file + offset: compaction rewrites files, so remembered keys go stale |
| Code ownership | BlueStore's own class | a `rocksdb::Cache` implementation with `#if` branches per RocksDB version |

The first row is measured; the other three are design reasons, not tested.

Unlike classic 2Q, the ghost list remembers only what the *main LRU*
evicted. Classic A1out remembers probation's evictions, and that would
reward a scan: backfill lists an object, the object falls off probation,
then the push misses and would be promoted.

### 4.2 Recovery reads with FADVISE_DONTNEED (commits 1, 2)

```
 replicated   RecoveryHandle::cache_dont_need: default false, nothing sets it true
              → the first push chunk (up to osd_recovery_max_chunk, 8 MiB) is cached
   commit 1   default true; cleared only in maybe_kick_recovery,
              where a client op waits for the object and will read it next

 EC           ECBackendL passes 0 for recovery reads; the ECCommon read request
              leaves its default, also 0 → sources cache what they read
   commit 2   FADVISE_DONTNEED in both places
```

Source OSD data cache during backfill: 1.05 → 0.00 GiB. On an EC pool:
1.8–2.0 GiB per source → none (§5.7).

### 4.3 Onode cache probation (commit 5)

Each shard gets a probation FIFO beside its LRU. When a use ends, the
onode's age bin decides what happens:

```
 age bin (1 s each):   bin 0        bin 1        bin 2        bin 3
                       ├────────────┼────────────┼────────────┼───────────►
 one client op         s r g a                                  one use: enters probation
 scrub, two strides    r                        r               one later use: stays
 backfill              list                     push            one later use: stays
 a hot object          r            r           r               two later uses: promoted
```

```
                        load (miss) or create, pinned by the op
                                │
                ┌──── first use ends: maybe_unpin → _touch ────┐
                │                                              │
       key on the ghost list (§4.5)                     not remembered
                ▼                                              ▼
          ┌───────────┐                               ┌──────────────────┐
          │ MAIN LRU  │◄──── 2nd later use ───────────│ PROBATION (FIFO) │
          │ promoted  │                               │ later_hit 0 → 1  │
          └─────┬─────┘                               └────────┬─────────┘
                │ tail goes when over budget                   │ tail goes when over
                ▼                                              ▼ its share
        out; key remembered                           out; nothing remembered
```

`_touch()` runs when a use ends:

| State of the onode | What `_touch()` does |
|---|---|
| promoted | moves it to the LRU's front, as before |
| on probation, same bin as its stamp | nothing; it keeps its FIFO place |
| on probation, first later bin | sets `cache_later_hit`, re-stamps; stays in place |
| on probation, second later bin | moves it to the LRU's front (`cache_promoted`) |

A third flag, `cache_popped`, marks an onode a trim unlinked while it was
pinned. It goes back to its list when the op lets go, not as a new arrival.

**How big probation may be:**

```
 pmax = max( floor,                        bluestore_onode_cache_probation_floor, 1024
             ratio × budget,               bluestore_onode_cache_probation_ratio, 0.1
             arrivals in the last 4 bins ) a ring of 4 counters, probation_arrivals
```

- The floor holds a backfill batch: `osd_backfill_scan_max` (512) objects of
  one PG, read into one shard and pushed over the next seconds.
- The arrivals term gives every onode a few seconds, however fast a scan runs
  and however small the tuner makes the shard. It counts arrivals in the
  shard's own ring, not in the age bins; §6 shows why.

**Who goes first when there is too much** (`_trim_to()`, up to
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
| Over budget, promoted onodes come first: probation gets what the budget leaves after the LRU, below the floor if need be | the hot set goes only when it does not fit by itself |
| Probation still keeps half its share | a shifted working set can prove itself against a stale LRU |
| Only *linked* onodes count against the budget | the onode being added is pinned during its own add's trim; counting it drained one promoted onode per two arrivals |

**When admission is on:**

```
 mempool thread starts  ──► cache_bins_rotate = true  ──► ratio, floor applied to shards
 an option changes      ──► config_changed++          ──► the thread re-applies
 mempool thread stops   ──► cache_bins_rotate = false ──► ratio 0 applied
 bluestore_cache_age_bin_interval = 0                 ──► ratio reads as 0
```

- Promotion needs the bins to move, and only the mempool thread moves them. A
  tool without that thread admits at once, as before. The bins now rotate
  without the autotuner too.
- Ratio 0 gives one LRU per shard: every onode is admitted on its first use.
  One difference from the old code remains: the trim counts only linked
  onodes.
- Ratio set to 0 at run time: under budget, what is on probation stays until
  used, then is admitted; over budget, probation's tail goes first. The ghost
  list is cleared.
- Counters: new `onodes_probation`; `onodes_pinned` no longer counts
  probation onodes.

### 4.4 RocksDB block cache probation (commits 7, 8)

BlueStore has two `binned_lru` caches: the default one, shared by every
column family except `O`, and the onode column family's own. An onode miss
is a RocksDB get, which is block cache lookups. Same rule as the onodes.

A cache shard is one ring list with a sentinel. Probation is a third segment
at the old end:

```
 lru_.next (evicted first)                                        lru_.prev
 ┌─────────────────────┬─────────────────────────────┬─────────────────────┐
 │ PROBATION           │ LOW-PRI POOL (main)         │ HIGH-PRI POOL       │
 │ used once so far    │ used in two later bins      │ index and filter    │
 │ ≤ 10% of capacity   │                             │ blocks, only if     │
 │ NOT in the age bins │ in the age bins             │ _with_high_priority │
 │                     │                             │ (off by default);   │
 │                     │                             │ counted at PRI0,    │
 │                     │                             │ not in the age bins │
 └─────────────────────┴─────────────────────────────┴─────────────────────┘
                     ▲                             ▲
              lru_probation_                 lru_low_pri_
```

Index and filter blocks are the metadata blocks of each SST file. The
filter block (a bloom filter) says whether a key may be in the file; the
index block says which data block holds it. Every RocksDB get reads them
before any data block.

| Option | Default | Effect |
|---|---|---|
| `rocksdb_cache_index_and_filter_blocks` | true | they live in the block cache, next to data blocks |
| `rocksdb_cache_index_and_filter_blocks_with_high_priority` | false | only when true does RocksDB insert them as `Priority::HIGH`, into the high-pri pool |

So on a stock OSD the high-pri pool is empty, and index and filter blocks go
through probation like data blocks. A hot one is used in many age bins and
is promoted within seconds.

The key point: probation's bytes are **not in the age bins**. The tuner sees
them at its lowest priority and does not grow the cache for them. In scrub
the omap block cache went 1.72 → 0.12 GiB (§5.2).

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
                         first later bin         ──► probation, HasLaterHit, re-stamped
                         second later bin        ──► LOW-PRI POOL: promoted
```

`LRU_Insert()` is the one place the rule runs. The rules around it:

| Rule | What happens |
|---|---|
| Some blocks skip probation | high-priority blocks (index and filter blocks, only with `..._with_high_priority` set), blocks larger than the share, everything at ratio 0 |
| Trimmed outside the tuner's 5 s balance | `MaintainProbationSize()` evicts probation's oldest while it is over its share: on every release, on an insert without a handle, on a capacity cut |
| Newcomers keep half the share | cache full and probation below half its share: the main pool's oldest goes instead. Otherwise a full main pool would evict every newcomer before its second use |
| One eviction on overflow | a new block that overflows the share anyway evicts the oldest probation block, once |
| Other evictions take probation first | room for a block that skips probation, and a capacity cut, take the oldest blocks, probation's first |
| A smaller share throws nothing away | `SetProbationRatio()` moves the newest probation blocks into the main pool |
| Off until BlueStore turns it on | `PriCache::set_probation_ratio()` is a no-op that `BinnedLRUCache` overrides. The mempool thread sets it at start and on change, and 0 before it stops. The mon's cache is untouched |

Commit 7 is a refactor: one `EvictEntry()` and one `LRU_InsertAfter()`
instead of two copies. It also fixes a stat: `EraseUnRefEntries()` did not
decrement `elems`. Each `rocksdb-cache-*` perf group gets a new `probation`
stat (bytes).

### 4.5 Ghost list: a squeezed-out hot onode comes straight back (commit 10)

When the hot set is bigger than the tuner's budget, probation gets in the
way. A plain LRU holds whatever the budget allows; with probation, a
re-missed hot onode must prove itself again (§6.5):

```
 without the ghost list:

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

| Part | How it works |
|---|---|
| Containers | `ghosts`, a list of 64-bit keys, oldest first; `ghost_pos`, key → place. In the `bluestore_cache_other` mempool, so the tuner charges them to the meta cache. Tens of bytes per key. |
| Remember | When `_trim_to()` pops an onode from the LRU (not from probation), the object exists and admission is on. |
| Bound | The shard's budget; up to four of the oldest keys dropped per add. |
| Take | In `_touch()`, for an arrival: key found → forget it, link the onode to the LRU's front. Not found → probation. |
| Key | A 64-bit hash of the whole id (name, namespace, locator, pool, snap, hash, generation, shard). `std::hash<ghobject_t>` uses only the 32-bit placement hash, snap, generation and shard, so same-named objects of two pools would share it. A collision promotes a stranger; the LRU ages it out. |
| Not remembered | probation's residue (a scan), deleted objects, evictions with admission off |

A later commit also remembers what probation evicts (§6.6).

### 4.6 Why it holds up

| What could go wrong | Guard |
|---|---|
| A fast scan flushes a newcomer before its second use | under budget, probation keeps the last four bins of arrivals, and at least 1024 per shard |
| The scan's residue is protected over the hot set (§6) | arrivals counted in their own ring; over budget, promoted onodes come first |
| A stale LRU keeps a shifted working set out | half of probation's share is kept for newcomers, over budget too; the keys probation evicts keep their credit (§6.6) |
| A hot set larger than the budget churns through probation (§6.5) | the ghost list sends a re-missed onode straight to the LRU |
| The tuner grows the cache for probation anyway | block probation is not binned, so the tuner ranks it last; onode probation is trimmed first, even under budget |
| Nothing is ever promoted (bins not rotating) | admission is off unless the mempool thread rotates the bins |
| An operator wants the old behaviour | ratio 0: every onode and block is admitted on first use |

### 4.7 Knobs and counters

| Option | Default | 0 means |
|---|---:|---|
| `bluestore_onode_cache_probation_ratio` | 0.1 | one LRU per shard: every onode admitted on first use |
| `bluestore_onode_cache_probation_floor` | 1024 | no floor; raise it with `osd_backfill_scan_max` |
| `rocksdb_cache_probation_ratio` | 0.1 | every block to the main pool at once |

- All three change at run time; the mempool thread applies them.
- Admission is on only while that thread rotates the bins: not in tools
  without it, not in the mon, not with `bluestore_cache_age_bin_interval` 0.
- Watch it live: `ceph tell osd.0 perf dump` shows
  `bluestore.onodes_probation`, `rocksdb-cache-O.probation` and
  `rocksdb-cache-default.probation`.

## 5. Measurements

### 5.1 How it was measured

- Cluster, build and tools are those of the previous post: vstart, two NVMe
  OSDs with write cache set to write-through, RelWithDebInfo, memtop at one
  sample per second.
- §1 pairs: each run on a new cluster (`vstart -n`). Both NVMe drives get
  `blkdiscard` and 30 s idle first. Without that, SSD garbage collection
  differed within a pair, and the same 128 GiB fill varied by 14%.
- Scrub and recovery get an unrecorded fill first (four RBD images, 128 GiB;
  for scrub also 180 s each of RGW PUT 4 MiB and 4 KiB, about 52 thousand
  big and 1.6 million small objects), then a daemon restart and the recorded
  phase. RBD and RGW run their phases on the empty cluster.
- A first set of pairs, drives formatted but not discarded, gave the same
  picture: scrub 4.33 → 1.27, recovery source 3.92 → 2.63, RGW PUT 4 KiB
  4.74 → 2.09 GiB.
- All builds are at the same commit, with the patches in the working tree.
  Ceph refuses an erasure-code plugin whose version differs from the
  daemon's.
- Peak = RSS as sampled. A part's value = its highest value held for three
  samples in a row.

### 5.2 Step by step: both caches need admission

These runs used the first onode rule (promote on one later use). They ran on
one cluster, restarted before each run, with a data set that grew to about
6 million small objects. They show where the room goes after each change.

Peak RSS, GiB:

| Workload | Unchanged | + recovery DONTNEED + onode admission | + block admission |
|---|---:|---:|---:|
| Deep scrub, osd.0 | 4.35 | 3.34 | **1.57** |
| Recovery, source / target | 4.12 / 2.63 | 3.94 / 2.00 | **3.10 / 1.33** |
| RGW PUT 4 MiB | 2.96 | 1.59 | **1.38** |
| RGW PUT 4 KiB | 4.65 | 2.26 | **2.09** |
| RBD write 4 KiB | 3.50 | 3.87 | **2.85** |

Deep scrub, osd.0 at its peak, by consumer:

| Consumer, GiB | Unchanged | + onode admission | + block admission |
|---|---:|---:|---:|
| onode cache (counted) | 1.48 | 0.13 | 0.21 |
| heap not in any mempool (twin) | 1.77 | 0.48 | 0.42 |
| RocksDB block cache, omap (default CF) | 1.72 | **2.00** | 0.12 |
| RocksDB onode block cache | 0.58 | 0.69 | 0.23 |
| tcmalloc free lists | 2.13 | 0.29 | 0.20 |
| **RSS peak** | **4.35** | **3.34** | **1.57** |

With onode admission alone, the tuner moved the room to the block caches
(1.72 → 2.00), and RBD write 4 KiB even *rose*. Only when the block caches
also refuse read-once blocks does the OSD stop at what the workload needs.

### 5.3 Scrub and recovery

**Deep scrub** (final patches, §1):

| osd.0 at peak, GiB | Unchanged | Final |
|---|---:|---:|
| onodes + twin | 1.70 + 1.81 | 0.38 + 0.35 |
| the two block caches | 0.69 + 0.79 | 0.11 + 0.21 |
| free lists | 1.73 | 0.40 |

- The smaller onode block cache hits more: 19.1 M hits / 0.92 M misses
  against 12.4 M / 1.09 M, since scan blocks no longer evict reused ones. The
  scrub was 4% faster.
- Caveat: deep scrub writes digests for objects older than two hours that
  have none. The first scrub after a bulk write also writes (0.55–0.64 GiB
  of memtables). Compare scrubs on the same digest state.

**Recovery:** osd.1 is stopped; 32 GiB of 4 MiB writes and 90 s of 4 KiB
random writes land on osd.0 alone; osd.1 returns and 177 PGs recover (113
from their logs, 64 by backfill).

- Source: data cache 1.16 → 0.00 GiB, onode block cache 0.62 → 0.06 GiB.
- What stays on the source is real: 1.09 GiB of onodes and extent maps of
  the 32 thousand RBD objects that the random writes fragmented and touched
  again and again. They belong in the main LRU.
- A first pair showed +12% recovery time. That cluster's fill was already
  slower (1125 vs 1309 MiB/s) before any patched code ran. On discarded
  drives: 287 s vs 292 s.

### 5.4 RGW

Four phases on fresh buckets, 180 s each: PUT 4 MiB, PUT 4 KiB, GET 4 MiB,
GET 4 KiB.

**PUT 4 KiB:** onodes + twin 2.03 + 1.81 → 0.69 + 0.34 GiB, free lists
2.63 → 0.74 GiB. What remains is RocksDB memtables (0.72 GiB), outside the
tuner.

**PUT 4 MiB:** 1.57 GiB, against 1.38 with the first version. The 1024
floor keeps 0.69 GiB of just-written onodes: 32 thousand 4 MiB objects with
about 12 KiB of extents and blobs each. That is the price of keeping
backfill batches and the RBD hot set whole (§5.6).

**GETs: the data cache holds a real working set.** warp's
`--list-existing` keeps the first `--objects` keys of the bucket (2,500 by
default) and reads them at random:

```
 RGW GET 4 MiB, 180 s
   keys read           2,501 of 53,774 written; 112 thousand GETs = 45 reads per object
   osd.0 primary for   55% of them: a 5.4 GiB working set
   data cache at end   2.15 GiB = 40% of it → 40% of read bytes hit (31% over the phase)
```

Uniform random reads hit exactly the resident fraction, whatever the policy.
A uprobe trace of the 2Q shards shows a third of the inserts are objects
evicted seconds earlier and read again. The two builds' peaks are different
events:

| osd.0 at its peak, GiB | Unchanged, 47 s in | Final, 179 s in |
|---|---:|---:|
| RSS | 4.37 | 3.85 |
| data cache | 0.86 | 2.13 |
| onodes + twin | 0.32 + 0.42 | 0.11 + 0.19 |
| allocator free lists | 2.00 | 0.73 |

- Unchanged: the peak is PUT 4 KiB residue, free lists above all. It stays
  over the target until tcmalloc releases it 15 s later.
- Final: the peak is the data cache filled to the tuner's budget
  (0.85 × target − 768 MiB = 2.65 GiB, about 0.4 GiB of it kept by the kv and
  onode caches), under the target. §1's 4.09 includes the 15 s after warp
  stops.
- The gain shows as throughput. With the residue over the target, the
  unchanged build's tuner cut its budget twice in the phase, so its data
  cache grew slower and GET 4 MiB ran 10–12% slower (2187 → 2408 MiB/s in
  §1) from the same number of drive reads.

**Truly read-once GETs** (the first 50,000 keys, each read about twice in
180 s) still fill the data cache to its budget, in both builds:

| osd.0, GET 4 MiB over 50,000 keys | Unchanged | Final |
|---|---:|---:|
| data cache hit share, bytes | 0.6% | 1.3% |
| data cache at end, GiB | 1.18 | 1.97 |
| RSS peak, GiB | 4.48, 28 s in | 3.67, 169 s in |

The 2Q warm-in bound does not hold for a scan. The hot list's unused share
is lent to warm-in, and warm-in bytes count as fresh for the tuner. A fix
would be data-cache admission, which is not in this series. §8 gives the
operator a pool flag instead.

### 5.5 RBD: the hot-set check

fio touches the same 32 thousand 4 MiB objects again and again, so their
onodes must be promoted and kept. Phases: a 4 MiB sequential fill, then
4 KiB random writes, 4 KiB random reads and 4 MiB reads, 180 s each.

- **The hot set is kept.** The onode cache holds 0.92–0.93 GiB in read
  4 KiB on every build. Each object is touched several times a second and
  is promoted within its first second on probation.
- **On a new cluster, memory does not change.** The floor holds
  1024 × 32 = 32,768 onodes, as many as the images have objects.
- **On a grown data set it does.** In §5.2's runs, write 4 MiB lost half its
  peak (2.72 → 1.36 GiB): stale onodes of earlier phases.
- **Spread.** Two identical unchanged runs differed by 11% in read 4 KiB
  (175k vs 156k IOPS). Every patched number fell inside that spread, except
  write 4 KiB, 2–4% lower.

### 5.6 Tuning the floor and the ratio

The floor came from three re-tests on the grown data set (about 7.5 million
small objects):

| Probation floor | Memory | Cost |
|---|---|---|
| 1024 onodes per shard | RGW PUT 4 MiB 2.13 GiB instead of 1.38 | none |
| 256 per shard | scrub 1.40, recovery 1.56 GiB | recovery 484 s instead of 358, degraded 4K writes −16%; RBD read 4 KiB 130k IOPS instead of 156–175k |
| time only: last four bins of arrivals | as above | recovery 537 s; RBD read 4 KiB 140k IOPS |
| **final: last four bins, and at least 1024** | §1 | none measured |

- 256 is too small: a backfill scan reads up to 512 objects of one PG into
  one shard and pushes them over the next seconds. Half were evicted before
  their push. The RBD hot set lost onodes before their second use the same
  way.
- Time alone shrinks to nothing under a scan: the tuner's budget follows the
  binned onodes, and under a scan those are probation itself.

The ratio, swept on new clusters with scrub as the scan and RBD as the hot
set:

| ratio | scrub peak, osd.0, GiB | scrub time, s | RBD read 4 KiB, IOPS | onode block cache misses, RBD run |
|---|---:|---:|---:|---:|
| unchanged | 4.30 | 420 | 174k | 0.94M |
| 0.05 | 1.03 | 410 | 163k | 1.97M |
| **0.1** (two runs) | 1.28 | 404 | 169k, 170k | 1.13M, 1.59M |
| 0.25 | 1.87 | 393 | 166k | 0.88M |
| 0.5 | 3.04 | 394 | 177k | 0.89M |

- 0.05 costs the hot set: twice the misses.
- 0.25 gets the misses back for 0.6 GiB more in the scan.
- 0.5 costs the scan (3.04 GiB) and gains no time.
- The two runs at 0.1 differ by a third in misses, so only the ends are
  clear. 0.1 stays.

### 5.7 An erasure-coded data pool

Dense RGW deployments keep the data pool erasure coded. Setup:

| Item | Value |
|---|---|
| RGW data pool | EC k=4 m=2, failure domain OSD |
| OSDs | six (each NVMe split in three), target 4 GiB |
| Other pools | replicated, size 3 |
| Per OSD | a 1 MiB shard of each 4 MiB object, a 4 KiB shard of each small one, so more onodes per byte than replicated |

Peak RSS, GiB, highest of the six OSDs (osd.1 for the recovering OSD):

| Workload | Unchanged | Final | Change | Load, unchanged → final |
|---|---:|---:|---:|---|
| RGW PUT 4 MiB | 1.15 | **0.95** | −17% | 1079 → 1079 MiB/s |
| RGW PUT 4 KiB | 4.57 | **1.63** | −64% | 6210 → 7039 obj/s |
| RGW GET 4 MiB | 4.46 | **3.49** | −22% | 2058 → 2260 MiB/s |
| RGW GET 4 KiB | 4.14 | **2.99** | −28% | 3075 → 3076 obj/s |
| Deep scrub | 4.44 | **1.24** | −72% | 340 s → 325 s |
| EC recovery, sources / osd.1, without commit 2 | 3.05 / 1.11 | 3.07 / 1.09 | +1% / −2% | clean after 158 s → 168 s |
| EC recovery: three patches → + commit 2 | 3.02 / 1.09 | **1.16** / 1.09 | −62% / 0% | clean after 164 s → 156 s |
| Replicated RBD recovery, source / osd.1 | 2.71 / 1.41 | 1.78 / 1.34 | −34% / −5% | clean after 80 s → 81 s |

- **PUT 4 KiB:** all six unchanged OSDs ran past the target, with about
  3.5 GiB of onodes and twin each. Patched, the onode cache stays at
  0.23 GiB and the phase writes 13% more objects per second.
- **GET 4 MiB** drops 22% here against 6% replicated. Each OSD's working set
  is a quarter of the replicated one (1 MiB shards), so the data cache
  settles further under the budget.
- **Scrub:** unchanged, each OSD sits at 4.4 GiB (1.5 onodes, 1.9 twin,
  0.9 onode block cache). Patched, 73–76 thousand onodes are resident per
  OSD instead of 390–560 thousand, almost all on probation. 4% faster.
- **EC recovery:** osd.1 was down for 120 s of 4 MiB PUTs (33–34 thousand
  objects), then rebuilt from the other five. The primary reads four
  shards, one per source, with no fadvise flag, and each source's data cache
  grew 0 → 1.8–2.0 GiB. Commit 2 keeps them at zero: the sources stay at
  their pre-recovery 1.16 GiB and the rebuild is 5% faster.

## 6. Review: a scan beside a hot set

Dan van der Ster reviewed PR #73273 on 2 November 2026 and found a gap no
test above could show, since each test ran one workload at a time.

### 6.1 The problem

- Probation promises every new onode the time of "the last four bins of
  arrivals" before eviction.
- The first code measured this with the age bins. But the age bins count
  every onode stamped in the last four seconds, hot onodes in the main LRU
  too.
- So with a hot set of H onodes and a scan of R onodes per second, probation
  may hold H + 4R scan onodes, not 4R.
- When the budget is tight, the shard is over budget while probation is
  within its bound. The trim takes the LRU's tail: the hot set.

```
 shard over budget, probation within pmax: _trim_to takes the LRU's tail

 ┌───────────── main LRU: the hot set, H ─────────────┬───── probation, ≤ pmax ──────┐
 │ hot  hot  hot  hot  hot  hot  hot  hot ◄── evicted │ scan scan scan scan scan     │
 └────────────────────────────────────────────────────┴──────────────────────────────┘

 pmax = max(1024,  ratio × budget,  sum of the newest four age bins)
                                    └── stamps: the H hot onodes count too, not only arrivals
```

With M the shard's budget in onodes:

| | Intended | As first written |
|---|---|---|
| Probation may hold | max(1024, M/10, 4R) | max(1024, M/10, **H + 4R**) |
| Shard when memory is tight (M ≈ H + 4R) | H + 4R = M: fits | H + (H + 4R) = M + H: over by H |
| What `_trim_to()` evicts | nothing | H onodes from the LRU's tail: the hot set |

Why M ≈ H + 4R when memory is tight: the tuner budgets the shard from the
age bins. The hot onodes and the newest four seconds of arrivals share the
top priorities. Older probation onodes rank lower and get memory only if no
other cache asks, and at the target the data and block caches do ask.

What happens to a hot onode: it misses once, re-enters probation and needs
about two seconds to be promoted again. Then the LRU is over budget by H
again and the tail goes again. The hot set misses once every few seconds.

How big:

| | H per shard | 4R per shard | Probation may hold |
|---|---:|---:|---:|
| This lab (scrub of 6 M objects in 404 s, 32 shards) | 1,000 | 1,900 | 2,900 instead of 1,900 |
| A host with 2 M hot objects | 62,000 | 1,900 | 64,000 instead of 1,900 |

The lab tests missed it: each workload ran alone, and the lab's hot set per
shard (32 thousand / 32) is about the floor.

### 6.2 The fix: count arrivals, not stamps

- Each shard keeps its own ring of four counters that counts only entries
  into probation. A `shift_bins()` override rotates it, so
  `CacheShard::shift_bins()` became virtual.
- Arrivals are not decremented on promotion or eviction. The bound is "what
  came in during the last four seconds", generous by at most what left
  early.
- The age bins are unchanged, so the tuner's view does not change.
- Result: probation ≤ max(1024, M/10, 4R). Nothing is evicted while the
  budget covers H + 4R. Below that, the LRU's tail still goes, and that is
  the tuner's call.

A unit test drives the case directly:

| Step | Value |
|---|---|
| Hot set | 1,000 promoted onodes, touched every bin |
| Scan | 400 new onodes per bin, for six bins |
| Budget | hot set plus four bins of arrivals |
| Without the fix | probation holds 2,400; the first hot onode is gone |
| With it | probation holds 1,600; the hot set is intact |

Nine more review passes settled the trim order and the on/off rule of §4.3,
and moved the `maybe_unpin` race fix out to its own PR (§10).

### 6.3 Test on a small box

| Item | Value |
|---|---|
| Host | 8-core VM, two 8 GiB virtio disks, two OSDs |
| Shards | `osd_num_cache_shards` 8, so the hot set per shard is well above the floor |
| Hot set | two 1536 MiB RBD images, 64 KiB objects: 21–30 thousand primary onodes per OSD |
| Scan | deep scrub of a pool of 250–320 thousand 4 KiB objects |
| Run | random reads alone; the same during the scrub; alone again |

Hot-set misses during the scrub (the scan phase's onode misses minus the
scrub's own loads):

| Target | Build | Misses, osd.0 / osd.1 | Onodes held, reads alone → end of scrub (on probation), osd.0 |
|---|---|---:|---:|
| 1 GiB | stock main | 22.7k / 43.4k | 52.2k → 82.8k (0) |
| 1 GiB | PR as reviewed | 41.9k / 75.1k | 21.4k → 27.8k (7.8k) |
| 1 GiB | PR with the fix | **13.7k / 52.3k** | 21.1k → 23.8k (3.8k) |
| 1.25 GiB | stock main | 5.0k / 24.6k | 52.4k → 82.5k (0) |
| 1.25 GiB | PR as reviewed | 43.9k / 88.7k | 21.3k → 26.8k (6.8k) |
| 1.25 GiB | PR with the fix | **30.7k / 84.0k** | 21.3k → 24.5k (4.4k) |

- The fix cuts the hot set's misses in all four comparisons against the
  reviewed build, and halves probation at the end of the scrub.
- The hot set still misses. On this box the budget dips below H + 4R while
  the scrub also fills the data and block caches, and no bound helps then.
- Stock misses least because it keeps three times the onodes (82 thousand
  against 24–28), and the tuner grants it that memory. The series trades a
  cache a third the size for a few thousand extra misses under a scan when
  memory is this tight.
- Throughput on this box was too noisy to use (15–30 thousand IOPS for the
  same code).

### 6.4 Re-run on the blog's host

The §1 pairs again, unchanged against the series after all review passes.
Peak RSS, GiB, osd.0 / osd.1:

| Workload | Before | After | Change | Time or throughput |
|---|---:|---:|---:|---|
| Deep scrub | 4.31 / 4.31 | **1.29 / 1.29** | −70% | 393 s → 414 s |
| Recovery, source / target | 4.07 / 1.97 | **2.60 / 1.58** | −36% / −20% | clean after 326 s → 266 s |
| RGW PUT 4 MiB | 2.07 / 2.07 | **1.58 / 1.57** | −24% | 1130 → 1208 MiB/s |
| RGW PUT 4 KiB | 4.60 / 4.56 | **2.09 / 2.05** | −55% | 7885 → 8516 obj/s |
| RGW GET 4 MiB | 4.30 / 4.33 | 4.11 / 3.67 | −4% / −15% | 2293 → 2324 MiB/s |
| RGW GET 4 KiB | 3.75 / 3.80 | 3.71 / 3.40 | −1% / −11% | 3092 → 3092 obj/s |
| RBD, four phases | 1.62–4.61 | 1.61–4.56 | 0% to −4% | −4% to +6% |

The same picture as §1, which is what the review's changes should leave
alone: on this host the hot set and the scan never meet in one phase. All
time and throughput changes are inside the spread of §5.5. One number moved
the wrong way: RBD onode misses over the run, 320 thousand → 640 thousand
per OSD. That is 1% of 60 million lookups, with reads faster, but a doubling.

### 6.5 Where the RBD misses came from

osd.0's onode counters between the RBD phases:

| Phase | Unchanged: misses | resident | Series: misses | resident |
|---|---:|---:|---:|---:|
| write 4 MiB (fill, 32 thousand objects) | 49.2k | 33.4k | 49.2k | 32.6k |
| write 4 KiB random | 4 | 33.4k | 424 | 33.0k |
| read 4 KiB random | 197.9k | 29.7k | **624.6k** | **21.2k** |
| read 4 MiB | 65.4k | 8.8k | 55.1k | 11.9k |

- Only the random 4 KiB reads differ. The data cache fills with 4 KiB
  buffers, and the tuner squeezes the onode cache below the hot set on both
  builds.
- Unchanged admits a missed onode to the LRU at once, so it keeps whatever
  the tuner grants: 29.7 thousand resident.
- The series sends it to probation. At 3,500 misses a second, it is gone
  before its second later use. The LRU shrinks and never regains: 21.2
  thousand resident, three times the misses. (Reads were still 4% faster;
  the onode is found in the block cache.)
- Proof: the same run with `bluestore_onode_cache_probation_ratio` set to 0
  just before this phase gives 172 thousand misses and 29.3 thousand
  resident, the unchanged build's numbers.

The fix is the ghost list (§4.5, commit 10). This RBD phase has not been
re-run with it yet.

### 6.6 A working set that shifts

A later pass over the code found one more gap. No test above could show it:
none moves the working set from one group of objects to another.

```
 shard at budget, LRU full of set A (no longer read):

 ┌────────────── LRU: set A ──────────────┐   nothing ages it out
 └────────────────────────────────────────┘
 ┌ probation: 5% ┐ ◄── set B arrives, ten times larger than probation
 └───────────────┘     each onode is pushed out before its second later use
                        → B is never promoted, A keeps the cache
```

| Cause | Where |
|---|---|
| Beside a full LRU, probation keeps only half its share, 5% of the shard | `_trim_to()`: over budget, promoted onodes come first (§4.6) |
| A use on probation does not move the onode in the FIFO | `_touch()` |
| Promotion needs uses in two later bins, so one to two seconds on probation | §4.3 |
| The ghost list remembers only what the LRU evicts | §4.5 |

Test: one OSD, file-backed BlueStore, `osd_memory_target` 1.5 GiB, about
120 thousand onodes cached. `rados bench rand`, 64 threads, 4 KiB objects.

| Phase | What runs |
|---|---|
| A, 60 s | random reads over set A, 126 thousand objects: the LRU fills with A |
| B, 120 s | random reads over set B, 52 thousand objects: the working set shifts |

Onode misses per second in phase B. The OSD is restarted before each run,
on the same stored objects:

| Time in phase B | Series without the fix | Series with the fix | Ratio 0 (plain LRU) |
|---|---:|---:|---:|
| first 10 s | 10,974 | 9,151 | 4,816 |
| 20 s | 13,325 | **1** | 7 |
| 60 s | 14,093 | **0** | 0 |
| 110 s | 13,292 | **0** | 0 |
| On probation | 5,760, stuck at 5% | 0 | 0 |
| Remembered keys | 38.7k | 60.1k | 0 |

- Without the fix, set B misses for the whole phase. A plain LRU takes B in
  within 10 seconds, so this was a regression.
- With the fix, B is in as fast as with a plain LRU.

The fix (`os/bluestore: remember the onodes probation evicts`, not in §10's
list yet) extends the ghost list of §4.5:

| Part | How it works |
|---|---|
| Second list | keys of the onodes probation evicts, with what each had earned: no later use, or one |
| A miss on such a key | counts as a use, by §4.3's rule: back on probation with its credit, or to the LRU at its second later use |
| A scan | its onodes are used in one or two bins, so they are still not promoted |
| Expiry | credit older than the age bins is dropped: a scan that returns much later starts over |
| Bound | each list holds at most as many keys as the shard holds onodes: two keys per cached onode |

Limits of this test:

- One run per build. The miss counts are clear-cut; read throughput varied
  too much between runs to compare.
- It is the worst case: a complete, sudden shift, read at full speed. A slow
  or partial shift was not tested.
- The cache is small. A larger cache has a larger probation, and needs a
  proportionally larger and faster shift to show the problem.

#### 6.6.1 The fix, piece by piece

Where the change sits. Both functions are in `LruOnodeCacheShard`
(`BlueStore_components.cc`):

```
Onode::put()                       a use of an onode ends
   │
   ▼
maybe_unpin() → _touch()           admit, promote or refresh   ◄── changed
   │
   ▼
_trim_to()                         evict down to the budget    ◄── changed
```

There are now two lists of remembered keys, and one map over both:

```
      evicted from the LRU              evicted from probation
               │                                  │
               ▼                                  ▼
      ghosts[0]  GHOST_LRU           ghosts[1]  GHOST_PROBATION  (no later use yet)
                                                GHOST_LATER_HIT  (one later use)
               └────────── ghost_pos: key → {pos, seq, kind} ──────────┘
```

When an evicted onode is read again, `_touch()` looks its key up. The miss
counts as a use, by the same rule as a hit on a cached onode:

| Remembered as | Miss in a later bin | Miss in the same bin | Credit expired |
|---|---|---|---|
| `GHOST_LRU` | straight to the LRU | straight to the LRU | never expires |
| `GHOST_LATER_HIT` | straight to the LRU | probation, credit kept | probation, no credit |
| `GHOST_PROBATION` | probation, with one later use | probation, no credit | probation, no credit |

Promotion still takes uses in two later bins. The onode no longer has to
stay on probation between them.

What each piece is for:

| Piece | Purpose |
|---|---|
| Two lists, `ghosts[2]` | a scan fills the probation list; it must not push out the LRU list's keys |
| Three kinds, `ghost_kind_t` | carry the onode's admission state across the eviction |
| `bin_seq` and `ghost_t::seq` | tell a miss in the same bin from one in a later bin |
| Expiry, `bin_seq - seq` against the age bins | a scan's onode is not promoted by another pass much later |
| `_ghost_trim()`, cap `min(max, num)` | at most one key per cached onode in each list |
| `_ghost_clear()` | a flush, or admission turned off, leaves no keys |

In `_trim_to()` the change is small: every evicted onode that still exists
is remembered, with its kind and the bin of its last use. Before, only the
LRU's were.

This is the idea behind the history lists of 2Q and ARC: when the cache
cannot hold an item until its next use, remember only its key. Here the key
also carries a state, because promotion needs two later uses, not one. Most
of the commit's size comes from that state.

## 7. Integration test: seven open PRs together

Patches tested alone can still interact badly. This test merges seven open
OSD memory and IO PRs and runs RGW on a replicated and on an EC data pool.

Result: every phase has a lower peak, by 8% to 65% on the highest OSD. No
phase lost more than 1% throughput. All four runs ended `HEALTH_OK`, all 177
PGs `active+clean`, with no OSD restart, no signal or failed assert, and no
client error.

### 7.1 What was tested

Branch
[`wip-osd-mem-integration`](https://github.com/ming1/ceph/tree/wip-osd-mem-integration),
commit `3e6cd5f4e58`: Ceph main at `0f8fa6b9ce7` with the seven PRs merged
without conflict. Baseline: `0f8fa6b9ce7`.

| PR | Change | Exercised? |
|---|---|---|
| [#73018](https://github.com/ceph/ceph/pull/73018) | buffer cache shard limits weighted by occupancy | yes, in the GET phases |
| [#73203](https://github.com/ceph/ceph/pull/73203) | memtable memory reported for all column families | reporting only |
| [#73273](https://github.com/ceph/ceph/pull/73273) | this post | onode and RocksDB parts yes; recovery parts no |
| [#73282](https://github.com/ceph/ceph/pull/73282) | EC read replies drop their data in `clear_buffers()` | reached, but frees almost nothing here; its case, `allow_ec_optimizations`, did not run |
| [#73286](https://github.com/ceph/ceph/pull/73286) | pushed data in the message's data segment | no, there was no recovery |
| [#72045](https://github.com/ceph/ceph/pull/72045) | aligned transaction format for EC sub-writes | EC writes only |
| [#72964](https://github.com/ceph/ceph/pull/72964) | uncached limits scaled below a 4 GiB target | no, the target was 4 GiB |

Setup: six OSDs (three partitions per NVMe), 4 GiB target, a new cluster on
discarded drives per run. Phases PUT 4 MiB, PUT 4 KiB, GET 4 MiB, GET 4 KiB,
180 s each, on one cluster with no restart, so each phase starts with what
the last one left. One pair of runs per pool. Six OSDs, so the numbers do
not compare directly with §1.

### 7.2 Results

Peak = highest of the six OSDs, including about 15 s after warp stops.

| Pool | Phase | Peak RSS, GiB | Change | Objects/s | Change | p99 latency, ms |
|---|---|---:|---:|---:|---:|---:|
| replicated | PUT 4 MiB | 1.25 → 1.16 | −7.6% | 265 → 271 | +2.3% | 370.5 → 340.1 |
| replicated | PUT 4 KiB | 4.32 → **1.65** | **−61.6%** | 8505 → 8427 | −0.9% | 32.3 → 35.8 |
| replicated | GET 4 MiB | 4.30 → 3.22 | −25.2% | 656 → 727 | +10.8% | 169.5 → 157.7 |
| replicated | GET 4 KiB | 3.94 → 2.80 | −28.8% | 3090 → 3090 | 0.0% | 43.0 → 43.2 |
| EC 4+2 | PUT 4 MiB | 1.15 → 0.96 | −16.4% | 268 → 272 | +1.7% | 352.7 → 333.6 |
| EC 4+2 | PUT 4 KiB | 4.62 → **1.60** | **−65.3%** | 6243 → 6952 | +11.3% | 63.0 → 48.7 |
| EC 4+2 | GET 4 MiB | 4.48 → 3.41 | −23.9% | 560 → 562 | +0.4% | 185.3 → 181.6 |
| EC 4+2 | GET 4 KiB | 4.26 → 3.26 | −23.4% | 3076 → 3075 | 0.0% | 43.8 → 43.1 |

- **Memory.** PUT 4 KiB falls by 2.5 to 3 GiB per OSD on both pools. The EC
  numbers match §5.7 (−16%, −65%, −24% here; −17%, −64%, −22% there). This
  test cannot split the gain between the PRs.
- **Carried-over memory.** The GET 4 KiB peak is at its first sample in all
  four runs: memory left by GET 4 MiB. The replicated GET 4 MiB peak is PUT
  4 KiB residue (§5.4). These rows repeat part of the PUT 4 KiB saving.
- **Throughput.** Worst change −0.9%. EC GET 4 MiB gained 9.8% in §5.7 but
  only 0.4% here, so a gain on that phase is not reliable from one pair.
- **Latency.** The one p99 rise beyond 1% is replicated PUT 4 KiB (+11%).
  One pair; it needs a repeat.
- **GET 4 KiB is bound outside the OSD.** Its latency sits at about 41 ms
  everywhere, with a fastest request of 2–5 ms and an OSD mean read latency
  of 0.5–1.9 ms. With 128 clients the fixed wait sets the rate near 3,080
  objects/s. The cause was not investigated.

Not covered: recovery and scrub (so the recovery commits of #73273 and all
of #73286 are compile-tested only here), `allow_ec_optimizations`, targets
below 4 GiB, and RBD. Each run lasts about 15 minutes: a smoke test, not a
soak test.

## 8. RGW GETs under 3 GiB: a pool flag for read-once data

After §7, RGW GETs were the only phases near 3 GiB (3.22 / 2.80 replicated,
3.41 / 3.26 EC). Half to 60% of that is the data cache, filled by the reads
themselves (§5.4). Goal: every RGW phase under 3 GiB on both pools, no
throughput loss.

```
 ceph osd pool set default.rgw.buckets.data read_fadvise_dontneed true

   RGW GET peak     −44% to −59%, to 1.29–1.69 GiB; every RGW phase ≤ 1.7 GiB
   GET throughput   within run-to-run spread
   cost             OSD mean read latency 2.5–5× (the cache was serving 63–86%
                    of read bytes); hidden behind an 84–116 ms RGW GET
```

### 8.1 The change

The pool flag `write_fadvise_dontneed` already covers writes. This adds the
read side:

```
 pool flag read_fadvise_dontneed
   → PrimaryLogPG::do_osd_ops adds FADVISE_DONTNEED to read, sync read,
     sparse read, checksum, cmpext and copy-get
   → replicated backend passes op flags to the store;
     both EC backends carry them in the shard reads
   → BlueStore::_do_read serves the read without inserting into the buffer cache
```

- Unchanged: a client that hints `FADVISE_WILLNEED` is still cached
  (BlueStore checks that first), and cached data is still served.
- Setting the flag evicts nothing; new reads just stop filling the cache.
- Also covers object class reads, replica reads and EC direct reads, which
  go through the same code.
- Off by default; a per-pool operator choice.
- [`read_fadvise_dontneed.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/read_fadvise_dontneed.patch):
  nine files, 57 lines, on branch
  [`wip-read-fadvise-dontneed`](https://github.com/ming1/ceph/tree/wip-read-fadvise-dontneed)
  on top of the §7 branch.

Why a pool flag and not a cache policy: §5.4 showed the GET 4 MiB cache is
not read-once; a third of its inserts are re-reads. A heuristic would have
to guess which pool is which. The operator knows: an RGW data pool behind a
backup or file-sharing service is read once; an RBD pool whose hot set fits
the cache is not.

### 8.2 Results

§7's harness. Same build in a pair; only the flag differs. One pair per
cell.

| Pool | Phase | Peak RSS, GiB, off → on | Change | Objects/s | Change |
|---|---|---:|---:|---:|---:|
| replicated | PUT 4 MiB | 1.12 → 1.11 | −0.4% | 258 → 250 | −3.0% |
| replicated | PUT 4 KiB | 1.57 → 1.68 | +6.8% | 7709 → 8320 | +7.9% |
| replicated | GET 4 MiB | 2.81 → **1.57** | **−44.2%** | 655 → 767 | +17.0% |
| replicated | GET 4 KiB | 2.81 → **1.33** | **−52.4%** | 3090 → 3077 | −0.4% |
| EC 4+2 | PUT 4 MiB | 0.96 → 0.99 | +3.3% | 267 → 277 | +3.5% |
| EC 4+2 | PUT 4 KiB | 1.61 → 1.59 | −1.7% | 6362 → 6486 | +2.0% |
| EC 4+2 | GET 4 MiB | 3.16 → **1.69** | **−46.4%** | 549 → 561 | +2.2% |
| EC 4+2 | GET 4 KiB | 3.13 → **1.29** | **−58.8%** | 3075 → 3056 | −0.6% |

The highest OSD at its GET 4 MiB peak, GiB:

| Row | Replicated, off | Replicated, on | EC, off | EC, on |
|---|---:|---:|---:|---:|
| RSS | 2.81 | 1.57 | 3.16 | 1.69 |
| data cache | 1.49 | **0.00** | 1.88 | **0.00** |
| RocksDB memtables | 0.39 | 0.63 | 0.29 | 0.34 |
| allocator free lists | 0.49 | 0.49 | 0.46 | 0.74 |
| heap outside the mempools | 0.15 | 0.19 | 0.20 | 0.25 |
| onode, kv and kv_onode caches | 0.14 | 0.14 | 0.16 | 0.18 |
| PG log | 0.07 | 0.07 | 0.12 | 0.12 |

Control: read caching off for every pool (`bluestore_default_buffered_read =
false`) on the §7 build, which has no flag:

| Pool | Phase | Peak RSS, GiB | Change | Objects/s | Change |
|---|---|---:|---:|---:|---:|
| replicated | GET 4 MiB | 3.22 → 1.49 | −53.9% | 727 → 696 | −4.2% |
| replicated | GET 4 KiB | 2.80 → 1.41 | −49.7% | 3090 → 3036 | −1.7% |
| EC | GET 4 MiB | 3.41 → 1.54 | −54.7% | 562 → 532 | −5.4% |
| EC | GET 4 KiB | 3.26 → 1.43 | −56.3% | 3075 → 3054 | −0.7% |

All six runs ended `HEALTH_OK` with no restart, signal, assert or client
error.

- **Goal met.** The highest RGW peak is 1.69 GiB, under half the target.
- **What is left** at the GET peaks: idle memtables from the PUT phases
  (0.3–0.6 GiB), tcmalloc free lists (0.5–0.7) and heap outside the mempools
  (0.2–0.25). Those are the next targets.
- **Throughput is within the spread.** Replicated GET 4 MiB +17% is not
  proof: the same code with the flag off gave 655 objects/s here and 727 in
  §7, 11% apart. PUT phases, which the flag does not touch, moved −3% to
  +8%: that is the harness's spread.
- **The cache it gives up was in use.** With the flag off, the buffer cache
  served 63% (replicated) and 86% (EC) of read bytes. OSD mean read latency
  rose from 0.07–0.58 to 0.51–1.06 ms (replicated) and from 0.07–0.13 to
  0.34–0.55 ms (EC). Clients did not see it, since the OSD read is about 1%
  of an 84–116 ms RGW GET. On slower media, or with a client bound by OSD
  read latency, it would show. That is why it is a flag, not a default.
- **Flag or global option.** Both remove the peak. The global option gave
  4–5% less GET 4 MiB throughput in one pair per pool, within the spread.
  The flag's advantage is scope: it changes one pool, and the operator picks
  which.

### 8.3 RBD with the flag on its pool

§5.5's RBD phases on §7's six-OSD layout: four 32 GiB images (128 GiB),
`rbd` pool replicated size 3. Four runs on new clusters: off, on, off, on.

| Phase | Peak RSS, GiB: off, off again | on, on again | Change | Throughput: off, off again | on, on again |
|---|---:|---:|---:|---:|---:|
| write 4 MiB | 0.99, 0.97 | 0.97, 0.95 | −2% | 1668, 1617 MiB/s | 1631, 1633 MiB/s |
| write 4 KiB | 1.52, 1.51 | 1.55, 1.48 | +2% | 53.1k, 53.6k IOPS | 53.9k, 51.5k IOPS |
| read 4 KiB | 2.52, 2.51 | **1.41, 1.47** | **−42%** | 171k, 166k IOPS | **195k, 190k IOPS** |
| read 4 MiB | 2.98, 3.05 | **1.50, 1.58** | **−48%** | 4391, 4434 MiB/s | 4554, 4487 MiB/s |

- **The cache was not helping.** Each OSD holds 64 GiB of replicas and the
  data cache held 1.1 GiB of it (1.7%). It served 0.6–0.7% of read bytes.
  This workload is read once in effect, the opposite of the RGW benchmark.
- **Memory.** Read 4 KiB loses 1.1 GiB, the data cache itself. Read 4 MiB
  loses 1.5 GiB: the data cache plus 0.5–0.6 GiB of free lists it churned.
  The onode cache keeps its hot set (0.4–0.5 GiB) in every run.
- **4 KiB reads likely got about 14% faster.** Both flag-on runs beat both flag-off
  runs; p99 fell from 13.6 / 15.5 to 10.0 / 10.9 ms; the OSD mean read
  latency fell from 0.186 to 0.157 ms. That fits the cost of inserting and
  evicting 28 thousand 4 KiB buffers per OSD per second for nothing. But the
  worst pair differs by 11%, which is also §5.5's spread, so it is likely,
  not proven. The gain depends on the host: here six OSDs share one CPU.
- **Not measured:** an RBD pool whose hot data fits in the cache. There the
  flag would cost hits. Check `buffer_hit_bytes` against
  `buffer_miss_bytes` before setting it.

## 9. What is left

| Item | Detail |
|---|---|
| RocksDB memtables | 0.72 GiB in RGW PUT 4 KiB, outside the tuner; the largest consumer left there |
| The onodes' real cost | the tuner still budgets from mempool bytes, half the real heap for small objects. A large hot set of small objects would still overshoot |
| Data cache for read-once GETs | the 2Q warm-in bound does not hold for a scan (§5.4). Admission for the data cache, or warm-in bytes at the lowest priority, would be a separate change |
| Ghost list | onode cache only; the block cache has none. §6.5's RBD phase not yet re-run with it |
| `read_fadvise_dontneed` | no functional test beyond the flag lists; a `ceph_test_rados` run with the flag set comes next. Not posted upstream yet |

## 10. The series, commit by commit

PR [#73273](https://github.com/ceph/ceph/pull/73273) as of 3 December 2026
(head `fd5095dc642`):

| # | Commit | What it is |
|---|---|---|
| 1 | `osd: read recovery push data with FADVISE_DONTNEED` | recovery reads (§4.2) |
| 2 | `osd: read EC recovery data with FADVISE_DONTNEED` | the same for EC pools (§4.2) |
| 3 | `os/bluestore: drop the level argument of OnodeCacheShard::_add()` | preparation, no behaviour change |
| 4 | `os/bluestore: factor _touch() out of LruOnodeCacheShard::maybe_unpin()` | preparation, no behaviour change |
| 5 | `os/bluestore: admit an onode to the cache on its second use` | **onode probation** (§4.3) |
| 6 | `test/objectstore: unit tests for onode cache admission` | 12 tests |
| 7 | `kv/rocksdb_cache: factor EvictEntry() and LRU_InsertAfter() out` | refactor + stat fix (§4.4) |
| 8 | `kv/rocksdb_cache: put new blocks on probation before the LRU` | **block probation** (§4.4) |
| 9 | `test/objectstore: unit tests for binned LRU cache probation` | 16 tests, the cache's first |
| 10 | `os/bluestore: admit a re-missed onode back to the LRU` | **ghost list** (§4.5) |
| 11 | `test/objectstore: unit tests for the onode cache ghost list` | 5 tests |
| 12 | `doc/rados: describe BlueStore cache admission` | docs and release note (§4.7) |

- The `maybe_unpin` race fix, found in review, left the series. It is
  [PR #73664](https://github.com/ceph/ceph/pull/73664), merged on 24 November
  2026.
- Commits 3 and 4 only move code, so that commit 5 changes one function,
  `_touch()`.
- Each unit test drives one shard and rotates the bins by hand, so none
  depends on the RocksDB Cache API or the mempool thread. Commit 6 includes
  §6.2's hot-set test.

## 11. Reproduce

| File | What it does |
|---|---|
| [`0001-osd-read-recovery-push-data-with-FADVISE_DONTNEED.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0001-osd-read-recovery-push-data-with-FADVISE_DONTNEED.patch) | §4.2 |
| [`0002-os-bluestore-admit-an-onode-to-the-cache-on-its-seco.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0002-os-bluestore-admit-an-onode-to-the-cache-on-its-seco.patch) | §4.3 |
| [`0003-kv-rocksdb_cache-put-new-blocks-on-probation-before-.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0003-kv-rocksdb_cache-put-new-blocks-on-probation-before-.patch) | §4.4 |
| [`0004-osd-read-EC-recovery-data-with-FADVISE_DONTNEED.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/0004-osd-read-EC-recovery-data-with-FADVISE_DONTNEED.patch) | §4.2, §5.7: EC recovery reads |
| [`memtop-exp.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp.sh) | one A/B run: optional config, pick the `ceph-osd` binary, restart the cluster, run the phases under memtop. Sources the previous post's [`memtop-workloads.sh`]({{ site.baseurl }}/code/ceph/memtop-workloads.sh) (edit the path at the top) |
| [`memtop-exp-fresh.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-fresh.sh) | the same on a new cluster (§5.1): `vstart -n`, unrecorded fill, recorded phases; `-o key=value` sets an OSD option (§5.6 sweep); step `get4m-scan` is §5.4's read-once GET |
| [`memtop-exp-ec.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-ec.sh) | §5.7: six OSDs, RGW data pool EC 4+2, step `recovery-ec` |
| [`memtop-quick-peaks.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-quick-peaks.py) | per phase and OSD: RSS peak and the held peaks of the main rows |
| [`memtop-ab.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-ab.py) | A/B tables from two runs |
| [`memtop-rbd-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-rbd-table.py) | multi-run RBD tables (§5.5): `memtop-rbd-table.py LABEL=RUN...` |
| [`memtop-exp-int.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-int.sh), [`memtop-series-int.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-int.sh) | §7: one RGW run on six OSDs, replicated or EC data pool; the series of four runs |
| [`memtop-int-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-int-table.py) | §7: peak RSS and IO tables from two runs |
| [`read_fadvise_dontneed.patch`]({{ site.baseurl }}/code/ceph/osd-mem-admission/read_fadvise_dontneed.patch) | §8: the pool flag, on top of the §7 branch |
| [`memtop-series-rdn.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-rdn.sh) | §8: the six runs; `memtop-exp-int.sh` takes `EXTRA_OPTS` (an OSD option) and `POOL_FLAGS` (data pool flags) |
| [`memtop-peak-rows.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-peak-rows.py) | §8: the rows of the highest OSD at its peak, runs side by side |
| [`memtop-exp-rbd.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-exp-rbd.sh), [`memtop-series-rbd.sh`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-series-rbd.sh) | §8.3: RBD phases on six OSDs; `RBD_FLAGS` sets flags on the `rbd` pool; the series of four runs |
| [`memtop-rbd6-table.py`]({{ site.baseurl }}/code/ceph/osd-mem-admission/memtop-rbd6-table.py) | §8.3: per phase, highest and mean OSD peak, fio throughput and latency |

```
cp build/bin/ceph-osd bin/ceph-osd.base      # before building the patched one
memtop-exp.sh scrub-base -b base scrub       # restart, deep scrub under memtop
memtop-exp.sh scrub-new  -b new  scrub
memtop-ab.py scrub-base scrub-new

# the same on a new cluster, drives discarded first (§5.1)
for b in base new; do
    ../src/stop.sh; blkdiscard /dev/nvme1n1; blkdiscard /dev/nvme2n1; sleep 30
    memtop-exp-fresh.sh scrub-$b -b $b fill-rbd fill-rgw restart scrub
done
```

The four patch files are the version measured in §1 and §5; the PR started
as them, in the order 0001, 0004, 0002, 0003. They apply on
Ceph main at f8f6ac2a1c1 (October 2026) plus the open PRs
[#73203](https://github.com/ceph/ceph/pull/73203) and
[#73018](https://github.com/ceph/ceph/pull/73018), which the test build
included. The current series is PR #73273 (§10).
