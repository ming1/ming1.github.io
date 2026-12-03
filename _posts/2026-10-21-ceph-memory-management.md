---
title: "Explaining Ceph's memory management"
category: storage
tags: [ceph, bluestore, osd, memory, cache, rocksdb, tcmalloc, mempool, prioritycache, cephadm, page-cache, perf, memtable, cgroup, recovery, pg-log, uprobe, rgw, scrub]
---

* TOC
{:toc}

**Summary.** A Ceph OSD manages memory around one number,
`osd_memory_target`.

| Step | What happens |
|---|---|
| Measure | The OSD reads how much memory it really has mapped. |
| Resize | It grows or shrinks four caches so that the total lands on the target. |
| Split | A tuner called PriorityCache hands memory to the caches by how recently each cache's entries were used. |
| Enforce | A background thread turns the result into per-shard limits and evicts the rest. |

The four caches are the two RocksDB block caches, BlueStore's metadata cache
and BlueStore's data cache. This post explains the configuration options, how
the caches are grouped, and which code paths do the work, with references to
Ceph v21.3.0.

Scope: this is about the OSD daemon, where almost all of Ceph's memory logic
lives. The last section covers how cephadm sets the OSD's budget on a host,
which is the only place other daemons enter the picture.

## 1. The one number: `osd_memory_target`

`osd_memory_target` is the amount of memory the OSD tries to keep *mapped*.

- **Mapped** means memory the process has actually taken from the kernel and
  not given back, as reported by the memory allocator (tcmalloc).
- **It is not a hard limit.** The OSD does not refuse allocations when it goes
  over; it shrinks its caches to make room, down to a floor.

Six more options decide where the number comes from and what BlueStore does
with it.

### 1.1 The seven options in one view

```
                       who sets the target (§1.5)
  ┌──────────────────────────────────────────────────────────────┐
  │ container  POD_MEMORY_LIMIT                                  │
  │              × osd_memory_target_cgroup_limit_ratio,         │
  │            or POD_MEMORY_REQUEST                             │
  │ cephadm    osd_memory_target_autotune → osd/host:X           │
  │ operator   ceph config set osd... osd_memory_target          │
  └───────────────────────────────┬──────────────────────────────┘
                                  ▼
                   osd_memory_target: the setpoint (§1.2)
                   "keep tcmalloc's mapped bytes here"
                                  │
            ┌─────────────────────┴───────────────────────┐
            ▼                                             ▼
  cache range (§1.3)                          loop (§1.4)
  static, from options only                   measured, every
  ceiling = target × (1 − frag) − base        osd_memory_cache_resize_interval:
  floor   = osd_memory_cache_min                mapped < target → grow the total
                                                mapped ≥ target → shrink the total
            └─────────────────────┬───────────────────────┘
                                  ▼
             caches' total, kept in [floor, ceiling]   (tuned_mem, §5)
             split between kv | kv_onode | meta | data (§6)

  frag = osd_memory_expected_fragmentation      base = osd_memory_base
```

All seven are defined in
[`src/common/options/global.yaml.in`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3913)
(L3913–L4016):

| Group | Option | Default | Level | Takes effect | Role |
|---|---|---|---|---|---|
| setpoint | `osd_memory_target` | 4 GiB (min 896 MiB) | basic | at runtime | Mapped memory the tuner steers toward. |
| cache range | `osd_memory_base` | 768 MiB | dev | at runtime | Guess of the non-cache memory; lowers the ceiling. |
| | `osd_memory_expected_fragmentation` | 0.15 | dev | at runtime | Share of the target assumed lost in the allocator; lowers the ceiling. |
| | `osd_memory_cache_min` | 128 MiB (min 128 MiB) | dev | at runtime | Floor of the caches' total. |
| loop | `osd_memory_cache_resize_interval` | 1 s | dev | at mount | Period of the measure-and-resize step. |
| who sets it | `osd_memory_target_cgroup_limit_ratio` | 0.8 (0 = off) | advanced | at process start, from ceph.conf only | Container: default target = `POD_MEMORY_LIMIT` × ratio. |
| | `osd_memory_target_autotune` | false (`cephadm bootstrap` sets true) | advanced | next cephadm pass, about 10 min | cephadm splits a host's memory between its OSDs. |

Only the target is `basic`; four of the seven are `dev`, not meant for
routine tuning. The loop has three preconditions, all defaults:

- **`bluestore_cache_autotune = true` and `rocksdb_cache_type = binned_lru`.**
  With either off, no PriorityCache manager is created
  ([L5569](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5569)):
  the caches get the fixed `bluestore_cache_size` (or `_hdd` 1 GiB / `_ssd`
  3 GiB) split by the `kv`, `meta` and `data` ratios, the `kv_onode` block
  cache keeps its own `rocksdb_cache_size` (512 MiB), and none of the seven
  options sizes a cache.
- **tcmalloc.** Without it the loop never runs `tune_memory()`: the caches'
  total is fixed at the mount-time ceiling (§5), and the "at runtime"
  changes in the table do not move it. Their setters only store the new
  numbers
  ([PriorityCache.h:138](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L138));
  `tune_memory()` is what clamps the total to them.

### 1.2 The setpoint: `osd_memory_target`

- **What it sizes.** Only the four caches, through the feedback loop of §5:
  each round the tuner reads mapped memory and moves the caches' total
  toward what is left of the target. Memtables, the pg log and in-flight
  messages have bounds of their own (§14, §15). Nothing in `src/osd/OSD.cc`
  or `src/ceph_osd.cc` reads the option; the OSD never caps the allocator,
  only BlueStore acts on the number.
- **Not a limit.** The caches shrink only once mapped memory is over the
  target, and only down to their floor (§1.3); if memory outside the caches
  keeps growing, mapped memory stays over. A hard bound is the cgroup's job.
- **Mapped, not RSS.** Mapped is tcmalloc's own count: the OSD's live heap
  plus tcmalloc's free lists (§5). It also counts heap pages never touched
  or swapped out, which RSS does not. RSS also counts the binary and
  libraries, tcmalloc's metadata, thread stacks and memory allocated outside
  tcmalloc, which mapped does not. On an idle OSD of the test VM (§14) the
  two errors nearly cancel: mapped 148 MiB, anonymous RSS 147.9 MiB, total
  RSS 186.6 MiB with 38.7 MiB of file pages.
- **The "20 %" warning.** The option's description says RSS ran up to 20 %
  above mapped during development, because the kernel did not always
  reclaim the pages tcmalloc unmapped. That cause does not hold for
  gperftools 2.15 on Linux: it releases pages with `MADV_DONTNEED`
  (`MADV_FREE` is compiled out,
  [system-alloc.cc:63](https://github.com/gperftools/gperftools/blob/gperftools-2.15/src/system-alloc.cc#L63)),
  which drops them from RSS at once. A cgroup limit still needs a margin
  above the target, since the cgroup also charges file pages and page cache
  (§1.5).
- **Its floor.** The minimum of 896 MiB is the sum of the defaults of
  `osd_memory_base` and `osd_memory_cache_min`, written as a constant in the
  yaml: it does not follow when either option changes. `ceph config set`
  rejects a smaller value; through `POD_MEMORY_LIMIT` the OSD asserts at
  start instead (a limit below 1120 MiB at ratio 0.8,
  [config.cc:276](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.cc#L276)), and a
  too-small `POD_MEMORY_REQUEST` is dropped silently. Up to about 1054 MiB the caches get no tuning range at all
  (§1.3).
- **Other readers.** fsck sizes its shared-blob tracker from it
  (target × `bluestore_fsck_shared_blob_tracker_size` 0.03125 = 128 MiB at
  4 GiB,
  [L11060](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L11060)),
  and the allocation-map checks pass it to `compare_allocators()`.
- **Runtime.** A change reaches the tuner within one loop pass (0.05 s,
  §10); the caches follow at the next `tune_memory()` and `balance()`,
  within 5 s.

### 1.3 The cache range: `osd_memory_base`, `osd_memory_expected_fragmentation`, `osd_memory_cache_min`

These three never measure anything. With the target they fix the range
[floor, ceiling] of the §1.1 diagram; when the ceiling formula does not
clear the floor, the ceiling is the floor. The code is
[`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5562),
repeated in
[`_update_cache_settings()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5765)
after a change; §2 has the default numbers.

Base and fragmentation are a cap on the caches, not a reservation: nothing
checks that the non-cache memory fits in them. The loop still aims mapped
memory at the target, so two cases follow (target 4 GiB, ceiling 2713 MiB):

```
                     0                               2713            4096 MiB
                     |─ caches may use ──────────────|─ base + frag ─|
                                                      1382 MiB
 A: non-cache 0.4G   |═══════════════════════════════|░░░░|             mapped < target
 B: non-cache 2G     |═══════════════════════|░░░░░░░░░░░░░░░░░░░░░░░|  mapped ≈ target

 ═ caches   ░ memory outside the caches
```

In case A, base + fragmentation decide the cache size: the caches stop at
the ceiling, below what the target would allow. That is what the test VM of
§14 showed, with 0.1–0.46 GiB outside the caches. In case B the loop
decides it, and the three options only bound how far it can go.

**`osd_memory_base`** (768 MiB). The guess for everything that is not cache:
memtables, pg log, in-flight messages, OSD maps, threads, tcmalloc free lists.
It is subtracted whole at every target, so it weighs more as the target
shrinks:

| Target | Base alone | Base plus the fragmentation share (§14.1) |
|---|---|---|
| 4 GiB | 19 % | a third |
| 2 GiB | 38 % | more than half |

- Raising it only lowers the ceiling; it hands memory to nothing.
- Which parts it has to cover, and when the guess is too low, is §14 and §15.

**`osd_memory_expected_fragmentation`** (0.15, range 0–1). The share of the
*target* assumed held by the allocator but used by no object. Unlike the
base it scales: 614 MiB at 4 GiB, 1.2 GiB at 8 GiB. The code comment calls
it overhead "that scales with cache usage", but it is taken from the target,
not from the cache size.

Both are also read by the monitor: with `mon_memory_autotune`,
[`OSDMonitor::_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L610)
uses them for the ceiling of its own caches (its RocksDB block cache and
the two osdmap caches) under `mon_memory_target`, read when the mon starts.
Set them under `osd`, not `global`, or the mons move too at their next
restart.

**`osd_memory_cache_min`** (128 MiB, also its own minimum). The floor that
[`tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119)
never shrinks the total below, and the total's start value. It bounds the
total handed out, not the caches' footprint: each of the four caches still
commits its 64 MiB headroom on top (§6.3), so at the floor they hold
256 MiB. Two consequences:

- The floor wins over the target. Shrinking from the ceiling to the floor
  frees about ceiling − 256 MiB: ≈ 2.4 GiB at 4 GiB, ≈ 0.7 GiB at 2 GiB.
  Past that, mapped memory stays over the target (§1.2).
- If (1 − frag) × target does not clear base + min, there is no range:
  `max = min`. With the defaults that is any target up to
  (768 + 128) / 0.85 ≈ 1054 MiB, so every target from the 896 MiB floor to
  1054 MiB gives the same caches.

The option's description warns that a low value thrashes the caches.

### 1.4 The loop period: `osd_memory_cache_resize_interval`

How often `bstore_mempool` runs `tune_memory()` (step 4 of §4, gated at
[L5648](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5648)).
Each run does two things: asks tcmalloc to release its free pages to the
kernel, and moves the caches' total one step: toward the ceiling while
mapped < target, toward the floor otherwise, by (relative gap) × (room
left) (§5).

- **The total reaches the caches at `balance()`**, every
  `bluestore_cache_autotune_interval` (5 s). With the defaults five
  measurements happen per balance; below 5 s the interval adds steps between
  balances, above it slows the reaction to growth outside the caches. The
  option's description warns that too short an interval thrashes the
  allocator.
- **`0` stops both the measurement and the release.** The gate is
  `resize_interval > 0`, so the total keeps the value from the constructor's
  single call (§5) for the life of the OSD, and runtime changes to the
  sizing options no longer move it.
- **Mount only.** It has no `runtime` flag and is read once in
  [`_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6155)
  (§10).
- **tcmalloc only.** Without it this step is skipped
  ([L5649](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5649));
  age bins, `balance()` and `_resize_shards()` still run.

### 1.5 Who sets the target: `osd_memory_target_cgroup_limit_ratio`, `osd_memory_target_autotune`

The value in effect comes from the highest-priority source that has one.
[`ConfigValues::get_value()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config_values.cc#L56)
takes the highest level, in the order of
[`config.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.h#L33):
default < mon < file < env < cmdline < override. This flowchart lists the
sources from lowest to highest.

```mermaid
flowchart TD
    A["1. option default: 4 GiB"] --> D
    B["2. POD_MEMORY_LIMIT × osd_memory_target_cgroup_limit_ratio<br/>replaces the default (config.cc:558)"] --> D
    C["3. mon config store, most specific mask first:<br/>osd.N, osd/host:X (cephadm autotune), osd, global"] --> D
    E["4. ceph.conf on the OSD host"] --> D
    F["5. POD_MEMORY_REQUEST, capped at limit × ratio<br/>env level (config.cc:582)"] --> D
    G["6. --osd_memory_target on the command line,<br/>then ceph tell osd.N config set"] --> D
    D["osd_memory_target in effect:<br/>the highest-numbered source with a value"]
```

Take away: the container path reads environment variables the orchestrator
sets, not cgroup files, and a pod memory request beats anything set with
`ceph config set`.

**`osd_memory_target_cgroup_limit_ratio`** (0.8, range 0–1). Read once at
process start by
[`md_config_t::parse_env()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.cc#L475),
for OSDs only, and only when the orchestrator exported `POD_MEMORY_LIMIT`
(Rook does, from the container's memory limit). It runs before the command
line, `CEPH_ARGS` and the mon config are applied
([`global_init.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/global/global_init.cc#L174)),
so only a ratio in the OSD's local ceph.conf, or the default, is seen; one
set with `ceph config set` never takes effect, even after a restart.

- **Limit alone:** limit × ratio becomes the *default*, so any configured
  value overrides it. 0.8 puts the limit 25 % above the target, the
  margin of §1.2.
- **Request as well:** `POD_MEMORY_REQUEST` is set at env level, capped at
  limit × ratio when both exist. Kubernetes fills the request with the
  limit when only a limit is given, which is why the cap is taken. Env
  beats the mon store and ceph.conf, so `ceph config set` cannot change
  this OSD's target; only `ceph tell` or the command line can.
- **0** turns off the limit path; a request still applies, uncapped.
- A plain container with a cgroup limit but no `POD_MEMORY_LIMIT` keeps
  4 GiB.

**`osd_memory_target_autotune`** (false). Read by the cephadm mgr module, not
by the OSD; §11 has the algorithm.

- **On in practice.** `cephadm bootstrap` writes
  `osd_memory_target_autotune = true` under `[osd]` in the bootstrap config
  and assimilates it into the mon store
  ([`cephadm.py`](https://github.com/ceph/ceph/blob/v21.3.0/src/cephadm/cephadm.py#L2618)),
  so cephadm clusters start with it on.
- **Per OSD and per host.** It is read per daemon
  ([`autotune.py`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/autotune.py#L54)):
  turning it off for `osd.N` takes that OSD out of the split and subtracts
  its own target from the host budget first. A whole host opts out with the
  `_no_autotune_memory` label.
- **Overwrites per-OSD values.** The result goes to the mask
  `osd/host:<short hostname>` every `autotune_interval` (10 min). Since
  `osd.N` would beat that mask, cephadm deletes any differing `osd.N` value
  on an autotuned OSD
  ([`serve.py`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/serve.py#L212)).
  To pin one OSD's target, turn its autotune off first.

## 2. From the target to a cache ceiling

BlueStore does not hand the whole target to its caches. It first takes off
the memory the OSD needs anyway and the fragmentation reserve. The code is in
[`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5562):

```cpp
  uint64_t ltarget = (1.0 - fragmentation) * target;
  if (ltarget > base + min) {
    max = ltarget - base;
  }                              // else max stays equal to min
```

Here `target` is `osd_memory_target`, `fragmentation` is
`osd_memory_expected_fragmentation`, `base` is `osd_memory_base` and `min` is
`osd_memory_cache_min`. The result `max` is the most the four caches may use
together. With the defaults:

| Step | Value |
|---|---|
| target | 4096 MiB |
| × (1 − 0.15) | 3481.6 MiB |
| − base 768 MiB | **2713.6 MiB ≈ 2.65 GiB** cache ceiling |
| floor | 128 MiB (`osd_memory_cache_min`) |

This diagram shows how the target is carved up.

```mermaid
graph TD
    T["osd_memory_target<br/>4096 MiB"] --> F["fragmentation reserve<br/>15 % = 614 MiB"]
    T --> B["osd_memory_base<br/>768 MiB, not for caches"]
    T --> C["cache ceiling 'max'<br/>2713 MiB"]
    C --> KV["kv: RocksDB block cache"]
    C --> KVO["kv_onode: RocksDB cache<br/>for the onode column family"]
    C --> META["meta: BlueStore onode cache"]
    C --> DATA["data: BlueStore buffer cache"]
```

Take away: the four caches never see the raw target; they share at most the
ceiling, and the tuner usually gives them less than that.

The same formula is recomputed in
[`_update_cache_settings()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5765)
when the options change at runtime.

## 3. The four caches

| Name in the tuner | Class | What it holds | Static share (ratio option, default) |
|---|---|---|---|
| `kv` | `rocksdb_cache::BinnedLRUCache` | RocksDB data, index and filter blocks for all column families except the onode one. | `bluestore_cache_kv_ratio` = 0.45 |
| `kv_onode` | `rocksdb_cache::BinnedLRUCache` | RocksDB blocks of the `O` column family, which stores onodes (object metadata) on disk. | `bluestore_cache_kv_onode_ratio` = 0.04 |
| `meta` | `MempoolThread::MetaCache` over the onode cache shards | Decoded onodes with their extent maps, blobs, shared blobs, checksums and attributes. | `bluestore_cache_meta_ratio` = 0.45 |
| `data` | `MempoolThread::DataCache` over the buffer cache shards | Object data that was read or written recently. | derived: 1 − 0.45 − 0.45 − 0.04 = **0.06** |

An *onode* is BlueStore's in-memory record of one object: where its bytes
live on disk and what attributes it has. A *blob* is one allocated piece of
disk space that an onode's extents point to.

The ratios are validated and the data ratio derived in
[`_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6155):
each ratio must be in [0, 1], their sum must not exceed 1, and
`cache_data_ratio = 1 − meta − kv − kv_onode`, clamped at 0
([L6226](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6226)).

Two sizing options matter mainly in the static case, when no tuner exists:

| Option | Default | Used when |
|---|---|---|
| `bluestore_cache_size` | 0 (= pick by media) | No tuner exists: `bluestore_cache_autotune = false`, or `rocksdb_cache_type` is not `binned_lru` (§3.1) |
| `bluestore_cache_size_hdd` / `_ssd` | 1 GiB / 3 GiB | Same; chosen by whether the device is rotational ([L6189](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6189)) |

With the tuner on (the default):

- These sizes are replaced by the tuner's result. They only set the kv block
  cache's starting size when the database opens, `kv_ratio × cache_size`
  ([L8280](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L8280)),
  which holds until the first `balance()`.
- **The ratios still matter**: they become the weights the tuner uses when
  caches compete (§6).

### 3.1 How the pieces connect

This diagram shows the components from the option down to the shards that
hold entries.

```mermaid
graph TD
    O["osd_memory_target and friends"] --> MT["MempoolThread 'bstore_mempool'<br/>(BlueStore.cc:5548)"]
    MT --> PCM["PriorityCache::Manager 'bluestore-pricache'<br/>(PriorityCache.cc)"]
    PCM --> KV["kv<br/>BinnedLRUCache"]
    PCM --> KVO["kv_onode<br/>BinnedLRUCache"]
    PCM --> META["meta<br/>MetaCache"]
    PCM --> DATA["data<br/>DataCache"]
    META --> OS["32 onode cache shards<br/>LruOnodeCacheShard"]
    DATA --> BS["32 buffer cache shards<br/>TwoQBufferCacheShard"]
    KV --> RS["16 RocksDB cache shards<br/>(rocksdb_cache_shard_bits = 4)"]
```

Take away: the tuner only decides byte counts; the shards are where entries
are stored, aged and evicted.

The manager is created in
[`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5569)
only if `bluestore_cache_autotune` is on *and* the RocksDB block cache is a
`BinnedLRUCache` (`rocksdb_cache_type = binned_lru`, the default). With any
other RocksDB cache type there is no tuner, and the static ratios apply.

## 4. The background thread and its loop

One thread per OSD, named `bstore_mempool`, does all cache sizing. It is
started at mount, after the key-value store and deferred-write replay are up
([`_mount()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L9556),
which calls `mempool_thread.init()` at L9641),
and stopped at unmount.

This flowchart shows one pass of the loop in
[`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5587).

```mermaid
flowchart TD
    S["Wake up"] --> C{"Config changed?"}
    C -- yes --> U["_update_cache_settings():<br/>push new min/max/target to the tuner"]
    C -- no --> A
    U --> A{"Age-bin interval passed?<br/>(bluestore_cache_age_bin_interval, 1 s)"}
    A -- yes --> A2["import_bins() on all four caches,<br/>then pcm.shift_bins()"]
    A -- no --> B
    A2 --> B{"Autotune interval passed?<br/>(bluestore_cache_autotune_interval, 5 s)"}
    B -- yes --> B2["set_cache_ratio() on each cache,<br/>then pcm.balance()"]
    B -- no --> R
    B2 --> R{"Resize interval passed?<br/>(osd_memory_cache_resize_interval, 1 s)"}
    R -- "yes, and tcmalloc in use" --> R2["pcm.tune_memory()"]
    R -- no --> Z
    R2 --> Z["_resize_shards(): per-shard limits, trim"]
    Z --> W["Sleep bluestore_cache_trim_interval (0.05 s)"]
```

Take away: the thread wakes twenty times a second, but the expensive steps
run on their own timers; only `_resize_shards()` and a perf-counter refresh
run every pass.

The steps in order, with their code:

1. If a config change was flagged (`config_changed`, incremented by
   [`_update_osd_memory_options()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6122)),
   recompute min, max and target and push them to the tuner.
2. Every `bluestore_cache_age_bin_interval`: load the age-bin boundaries
   into each cache and rotate the bins
   ([L5610](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5610)).
   §6.1 explains bins.
3. Every `bluestore_cache_autotune_interval`: give each cache its ratio and
   run `balance()`
   ([L5627](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5627)).
4. Every `osd_memory_cache_resize_interval`, and only when the process runs
   on tcmalloc: run `tune_memory()`
   ([L5648](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5648)).
5. Every pass: `_resize_shards()`
   ([L5667](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5667)).
6. Sleep `bluestore_cache_trim_interval`
   ([L5688](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5688)).

## 5. Step one of tuning: measure and move the total

`tune_memory()` decides how much memory *all* caches together may use right
now. It lives in
[`PriorityCache::Manager::tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119).

The procedure:

1. Ask tcmalloc to give free pages back to the kernel
   (`ceph_heap_release_free_memory()`).
2. Read two tcmalloc numbers: `generic.heap_size` and
   `tcmalloc.pageheap_unmapped_bytes`.
3. `mapped = heap_size − unmapped`. This is the OSD's real footprint.
4. Start from the previous total, clamped between `min` and `max` (§2).
5. If `mapped < target`: grow by a fraction of the room left up to `max`.
   If `mapped ≥ target`: shrink by a fraction of the room left down to
   `min`.
6. Store the result as `tuned_mem` and publish it as a perf counter.

The two formulas, from the code:

```cpp
  if (mapped < target_mem) {
    double ratio = 1 - ((double) mapped / target_mem);
    new_size += ratio * (max_mem - new_size);
  } else {
    double ratio = 1 - ((double) target_mem / mapped);
    new_size -= ratio * (new_size - min_mem);
  }
```

This flowchart shows the decision.

```mermaid
flowchart TD
    A["release free memory to the kernel"] --> B["mapped = heap_size − unmapped"]
    B --> C{"mapped < target?"}
    C -- yes --> G["grow: new += (1 − mapped/target) × (max − new)"]
    C -- no --> S["shrink: new −= (1 − target/mapped) × (new − min)"]
    G --> T["tuned_mem = new"]
    S --> T
```

Take away: the further the OSD is from its target, the bigger the step. Close
to the target the steps become tiny, so the total settles instead of
oscillating. The code's own comment: "Approach the min/max slowly, but bounce
away quickly."

Two consequences worth knowing:

- `tuned_mem` is initialised to `min` (128 MiB), but the constructor runs
  `tune_memory()` once
  ([constructor](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L69),
  L110), so the first value is `min + (1 − mapped/target) × (max − min)`.
  From there it approaches the target over the first minutes after an OSD
  starts.
- Without tcmalloc the loop never calls `tune_memory()`
  ([L5649](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5649)).
  The one call from the constructor reads heap statistics that stay at zero,
  so `mapped = 0` and `tuned_mem` is set to `max` for the life of the OSD.

## 6. Step two of tuning: split the total between caches

`balance()` divides `tuned_mem` among the four caches. It does not divide by
ratio first. It walks twelve priority levels from most to least important,
and at each level every cache may ask for bytes. Ratios only decide who wins
when the caches ask for more than is left: each cache's *fair share* is the
remaining memory times its ratio (§6.2).

### 6.1 Priorities are ages

The priority levels are `PRI0` to `PRI11` (`LAST`) in
[`PriorityCache.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L43).
The header has no comments on them; their meaning comes from how the caches
fill them:

| Level | kv / kv_onode (RocksDB) | meta / data (BlueStore) |
|---|---|---|
| `PRI0` | The bytes in RocksDB's high-priority pool (index and filter blocks marked high priority, none by default) plus 64 MiB, rounded up to a chunk (§6.3), so at least 64 MiB even when the pool is empty ([BinnedLRUCache.cc:776](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L776)) | Nothing; BlueStore puts nothing in PRI0 ([BlueStore.h:2618](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618)) |
| `PRI1` … `PRI10` | Bytes whose last use falls in age bin range *p* | Same |
| `PRI11` (`LAST`) | Everything older than the last bin | Same |

An *age bin* is a counter of bytes (for data and RocksDB) or of onodes (for
meta) touched during one interval of `bluestore_cache_age_bin_interval`
(1 s). Every interval the bins shift by one, so an entry that is not touched
moves into older bins. The option `bluestore_cache_age_bins_<cache>` lists
ten boundaries; priority *p* covers the bins between boundary *p−1* and
boundary *p*.

With the default `"1 2 6 24 120 720 0 0 0 0"` for kv, meta and data:

| Priority | Age of the entries |
|---|---|
| PRI1 | touched in the last 1 s |
| PRI2 | 1 to 2 s ago |
| PRI3 | 2 to 6 s ago |
| PRI4 | 6 to 24 s ago |
| PRI5 | 24 s to 2 min ago |
| PRI6 | 2 to 12 min ago |
| PRI7 to PRI10 | empty (boundary 0) |
| LAST | older than 12 min |

The kv_onode cache uses `"0 0 0 0 0 0 0 0 0 720"`: all its entries up to 12
minutes old sit in PRI10, behind everything the other caches used in the
last 12 minutes.

### 6.2 How one balance runs

This sequence shows one `balance()` call between the manager and the caches.

```mermaid
sequenceDiagram
    participant M as Manager.balance()
    participant C as each cache (kv, kv_onode, meta, data)
    M->>M: mem_avail = tuned_mem − get_chunk(1, tuned_mem) per cache (reserve_extra)
    loop for pri = PRI0 .. LAST
        M->>C: set_cache_bytes(pri, 0)
        M->>C: request_cache_bytes(pri, tuned_mem)
        C-->>M: wants (bytes in that age range, minus already assigned)
        M->>C: add_cache_bytes(pri, min(wants, fair share))
        Note over M,C: repeat rounds while someone wanted more than their fair share
    end
    M->>C: commit_cache_size(tuned_mem)
    C-->>M: committed = get_chunk(assigned, tuned_mem)
```

Take away: a cache gets everything it asks for at a high priority as long as
memory lasts; the ratio is only used to split what is left when several
caches ask for more than the fair share.

The rounds at one priority, from
[`balance_priority()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L332):

1. Every cache's bytes for this priority are reset to 0.
2. Each cache says what it wants at this priority.
3. Each cache's fair share is `mem_avail × (its ratio ÷ sum of ratios of the
   caches still asking)`. If every remaining cache has ratio 0, they split
   equally.
4. A cache that wants less than its fair share gets exactly what it wants and
   drops out of the round. A cache that wants more gets its fair share and
   stays in for the next round.
5. Repeat while there are caches still asking and memory left.
6. For `LAST` the rounds run as usual and what they assign is subtracted
   from `mem_avail` ([L390](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L390));
   then each cache's `LAST` share is overwritten with the remaining
   `mem_avail × ratio`
   ([L398](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L398)).
   The bytes the rounds assigned at `LAST` are lost, gone from `mem_avail`
   and kept by no cache, and if the ratios sum to less than 1 the remainder
   stays unassigned. Section 18 measures this loss and two ways to fix it.

### 6.3 Commit rounds up

After balancing, each cache is told to commit. The committed size is not the
assigned bytes; it is rounded up by
[`get_chunk()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L33):

1. `chunk` = the total rounded up to a power of two, divided by 256, clamped
   between 4 MiB and 64 MiB.
2. committed = assigned + 64 MiB, rounded up to a multiple of `chunk`.

The 64 MiB of headroom exists, per the comment in the code, so the RocksDB
block cache can absorb reads during compaction without evicting. Because of
it, `balance()` first subtracts `get_chunk(1, tuned_mem)`, which is 64 MiB
plus one chunk, per cache from `mem_avail` (`reserve_extra`,
[L280](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L280)).
With `tuned_mem` near the default ceiling the chunk is 16 MiB, so that is
80 MiB per cache, 320 MiB for four.

What commit does per cache type:

- RocksDB (`BinnedLRUCache::commit_cache_size`,
  [L803](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L803)):
  sets the block cache capacity to the committed size, which evicts at once,
  and sets the high-priority pool ratio to `PRI0 bytes ÷ committed`.
- BlueStore (`MempoolCache::commit_cache_size`,
  [BlueStore.h:2665](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2665)):
  only records the number. The eviction happens in `_resize_shards()` (§7).

## 7. Step three: from bytes to shard limits and eviction

[`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699)
runs every pass of the loop and turns the committed sizes into limits that
each shard enforces.

```cpp
  uint64_t max_shard_onodes = static_cast<uint64_t>(
      (meta_alloc / (double) onode_shards) / meta_cache->get_bytes_per_onode());
  uint64_t max_shard_buffer = static_cast<uint64_t>(data_alloc / buffer_shards);
```

- With the tuner on, `meta_alloc` and `data_alloc` are the committed sizes
  ([L5718](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5718)).
  With it off, they are `ratio × cache_size`.
- The onode limit is a *count*, because the onode cache evicts whole onodes.
  `get_bytes_per_onode()` is the metadata mempool bytes divided by the number
  of onodes
  ([BlueStore.h:2761](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2761)).
- The buffer limit is in bytes.

This flowchart shows how a limit becomes an eviction.

```mermaid
flowchart TD
    R["_resize_shards(): limit per shard"] --> S["shard.set_max(limit)"]
    S --> Q{"bluestore_cache_meta_evict_in_autotune?<br/>(default true)"}
    Q -- yes --> T["_trim_some(): onode shards evict at most<br/>bluestore_cache_meta_evict_limit (10) onodes,<br/>buffer shards trim to the byte limit at once"]
    Q -- no --> N["nothing now; the next onode add calls _trim_some(),<br/>the next buffer read or write calls _trim()"]
    T --> E["evict from the LRU tail"]
    N --> E
```

Take away: onode eviction is gradual and spread over the loop's many passes;
buffer eviction is immediate.

The per-shard details:

- [`CacheShard::set_max()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1537)
  stores the limit and, when `bluestore_cache_meta_evict_in_autotune` is
  true, calls `_trim_some()`.
- [`_trim_some()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1557)
  trims to `max(num − bluestore_cache_meta_evict_limit, max)`. For an onode
  shard `num` is an onode count, so at most 10 onodes go per call; a value
  below 2 means "trim all at once". For a buffer shard `num` counts buffers
  while `max` is in bytes, so the subtraction almost never matters and the
  shard trims to its byte limit in one call.
- Adding or renaming an onode calls `_trim_some()` on its shard
  ([`OnodeSpace::add_onode`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2064)),
  so onode shards trim gradually even with
  `bluestore_cache_meta_evict_in_autotune` off. Any buffer fill after a read miss (`did_read`), write,
  discard or write completion calls `_trim()` on its buffer shard right away.

### 7.1 Shards and how a collection finds its shard

- The OSD creates the shards at start with
  `store->set_cache_shards(get_num_cache_shards())`
  ([OSD.cc:3699](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/OSD.cc#L3699)).
  The count is `osd_num_cache_shards`, default 32
  ([osd.yaml.in:950](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/osd.yaml.in#L950)).
- [`BlueStore::set_cache_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L9405)
  creates that many onode shards and that many buffer shards. It can only
  grow the count.
- A collection (one placement group's objects) is assigned a shard by the
  placement group's hash: `onode_cache_shards[cid.hash_to_shard(n)]`
  ([L8459](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L8459)),
  where `coll_t::hash_to_shard`
  ([osd_types.h:800](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L800)) is the PG's
  placement seed modulo the shard count (`spg_t::hash_to_shard`,
  [L634](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L634)); non-PG collections go to
  shard 0.
- When a PG splits, `Collection::split_cache` moves the affected onodes and
  buffers to the new collection's shards.

## 8. Inside the caches

The tuner gives no cache a rank of its own. A cache's priority is the set
of levels its age bins fill (§6.1), so this table turns §6.1 around and shows
one cache per row, at the defaults.

| Cache | Holds | `PRI0` | Age levels | `LAST` | Ratio |
|---|---|---|---|---|---|
| `kv` | RocksDB blocks, all column families but the onode one | high-priority pool | `PRI1`–`PRI6`: up to 1, 2, 6, 24, 120, 720 s old | older than 720 s | 0.45 |
| `meta` | decoded onodes | nothing | `PRI1`–`PRI6`, same ages | older than 720 s | 0.45 |
| `data` | object data buffers | nothing | `PRI1`–`PRI6`, same ages | older than 720 s | 0.06 |
| `kv_onode` | RocksDB blocks of the onode column family | high-priority pool | `PRI10` only: everything up to 720 s old | older than 720 s | 0.04 |

Read as an order of service, first to last:

| Order | Level | Who is served |
|---|---|---|
| 1 | `PRI0` | The high-priority pools of `kv` and `kv_onode`; at the defaults that is their 64 MiB minimum each (§8.3). |
| 2 | `PRI1`–`PRI6` | `kv`, `meta` and `data` together, youngest entries first. |
| 3 | `PRI10` | The main content of `kv_onode`. |
| 4 | `LAST` | Entries of all four older than 720 s (§18). |

Take away:

- `kv`, `meta` and `data` share the same age levels (`PRI1`–`PRI6` and
  `LAST`) and differ there only in ratio. `kv` also has a `PRI0` request.
- The ratio matters only at the level where memory runs out, and at `LAST`.
- `kv_onode` is placed behind them by its age bins. A likely reason is that an
  onode held in the meta cache makes its RocksDB block a second copy.
- Moving the `720` to an earlier position in
  `bluestore_cache_age_bins_kv_onode` would put it level with the others.

Within one level no cache is served before another. The manager keeps the
caches in an unordered map and visits them in hash order, but every share in
a round is computed from the same remaining memory, which is reduced only
after the round (§6.2). The visiting order changes nothing but a few bytes
of rounding.

Each cache below ends with the call stacks that allocate and free its
entries, recorded on a live OSD.

| Item | Value |
|---|---|
| Build | ceph `21.3.0-2868-gba165903a5a`, RelWithDebInfo, vstart, four OSDs |
| Target | `osd_memory_target` = 1 GiB, so the tuner sits at the 128 MiB floor: `balance()` assigns nothing, every cache gets the 64 MiB minimum chunk, and the shards trim all the time |
| Probes | perf uprobes on the OSD binary with DWARF unwinding |
| Load | recovery pushes, client reads, and cold reads after a `compact` |
| Tools | [`cachestacks.sh`]({{ site.baseurl }}/code/ceph/cachestacks.sh) records the stacks, [`cachefold.py`]({{ site.baseurl }}/code/ceph/cachefold.py) folds them |

How to read a stack: it runs top-down from the probed function, `*` marks an
inlined frame, the number is how often that exact stack fired in one window,
and `std::` and thread-pool frames are dropped.

Three things the binary taught about probing it:

- **Constructors are inlined.** The constructors of `Onode` and `Buffer` are
  inlined into every caller, so the class's `operator new` and
  `operator delete` are probed instead; they are out-of-line mempool
  allocators and fire for every object.
- **A probe can attach cleanly and count zero.**
  `BinnedLRUCacheShard::Insert()` has an out-of-line copy for the vtable that
  is never executed, because its only caller,
  `rocksdb_cache::ShardedCache::Insert()`, inlined it.
- **bpftrace cannot do this job on this build.** Without frame pointers its
  `ustack()` stops after two frames.

### 8.1 The onode cache: an LRU with pinning

`bluestore_cache_type` names two cache kinds, `2q` (default) and `lru`, but
the onode cache ignores it and is always an LRU
([`OnodeCacheShard::create`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1222)).
LRU means "least recently used": the entry that has gone longest without use
is evicted first.

An onode that an operation is using must not be evicted. The mechanism is
a second reference counter, `pin_nref`:

1. The cache's own index holds one reference, so an idle onode has
   `pin_nref == 1` and sits on the LRU list.
2. Any operation or transaction that takes the onode bumps `pin_nref`
   ([`Onode::get()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4912)).
   Taking it does not move it. But `_add` links only unpinned onodes, and
   when [`_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1172)
   reaches a pinned one at the tail it unlinks and skips it instead of
   evicting it. The shard still counts it toward `num`.
3. When the last extra reference drops
   ([`Onode::put()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4917)),
   the onode goes back to the front of the LRU.

The option `bluestore_cache_trim_max_skip_pinned` still exists but nothing
reads it at this version.

Onode memory is not fixed. An onode's extent map is stored on disk in
pieces ("shards" of the map, unrelated to cache shards) and loaded on demand
by `fault_range()`. Nothing unloads a loaded piece; the memory is released
only when the whole onode is evicted.

**Call stacks.** Allocation and insertion are one step:
[`get_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5388) misses the onode space,
[`create_decode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4953) builds the onode from
its RocksDB value, and
[`add_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2064) registers it with the
shard (counted, but not yet on the LRU list: the operation still holds it)
and trims the shard on the spot.

```
alloc + insert, client read              3496x  tp_osd_tp
  BlueStore::Onode::operator new
  BlueStore::Onode::create_decode
  BlueStore::Collection::get_onode          -> OnodeSpace::add_onode -> _trim_some*
  BlueStore::getattr
  PGBackend::objects_get_attr
  PrimaryLogPG::get_object_context
  PrimaryLogPG::find_object_context
  PrimaryLogPG::do_op_impl
  PrimaryLogPG::do_op
  OSD::dequeue_op

alloc + insert, write (recovery push)     193x  tp_osd_tp
  BlueStore::Onode::operator new
  BlueStore::Onode::create_decode
  BlueStore::Collection::get_onode
  BlueStore::_txc_add_transaction
  BlueStore::queue_transactions
  PrimaryLogPG::queue_transaction
  ReplicatedBackend::_do_push
  PGBackend::handle_message
  PrimaryLogPG::do_request
  OSD::dequeue_op
```

```
free, inline on insert                   1124x  tp_osd_tp   (same op as above)
  BlueStore::Onode::operator delete         <- OnodeSpace::_remove drops the last ref, Onode::put
  std::_Hashtable::_M_erase
  LruOnodeCacheShard::_trim_to
  BlueStore::CacheShard::_trim_some*
  BlueStore::OnodeSpace::add_onode
  BlueStore::Collection::get_onode
  BlueStore::getattr
  ...

free, background                         2300x  bstore_mempool
  BlueStore::Onode::operator delete
  std::_Hashtable::_M_erase
  LruOnodeCacheShard::_trim_to
  BlueStore::CacheShard::_trim_some*
  BlueStore::CacheShard::set_max*
  BlueStore::MempoolThread::_resize_shards
  BlueStore::MempoolThread::entry

free, collection removed                   14x  bstore_kv_final
  BlueStore::Onode::operator delete
  BlueStore::OnodeSpace::clear
  BlueStore::_reap_collections
  BlueStore::_kv_finalize_thread
```

Take away: the op thread that inserts an onode is also the thread that
evicts one, because `add_onode()` calls `_trim_some()`; the mempool thread
only catches up. In the read window the split was about 1,700 inline to
2,300 background, in the recovery window 330 to 58. An eviction frees the
onode, its loaded extent-map shards, and its cached buffers (§8.2).

### 8.2 The data cache: 2Q

The buffer cache holds `Buffer` objects: a range of one object's data. The
default `2q` shard
([`TwoQBufferCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1343))
keeps three lists, so that data touched once does not push out data touched
often.

This diagram shows the lists and the moves between them.

```mermaid
graph LR
    NEW["new buffer"] -->|"_add"| WIN["warm_in<br/>(share: bluestore_2q_cache_kin_ratio = 0.5)"]
    WIN -->|"trimmed: data dropped,<br/>only the record is kept"| WOUT["warm_out<br/>'ghost' entries, no data<br/>(count: kout_ratio = 0.5)"]
    WOUT -->|"read again: promoted"| HOT["hot<br/>(the rest of the budget)"]
    HOT -->|"touch: move to front"| HOT
    HOT -->|"trimmed: removed"| GONE["evicted"]
    WOUT -->|"trimmed"| GONE
```

Take away: a buffer has to be read twice, with the second read coming while
its ghost record is still around, before it is treated as hot. A touch in
`warm_in` deliberately does not move it, per the comment in the code.

Trim in
[`_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1521)
sizes the three lists:

| List | Limit |
|---|---|
| `warm_in` | `max × kin_ratio` bytes |
| `hot` | the rest of `max` |
| `warm_out` | a *count* of ghosts: `(max / average buffer size) × kout_ratio` |

If `hot` or `warm_in` holds less than its limit, the other may use the slack.

Each buffer's data moves between memory pools as it changes state. This
state diagram shows the lifecycle.

```mermaid
stateDiagram-v2
    [*] --> WRITING: write path (_add_buffer), data tagged bluestore_writing then re-tagged bluestore_cache_data at once
    WRITING --> CLEAN: write finished (_finish_write), FLAG_NOCACHE clear
    WRITING --> [*]: write finished, FLAG_NOCACHE set (the default, bluestore_default_buffered_write = false)
    [*] --> CLEAN: read filled it (did_read)
    CLEAN --> EMPTY: trimmed out of warm_in, data dropped
    EMPTY --> [*]: read again, the ghost is dropped by _discard
    [*] --> CLEAN: read again, a new buffer goes straight into hot
    CLEAN --> [*]: evicted from hot
    EMPTY --> [*]: evicted from warm_out
```

Take away: `bluestore_cache_data` in a mempool dump already includes the data
of writes still in flight, because `_add_buffer` re-tags it at once. The
`bluestore_writing` tag lasts only for the moment in between. Deferred writes
are no exception: their in-flight buffer is counted in
`bluestore_cache_data` too, and
`bluestore_writing_deferred` holds a second copy, made for the deferred I/O
([`DeferredBatch::prepare_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5170)).

The tagging is in
[`_add_buffer`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1705)
at L1721 and L1742. The re-tag in
[`_finish_write`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1933)
at L1957 changes nothing by then.

**Call stacks.** A buffer is allocated by the reader or writer that needs
it. [`did_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L514) and `write()` do the
same three things: `_discard()` whatever overlaps, `_add_buffer()`, then
`cache->_trim()`.

```
alloc, read fill                         4167x  tp_osd_tp
  BlueStore::BufferSpace::_add_buffer
  BlueStore::BufferSpace::did_read*         -> _discard* before, cache->_trim() after
  BlueStore::_generate_read_result_bl
  BlueStore::_do_read
  BlueStore::read
  ReplicatedBackend::objects_read_sync
  PrimaryLogPG::do_read
  PrimaryLogPG::do_osd_ops
  PrimaryLogPG::execute_ctx
  PrimaryLogPG::do_op

alloc, write                              221x  tp_osd_tp
  BlueStore::BufferSpace::_add_buffer
  BlueStore::BufferSpace::write*
  BlueStore::_buffer_cache_write*
  BlueStore::_do_alloc_write
  BlueStore::_do_write
  BlueStore::_write
  BlueStore::_txc_add_transaction
  BlueStore::queue_transactions
```

Recovery reads take the first path through `readv()` from
`build_push_op()`, with the same frames below `_generate_read_result_bl`.

```
free, write finished                      244x  bstore_kv_final
  BlueStore::Buffer::operator delete        FLAG_NOCACHE: the default write is not cached
  BlueStore::BufferSpace::_finish_write
  BlueStore::Onode::finish_write
  BlueStore::TransContext::finish_writing
  BlueStore::_txc_finish
  BlueStore::_kv_finalize_thread

free, trim inline on a read fill         2418x  tp_osd_tp
  BlueStore::Buffer::operator delete
  BlueStore::BufferSpace::_rm_buffer*
  TwoQBufferCacheShard::_trim_to
  BlueStore::CacheShard::_trim*
  BlueStore::BufferSpace::did_read*
  BlueStore::_generate_read_result_bl
  BlueStore::_do_read
  ...

free, overlapped by the new buffer        169x  tp_osd_tp
  BlueStore::Buffer::operator delete
  BlueStore::BufferSpace::_discard
  BlueStore::BufferSpace::did_read*
  BlueStore::_generate_read_result_bl
  ...

free, onode evicted                       282x  bstore_mempool
  BlueStore::Buffer::operator delete
  BlueStore::BufferSpace::_clear
  BlueStore::Onode::~Onode
  BlueStore::Onode::put
  std::_Hashtable::_M_erase
  LruOnodeCacheShard::_trim_to
  BlueStore::CacheShard::_trim_some*
  BlueStore::CacheShard::set_max*
  BlueStore::MempoolThread::_resize_shards
```

Take away: in these windows no buffer was freed by the mempool thread's own
buffer-shard `set_max()`. A buffer leaves with the reader that inserts the
next one, with the write that finishes, or with its onode. The writing
buffer of a default write is not cache at all: it serves readers while the
write is in flight and is erased in `_txc_finish()`.

### 8.3 The RocksDB block caches

BlueStore stores all metadata in RocksDB, a key-value database. RocksDB
reads its files in blocks and keeps them in a block cache. Ceph replaces
RocksDB's own cache with `BinnedLRUCache`, a copy of RocksDB's LRU cache
(high-priority pool included) extended with age bins and the tuner's
`PriCache` interface, so that the tuner can see how old each block is.

| Option | Default | Effect |
|---|---|---|
| `rocksdb_cache_type` | `binned_lru` | Must stay `binned_lru` for the tuner to exist (§3.1). `lru` and `clock` are RocksDB's own caches. |
| `rocksdb_cache_size` | 512 MiB | Initial size of the default block cache; BlueStore overrides that one with `kv_ratio × cache_size` at startup ([L8280](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L8280)). The onode column family's cache starts at `rocksdb_cache_size` unless `bluestore_rocksdb_cfs` gives a `size=`. The tuner resizes both afterwards. |
| `rocksdb_cache_shard_bits` | 4 | 2⁴ = 16 internal shards, for lock spreading. |
| `rocksdb_cache_index_and_filter_blocks` | true | Index and filter blocks live in the block cache instead of outside it. |
| `rocksdb_cache_index_and_filter_blocks_with_high_priority` | false | They are *not* marked high priority by default, so the high-priority pool is normally empty and the PRI0 request is its 64 MiB minimum. |
| `bluestore_rocksdb_cfs` | `... O(3,0-13)=block_cache={type=binned_lru} ...` | Gives the onode column family its own `BinnedLRUCache`; that is the `kv_onode` cache. |

The block cache is created in
[`RocksDBStore::create_block_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L468)
and the per-column-family cache in
[`apply_block_cache_options()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L960).
A separate cache for a column family is only created when its option string
gives a type, size or high ratio; otherwise the family shares the default
cache.

**Call stacks.** A block enters through RocksDB's table reader, which calls
[`ShardedCache::Insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/ShardedCache.cc#L46) after a
cache miss. BlueStore reaches it with point gets and with iterators.

```
alloc, onode point get (kv_onode cache)   519x  tp_osd_tp
  rocksdb_cache::ShardedCache::Insert       -> BinnedLRUCacheShard::Insert* -> EvictFromLRU* -> FreeDeleted
  rocksdb::BlockBasedTable::PutDataBlockToCache
  rocksdb::BlockBasedTable::MaybeReadBlockAndLoadToCache
  rocksdb::BlockBasedTable::RetrieveBlock
  rocksdb::BlockBasedTable::NewDataBlockIterator
  rocksdb::BlockBasedTable::Get
  rocksdb::TableCache::Get
  rocksdb::Version::Get
  rocksdb::DBImpl::Get
  RocksDBStore::get
  BlueStore::Collection::get_onode
  BlueStore::getattr
  PGBackend::objects_get_attr
  PrimaryLogPG::get_object_context
  PrimaryLogPG::do_op_impl

alloc, collection listing (backfill scan) 624x  tp_osd_tp
  rocksdb_cache::ShardedCache::Insert
  rocksdb::BlockBasedTable::PutDataBlockToCache
  rocksdb::BlockBasedTable::MaybeReadBlockAndLoadToCache
  rocksdb::BlockBasedTable::RetrieveBlock
  rocksdb::BlockBasedTable::NewDataBlockIterator
  rocksdb::BlockBasedTableIterator::InitDataBlock
  rocksdb::BlockBasedTableIterator::FindBlockForward
  rocksdb::BlockBasedTableIterator::Next
  rocksdb::MergingIterator::Next
  rocksdb::DBIter::Next
  ShardMergeIteratorImpl::next
  SortedCollectionListIterator::get_next_chunk
  BlueStore::_collection_list

alloc, extent-map shard load               18x  tp_osd_tp
  rocksdb_cache::ShardedCache::Insert
  ... rocksdb::BlockBasedTable::Get ... RocksDBStore::get
  BlueStore::ExtentMap::maybe_load_shard
  BlueStore::_fiemap
  ReplicatedBackend::build_push_op

compaction, placeholder entry           19168x  RocksDB background thread
  rocksdb_cache::ShardedCache::Insert
  rocksdb::PlaceholderCacheInterface::Insert*
  rocksdb::BlockBasedTable::NewDataBlockIterator
  rocksdb::BlockBasedTableIterator::InitDataBlock
  rocksdb::BlockBasedTableIterator::Next
  rocksdb::MergingIterator::Next
  rocksdb::CompactionIterator::Next
  rocksdb::CompactionJob::ProcessKeyValueCompaction
  rocksdb::CompactionJob::Run
  rocksdb::DBImpl::BackgroundCompaction
```

The last one is not a cached block. A compaction reads with the cache fill
off, and RocksDB inserts a value-less placeholder that charges the block's
size to the cache while the iterator holds it; the block is freed when the
iterator moves on (36,000 `Block::~Block` in that window). It is why
`inserts` in the `rocksdb-cache-O` perf counters runs far ahead of `elems`.

```
free, tuner resize                         30x  bstore_mempool   (every balance round)
  rocksdb_cache::BinnedLRUCache::commit_cache_size   -> SetCapacity -> EvictFromLRU -> FreeDeleted -> Block::~Block
  PriorityCache::Manager::balance
  BlueStore::MempoolThread::entry

free, insert into a full shard                        (inlined into ShardedCache::Insert, see above)
  rocksdb_cache::ShardedCache::Insert
  rocksdb_cache::BinnedLRUCacheShard::Insert*
  rocksdb_cache::BinnedLRUCacheShard::EvictFromLRU*
  rocksdb_cache::BinnedLRUCacheShard::FreeDeleted    -> Block::~Block
```

Take away: both free paths exist, neither freed a block in this run.

- At the floor each RocksDB cache is handed its 64 MiB minimum chunk and
  never shrinks.
- The kv_onode cache's usage stayed under it. `rocksdb-cache-O` in
  `perf dump`: capacity 64 MiB, usage 48 MiB, 10,743 blocks after 32,750
  inserts over the OSD's life.
- So on a small OSD the RocksDB caches only grow to the chunk. The `hits`,
  `misses` and `inserts` counters there are the way to see them work, since
  `dump_objectstore_kv_stats` needs `rocksdb_perf` on.

## 9. Mempools: how BlueStore knows what it uses

The tuner needs to know how many bytes the metadata cache holds. BlueStore
does not walk its data structures to find out. Instead, every cached object
type is allocated from a named *mempool*, and each pool keeps running
counters of bytes and items.

- The pool list is one macro,
  [`DEFINE_MEMORY_POOLS_HELPER`](https://github.com/ceph/ceph/blob/v21.3.0/src/include/mempool.h#L154).
  The BlueStore pools: `bluestore_cache_data`, `bluestore_cache_onode`,
  `bluestore_cache_meta`, `bluestore_cache_other`, `bluestore_cache_buffer`,
  `bluestore_extent`, `bluestore_blob`, `bluestore_shared_blob`,
  `bluestore_inline_bl`, `bluestore_fsck`, `bluestore_txc`,
  `bluestore_writing_deferred`, `bluestore_writing`, `bluestore_alloc`, plus
  `bluefs`, `bluefs_file_reader` and `bluefs_file_writer`.
- Counting is done in the allocator
  ([`pool_allocator::allocate`](https://github.com/ceph/ceph/blob/v21.3.0/src/include/mempool.h#L345)):
  it adds `sizeof(T) × n` bytes and `n` items to one of up to 128 per-pool
  counter shards, picked by CPU or by a per-thread index so that threads do
  not fight over one counter.
- Reading a pool's total
  ([`allocated_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/mempool.cc#L124))
  sums the counter shards.

Which pools feed which cache:

| Cache | "Used bytes" come from |
|---|---|
| meta | Sum of `bluestore_blob`, `bluestore_extent`, `bluestore_cache_buffer`, `bluestore_cache_meta`, `bluestore_cache_other`, `bluestore_cache_onode`, `bluestore_shared_blob`, `bluestore_inline_bl` ([BlueStore.h:2731](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2731)) |
| data | The buffer shards' own `buffer_bytes` counters, not a mempool ([BlueStore.h:2778](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2778)) |
| kv, kv_onode | RocksDB's own usage counters (`GetUsage()`, `GetHighPriPoolUsage()`) |

Note that `bluestore_cache_buffer` counts the `Buffer` *records*, not the
data they point to, so it belongs to meta. The data itself is in
`bluestore_cache_data`, which is shown in dumps but not used by the tuner.

### 9.1 How to look at an OSD's memory

1. The tuner's view, as perf counters:
   ```
   ceph daemon osd.N perf dump bluestore-pricache
   ```
   gives `target_bytes`, `mapped_bytes`, `unmapped_bytes`, `heap_bytes` and
   `cache_bytes` (the manager's counters,
   [PriorityCache.cc:86](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L86)).
   Each cache has its own set, `bluestore-pricache:kv`,
   `bluestore-pricache:meta` and so on, with `pri0_bytes` to `pri11_bytes`,
   `reserved_bytes` and `committed_bytes`.
2. The pools:
   ```
   ceph daemon osd.N dump_mempools
   ```
   registered in
   [`ceph_context.cc:172`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/ceph_context.cc#L172);
   it works for every Ceph daemon, not only OSDs.
3. The allocator:
   ```
   ceph tell osd.N heap stats
   ```
   which needs tcmalloc.
4. The tuner's decisions, at debug level 5 of the `prioritycache` subsystem,
   as lines `prioritycache tune_memory target: … mapped: … unmapped: … heap: … old mem: … new mem: …`.
5. The kernel's view next to the tuner's view, sampled over time:
   [`osd-rss-watch.sh`]({{ site.baseurl }}/code/ceph/osd-rss-watch.sh)
   prints one line per OSD per interval with `VmRSS` split into anon and
   file from `/proc/PID/status`, the charge of the cgroup the OSD runs in,
   and `heap`, `mapped`, `unmapped`, `target` and `tuned` from the perf
   counters above, plus the mempool total.
   ```
   osd-rss-watch.sh -i 10                                    # packaged OSDs
   CEPH=build/bin/ceph osd-rss-watch.sh -c build/ceph.conf   # vstart
   ```
   Read it as `rss = anon + file`, and `anon ≈ mapped` plus what tcmalloc
   does not manage (thread stacks, RocksDB's own mmaps). `unmapped` is
   released to the kernel and not resident. An `anon` that keeps growing
   while `mapped` stays flat is memory the tuner does not see; `tuned`
   dropping while `anon` does not is the tuner shrinking caches that are
   not what fills the OSD.

## 10. What changes at runtime, and what does not

Among the cache-sizing options, only the four `osd_memory_*` options take
effect at runtime. `rocksdb_cache_size` also carries the `runtime` flag, but
nothing reads it again after the database opens. Of the keys BlueStore
tracks, only some have a handler.
From
[`BlueStore::handle_conf_change()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5918)
and
[`_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6155):

| Option | Takes effect |
|---|---|
| `osd_memory_target`, `osd_memory_base`, `osd_memory_cache_min`, `osd_memory_expected_fragmentation` | At runtime, within one loop pass (0.05 s): the change flags `config_changed`, the thread calls `_update_cache_settings()`. |
| `bluestore_cache_autotune`, `bluestore_cache_autotune_interval`, `bluestore_cache_age_bin_interval` | Tracked, but no handler: only at mount. |
| `osd_memory_target_cgroup_limit_ratio` | Tracked, but only `parse_env()` reads it, at process start and from ceph.conf (§1.5). |
| `bluestore_cache_age_bins_*` | Only at mount. The tracked key names (`bluestore_cache_kv_age_bins` and so on) do not match the real option names, and there is no handler for them. |
| `osd_memory_cache_resize_interval` | Only at mount; it is read once in `_set_cache_sizes()`. |
| `osd_num_cache_shards` | Startup only. |

Two environment facts matter as much as any option:

- The tuner only measures memory when the OSD runs on tcmalloc
  ([L5649](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5649)).
- The packaged units set `TCMALLOC_MAX_TOTAL_THREAD_CACHE_BYTES=134217728`
  (128 MiB) in `etc/sysconfig/ceph` and `etc/default/ceph`, and cephadm sets
  the same for its containers. That caps tcmalloc's per-thread free lists,
  which are part of "mapped" but not of any cache.

## 11. cephadm: setting the target per host

With `osd_memory_target_autotune = true`, the cephadm orchestrator computes
one target for all autotuned OSDs on a host and writes it into the cluster
configuration. The code is
[`MemoryAutotuner.tune()`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/autotune.py#L32),
called from
[`_autotune_host_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/serve.py#L194).

The procedure:

1. Start with the host's total memory times `autotune_memory_target_ratio`
   (module option, default 0.7).
2. Subtract, for every non-OSD daemon on the host, the larger of a per-type
   minimum and its measured usage. The minimums: 4 GiB for mds, mgr and
   nvmeof; 1 GiB for mon; 128 MiB for crash, keepalived and haproxy; 1 GiB
   otherwise. For an mds, subtract `mds_cache_memory_limit` instead.
3. Subtract the `osd_memory_target` of every OSD that has autotune turned
   off.
4. Divide what is left equally among the OSDs that have autotune on.
5. If the result differs from an OSD's own setting, remove the per-OSD value
   and set `osd_memory_target` for the mask `osd/host:<short hostname>`
   (the first DNS label).
6. If there is nothing to tune, because no OSD is autotuned or the remainder
   is negative, and autotune is on globally, remove the host mask's
   `osd_memory_target` instead (a remainder of exactly 0 is handed to
   `config set` and rejected by the option's 896 MiB minimum).

This flowchart shows the computation.

```mermaid
flowchart TD
    A["host memory × autotune_memory_target_ratio (0.7)"] --> B["− each non-OSD daemon:<br/>max(type minimum, measured usage)<br/>mds: mds_cache_memory_limit"]
    B --> C["− osd_memory_target of OSDs<br/>with autotune off"]
    C --> D{"anything left, and<br/>at least one autotuned OSD?"}
    D -- no --> N["no per-OSD value set; if autotune is on globally,<br/>the osd/host:X value is removed"]
    D -- yes --> E["per OSD = remainder ÷ number of autotuned OSDs"]
    E --> F["ceph config set osd/host:X osd_memory_target per"]
```

Take away: cephadm has no floor or ceiling of its own; the only floor is the
option's minimum of 896 MiB, and a `config set` below it fails with a logged
warning. It runs every `autotune_interval` (default 10 minutes) on hosts
without the `_no_autotune_memory` label.

## 12. The whole picture in one pass

Putting §2 to §7 together, this is what one OSD does after start, with the
defaults:

1. At mount, `_set_cache_sizes()` reads the options and the ratios
   0.45 / 0.45 / 0.04 / 0.06; when the thread starts it derives the ceiling
   (1 − 0.15) × 4096 − 768 = 2713 MiB and the floor 128 MiB
   ([L5555](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5555)).
2. The thread starts; the tuner's first measurement puts `tuned_mem`
   between 128 MiB and the ceiling, depending on how much is already mapped.
3. Every second, `tune_memory()` sees mapped memory below 4 GiB and grows
   `tuned_mem` by a fraction of the distance to the ceiling.
4. Every five seconds, `balance()` walks the priorities: the two RocksDB
   caches' PRI0 requests first (their high-priority blocks plus 64 MiB
   each), then everything any cache touched in the last second, then the last two seconds, and so on, giving each cache what
   it asks for until the memory runs out. Whatever is left goes out by
   ratio. Each cache commits a size rounded up to a chunk plus 64 MiB.
5. Twenty times a second, `_resize_shards()` turns the committed sizes into
   per-shard limits: onode counts for the 32 onode shards, bytes for the 32
   buffer shards. RocksDB got its new capacity at commit.
6. Onode shards evict a few onodes per pass until they are under their
   limits; buffer shards trim to their byte limit at once.
7. If mapped memory climbs past 4 GiB, step 3 shrinks `tuned_mem`, step 4
   hands out less, and step 6 evicts more, until mapped memory falls back
   under the target.

## 13. A case: the page cache "beat" BlueStore's cache

[PR #72884](https://github.com/ceph/ceph/pull/72884) lets BlueStore read object data through the kernel's page cache. Its
author measured hot 4K random reads and found 1 GiB OSDs plus the page cache
21 % faster than OSDs with a 4 GiB target.

Two explanations are possible:

1. The kernel caches data better than BlueStore.
2. BlueStore's cache was not using the memory it had.

I repeated the test on a 4-OSD vstart cluster and found the second.

### 13.1 The test

```mermaid
flowchart LR
    F["fio: 4K random reads<br/>3 GiB hot region of the image<br/>4 jobs x queue depth 8, 120 s"] --> R["/dev/rbd1<br/>6 GiB image, pool size 2"]
    R --> O0["osd.0<br/>nvme"]
    R --> O1["osd.1<br/>vdb"]
    R --> O2["osd.2<br/>sda, slow"]
    R --> O3["osd.3<br/>sdb, slow"]
    subgraph CG["one cgroup of 8 GiB: the OSDs and their page cache"]
      O0
      O1
      O2
      O3
    end
```

Three settings, called arms. Each arm restarts the OSDs, warms up with two
sequential reads of the hot region, then runs the measured pass.

| arm | `osd_memory_target` | tuner settings | page cache reads |
|---|---|---|---|
| base | 2 GiB | defaults | off |
| fw | 2 GiB | `osd_memory_base` 256 MiB, meta and kv ratios 0.30 | off |
| pc | 1 GiB | the PR's advice: `osd_memory_base` 256 MiB, meta 0.50, kv 0.45 | on |

Per OSD the harness records `buffer_hit_bytes` and `buffer_miss_bytes`,
`read_lat`, CPU time per read, and a perf profile of the threads:
[`hotpass.sh`]({{ site.baseurl }}/code/ceph/hotpass.sh).

### 13.2 What came out

| arm | IOPS | buffer hit rate | p99 latency | data cache held per OSD |
|---|---|---|---|---|
| base | 3,179 | 55 % | 80 ms | 330 to 490 MiB |
| fw | 5,824 | 85 % | 52 ms | 490 to 680 MiB |
| pc | 98,032 | page cache, all hits | 1.0 ms | 60 MiB, plus 3.2 GiB of page cache |

Each OSD's share of the hot region is 0.6 to 1.0 GiB. The page cache held
all of it after one pass. BlueStore's cache never did, although the tuner
had committed 760 to 880 MiB per OSD to it. On this machine a miss goes to a
slow disk, so the hit rate decides the result.

Two things it was *not*:

- **Not the hit path.** With a 3 GiB target and ratios of 0.10 the cache
  finally held the data (98 to 100 % hits). A hit then cost 4 µs of
  `read_lat`, against 20 µs for a page-cache hit, at the same CPU per read.
  Once BlueStore's cache has the data, it serves it faster than the kernel.
- **Not the growth ramp of §6.3.** Six warm passes instead of two changed
  nothing. The cache reached the same size within a minute and stayed there.

### 13.3 Why the cache stops at 70 % of its budget

First, what a shard is. BlueStore does not keep one data cache and one onode
cache; it cuts each into N independent pieces, so that the OSD's op threads
do not all wait for one lock.

- **N** is `osd_num_cache_shards`, 32 by default and fixed at start, passed
  by `OSD::init()` to [`set_cache_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L9405); it is independent of the op-queue shard count.
- **Each piece** has its own lock, its own 2Q lists and its own byte limit.
- **Every collection**, that is every PG on the OSD, belongs to exactly one
  piece, and all of that PG's data is cached there.
- **Budget cannot move between pieces.**

```
        data cache budget, committed by the tuner: 816 MiB
                         │  split 32 ways
   ┌──────────┬──────────┼──────────┬─────────────┐
 shard 0    shard 1    shard 2    shard 3   ...  shard 31     own lock, own lists,
 25.5 MiB   25.5 MiB   25.5 MiB   25.5 MiB        25.5 MiB     own limit
   ▲          ▲          ▲          ▲              ▲
 PG 2.0     PG 2.1     PG 2.2     PG 2.3         PG 2.1f      PG n -> shard n mod 32
 PG 2.20    PG 2.21    PG 2.22    PG 2.23        PG 2.3f
  ...        ...        ...        ...            ...
```

Two facts combine:

- **Even limits.** [`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699) gives every buffer shard the same limit, the
  committed bytes divided by the shard count (L5752).
- **Uneven load.** A collection goes to a shard by its PG number modulo the
  count ([`hash_to_shard()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L634)), and the PGs an OSD is primary for do not spread evenly.

On a 4-OSD vstart with 320 PGs there were two to five primaries per shard on
average, depending on the OSD. The busiest shard carried 1.5 to 2 times the
average, and one or two shards had no primary at all.

```
toy example with 8 shards (the OSD has 32): the tuner commits 816 MiB; each shard is allowed 816 / 8 = 102 MiB

shard        0     1     2     3     4     5     6     7
hot data   140   140    70    70    90   140   120   170  MiB  what the shard needs (940)
allowed    102   102   102   102   102   102   102   102  MiB  equal split
held       102   102    70    70    90   102   102   102  MiB  = 740 of 816

             ^ full: trims on every insert   ^ never fills: 32 + 32 + 12 = 76 MiB stranded
```

- **Loaded shards** sit at their limit. [`_trim()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1550) runs after every buffer insert
  (`did_read`, `write`) and trims the shard back to its byte limit.
- **Light shards** never reach their limit, and the budget stranded in them
  is lost.
- Inside a loaded shard the 2Q split between `warm_in` and `hot` (§8.2) loses
  a little more.

Measured: **574 MiB held of 816 committed**, which is where the 85 % hit rate
comes from. More budget only helps by accident, when even the busiest shard
fits.

### 13.4 The fix

Keep a small floor per shard and split the rest by what each shard holds:

```
max_i = floor + (committed - N * floor) * held_i / sum(held)      floor = (committed / N) / 8
```

- The limits still add up to at most the committed size.
- A shard at its limit gains budget as long as another shard holds less than
  its share, so the split follows the data in a few rounds of the mempool
  thread.
- A shard holding exactly its even share is a fixed point, so when every
  shard wants more than its share the split stays even, as today.
- The onode shards keep the even split for now, because their count includes
  pinned onodes that cannot be evicted.

The change is confined to `_resize_shards()`: [`shard-demand.patch`]({{ site.baseurl }}/code/ceph/shard-demand.patch), filed as [tracker #82021](https://tracker.ceph.com/issues/82021), fix in
[PR #73018](https://github.com/ceph/ceph/pull/73018).

Same fw settings, same test, with the patch:

| arm | IOPS | buffer hit rate | p99 | `op_r_latency` | OSD CPU per read | cgroup memory |
|---|---|---|---|---|---|---|
| fw, stock | 5,824 | 85 % | 52 ms | 0.2 to 15 ms | 130 to 150 µs | 2.8 GiB |
| fw + patch | 105,585 | 100 % | 0.95 ms | 0.046 ms | 33 to 43 µs | 3.4 GiB |
| pc | 98,032 | page cache | 1.04 ms | 0.071 ms | 37 to 48 µs | 3.7 GiB |

With a 2 GiB hot region the patched fw arm gives 107,543 IOPS against 98,020
for the page cache, at 2.4 against 2.7 GiB.

A later A/B on the same cluster gave the same picture. It used the reviewed
patch, stock and patched binaries built from one tree, and disk reads per OSD
recorded as cache-independent evidence:

| Binary | IOPS | Read from disk per OSD |
|---|---|---|
| stock | 5,643 | 77 to 253 MiB |
| patched | 106,712 | none |

Take away: BlueStore's own cache beats the page cache on every column once it
is allowed to hold the data.

The other side of the change, what the data cache's growth costs the
other caches, is traced in §17.

### 13.5 Three more things the tuner does to a small OSD

- It only lets a cache's commit run 64 MiB plus one chunk ahead of what it
  holds per 5-second round, plus its ratio share of any memory left at
  `LAST`, because [`request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618)
  asks for what the cache already holds (§6.3).
- At the `LAST` priority the defaults give the data cache 6 % (§6.2), and
  `osd_memory_base` takes 768 MiB before any cache is sized (§2). On a
  1.5 GiB OSD that is half the target.
- `bluestore_cache_type = lru` aborts the OSD at start on current main, an
  assert in `LruBufferCacheShard::_rm()` on the age-bin accounting. The
  2Q cache is the only one that runs.

### 13.6 Takeaways

- Measure the hit rate before judging the mechanism. `buffer_hit_bytes`,
  `buffer_miss_bytes` and `read_lat` in `perf dump` tell in one minute
  whether a cache holds its working set.
- An equal split over shards plus an uneven mapping onto them strands
  budget. Any sharded cache with fixed per-shard caps has this problem;
  let the caps follow demand.
- A page-cache hit costs a system call, a copy and a checksum. A BlueStore
  cache hit costs a reference count. When both hold the data, BlueStore's
  is the faster one, and it is the one the tuner can see.

## 14. Can the default target be 2 GiB?

### 14.1 The answer in one view

**The target sizes the caches and nothing else.**

- Everything else the OSD allocates has its own bound, set by other options,
  and `osd_memory_base` is a fixed guess for the sum of those bounds.
- With the fragmentation share, the part kept from the caches is a third of
  the target at 4 GiB and more than half at 2 GiB.
- Measured on four capped OSDs, a 2 GiB target never came close to its cgroup
  limit, so 2 GiB works for a normal read/write/recovery mix.
- It is not a safe *default* until the parts outside the target are tied to
  it.

```
osd_memory_target = 2048 MiB
 ├─ 15 % fragmentation reserve    307 MiB   fixed share
 ├─ osd_memory_base               768 MiB   fixed guess for "everything else"
 └─ cache ceiling (max)           973 MiB   the only part the tuner moves (§2)
                                             kv | kv_onode | meta | data

"everything else" is bounded per part, not by the target:
  RocksDB memtables   ≤ max_total_wal_size              1024 MiB   #1
  client messages     ≤ osd_client_message_size_cap      500 MiB   #2
  pg log              ≈ 300000 entries/OSD × ~500 B    ~143 MiB   #3
  tcmalloc free lists   seen 15–140 MiB per OSD, released each round
  maps, threads, in-flight data, BlueFS                   tens of MiB
                                                         ----------
  sum of the bounds                                     ~1.6 GiB  >  1075 MiB reserve
```

1. In every phase of the test the "everything else" part stayed between
   0.1 and 0.46 GiB per OSD (§14.2). The reserve of 1075 MiB is 2.3× that.
2. The caches, not the reserve, set the OSD's size: the peak RSS was the
   cache ceiling plus about 60 MiB (§14.2).
3. The default stays 4 GiB because #1 to #3 are not sized by the target. A
   write burst can put 1 GiB of memtables and 0.5 GiB of client messages
   next to the caches, and the tuner only reacts after `mapped` has grown
   (§14.3).
4. Tie #1 and #2 to the target, then `osd_memory_base` can drop and a 2 GiB
   OSD keeps about 1.4 GiB of cache instead of 0.95 (§14.4).

### 14.2 What was measured

[`memtarget.sh`]({{ site.baseurl }}/code/ceph/memtarget.sh) runs the vstart cluster of §13 with each OSD capped at 2 GiB.

| Item | Value |
|---|---|
| Cluster | 4 OSDs, 512 PGs, pool size 2, 6 GiB RBD image |
| Cap | each OSD in its own cgroup capped at 2 GiB, with `memory.oom.group = 1` so a kill is visible |
| Target | `osd_memory_target` 2 GiB |
| Phases | idle, 4 GiB sequential write, 4K random write (180 s), 4K random read (120 s), recovery (osd.0 out, then in), deep scrub |
| Sampling | cgroup and RSS every 5 s; `perf dump`, `dump_mempools` and `heap stats` of every OSD at the end of each phase |

| Arm | Options on top of the defaults | Binary |
|---|---|---|
| d2 | none | stock |
| d2b | `osd_memory_base` 256 MiB | stock |
| r2 | pg log 50000/100/500, `max_write_buffer_number=4, write_buffer_size=64 MiB, max_total_wal_size=256 MiB`, `osd_client_message_size_cap` 128 MiB | stock |
| r2p | r2 + `osd_memory_base` 256 MiB | shard-limit patch (§13.4) |

Peak RSS (MiB, the largest of the four OSDs) per phase, and the range of
"everything else" (`mapped` minus the bytes the four caches hold; it
includes tcmalloc's free lists):

| Arm | cache ceiling | seq write | rand write | rand read | recovery | scrub | everything else | OOM kills |
|---|---|---|---|---|---|---|---|---|
| d2 | 972 | 515 | 431 | 650 | 1036 | 1019 | 131–460 | 0 |
| d2b | 1484 | 257 | 428 | 663 | 1098 | 1093 | 103–489 | 0 |
| r2 | 972 | 284 | 420 | 626 | 980 | 975 | 123–438 | 0 |
| r2p | 1484 | 250 | 382 | 611 | 1499 | 1494 | 100–464 | 0 |

What the numbers say:

- The peak is the recovery phase, and it is the cache ceiling plus tcmalloc
  overhead: d2's busiest OSD reached `mapped` 975 MiB against a ceiling of
  972 (data cache 467 MiB of recovered objects); r2p reached 1441 against
  1484 (data cache 939 MiB). A smaller `osd_memory_base` raises the
  ceiling and nothing else moves.
- Whether the OSD uses the higher ceiling depends on the cache code, not
  on the tuner: d2b (stock binary, same 256 MiB base as r2p) stopped at
  `mapped` 1047 with a data cache of 514 MiB, because the equal per-shard
  limits of §13.3 cap each shard and the cache then asks for less. The
  patched r2p filled the same ceiling to 1441.
- The tuner granted the full ceiling in every snapshot (`cache_bytes` =
  `max`), because `mapped` never reached the target. Below the ceiling the
  caches are sized by the working set, not by the tuner: 0 to 300 MiB of
  data cache in the read phase, up to 986 MiB after recovery.
- "Everything else" is 100–460 MiB and peaks in recovery, where 50–140 MiB
  of it is tcmalloc free lists after the data cache churned. The pg log is
  the next item: 130 000 entries of about 500 B, 44–66 MiB per OSD with
  the defaults, 27–40 MiB with `osd_target_pg_log_entries_per_osd` 50000.
- The RocksDB bounds of r2 changed nothing measurable, and that is a limit
  of this VM, not a result: its disks take 15 MiB/s of sequential and 250
  IOPS of random writes, so a 16 MiB memtable fills in minutes and is
  flushed long before the WAL cap matters. The memtable bound in §14.3 is
  read from the options, not measured; §15.3 measures it.

Unit of all the memory numbers: MiB. All four arms ran on
21.3.0-2872-gfe630588daf; r2p used the §13.4 patch. One OSD of d2b failed
to start on the first try (device still busy after the previous arm) and
was restarted by the harness before the idle phase; no OSD was killed in
any phase.

### 14.3 Why the default is still 4 GiB

**The tuner only reacts.**

- It measures `mapped` once per `osd_memory_cache_resize_interval` (1 s).
  While `mapped` is under the target it moves the cache total a fraction of
  the way toward the ceiling, and while it is over, toward the floor. The
  fraction is the relative gap:
  1 − mapped/target, or 1 − target/mapped ([`tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119)).
- It sees a memtable or a message buffer only after it was allocated.
- The caches can give back at most about ceiling − 256 MiB (≈ 717 MiB at
  2 GiB, §1.3). The caches pick up the new total only at the next
  `balance()`, every `bluestore_cache_autotune_interval` (5 s), so one cut
  can contain up to five steps (§1.4).

Anything outside the caches that grows faster or larger than that makes RSS
pass the target; whether the OSD dies is then decided by the cgroup, not by
Ceph.

```
            what can grow outside the caches at 2 GiB, worst case
            ───────────────────────────────────────────────────────
 #1 memtables   16 MiB × up to 64 per column family, 12 families;
                L and P merge 32 memtables before a flush;
                the only global bound is max_total_wal_size = 1 GiB:
                RocksDB flushes every family with data in the oldest WAL
                when the WALs pass it, so ≈ 1 GiB can sit in memory.
                The WriteBufferManager is off (db_write_buffer_size = 0):
                nothing ties this to the target.
 #2 messages    osd_client_message_size_cap = 500 MiB of client data
                waiting in the messenger before the throttle blocks.
 #3 pg log      osd_target_pg_log_entries_per_osd = 300000 entries
                plus osd_pg_log_dups_tracked = 3000 per PG.
            ───────────────────────────────────────────────────────
                #1 + #2 + #3 ≈ 1.6 GiB   vs   reserve 1075 MiB
```

On the VM none of this happened: writes are too slow to fill a memtable, and
one fio client never had 500 MiB in flight.

An NVMe OSD is different. At 50 000 4K writes per second a 16 MiB memtable
fills in well under a second and the WAL cap is reached in tens of seconds.
That is the case the 768 MiB base and the 4 GiB default were sized for.

Three details of how the target is set, for completeness:

- **Floor.** The option has a floor of 896 MiB, which is `osd_memory_base` +
  `osd_memory_cache_min` (`global.yaml.in`).
- **Kubernetes.** The default becomes `osd_memory_target_cgroup_limit_ratio`
  (0.8) × `POD_MEMORY_LIMIT`, and with `POD_MEMORY_REQUEST` also set the
  target is min(request, limit × 0.8) ([`config.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.cc#L553)).
- **No cgroup file.** The target is never read from a cgroup file. Ceph's one
  cgroup reader, [`get_cgroup_memory_limit()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/util.cc#L173), only fills the `mem_cgroup_limit` field of
  `ceph osd metadata`, and it reads the v1 path, so that field is missing on
  a cgroup v2 host.

### 14.4 What would make 2 GiB a safe default

In order of effect:

1. **Bound memtables by the target.** Scale `max_total_wal_size` with the
   target: §15.3 measured the memtable peak at about 1.1 times the cap. A
   `WriteBufferManager` sized from the target does not help with Ceph's
   merge counts (§15.3.5). Cost: more and smaller flushes on a
   write-heavy OSD, so more SST writes. Until this is in the code the r2
   annex gives the same bound by configuration.
2. **Scale the message cap.** `osd_client_message_size_cap` 500 MiB is a
   quarter of a 2 GiB target. A cap tied to the target (target / 16 =
   128 MiB) only moves the point where the messenger stops reading from
   clients; it is back-pressure, not an error.
3. **Lower `osd_memory_base` once 1 and 2 hold.** The measured
   "everything else" peaked at 460 MiB including 140 MiB of free lists.
   With bounded memtables and messages, a base of 256–384 MiB gives the
   caches 1356–1484 MiB at 2 GiB instead of 973. r2p ran at that ceiling
   (1441 of 1484 MiB) with no kill.
4. **Let the shard limits follow demand** (§13.4, PR #73018). With the
   same 256 MiB base the stock OSD ended recovery with 514 MiB of data
   cache, the patched one with 939; at 2 GiB every stranded shard limit is
   a larger share of what is left.
5. **Keep the pg log where it is.** 300000 entries per OSD is at most
   about 150 MiB at the 500 B per entry measured here.
   Lowering it (r2: 50000) saves about 30 MiB and shortens the window in
   which a returning OSD can log-recover instead of backfill; not worth
   it for memory alone.

With 1 to 3 in place a 2 GiB OSD looks like this:

```
 today, 2 GiB target                   with bounded memtables and messages
 ┌──────────────────────────────┐      ┌──────────────────────────────┐
 │ caches            973 MiB    │      │ caches          ~1400 MiB    │
 │ base (guess)      768 MiB    │      │ memtables  ≤ 256, msgs ≤ 128 │
 │ fragmentation     307 MiB    │      │ pg log + rest   ~250 MiB     │
 │ unbounded: memtables ≤ 1 GiB,│      │ fragmentation     307 MiB    │
 │   messages ≤ 500 MiB on top  │      │ nothing on top               │
 └──────────────────────────────┘      └──────────────────────────────┘
```

### 14.5 Takeaways

- Judge the target by what it does not control. On this cluster the OSD's
  size was the cache ceiling plus 60 MiB; the 768 MiB base was a 2.3×
  guess for a 100–460 MiB reality.
- 2 GiB is fine today for an OSD whose writes are modest and whose host
  has the headroom; the price is cache, 973 MiB instead of 2714.
- A 2 GiB *default* needs RocksDB's memtables and the client message cap
  tied to the target first. After that, `osd_memory_base` can drop and the
  caches get the difference.

## 15. Memory outside the caches: what to cut next

**Summary.** With the shard fix of §13.4 the caches fill their budget, so
whether a small `osd_memory_target` holds now depends on the memory outside
them. On four OSDs on c28's four disks, at a 2 GiB target, three consumers
stand out:

| Consumer | What is wrong | Size |
|---|---|---|
| RocksDB memtables | bounded only by the WAL size cap | up to 470 MiB per OSD, 720 MiB on an HDD OSD |
| Recovery reads | stay in the data cache although nothing reads them again | +160 to +290 MiB per source OSD |
| pg log | costs more than its mempool reports | 40–70 % more |

§15.7 ranks the fixes.

### 15.1 The findings in one view

This graph shows where an OSD's memory goes and which part each finding is
about.

```mermaid
graph TD
    T["osd_memory_target = 2 GiB"] --> C["the four caches<br/>sized by the tuner, ceiling 973 MiB"]
    T --> O["everything outside the caches<br/>not sized by the target"]
    C --> R["#2 recovery reads<br/>cached once, never read again"]
    O --> M["#1 RocksDB memtables<br/>bounded by the WAL cap and merge counts"]
    O --> L["#3 pg log<br/>bounded by entry counts, not bytes"]
    O --> F["tcmalloc free lists<br/>freed, still mapped"]
```

Take away: #1 and #3 grow where the tuner cannot reach; #2 sits inside the
cache budget but spends it on data nobody wants.

| # | Consumer | Measured per OSD, 2 GiB target | Why | Fix | Cost |
|---|---|---|---|---|---|
| 1 | RocksDB memtables | peak 456–469 MiB (SSD-class), 719 MiB (HDD mode) | full memtables wait for a merge count of 6 (`O`) or 32 (`P`, `L`); only the WAL cap forces them out | lower the merge counts (2 held the peak to 83–114 MiB), or tie the WAL cap to the target | about 2× the bytes flushed to SST |
| 2 | Recovery reads | +157 to +294 MiB of once-read data in each source OSD's data cache | push reads never set DONTNEED | set `cache_dont_need` in background recovery; DONTNEED on EC recovery reads | none found |
| 3 | PG log | 782–789 B per entry, 175–181 B per dup: 42 % and 70 % above the mempool | strings, tree nodes and hash indexes sit outside the mempool; freed memory stays on tcmalloc's free lists | count them; move rarely used fields out of the entry; a dup budget per OSD | code change |

### 15.2 How it was measured

The test is a 4-OSD vstart cluster on the c28 VM (8 vCPUs, 32 GiB), one OSD
per disk, driven by fio through the kernel RBD client.
[`memopt.sh`]({{ site.baseurl }}/code/ceph/memopt.sh) does every step; each
experiment below is one of its subcommands.

This graph shows the test setup.

```mermaid
graph TD
    F["fio: 4K random writes or reads"] --> K["/dev/rbd0<br/>krbd, 3 GiB image"]
    K --> P["pool rbd<br/>256 PGs, 2 copies"]
    P --> O0["osd.0 on vdb"]
    P --> O1["osd.1 on nvme0n1"]
    P --> O2["osd.2 on sda"]
    P --> O3["osd.3 on sdb<br/>rotational: BlueStore HDD mode"]
    S["snapshots per OSD:<br/>perf dump, dump_mempools,<br/>heap stats, RSS"] -.-> O0
    S -.-> O3
```

Take away: four OSDs, one per disk; osd.3 runs with BlueStore's HDD
settings because sdb reports itself as rotational.

The disks, measured with fio on the raw devices before the cluster was
created:

| OSD | Disk | Kind in the VM | Size | 4K random writes, queue depth 32 | 1 MiB sequential writes |
|---|---|---|---|---|---|
| osd.0 | vdb | virtio | 8 GiB | 21800/s | 314 MB/s |
| osd.1 | nvme0n1 | QEMU NVMe | 8 GiB | 10500/s | 419 MB/s |
| osd.2 | sda | QEMU SCSI | 12 GiB | 23800/s | 245 MB/s |
| osd.3 | sdb | QEMU SCSI, rotational | 11 GiB | 822/s | 54 MB/s |

The build is `21.3.0-2873-g3410de9c419`: `main` at d78578929f9 plus 15 local
commits.

- **Two of them matter here:** the shard-limit fix of PR #73018, and a port
  of [PR #72964](https://github.com/ceph/ceph/pull/72964), which lowers three limits by `osd_memory_target / 4 GiB` and the
  WAL cap by the square root of that ratio.
- **The others** are an opt-in page-cache read option (off here) and work in
  progress on BlueStore's aio completion path.

At 2 GiB the OSD log shows what #72964 gives:

| Limit | Default (4 GiB) | At 2 GiB |
|---|---|---|
| `osd_client_message_size_cap` | 500 MiB | 250 MiB |
| `osd_target_pg_log_entries_per_osd` | 300000 | 150000 |
| `osd_pg_log_dups_tracked` | 3000 | 1500 |
| `max_total_wal_size` (in `bluestore_rocksdb_options`) | 1 GiB | 724 MiB |

Everything else is at its default. Scrubs are off so that they do not mix
into the numbers. Each OSD runs in its own cgroup with a 3 GiB limit, which
guards the host and was never reached.

What one sample records, per OSD: `perf dump`, `dump_mempools`,
`heap stats` (tcmalloc), RSS and the cgroup peak. Two derived numbers carry
the results:

- **Outside the caches** = `mapped` − (data cache + onode cache + RocksDB
  block caches). §14 called this "everything else". It includes tcmalloc's
  free lists.
- **Memtables** ≈ outside the caches during the run − outside the caches
  right after `ceph daemon osd.N compact`, which flushes every memtable.
  This is an estimate: it assumes nothing else changes while the compaction
  runs.

To reproduce it:

1. Build Ceph for vstart from `main` with PR #73018 and PR #72964 applied
   (or plain `main`: §15.9 has those numbers),
   on a host with four unused disks, and copy `memopt.sh` there. `B`,
   `VS`, `RES` and `DEVS` at the top of the script name the build, the
   cluster directory, the results directory and the disks.
2. `memopt.sh up`. This clears old BlueStore labels on the disks, reports
   their write cache as write-through (see below), turns on
   `bdev_enable_discard` (§15.9 shows what that costs), creates the cluster
   without cephx (the kernel client rejects this build's 32-byte keys),
   creates the pool and the image, maps it with krbd and fills it.
3. Memtables: `memopt.sh memtable 1800`, then
   `memopt.sh memtable 1200 wal256 max_total_wal_size=268435456`,
   `memopt.sh memtable 1200 wal128 max_total_wal_size=134217728` and
   `memopt.sh memtable 1200 wbm256 db_write_buffer_size=268435456`.
   Each restarts the OSDs with the given RocksDB options, runs 4K random
   writes, samples every 60 s, then compacts. The merge-count arm and its
   control need new clusters; §15.3.6 lists their steps.
4. Pg log: `memopt.sh pglog`.
5. Recovery: `memopt.sh recovery cache`, then `memopt.sh recovery nocache`.
6. tcmalloc: `memopt.sh tcmalloc 32`, then `memopt.sh tcmalloc 128`.
7. Read the results in `$RES/<experiment>/`. `memopt.sh show <dir> [<dir0>]`
   prints one line per OSD; `memopt.sh flushes <dir>` lists the RocksDB
   flushes of a memtable run by column family.
8. `memopt.sh down`.

Three things about the setup matter for the results:

- c28's virtual disks pass every cache flush on to slow host storage: sdb
  manages 68 4K writes per second with a flush after each. `up` therefore
  sets `/sys/block/<disk>/queue/write_cache` to `write through`. The guest
  kernel then sends no flushes, as with a datacenter SSD that has
  power-loss protection.
- sdb is slow even without flushes: during the write tests it was 97 %
  busy at about 535 writes/s, and osd.3's commit latency was about 250 ms.
  It caps the cluster at 700–780 4K writes/s, so memtables fill slowly
  and each write run lasts 20–30 minutes.
- The VM froze for 17 minutes during the first run of the uncached recovery
  arm. Two OSDs then aborted on their op-thread timeout, and the hot-set
  re-read was lost. Both recovery arms were run again; §15.4 uses the
  second pair.

### 15.3 Finding 1: RocksDB memtables

#### 15.3.1 How a write reaches RocksDB's memory

How a write reaches a memtable, and how it leaves:

1. BlueStore commits each transaction as one RocksDB write batch ([`RocksDBStore::submit_common()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L1607)).
2. RocksDB appends the batch to its write-ahead log (WAL), a file on disk
   that makes the write durable.
3. Then it inserts each key into a *memtable*, an in-memory sorted table, one
   per column family. A memtable is never edited in place: a key written ten
   times is in it ten times.
4. A *flush* writes a memtable out as an SST file, the sorted on-disk format,
   and keeps only the newest version of each key (plus delete markers).

Until the flush, every version takes memory.

BlueStore spreads its keys over column families by key prefix
([prefixes](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L134),
[`bluestore_rocksdb_cfs`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5407)).
These are the ones that matter here:

| Column family | Holds | A 4K RBD write adds | Memtables merged per flush |
|---|---|---|---|
| `O` (3 shards) | onodes: object metadata and extent maps | a new copy of the object's onode | 6 |
| `P` | the omap of each PG's meta object: pg log entries, dups, PG info | a log entry and new PG info; trimming deletes old entries and adds dups | 32 |
| `L` | deferred writes: small writes staged in RocksDB before BlueStore copies them to the data disk | on an HDD OSD: the 4K of data | 32 |
| `m` (3), `p` (3), `default` | object omap, statistics and the rest | little or nothing | 6 |

The defaults in
[`bluestore_rocksdb_options`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5370)
are 16 MiB per memtable (`write_buffer_size`), up to 64 per column family
(`max_write_buffer_number`), 6 merged per flush
(`min_write_buffer_number_to_merge`, 32 for `L` and `P`) and a WAL cap
(`max_total_wal_size`) of 1 GiB.

#### 15.3.2 When RocksDB frees a memtable

This state diagram shows the life of one memtable in RocksDB 7.9.2, the
version in v21.3.0 (the lab build ran 7.10.2, same code), and the three ways
out of memory that apply to Ceph.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Active: first write to the column family
    Active --> Immutable: reaches write_buffer_size (16 MiB)
    Immutable --> Immutable: waits while the count is below min_write_buffer_number_to_merge
    Immutable --> Flushing: count reached ("Write Buffer Full")
    Active --> Flushing: WAL total above max_total_wal_size ("WAL Full")
    Immutable --> Flushing: WAL total above max_total_wal_size ("WAL Full")
    Active --> Flushing: manual compaction
    Flushing --> [*]: SST written, memory freed
```

Take away: no exit looks at time or at the OSD's memory, so a memtable
stays until its column family has enough of them, the WAL is full, or
someone compacts.

The two automatic exits, from the code:

- **Write Buffer Full.** A column family flushes once it has
  `min_write_buffer_number_to_merge` immutable memtables
  ([`MemTableList::IsFlushPending()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/memtable_list.cc#L370)).
  For `O` that is 6 × 16 MiB; for `P` and `L` it is 32 × 16 = 512 MiB.
- **WAL Full.** A WAL file can only be deleted when every column family has
  flushed the keys it holds. When the live WAL files pass
  `max_total_wal_size`, RocksDB flushes every column family that still has
  keys in the oldest one
  ([`PreprocessWrite()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/db_impl/db_impl_write.cc#L1147),
  [`SwitchWAL()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/db_impl/db_impl_write.cc#L1559)).

Every key in a memtable is also in a live WAL file, so the WAL cap bounds
the memtables' content. For `P`, which needs 512 MiB before it flushes on
its own, the WAL cap is the bound that acts. Nothing flushes a memtable
because time passed: after the writes stop, the memtables stay in memory.

#### 15.3.3 What was measured

`memopt.sh memtable` runs 4K random writes (4 jobs × queue depth 32),
samples every minute and compacts at the end. The memory outside the caches
minus its value after the compaction gives the memtables. This estimate
reads low in the first minutes, while the pg log is still growing toward its
limit; the maxima below all come later.

Each arm changes one RocksDB option through `bluestore_rocksdb_options_annex`:

| Arm | Option | Run | 4K write IOPS | Memtables, SSD OSDs: mean / max | osd.3: mean / max | Flushed to SST, bytes per transaction: SSD OSDs / osd.3 | All SST writes, same unit |
|---|---|---|---|---|---|---|---|
| default | WAL cap 724 MiB | 30 min | 699 | 220–229 / 456–469 MiB | 365 / 719 MiB | 45–78 / 117 | 69–122 / 186 |
| wal256 | `max_total_wal_size=268435456` | 20 min | 746 | 141–146 / 268–294 MiB | 143 / 287 MiB | 87–147 / 197 | 158–278 / 570 |
| wal128 | `max_total_wal_size=134217728` | 20 min | 780 | 62–79 / 135–148 MiB | 66 / 135 MiB | 153–197 / 282 | 323–457 / 1040 |
| wbm256 | `db_write_buffer_size=268435456` | 20 min | 730 | 265–290 / 449–482 MiB | 411 / 800 MiB | 9–66 / 108 | 9–100 / 211 |

A *transaction* is one BlueStore commit (`txc_count`): one client write on
the primary or one replicated write on a replica. "Flushed to SST" counts
the SST files the flushes wrote; "all SST writes" adds the compactions that
merge them later (BlueFS `bytes_written_sst`).

What the table says:

- **The WAL cap sets the memtables.** 724 → 256 → 128 MiB of WAL gave
  peaks of about 460 → 290 → 145 MiB on the SSD OSDs. A RAM-disk run of the
  same arms at 18000 IOPS gave the same peaks (460–520, 280–290, 120–140 MiB):
  the bound does not depend on the disk's speed, only the time to reach it
  does.
- **The cost is SST writes.** With a smaller cap a memtable has less time
  to absorb rewrites before its flush, so more versions survive. Flushes
  wrote 1.7–2.0× the bytes per transaction at 256 MiB and 2.4–3.5× at
  128 MiB; compaction multiplies that, to 2.3–3.1× and 3.7–5.6× of all SST
  writes. Against what each transaction already writes (4 KiB of data and
  3.5–6.2 KiB of WAL), 128 MiB adds 3–4 % to an SSD OSD's device writes and
  8 % to the HDD OSD's.
- **Throughput did not drop.** IOPS went 699 → 746 → 780, within the noise
  of these disks.
- **Latency is open.** Write latency here is set by sdb: p50 152–169 ms,
  p99 0.7–0.8 s and p99.9 4–8 s in all arms, without a trend. PR #72964
  scales the WAL by the square root of the target because, in its code
  comment, a WAL at a quarter of its size cost 25 % at p99.9. This setup
  cannot confirm or rule that out.

#### 15.3.4 Where the peak comes from

Every flush leaves a line in the OSD log: the column family, how many
memtables it merged, their memory and data size, the reason, and the SST
file it wrote. `memopt.sh flushes` sums them per column family. For the
30-minute default run:

| OSD | Column family | Flushes | Memtables per flush | Data in | Kept in the SST | Reason |
|---|---|---|---|---|---|---|
| osd.0 | `O` (3 shards) | 7 | 6 | 648 MiB | 1.1 % | Write Buffer Full |
| osd.0 | `P` | 1 | 15 | 213 MiB | 29 % | WAL Full |
| osd.3 | `L` | 5 | 32 | 2489 MiB | 0.2 % | Write Buffer Full 3, WAL Full 2 |
| osd.3 | `O` (3 shards) | 15 | 3–4 | 725 MiB | 1.7 % | WAL Full |
| osd.3 | `P` | 5 | 5–7 | 410 MiB | 58 % | WAL Full |

"Kept" is the raw key and value bytes the flush wrote out, as a share of the
raw bytes that came in. The other column families flushed only empty or
near-empty memtables. Each flush freed 1.01–1.10 times its data in memory.

The flush times explain the sawtooth of the memory:

- **SSD-class OSD (osd.0).** The three `O` shards fill at the same rate and
  flush within two minutes of each other, 6 memtables (94 MiB) each, every
  9–10 minutes. `P` flushed once, at minute 20, when the WAL passed its cap;
  it held 15 memtables (235 MiB) by then. `P` (up to 235 MiB) sits on top
  of `O` (up to 3 × 110 MiB); they flush at different times, and the
  measured peak was 456–469 MiB.
- **HDD-mode OSD (osd.3).** `L` reaches its 32 memtables (504 MiB) every
  5.2 minutes and flushes; the WAL cap then flushes `O` and `P` within
  12 seconds. Just before that, `L` holds 504 MiB, `O` about 150 MiB and
  `P` up to 100 MiB; the measured peak was 719 MiB.

What the kept column says:

- **`O` is almost all dead data.** Each write rewrites the object's onode;
  the memtable keeps every copy, and the flush keeps one. Of 648 MiB,
  7 MiB reached disk.
- **`P` keeps more.** Pg log entries live longer than one flush interval,
  and trimming writes delete markers, which the flush must keep.
- **`L` is the HDD case.** BlueStore deletes a deferred write's data from
  RocksDB once it has copied it to the data disk, so 99.8 % of `L` dies in
  the memtables. Until the flush it all sits in memory: 2.5 GiB went
  through `L` on osd.3 in 30 minutes.

#### 15.3.5 Why a WriteBufferManager does not help

A WriteBufferManager is RocksDB's memory budget for memtables
(`db_write_buffer_size`). It looks like the natural way to tie memtables to
the target, but it does not work with Ceph's column-family settings. This
flowchart shows the test RocksDB 7.9.2 runs before each write
([`WriteBufferManager::ShouldFlush()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/include/rocksdb/write_buffer_manager.h#L94)).

```mermaid
flowchart TD
    A["a write batch arrives"] --> B{"active memtables<br/>above 7/8 of the budget?"}
    B -->|yes| F["flush one column family: the one whose<br/>active memtable is oldest, with no flush pending or running"]
    B -->|no| C{"all memtables at or above the budget,<br/>and active ones at least half of it?"}
    C -->|yes| F
    C -->|no| N["no flush"]
```

Take away: both triggers need the *active* memtables to be large; full
memtables waiting for their merge count do not count as active.
When a trigger fires, RocksDB flushes one column family: the one whose
active memtable is the oldest, skipping families with a flush pending or
running and families whose active memtable is empty
([`HandleWriteBufferManagerFlush()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/db_impl/db_impl_write.cc#L1661)).

A memtable leaves the "active" count as soon as it is full and becomes
immutable ([`MemTable::MarkImmutable()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/memtable.h#L442)).

- In the flush log of §15.3.4 only `O`'s three shards and `P` carry real
  data, plus `L` on an HDD OSD. So the active memtables hold about
  4 × 16 = 64 MiB at most (80 MiB on an HDD OSD).
- With a 256 MiB budget the triggers need 224 MiB, or 128 MiB, of active
  memtables. Neither can happen.
- Meanwhile the immutable memtables, up to 32 in `P` and in `L`, hold
  hundreds of MiB.

The wbm256 arm of §15.3.3 tests it. The OSD log confirms the budget
(`Options.db_write_buffer_size: 268435456`), and the memtables still reached
449–482 MiB on the SSD OSDs and 800 MiB on osd.3, as without it. Of the 32
flushes on the four OSDs in that run, none had the reason "Write Buffer
Manager"; all were "WAL Full" or "Write Buffer Full".

A budget would work only with lower merge counts, so that full memtables
flush instead of waiting. §15.3.6 tests that.

#### 15.3.6 Bounding the memtables by merge count instead

The other way to bound memtables is to flush full ones sooner: lower
`min_write_buffer_number_to_merge`.

- For `L` and `P` that value is part of the column-family definition, which
  BlueStore writes to the `sharding/def` file beside the database at mkfs and
  reads back when it opens the database ([`RocksDBStore::verify_sharding()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L1034)).
- Changing `bluestore_rocksdb_cfs` later does nothing to an existing OSD;
  `ceph-bluestore-tool reshard` rewrites the definition.

The tool in this build tree was older than its libraries and crashed, so the
arm builds a new cluster instead:

1. `memopt.sh down`
2. `CFS="m(3) p(3,0-12) O(3,0-13)=block_cache={type=binned_lru} L=min_write_buffer_number_to_merge=2 P=min_write_buffer_number_to_merge=2" memopt.sh up`
3. `memopt.sh memtable 1200 merge2 min_write_buffer_number_to_merge=2`
   (the annex sets 2 for `O`, `m`, `p` and `default`)
4. As a control, the same three steps with the default definition:
   `memopt.sh down`, `memopt.sh up`, `memopt.sh memtable 1200 fresh`.

The OSD log shows 2 for all 12 column families. A new cluster starts with an
empty pg log, which grows during the run, so the memtable numbers below
subtract that growth (at the 785 bytes per entry of §15.5).

| Arm | 4K write IOPS | Memtables peak, SSD OSDs / osd.3 | Flushed to SST, bytes per transaction: SSD OSDs / osd.3 | Memtables per flush |
|---|---|---|---|---|
| control: default definition | 341 | 362–378 / 768 MiB, still growing at 20 min | 0–16 / 55: few flushes yet | 6 (`O`), 32 (`L`) |
| merge2 | 315 | 83–96 / 114 MiB | 95–134 / 253 | 2 |

What this says:

- **Merge count 2 bounds the memtables lower than any WAL cap tried.** Each
  column family flushes at 2 full memtables (32 MiB), so the peak stayed at
  83–114 MiB, below the 135–148 MiB of a 128 MiB WAL cap. The control,
  same day and same steps, grew to 362–378 MiB (768 MiB on osd.3) and was
  still growing.
- **It flushes about as much as a 256 MiB cap.** Its flushes wrote
  95–134 bytes per transaction on the SSD OSDs and 253 on osd.3,
  against 45–78 and 117 for the 30-minute default run (§15.3.3), 87–147 and
  197 at a 256 MiB cap, and 153–197 and 282 at 128 MiB. The control had
  flushed too little in 20 minutes to compare with directly. Neither new
  database had compacted much yet, so their "all SST writes" are not
  comparable either.
- **Throughput did not move.** 315 against 341 IOPS for the control. Both
  are half of the morning's arms because the host's disks were slower in
  the afternoon: the fill of the first cluster ran at 35 MB/s, those of
  the two new ones at 16 and 19 MB/s.
- **It helps HDD OSDs most.** `L` dropped from 32 memtables (504 MiB) per
  flush to 2. Its data is still mostly dead by the flush: 3.3 % reached an
  SST, against 0.2 % at 32.

The catch is deployment: a new default for `bluestore_rocksdb_cfs` reaches
only new OSDs; existing ones need `ceph-bluestore-tool reshard`.

### 15.4 Finding 2: recovery reads fill the data cache

*Recovery* brings a PG copy that missed writes up to date; *backfill*
copies a whole PG to an OSD that did not have it. On a replicated pool the
primary reads each object and *pushes* it to the target OSD. Each object is
read once, so caching it on the primary only pushes hot data out of the data
cache.

This sequence diagram shows how a background push reads the object on the
primary.

```mermaid
sequenceDiagram
    participant PG as PrimaryLogPG
    participant RB as ReplicatedBackend
    participant BS as BlueStore
    participant DC as data cache
    PG->>RB: open_recovery_op(): cache_dont_need = false
    PG->>RB: start_pushes(object)
    RB->>RB: build_push_op(cache_dont_need = false)
    RB->>BS: readv(object, flags = 0)
    BS->>BS: _do_readv(): buffered, since bluestore_default_buffered_read<br/>is true and no DONTNEED flag is set
    BS->>DC: keep the read data as buffers
    RB-->>PG: PushOp, sent to the target OSD
```

Take away: the flag that would keep recovery reads out of the cache exists,
but nothing sets it, so every push read is a cached read.

The code path, in order:

1. [`recover_replicas()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.cc#L13984)
   and [`recover_backfill()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.cc#L14152)
   open a `RecoveryHandle`, whose constructor sets `cache_dont_need` to
   false ([`PGBackend.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGBackend.h#L353)).
   Neither sets it.
2. [`start_pushes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L2611)
   passes the flag on when the object goes to one peer (L2636).
3. [`build_push_op()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L2238)
   reads with `CEPH_OSD_OP_FLAG_FADVISE_DONTNEED` only if the flag is set
   (L2364).
4. [`BlueStore::_do_readv()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L13562)
   caches a read when
   [`bluestore_default_buffered_read`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5655)
   is true (the default) and the read carries neither DONTNEED nor NOCACHE
   (L13584).

The other paths differ:

- **Pulls.** When the primary itself is missing an object, it pulls it from
  a replica. The replica builds its reply in
  [`handle_pull()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L2502)
  with `build_push_op()`'s default, `cache_dont_need = true`, so that read is
  not cached.
- **Erasure-coded pools.** A recovery read is a `read_request_t` built in
  [`ECCommon.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ECCommon.cc#L1571)
  without flags; `flags` defaults to 0
  ([`ECCommon.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ECCommon.h#L120)).
  Each shard OSD reads with those flags in
  [`handle_sub_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ECBackend.cc#L517),
  so EC recovery reads are cached too.

The history of the flag:

| When | Commit | What it did |
|---|---|---|
| 2015 | fabd6357e42, "ReplicatedPG: Don't cache recovery and scrub data" | Added the flag. Set it to false where a client op waits for the object, since the client reads it next. The background paths were left at the constructor's default, which is also false. |
| 2016 | 3a28d01c4ba, a cleanup | Removed one of the explicit assignments as redundant. |

Since then no push read has used DONTNEED; only the pull reply does.

`memopt.sh recovery` measures the effect:

1. Read a 1 GiB hot set twice, so it is in the data caches, and read it at
   random for 60 s.
2. Mark osd.0 out, wait until the cluster is clean, mark it in, wait again.
   osd.1–3 read and push osd.0's objects, then osd.0 gets them back.
3. Read the hot set at random for 60 s again and count the misses.

The `nocache` arm sets `bluestore_default_buffered_read` to false for step 2
only. No client I/O runs during step 2, so this changes only how recovery
reads are cached: what DONTNEED on them would do.

On the three source OSDs (osd.1–3), from the second of two runs:

| | Stock | Recovery reads not cached |
|---|---|---|
| Data cache before recovery | 280–311 MiB | 228–292 MiB |
| Data cache after recovery | 464–574 MiB (+157 to +294) | 253–288 MiB (−4 to +25) |
| RSS after recovery | 672–818 MiB | 451–519 MiB |
| Hot-set misses in the next 60 s | 59–170 MiB | 0–55 MiB |
| Hot-set hit ratio | 96.5–98.5 % | 99.3–100 % |

The first stock run gave the same picture: +191 to +251 MiB of data cache
and 67–164 MiB of misses. osd.0 itself loses its cache in both arms, because
its PGs leave while it is out.

Two things follow:

- **Recovery fills the cache with data nobody reads again.** Each source OSD
  kept 160–290 MiB of recovered objects, 16–30 % of the 973 MiB that all
  four caches may hold at 2 GiB.
- **It pushes hot data out.** The hot set took 59–170 MiB of misses after a
  stock recovery against 0–55 MiB without the cached recovery reads. The
  two arms differ only in how recovery reads are cached.

The fix for replicated pools is one line in each background path:

```cpp
// PrimaryLogPG::recover_replicas() and PrimaryLogPG::recover_backfill()
PGBackend::RecoveryHandle *h = pgbackend->open_recovery_op();
h->cache_dont_need = true;   // read once to push: keep it out of the data cache
```

`start_pushes()` already keeps caching an object that goes to more than one
peer, since it is read once per peer. Recovery that a waiting client op
triggers (the paths of fabd6357e42) keeps the default. For EC, the recovery
`read_request_t` needs to carry `CEPH_OSD_OP_FLAG_FADVISE_DONTNEED`.

### 15.5 Finding 3: the pg log costs more than its mempool says

Every write adds one entry to its PG's log: the object, the version, the
client request id and what changed. The log lets a returning OSD catch up by
replaying entries instead of copying the whole PG. When the log is trimmed,
an old entry becomes a *dup*: just the request id, version and return code,
kept so that a resent client request is recognised and not applied twice.

How many of each an OSD keeps:

- Entries per PG = `osd_target_pg_log_entries_per_osd` / PGs on the OSD,
  clamped to `osd_min_pg_log_entries`…`osd_max_pg_log_entries` (250…10000)
  ([`get_target_pg_log_entries()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/OSD.cc#L9750)).
  Here 106–153 PGs per OSD, so about 1000–1400 entries per PG.
- Dups: a trimmed entry becomes a dup if it is among the PG's last
  `osd_pg_log_dups_tracked` versions, and the dup list is cut back to
  `osd_pg_log_dups_tracked` entries
  ([`IndexedLog::trim()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.cc#L56)).
  Older dups are not dropped by age, so a written PG holds the full count
  (1500 here, 3000 by default) however long its log is. The limit is per
  PG: an OSD with more PGs keeps more dups. On a primary the projected log
  holds a second list of up to the same count (below).

This diagram shows what one PG's log holds in memory and which parts the
`osd_pglog` mempool counts.

```mermaid
erDiagram
    PrimaryLogPG ||--|| IndexedLog : "projected_log: a second IndexedLog on the primary, with its own dups"
    IndexedLog ||--o{ pg_log_entry_t : "log: mempool list"
    IndexedLog ||--o{ pg_log_dup_t : "dups: mempool list"
    IndexedLog ||--o{ hash_index_node : "4 indexes: std::unordered_map (one multimap), not counted"
    pg_log_entry_t ||--|| object_name : "soid: std::string, heap when over 15 chars"
    pg_log_entry_t ||--o{ clean_regions_node : "interval_set: std::map nodes, not counted"
    pg_log_entry_t {
        bytes struct "536"
        bytes list_node "16"
    }
    pg_log_dup_t {
        bytes struct "88"
        bytes list_node "16"
    }
```

Take away: the mempool sees the list nodes; the strings, the
`clean_regions` tree nodes and the hash indexes are plain heap allocations
it does not see.

The parts, from the code and from `gdb` on the test build:

- The lists `log` and `dups` use the `osd_pglog` mempool allocator
  ([`pg_log_t`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L4733)).
  A `pg_log_entry_t` is 536 bytes, a `pg_log_dup_t` 88; a list node adds 16.
- The object name is a `std::string` inside `hobject_t`. An RBD data object
  name (`rbd_data.<image id>.<16 hex digits>`) is longer than the 15
  characters a string keeps inline, so it is a separate heap allocation.
- `clean_regions` is an `interval_set` on a `std::map`
  ([`ObjectCleanRegions`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L4318)):
  each interval is a tree node on the heap. One write in the middle of an
  object leaves two clean intervals, so two nodes.
- The PG keeps four hash indexes into the log: by object, by request id, by
  extra request id and for dups
  ([`PGLog.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.h#L172)).
  They are `std::unordered_map`s (`extra_caller_ops` a multimap), each built
  the first time something
  looks it up. The primary looks up every client write's request id to
  catch resent ops
  ([`get_request()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.h#L404)),
  which builds the request-id, extra-request-id and dup indexes.

About 250 of the 536 bytes of an entry are fields a plain write to a
replicated pool leaves empty
([`pg_log_entry_t`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L4525)):

| Field | Bytes | Used for |
|---|---|---|
| `mod_desc` | 40 | rollback information, EC pools |
| `snaps` | 32 | clone entries only |
| `extra_reqids` | 40 | ops that carry more than one client request |
| `extra_reqid_return_codes` | 64 | the same |
| `reverting_to` | 16 | `LOST_REVERT` entries |
| `op_returns` | 24 | ops sent with `CEPH_OSD_FLAG_RETURNVEC` (per-op return values) |
| `written_shards` | 32 | EC partial writes |
| total | 248 | |

`memopt.sh pglog` measures the real cost by removing the log in two steps
and charging the heap that comes back to what was removed:

1. Flush the memtables, take snapshot `a`.
2. Set `osd_pg_log_dups_tracked` to 10, write for 30 s, flush, take `b`.
   The dups go.
3. Set `osd_target_pg_log_entries_per_osd` to 2000 and
   `osd_min_pg_log_entries` to 10, write for 30 s, flush, take `c`. The
   entries go.
4. The `osd_pglog` mempool reports items and bytes. With a node of 552 bytes
   per entry and 104 per dup, the two numbers say how many entries and dups
   each step removed. The drop in tcmalloc's in-use bytes, minus the change
   in the caches and the other mempools, is the real heap freed. Two steps
   give two equations for two unknowns: the real bytes per entry and per
   dup.

The entry counts this gives match the PGs' `log_size` statistics exactly.

| OSD | PGs | Entries at `a` | Per entry: mempool / real | Per dup: mempool / real |
|---|---|---|---|---|
| osd.0 | 108 | 127725 | 552 / 782 B | 104 / 179 B |
| osd.1 | 106 | 126654 | 552 / 789 B | 104 / 175 B |
| osd.2 | 153 | 163847 | 552 / 782 B | 104 / 178 B |
| osd.3 | 147 | 154820 | 552 / 787 B | 104 / 181 B |

An entry costs 42 % more than the mempool reports, a dup 70 % more. The
RAM-disk run gave the same 783–788 bytes per entry.

What the pg log costs per OSD at the default target (4 GiB), estimated from
these per-item costs. Entries are 300000 per OSD; a PG makes dups only when
its share of entries is below `osd_pg_log_dups_tracked` (3000):

| PGs per OSD | Entries per PG | Dups | Mempool says | Real |
|---|---|---|---|---|
| 100 | 3000 | none | 158 MiB | 225 MiB |
| 128 | 2343 | 384000 | 196 MiB | 290 MiB |
| 200 | 1500 | 600000 | 217 MiB | 326 MiB |
| 300 | 1000 | 900000 | 247 MiB | 377 MiB |

The pg log also behaves as a high-water mark. Trimming the whole log freed
126–171 MiB of in-use heap, but `mapped` fell only 30–50 MiB; tcmalloc's
central free list grew by 95–119 MiB.

This flowchart shows why freed pg log memory stays mapped.

```mermaid
flowchart TD
    A["trim frees an entry,<br/>its name string and its tree nodes"] --> B["tcmalloc puts each object<br/>on the free list of its size"]
    B --> C{"is every object on that<br/>page run free now?"}
    C -->|yes| D["page run to the page heap;<br/>the tuner's release returns it to the OS"]
    C -->|no| E["stays on the central free list:<br/>mapped, but not in use"]
```

Take away: the entries were allocated one by one during the writes, between
other objects, so most page runs still hold something live and the freed
bytes stay mapped.

The tuner calls `ceph_heap_release_free_memory()` every round
([`tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L125)),
but that only returns free page runs. The OSD reuses free-list memory for
new objects of the same size, so it is not lost; it just does not go back
to the OS, and the peak pg log stays in `mapped`.

The mempool counts more dups than the PGs report: by its item count osd.0
held about 220000 at `a`, while the `log_dups_size` statistics of its 100
written PGs add up to 150000. The rest is a second copy on the primary.

This sequence diagram shows where it comes from.

```mermaid
sequenceDiagram
    participant C as client write
    participant PL as projected_log (primary only)
    participant L as pg log
    C->>PL: issue_repop(): add(entry)
    Note over C: the write commits
    C->>PL: log_operation(): trim(entry.version)
    Note over PL: IndexedLog::trim(): the trimmed entry becomes a dup,<br/>the list is cut back at osd_pg_log_dups_tracked
    C->>L: log_operation(): append_log(entry, trim_to)
```

Take away: the primary's projected log is trimmed by the same function as
the pg log, so it keeps its own dup list, up to `osd_pg_log_dups_tracked`
per primary PG, until the PG's next peering interval or the OSD stops being
primary.

The pieces:

- `projected_log` is an `IndexedLog` in every PG
  ([`PG.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PG.h#L1335)).
  The primary uses it to recognise a resent request whose entry has not
  committed yet: each client write adds its entry
  ([`issue_repop()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.cc#L11721)),
  and [`check_in_progress_op()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PG.cc#L791)
  looks there first, then in the pg log.
- When the write commits,
  [`log_operation()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.h#L537)
  trims `projected_log` to that version with
  [`IndexedLog::trim()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.cc#L56),
  the same function the pg log uses: each trimmed entry becomes a dup (L84)
  and the list is only cut back at `osd_pg_log_dups_tracked` (L142). The
  window test, within `osd_pg_log_dups_tracked` versions of the head, always
  passes here, since the projected log holds only in-flight entries.
- The list is reset by
  [`clear_primary_state()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PG.cc#L357):
  at every new peering interval (`start_peering_interval()`, even when the
  PG stays primary), when the PG stops being primary, and at restart.
  Between interval changes a primary PG keeps it.
- Every request in it is also in the pg log, which `check_in_progress_op()`
  checks next, so the copy answers nothing the pg log would not.

The numbers fit:

- osd.0 was primary for 52 of its 108 PGs, 48 of them at the 1500 cap, so
  about 72000 extra dups; 150000 + 72000 is the 220000 counted.
- On `main` with the default 3000 (§15.9) the mempool's dups per PG climbed
  to 3600–4100 and fell by 1200–1500 at every OSD restart, when the projected
  logs start empty.
- A direct check there: after 15 minutes of writes on a new cluster each
  OSD's mempool held 77000–130000 more dups than the logs of its PG
  instances, within 0.5 % of Σ min(writes, 3000) over its primary PGs. With
  the flag below the difference is zero on every OSD.

The cost is up to `osd_pg_log_dups_tracked` × 178 bytes per primary PG,
0.5 MiB at 3000: 20–50 MiB per OSD at 43–100 primary PGs. The fix is a flag
on `IndexedLog::trim()`, so that the projected log drops trimmed entries
instead of keeping dups:

```cpp
// PrimaryLogPG::log_operation(): the trimmed entries go into the pg log
// below, which keeps their dups
projected_log.trim(cct, last->version, nullptr, nullptr, nullptr, /*keep_dups=*/false);
```

The projected log dates from 2016 (ccbc90dd736) and dups from 2017
(2c856473990); nothing kept the one out of the other.

### 15.6 What was ruled out

These were checked and are not worth a change:

| Suspect | Check | Result |
|---|---|---|
| tcmalloc's per-thread caches | `TCMALLOC_MAX_TOTAL_THREAD_CACHE_BYTES=134217728`, which the packages ([`etc/sysconfig/ceph`](https://github.com/ceph/ceph/blob/v21.3.0/etc/sysconfig/ceph#L7)) and cephadm set, against the library default; 8 jobs of 4K writes, then reads (`memopt.sh tcmalloc`) | at most 5–9 MiB per OSD with it, 5–14 MiB without: the OSD's 58–76 threads never fill even the default |
| BlueFS reads in the page cache | `file` in each OSD cgroup's `memory.stat` (`bluefs_buffered_io` is true by default) | 23–26 MiB per OSD |
| Object contexts holding onode buffers | code: onode attributes are decoded with `begin_deep()` ([`BlueStore.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4928)), so they are copies | nothing pinned |
| Pg log growth while PGs are degraded | code: with the `pglog_hardlimit` OSD map flag the log is trimmed to its target even when degraded ([`PeeringState.h`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PeeringState.h#L2025)) | bounded |


### 15.7 Next steps

This graph shows the order I suggest.

```mermaid
graph TD
    A["1. DONTNEED on background recovery reads<br/>two lines, plus a flag for EC"] --> D["4. lower osd_memory_base<br/>caches get what 1-3 free"]
    B["2. memtables tied to the target<br/>WAL cap, or merge counts"] --> D
    C["3. pg log: count what it costs,<br/>then shrink entries and dups"] --> D
```

Take away: 1 is ready now; 2 needs a latency test on fast disks; 3 is code
work; only after them can the fixed reserve shrink.

1. **Mark background recovery reads DONTNEED.** Set `cache_dont_need` in
   `recover_replicas()` and `recover_backfill()`, and pass
   `CEPH_OSD_OP_FLAG_FADVISE_DONTNEED` in the EC recovery `read_request_t`.
   Effect measured here: 160–290 MiB less cold data on each source OSD
   after a recovery, and 0–55 instead of 59–170 MiB of misses when the hot
   set is read again. No cost was found; pulls already read this way.
   The A/B with the patch itself is in §15.9; before posting it, the same
   on an EC pool.
2. **Tie the memtables to the target.** The measurements give two knobs:
   - `max_total_wal_size`: the memtable peak follows it (§15.3.3). Scaling
     it linearly with the target instead of by the square root, as #72964
     does, gives 512 MiB of WAL at 2 GiB. It costs SST writes, and the open
     question is write tail latency: measure p99.9 on NVMe at 256–512 MiB.
   - `min_write_buffer_number_to_merge`: at 2 for every column family the
     peak was 83–114 MiB, lower than any WAL cap tried, at about the flush
     cost of a 256 MiB cap (§15.3.6). It needs a reshard on existing OSDs,
     and a longer run that includes compaction.

   A WriteBufferManager is not a knob with Ceph's merge counts (§15.3.5).
   RocksDB also never flushes on time, so memtables stay at their peak
   after a write burst; an OSD could flush them once its writes go quiet.
   That is an idea, not measured here.
3. **Make the pg log's cost visible, then smaller.** In order:
   - Count the object-name strings, the `clean_regions` tree nodes and the
     four hash indexes in the `osd_pglog` mempool, so `dump_mempools`
     stops reporting 42–70 % less than the real cost.
   - Move the 248 bytes of rarely used fields (§15.5) out of
     `pg_log_entry_t` into an allocation made only when one is set, and
     keep up to two `clean_regions` intervals inline, which covers one
     write. By arithmetic, not measurement, that takes an entry from about
     785 to about 500 bytes.
   - Stop the projected log from keeping dups: one flag (§15.5, A/B in
     §15.9). Up to 0.5 MiB per primary PG, in effect at once, nothing to
     deploy.
   - Bound dups per OSD rather than per PG. Today 3000 per PG means 384000
     dups at 128 PGs and 900000 at 300 (§15.5).
4. **Then lower `osd_memory_base`.** After a compaction the memory outside
   the caches was 206–267 MiB per OSD here, including the pg log and the
   free lists. With 1–3 in place, §14.4's base of 256–384 MiB at a 2 GiB
   target becomes safe to test.

Not measured, and worth a look: BlueStore's write throttles
(`bluestore_throttle_bytes` 64 MiB plus `bluestore_throttle_deferred_bytes`
128 MiB) are not scaled by #72964.

### 15.8 Takeaways

- At a 2 GiB target the memtables are the largest thing outside the
  caches: 0.45–0.8 GiB after a write burst, bounded only by the WAL cap,
  and still there when the writes stop. The tuner can only answer by
  shrinking the caches.
- Two knobs bound them: the WAL cap (the peak is about 1.1 times a 128–256
  MiB cap) and the merge count (2 held the peak to 83–114 MiB, for less
  flushing than a 128 MiB cap). A WriteBufferManager does nothing with
  Ceph's merge counts.
- Recovery reads have been meant to skip the cache since 2015. Two lines
  finish the job and keep 160–290 MiB of each source OSD's cache for data
  that is read again.
- `dump_mempools` under-reports the pg log: budget 785 bytes per entry and
  178 per dup, not 552 and 104. Freed pg log memory stays mapped.
- The primary keeps a second, unused copy of up to `osd_pg_log_dups_tracked`
  dups per PG in its projected log: 0.5 MiB per primary PG, gone with one
  flag.
- `bdev_enable_discard` without `bdev_async_discard_threads` is a
  synchronous `BLKDISCARD` per transaction on the thread that finishes
  every transaction: at 1–3 ms per discard an OSD tops out at 370–500
  transactions/s. The default is off; if on, set the threads.
- HDD OSDs need their own look: deferred writes put up to 512 MiB of data
  that is already on its way to the disk into the `L` memtables.

### 15.9 The same on upstream `main`

The build above carries two open PRs. To see what in §15 depends on them,
every experiment was run again on plain `main` (dc7b747c37c, 2026-10-28) with
the same VM and script. Two things differ:

- **Defaults.** Without #72964 the defaults apply: a 1 GiB WAL cap, 300000
  log entries per OSD and 3000 dups per PG.
- **osd.3's disk.** It runs on vdc instead of sdb: virtio, rotational, so
  still BlueStore's HDD mode, but 9300 raw 4K writes/s against sdb's 822. So
  sdb no longer bounds the cluster; what does is in the write-rate note at
  the end.

`main` also lacks #73018, which only matters for the recovery arm, below.

**Memtables** (§15.3.3, §15.3.6). Mean / max in MiB for the SSD OSDs and for
osd.3; "flushed" is bytes per transaction written by the flushes.

| Arm | §15, WAL cap 724 MiB: IOPS, SSD OSDs, osd.3, flushed | `main`, WAL cap 1 GiB: IOPS, SSD OSDs, osd.3, flushed |
|---|---|---|
| default | 699; 220–229 / 456–469; 365 / 719; 45–78 / 117 | 630; 180–194 / 495–564; 353 / 893; 99–113 / 86 |
| wal256 | 746; 141–146 / 268–294; 143 / 287; 87–147 / 197 | 917; 107–135 / 263–289; 101 / 240; 274–471 / 599 |
| wal128 | 780; 62–79 / 135–148; 66 / 135; 153–197 / 282 | 942; 41–65 / 120–145; 43 / 136; 566–758 / 1429 |
| wbm256 | 730; 265–290 / 449–482; 411 / 800; 9–66 / 108 | 1135; 333–398 / 686–758; 446 / 868; 109–122 / 290 |
| merge2, new cluster | 315; peak 83–96; 114; 95–134 / 253 | 601; peak 83–108; 131; 180–196 / 174 |
| control, new cluster | 341; peak 362–378; 768, still growing at 20 min | 686; peak 533–610; 785 at 20 min |

The peaks of the two new clusters add the pg log's growth back, as in
§15.3.6.

What holds:

- The peak follows the WAL cap: about 0.5× at 1 GiB on the SSD OSDs, 1.1× at
  256 and 128 MiB.
- osd.3's `L` family takes it to 0.9× of the cap.
- The WriteBufferManager never fires (686–868 MiB against its 256 MiB).
- Merge count 2 holds the memtables under 135 MiB.

What differs:

- The 1 GiB cap costs 40–110 MiB more per SSD OSD and 170 MiB more on osd.3
  than the 724 MiB of #72964.
- At the same cap of 256 or 128 MiB the flushes wrote 3–5× more per
  transaction.

The one input to RocksDB that changed is the pg log: twice the entries and
dups in the `P` family, which keeps 29–58 % of what it flushes. I did not
take that apart.

Order matters at the 1 GiB cap. Four 20-minute passes on one cluster and
image:

| Pass | WAL cap | Peak (MiB) | IOPS |
|---|---|---|---|
| 1 | 1 GiB | 447–653 | 596 |
| 2 | 1 GiB | 584–736 | 1190 |
| 3 | 256 MiB | 270–279 | 1116 |
| 4 | 1 GiB | 707–888 | 1133 |

Peaks are corrected for the pg log as in §15.3.6.

- A 256 MiB cap holds whatever came before.
- At 1 GiB the peak depends on what the pass writes, and the `default` row
  above, a first pass, is its low end. Without the discards of the write-rate
  note below, a first pass at 1 GiB ran at 1226–1318 IOPS and peaked at
  500–634 / 732–786 MiB.

**Pg log** (§15.5).

- **Per-item cost.** 779–786 bytes per entry and 175–178 per dup on `main`,
  against 782–789 and 175–181.
- **Entries.** At the default target each OSD held 248000–317000 entries.
- **Dups on disk.** An offline dump of osd.0 after a 20-minute write run on a
  new cluster (`ceph-objectstore-tool --op log` on its 109 PGs) shows no PG
  above 3000 dups on disk, primary or replica. Primaries, whose logs sit at
  the 2770-entry target, hold a median of 400 dups; replicas of the OSDs with
  more PGs, and so shorter logs, hold a median of 1100.
- **Dups in memory.** By the mempool's count, the dups per PG instance
  climbed to 3600–4100 during the write arms and fell by 1200–1500 at every
  OSD restart: the primaries' projected logs of §15.5, which start empty.
- **The A/B of §15.5's flag**, 15 minutes of writes on a new cluster each.
  Stock: the mempool's dups exceeded the PG instances' logs by 77000–130000
  per OSD (13–22 MiB at 178 bytes), within 0.5 % of Σ min(writes, 3000) over
  the OSD's primaries. Patched: by zero on all four OSDs.

**Recovery** (§15.4). Without #73018 the data cache holds less, so the
1 GiB hot set never fit: 38–68 % hits before recovery against 96–98 % in
§15. The cache-side numbers are the same picture, and a third arm runs the
two-line patch of §15.4 itself instead of the config switch. Source OSDs
1–3:

| | Stock | Recovery reads not cached (config) | `cache_dont_need` patch |
|---|---|---|---|
| Data cache before recovery | 111–215 MiB | 107–232 MiB | 130–240 MiB |
| Data cache after recovery | 174–301 MiB (+63 to +86) | 107–226 MiB (−6 to 0) | 128–207 MiB (−33 to 0) |
| RSS after recovery | 325–579 MiB | 244–429 MiB | 259–379 MiB |
| Hot-set hit ratio, before → after | 55–68 % → 54–61 % | 54–68 % → 53–68 % | 38–64 % → 39–71 % |

The patch behaves as the config switch did: no recovered data stays in the
source caches, and the hot set is read as well after the recovery as
before.

**tcmalloc** (§15.6). The thread caches peaked at 6–10 MiB per OSD at the
library default and 9–16 MiB at 128 MiB, against 5–14 and 5–9 in §15.
Still nothing to gain.

**Write rate.** Every new cluster wrote its first pass after the fill at
596–686 IOPS; later passes over the same image ran at 917–1190, on both
builds far below the SSDs.

What it is not:

| Suspect | Why it is ruled out |
|---|---|
| mclock | osd.3's startup bench (5500–9150 IOPS) falls outside the 50–500 IOPS window for a rotational disk, so its capacity stays at the 315 fallback. But the balanced profile does not cap client ops, and a cluster with that capacity set to 5000 wrote its first pass at 650. |
| RocksDB | `kv_sync_lat` stayed at 1–5 ms. |

What it is: **synchronous discards on the kv_finalize thread**, which
finishes every transaction.

- On one OSD per run its batch latency (`kv_final_lat`) ran at 70–800 ms, and
  every transaction's `state_kv_commiting_lat` with it.
- `memopt.sh` sets `bdev_enable_discard = true` to keep the VM's thin disks
  small. With the default `bdev_async_discard_threads = 0`, [`_txc_release_alloc`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/os/bluestore/BlueStore.cc#L11523) → [`KernelDevice::try_discard`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/blk/kernel/KernelDevice.cc#L934)
  issues one synchronous `BLKDISCARD` per transaction from that thread (each
  4K overwrite frees the 4K it replaces).
- On c28's virtual disks a discard takes 1–2.7 ms, so the OSD with the
  slowest one tops out at 370–500 transactions/s.

| Disk | Discard time | Effect |
|---|---|---|
| sda | 2.7 ms on the first pass after a fill, 1.0 ms afterwards | 96 % busy at 357 txc/s, the cluster at 600 IOPS |
| nvme0n1 | 2 ms throughout | the limit once sda is cheap: 92 % busy at 484 txc/s, the cluster at 1100–1190 |

Why sda's discards get cheaper after the first pass I did not pursue.

On the §15 build the same discards cost 0.4–1.1 ms and sdb capped the cluster
first: osd.3's finalize batches of 290–720 ms there were
`deferred_try_submit` waiting on the disk.

The A/B, a new cluster and a first pass each:

| Setting | IOPS |
|---|---|
| discard off | 1226 |
| discard on with one async thread | 1318 |

Finalize batches took 0.1–0.5 ms on every OSD, and the thread kept up (646000
discards on osd.0 in 20 minutes, used space unchanged).

Take away: the upstream default is off. With it on, set the threads (a pool
since [PR #55469](https://github.com/ceph/ceph/pull/55469), 2024, after ceph-users reports of exactly this cost), and know
that freed space reaches the allocator only when its discard completes.

## 16. Every allocation of one I/O, end to end

**Summary.** I traced every heap allocation that one 4 MiB I/O causes, in
every process on its path.

- **Method:** uprobes on the allocator record the size, the pointer and the
  call stack of each allocation.
- **Workloads:** an RBD write and read (librbd), an S3 PUT and GET (RGW), the
  recovery of one object, and a deep and a shallow scrub of its PG.
- **Where to look:** §16.1 shows the results; §16.7 lists the changes they
  suggest.

### 16.1 The results in one view

One 4 MiB RBD write to a new object. The diagram shows where the data is
allocated; the table shows what each process allocates for the op.

```
 rbdop (librbd client)     copies the caller's buffer            copy 1
   │
   │ MOSDOp
   ▼
 osd.3 (primary)           receives it into one page-aligned     copy 2
                           buffer; BlueStore writes from that
                           buffer without a copy
   │
   │ MOSDRepOp × 2
   ▼
 osd.1, osd.2 (replicas)   the same                              copies 3, 4
```

| Process (role) | Allocations | Main layers | Held at the end (allocs / bytes) | What is held |
|---|---|---|---|---|
| rbdop (librbd client) | 149 | messenger 62, librbd 51, objecter 36 | 5 / 296 B | |
| osd.3 (primary) | 2,022 | BlueStore 1,034 (832 = 64 blobs × 13), osd 461, messenger 455 | 473 / 72 KiB | blobs, RocksDB batch, op history |
| osd.1, osd.2 (replicas) | 1,452–1,560 each | BlueStore 1,019 | 420–439 / 57–67 KiB | |

Take away: four copies of the data for three copies on disk, and about
5,200 allocations, 60 % of them in BlueStore.

All workloads, as allocations / bytes in each process:

| 4 MiB workload | Client ¹ | Primary OSD | Replica OSDs | Held at the end | What is held |
|---|---|---|---|---|---|
| RBD write, new object | 149 / 4.0 MiB | 2,022 / 4.4 MiB | 1,452–1,560 / 4.3 MiB | 57–72 KiB per OSD | object metadata, RocksDB batch, op history |
| RBD read, from disk | 57 / 4.0 MiB | 1,197 / 4.1 MiB | – | 838 KiB | data in the cache |
| RBD overwrite | 103 / 4.0 MiB | 1,428 / 4.2 MiB | 1,192–1,193 / 4.1 MiB | 34–36 KiB per OSD | |
| RGW PUT ² | 1,170 / 4.3 MiB | **2,064 / 8.3 MiB** | 1,054–1,366 / 4.1–4.3 MiB | 35–43 KiB per OSD | |
| RGW GET, from disk | 755 / 4.2 MiB | 1,306 / 4.1 MiB | – | 4.0 MiB | data in the cache |
| Recovery ³ | – | 1,059 / 4.1 MiB | 1,887 / 4.2 MiB, plus the 4 MiB message | 4 MiB on the target | **the pushed data, for 600 s** |
| Deep scrub | – | 1,008 / 4.1 MiB | 746–840 / 4.1 MiB | ≤ 2 KiB | |
| Shallow scrub | – | 410 / 119 KiB | 101–192 / 31–56 KiB | ≤ 1 KiB | |

- ¹ librbd or radosgw.
- ² Plus the primary of the bucket index shard: 948 / 267 KiB.
- ³ The primary is the source of the push. The replica column is the
  target, the OSD that was down.

| # | Finding | Details | See |
|---|---|---|---|
| 1 | One copy of the data per hop | The client copies the caller's buffer. Each OSD receives the data into one aligned buffer and writes that buffer as is. Two paths copy it again (64 × 64 KiB, in `KernelDevice::aio_write()`). RGW PUT primary: two xattrs come before the data in the message. Recovery push target: the data is inside the message payload. | §16.4, §16.5 |
| 2 | BlueStore's counts are per blob | A blob is at most 64 KiB on SSD (`bluestore_max_blob_size_ssd`). A write makes 13 allocations per blob. A read makes 12, including the 64 KiB data buffer. | §16.3 |
| 3 | What is held after the op | The new object's metadata (25 KiB per 4 MiB object is per-blob state) and cached data. One case acts like a leak: the op history keeps a received recovery push, data included, for up to `osd_op_history_duration` (600 s). With 20 history slots, that is up to 160 MiB per OSD. | §16.3, §16.5 |
| 4 | Background | An idle OSD allocates 160–1,700 times in any one second, and 580–710 times a second averaged over 10 s; an idle radosgw 40–360 times a second. Heartbeats and PG lease renewals come in bursts; the cache tuner's bookkeeping runs every second. One OSD's 1,452–2,022 allocations for a 4 MiB write equal about 1–13 s of idle. | §16.2 |

### 16.2 How the trace is recorded

| Setting | Value |
|---|---|
| Host | the c28 VM of §15 (8 vCPUs, 32 GiB) |
| Cluster | a new vstart: 1 mon, 1 mgr, 1 RGW (beast), 4 OSDs, one per disk (vdb, nvme0n1, sda, vdc) |
| Device class | vdc reports itself rotational; it is set to SSD, so all four OSDs use BlueStore's SSD settings |
| Pools | 3 copies, 73 PGs in total. An idle OSD's allocations are mostly per-PG lease and heartbeat messages, so the PG count sets the background. |
| Debug levels | vstart's defaults. `debug_osd 1/5` formats messages up to level 5 into the in-memory log; that cost is part of the measurement. |
| Scrub | off (`noscrub`, `nodeep-scrub`), except in the scrub test |
| Other settings | vstart's defaults |
| Build | `main` at c2158f46763 (dc7b747c37c plus 20 commits, none in the traced code), plus the two PRs from this post: [PR #73018](https://github.com/ceph/ceph/pull/73018) (35e508847d1, the shard limits of §13.4) and [PR #73203](https://github.com/ceph/ceph/pull/73203) (fb0222ef01b, memtable memory of all column families). Cherry-picked as `21.3.0-4871-g56790e96a29`; RelWithDebInfo, RocksDB 9.11.2 (the submodule pin), RGW without its optional backends. |

**What is probed.** The OSDs and radosgw allocate through tcmalloc; the
librbd client allocates through glibc. One uprobe goes on each distinct
entry address:

| Library | Allocation entry points | Free entry points |
|---|---|---|
| tcmalloc 2.15 | `tc_new` (= `operator new`, `new[]`), `tc_new_nothrow`, `tc_malloc`, `tc_calloc`, `tc_realloc`, `tc_memalign` (= `memalign`, `aligned_alloc`), `tc_new_aligned`, `tc_new_aligned_nothrow` | `tc_free` (= `free`, `delete`), `tc_free_sized` (sized `delete`), `tc_delete_nothrow`, three aligned deletes |
| glibc 2.41 | `__libc_malloc`, `__libc_calloc`, `__libc_realloc`, `__libc_memalign`, `aligned_alloc`, `posix_memalign` | `__libc_free` |

| Probe | Records |
|---|---|
| allocation entry | the size, and a DWARF copy of the user stack |
| allocation return | the pointer |
| free | the pointer |

Four traps decided the list:

| Trap | Problem | Solution |
|---|---|---|
| Aliases | `operator new` and `tc_new` are one address; so are `free`, `delete` and `tc_free`. | One probe per address, so each call counts once. |
| Allocators that call allocators | tcmalloc's `posix_memalign`, `valloc` and `pvalloc` call `tc_memalign` through the PLT. glibc's `posix_memalign` and `memalign` call `malloc`. | Probe only `tc_memalign`. For glibc, the analysis drops an entry that arrives while another entry is open on the same thread. |
| glibc `posix_memalign` returns an int | The return value is not the pointer. | A second probe on the instruction that stores the pointer (`posix_memalign+0x4f`). |
| PLT stubs | `perf probe tc_malloc%return` also probes libtcmalloc's own `tc_malloc@plt`, and `perf probe malloc` also probes libc's `malloc@plt`. A call through the stub is seen twice. | Write the probes to tracefs, at the addresses that `nm -D` gives. |

**How it is recorded.**

| Choice | Reason and result |
|---|---|
| All traced processes in one cgroup; perf records system-wide, filtered by it (`perf record -a -G memtrace`) | Recording by pid opens threads × CPUs × events file descriptors: 30,000 for four OSDs. |
| DWARF stacks, 32 KiB of stack copied per allocation | The build has no frame pointers. 99.6 % of the stacks reach the thread entry. |
| One perf reader thread per CPU (`--threads`), writing to tmpfs | On a first cluster with 169 PGs, an idle OSD allocated about 2,000 times a second and perf wrote 130 MB/s; one perf thread writing to disk lost 22,000 samples. With this setup, no samples are lost in the measured windows, and `allocstat.py` flags a window that overlaps a loss. |
| `CLOCK_MONOTONIC` timestamps | The client marks each op's start and end with the same clock. |
| Window: op start to 300 ms after the op completes | The window also holds the work an OSD finishes after its reply. Recovery and scrub windows are in their sections. |

```
 time ----------------------------------------------------------------------->
 perf attaches (4 s) | base: 1 s idle |  op 1  | +300 ms    | gap | op 2 | ...
                     |                |<-- window "op 1" -->|
                     '----------------' background rate, measured here,
                                        scaled to each window
```

An allocation counts in the window that holds its entry.

[`allocstat.py`]({{ site.baseurl }}/code/ceph/allocstat.py) turns the
event stream into the tables below. It pairs each entry with its return on
the same thread, then each pointer with its free. "Held" means still
allocated at the end of the window. Each allocation gets three labels from
its stack:

| Label | How it is chosen | Values |
|---|---|---|
| layer | the component frame nearest the allocation | messenger, osd, pg log, bluestore, rocksdb, bluefs, librbd, librados / objecter, rgw, debug log, common |
| context | why the code ran: the first rule that matches any frame | heartbeat / tick / stats, scrub, recovery, peering / osdmap, else I/O path |
| call site | the first frame below allocator, container, buffer and encoder code | e.g. `bluestore::Collection::new_blob` |

The RBD and RGW numbers count the I/O path context. Recovery and scrub
count their own context.

| Limit | Effect |
|---|---|
| tcmalloc size classes and free lists | Sizes are as requested, not rounded up to a size class. Freed memory that tcmalloc keeps is not seen. |
| `mmap`, thread stacks, kernel memory (socket buffers, page cache) | Not seen. |
| A free of memory allocated before the recording | Counts as nothing. |
| Probe overhead | The 4 MiB write took 242 ms. The `ceph` CLI is a Python process that hits the system-wide glibc probes, so it takes seconds per command. |

[`memtrace.sh`]({{ site.baseurl }}/code/ceph/memtrace.sh) does every step,
with [`rbdop.c`]({{ site.baseurl }}/code/ceph/rbdop.c) as the librbd
client:

```
memtrace.sh up         # wipe the four disks; vstart with RGW; pools, bucket, cgroup; build rbdop
memtrace.sh probes     # the 35 uprobes
memtrace.sh rbd        # also: rgw, recovery, scrub, idle
memtrace.sh report results/rbd-<time> --top 20 --stacks 8 [--context scrub]
```

### 16.3 RBD: a 4 MiB write and read

Where the objects live:

- The image's object 0 maps to PG 6.9 (osd.3, osd.1, osd.2).
- Its object-map object is in PG 6.4, on the same three OSDs and also with
  osd.3 as primary.
- So osd.3 is the primary for both the object-map update and the data write.

The client is [`rbdop`]({{ site.baseurl }}/code/ceph/rbdop.c). It opens the image, takes the exclusive lock with a 4 KiB
write to the last object, then runs the traced ops with `rbd_write()` +
`rbd_flush()` and `rbd_read()`.

Cells are allocations / bytes. In parentheses: what is still held at the
end of the window.

| Op | Latency | rbdop | osd.3 (primary) | osd.1 | osd.2 |
|---|---|---|---|---|---|
| write, new object | 242 ms | 149 / 4.0 MiB (5 / 296 B) | 2,022 / 4.4 MiB (473 / 72 KiB) | 1,452 / 4.3 MiB (439 / 67 KiB) | 1,560 / 4.3 MiB (420 / 57 KiB) |
| read, from disk | 39 ms | 57 / 4.0 MiB | 1,197 / 4.1 MiB (71 / 838 KiB) | – | – |
| read again, 1 s later | 25 ms | 57 / 4.0 MiB | 958 / 3.3 MiB (215 / 3.2 MiB) | – | – |
| overwrite | 335 ms | 103 / 4.0 MiB | 1,428 / 4.2 MiB (350 / 34 KiB) | 1,192 / 4.1 MiB | 1,193 / 4.1 MiB |

**The bytes.**

| Op | Where | The data buffer |
|---|---|---|
| write | client | a 4 MiB copy of the caller's buffer, made by [`create_write_raw()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/librbd/librbd.cc#L103) |
| write | each OSD | the 4 MiB receive buffer of [`ProtocolV2::read_frame_segment()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/msg/async/ProtocolV2.cc#L1228), page aligned. BlueStore writes from it without a copy and frees it with the transaction. |
| read | primary | 64 aligned 64 KiB buffers, one per blob |
| read | client | one 4 MiB receive buffer for the reply, then a copy to the caller's buffer |

The client copy on a write: the synchronous `rbd_write()` always copies.
`rbd_aio_write()` copies too by default (`rbd_disable_zero_copy_writes` is
true), and any RBD cache forces the copy.

**The counts.** The primary's 2,022 write allocations by layer: BlueStore
1,034, osd 461, messenger 455, RocksDB 26, pg log 24, other 22. Each replica's
BlueStore makes 1,019. 832 of BlueStore's allocations are per blob:

| Per 64 KiB blob, new-object write | Size | Stays with the onode |
|---|---|---|
| `bluestore::Collection::new_blob` (the Blob) | 120 B | yes |
| `bluestore_blob_t::init_csum` (crc32c per 4 KiB) | 152 B | yes |
| `bluestore_blob_use_tracker_t::allocate` | 64 B | yes |
| `ExtentMap::set_lextent` (the Extent) | 48 B | yes |
| `bluestore_blob_t::allocated` (physical extents) | 16 B | yes |
| `KernelDevice::aio_write` (the aio) | 256 B | no |
| `BufferSpace::write` (the Buffer, writing state) | 128 B | no |
| `TransContext::add_writing` | 32 B | no |
| `_do_alloc_write` | 16 + 24 B | no |
| `_do_write_big`, `WriteContext::write_item`, `map_bl` | 3 × 24 B | no |
| **13 allocations** | **~900 B** | **5 / 400 B** |

All 64 come from one call path in the op thread:

```
operator new[]
bluestore::Collection::new_blob
BlueStore::_do_write_big
BlueStore::_do_write_data / _do_write / _write
BlueStore::_txc_add_transaction / queue_transactions
PrimaryLogPG::queue_transactions
ReplicatedBackend::submit_transaction
PrimaryLogPG::issue_repop / execute_ctx / do_op_impl / do_op
OSD::dequeue_op ... ShardedThreadPool::WorkThreadSharded::entry
```

What the write leaves on the primary, 72 KiB:

| Held | Size |
|---|---|
| per-blob state (5 allocations × 64 blobs) | 25 KiB |
| RocksDB batch | 12 KiB |
| op history (the ops and their messages) | about 11 KiB |
| queued small writes | 8 KiB |
| object-map bitmap | 4 KiB |
| the onode, the pg log entry | the rest |

Other ops, per blob:

| Op | Allocations per blob |
|---|---|
| overwrite | the 13 above, plus 3 to release the old extents: `OldExtent` 112 B, use-tracker `put` 16 B, `release_extents` 16 B |
| read | 12: the 64 KiB buffer and its 88 B raw header; the aio (256 + 2 × 24 B); `_read_cache` (64 + 48 + 88 B); `_generate_read_result_bl` (72 + 2 × 24 B); the cache's Buffer (128 B) |

**The cache after a read.** The first read left 13 of the 64 blobs
(832 KiB) in the data cache; the second read added the rest. This is
PR #73018 on a cold shard, a shard that held nothing at the last resize:

```
 PR #73018 shard limit = floor + a share of the rest, by what the shard held at the last resize
 floor                 = even share / 8
 cold shard (held 0)   = 208 MiB committed to the data cache / 32 shards / 8 = 832 KiB
                         → _trim() cuts the 4 MiB to 13 blobs at once
 stock even split      = 208 MiB / 32 shards = 6.5 MiB → keeps all 64 blobs
 next resize, ≤ 50 ms later (bluestore_cache_trim_interval): the limit grows by what
 the shard then held, too late for the trimmed blobs
```

So a cold shard's first fill is cut to the floor, 832 KiB.

### 16.4 RGW: a 4 MiB PUT and GET

The object fits in its head (`rgw_max_chunk_size` 4 MiB). The head maps to
PG 9.6 (osd.2, osd.3, osd.0); the primary of the bucket index shard is
osd.1. The client is curl with `--aws-sigv4`, one connection per request.
A small PUT just before the trace refreshes RGW's metadata cache.

Cells are allocations / bytes. In parentheses: what is held at the end.

| Op | Latency | radosgw | osd.2 (primary) | osd.3 | osd.0 | osd.1 (index) |
|---|---|---|---|---|---|---|
| PUT | 399 ms | 1,170 / 4.3 MiB | **2,064 / 8.3 MiB** | 1,054 / 4.1 MiB | 1,366 / 4.3 MiB | 948 / 267 KiB |
| GET, from disk | 377 ms | 755 / 4.2 MiB | 1,306 / 4.1 MiB (4.0 MiB of cached data) | – | – | – |
| GET again | 364 ms | 832 / 4.2 MiB | 881 / 135 KiB | – | – | – |

The counts include radosgw's own background RADOS traffic: in the GET
window, the three OSDs that did not serve the GET made 78–244 I/O-path
allocations. After subtracting the idle rate, the PUT is about 1,680 allocations on
osd.2, 690–1,240 on the replicas, 560 on the index shard and 960 in
radosgw.

What radosgw allocates for the PUT:

| Allocation | Count | Size |
|---|---|---|
| the body buffer, [`RGWPutObj_ObjStore::get_data()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/rgw/rgw_rest.cc#L1038) | 1 | 4 MiB |
| the parse buffer of a `Connection`, [`parse_buffer`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/rgw/rgw_asio_frontend_connection.h#L18) | 1 per accepted connection | 64 KiB |
| authentication, boost.asio operations, three RADOS ops (the head write, the bucket index prepare and complete) | about 1,100 | small |

With an expired metadata cache (user and bucket info,
`rgw_cache_expiry_interval`), the same PUT makes 2,013 allocations and 12
more RADOS reads. On a GET, radosgw serves the client from the 4 MiB reply
buffer, without a copy.

**The primary's second 4 MiB.** 64 aligned 64 KiB buffers, each with its
88 B raw header and two 24 B list nodes: 256 allocations, one call path:

```
aligned_alloc / tc_posix_memalign
ceph::buffer::create_aligned
ceph::buffer::list::rebuild_aligned_size_and_memory
KernelDevice::aio_write
map_bl / BlueStore::_do_alloc_write / _do_write / _write
BlueStore::_txc_add_transaction / queue_transactions
PrimaryLogPG::queue_transactions / ReplicatedBackend::submit_transaction
PrimaryLogPG::issue_repop / execute_ctx / do_op
```

[`KernelDevice::aio_write()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/blk/kernel/KernelDevice.cc#L1160)
copies data that is not aligned to the block size before it submits the
I/O. RGW's data is not aligned because of the op order of the head write,
as `dump_historic_ops` shows it:

```
[create, setxattr user.rgw.idtag (62) in=14b, setxattr user.rgw.tail_tag (62) in=17b,
 writefull 0~4194304, setxattr user.rgw.manifest (368) in=17b, ...]
```

A message's data segment carries the input of every op, in op order, and
the receive buffer is page aligned at the start of the segment. The two
tag xattrs come first, 14 + 62 + 17 + 62 = 155 bytes, so the 4 MiB starts
at byte 155:

```
 byte 0                                                     byte 155
 | idtag: name 14 | value 62 | tail_tag: name 17 | value 62 | writefull: 4 MiB of data ...
                                                            ^ not block aligned: aio_write() copies it
```

[`prepare_atomic_modification()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/rgw/driver/rados/rgw_rados.cc#L7934)
adds the two tags before
[`_do_write_meta()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/rgw/driver/rados/rgw_rados.cc#L3420)
appends `write_full`. In RBD's write the data belongs to the first op with
input, so it starts at byte 0. The replicas receive the data in a
`MOSDRepOp` and do not copy it.

### 16.5 Recovery of one object

The object `rec1` (4 MiB) maps to PG 7.3 (osd.3, osd.2, osd.0). The run:

```
 stop osd.0 (noout) → write rec1 → set norecover → restart osd.0 → wait until the PG peers
 → record 3 s idle → record 7 s: from 'ceph osd unset norecover' until 3 s after it returns
```

The CLI is slow under the probes, so the window is 7 s long. RGW is stopped for the
run: otherwise its background writes to log and gc objects are recovered
too (51 pulls of small omap objects in one run). The table counts the
recovery context:

| OSD | Role | Allocations / bytes | Held at the end |
|---|---|---|---|
| osd.3 | primary, the source | 1,059 / 4.1 MiB: 64 × 64 KiB reads | 69 / 838 KiB: 13 blobs in the data cache |
| osd.0 | the target | 1,887 / 4.2 MiB: the 64 × 64 KiB realign copy | 341 / 29 KiB |
| osd.0 | the target, messenger | 1 / 4,195,215 B: the `MOSDPGPush` | **held for 600 s** |
| osd.2 | the other replica | 5 / 841 B | – |

- **The source** reads the object like an RBD read and keeps 13 blobs of
  it: the `cache_dont_need` gap of §15.4, cut to the cold-shard floor of
  §16.3.
- **The target** copies the data again: a `PushOp` carries the data inside
  the message payload, not in an aligned data segment.

**The held push.** After the recovery, osd.0's mempools showed
`bluestore_writing`: 1 item, 4,195,215 bytes, while nothing was being
written. It is the receive buffer of the push message. This sequence shows
who holds it:

```
MOSDPGPush arrives              receive buffer, 4 MiB + 911 B (ProtocolV2::read_frame_segment)
  decode_payload()              pushes[0].data points into it
  _do_push, submit_push_data    BlueStore copies it to align it; its Buffer, in writing
                                state, tags the raw buffer bluestore_writing
  transaction commits           the copy and the Buffer are freed
  op done, unregistered         OpRequest::_unregistered(): clear_data(), clear_payload(),
                                and Message::clear_buffers(), which MOSDPGPush does not override
  op enters the op history      it keeps the 20 slowest ops of the last 600 s
  ... 600 s ...                 op dropped → pushes freed → the 4 MiB freed
```

Evidence from
[`pgpush-history-repro.sh`]({{ site.baseurl }}/code/ceph/pgpush-history-repro.sh)
(no probes: stop a replica, write a 4 MiB object, let it recover, poll the
target every 30 s):

| Time | Target |
|---|---|
| 13:24:17 | the push arrives |
| 13:24:17 – 13:33:53 | 4,195,227 bytes in `bluestore_writing` |
| 13:34:23 | nothing; in this sample the push has left `dump_historic_ops`, 606 s after it arrived |

A/B in the traced recovery:

| Run | `bluestore_writing` on osd.0 | osd.0 holds at the end of the window |
|---|---|---|
| as traced (op history size 20) | 1 item, 4,195,215 B | 4.1 MiB |
| `osd_op_history_size 0` | empty | 88 KiB |
| fix #1 of §16.7 | empty, while the push is still listed in `dump_historic_ops` | not measured |

Why it is held:

| Code | Behaviour |
|---|---|
| [`Message::clear_data()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/msg/Message.h#L419) | calls a virtual `clear_buffers()`, so that a message can drop what it decoded |
| `MOSDOp`, `MOSDECSubOpWrite` | override `clear_buffers()` |
| [`MOSDPGPush`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/messages/MOSDPGPush.h#L21) | does not override it |
| [`OpHistory::cleanup()`](https://github.com/ceph/ceph/blob/dc7b747c37c/src/common/TrackedOp.cc#L140) | drops ops older than `osd_op_history_duration` (600 s), then the shortest while more than `osd_op_history_size` (20) remain. A push is slower than a client op, so it stays the full 10 minutes. |
| slow-op history | a push slower than 10 s also enters it; it is trimmed by count (20) only, with no time limit |

- **Bound per OSD:** 20 slots × about 8 MiB = 160 MiB. `send_pushes()`
  fills a message up to `osd_max_push_cost`, plus one push.
- **Mempool name:** on `main` the buffer is booked as `bluestore_writing`,
  the last tag it got. v21.3.0's `_add_buffer()` re-tags every buffer
  `bluestore_cache_data` at once (§8.2), so there it looks like cached
  data. Both names are misleading.

### 16.6 Scrub

The PG of §16.5: a deep scrub, then a shallow scrub, each started with
`ceph pg (deep-)scrub 7.3`. The window runs from 0.2 s before the primary
logs `deep-scrub starts` (reservations come first) to 0.3 s after
`deep-scrub ok`. The scrub itself took 68 ms. Scrub context only:

| OSD | Deep scrub | Shallow scrub |
|---|---|---|
| osd.3 (primary) | 1,008 / 4.1 MiB | 410 / 119 KiB |
| osd.0 | 840 / 4.1 MiB | 192 / 56 KiB |
| osd.2 | 746 / 4.1 MiB | 101 / 31 KiB |

- **Deep scrub:** each OSD reads the whole object for its checksum,
  through the same 64 KiB per-blob path as a read. Almost nothing
  is held afterwards (≤ 2 KiB), because scrub reads carry DONTNEED.
- **Shallow scrub:** reads only metadata: RocksDB iterators (2.5 KiB each)
  and the primary's scrub bookkeeping.

### 16.7 What to change

| # | Change | Saves | Where | Status |
|---|---|---|---|---|
| 1 | `MOSDPGPush::clear_buffers()`: drop each `PushOp`'s data, omap and attrs; keep what `dump_historic_ops` prints | up to 160 MiB per recovering OSD, for 10 minutes | messages/MOSDPGPush.h | the same change is upstream [PR #72885](https://github.com/ceph/ceph/pull/72885): open, in QA |
| 2 | Write the RGW head's data before its tag xattrs | one 4 MiB copy and 256 allocations per PUT on the primary | rgw_rados.cc | not posted |
| 3 | Send push data in the aligned data segment | one copy per push on the target | ReplicatedBackend, MOSDPGPush | not posted |
| 4 | Check the other messages that keep decoded buffers without `clear_buffers()`: `MOSDECSubOpReadReply` (EC read data on the primary), `MOSDRepScrubMap` | not measured | messages/ | not checked |
| 5 | PR #73018: a shard that held nothing gets 1/8 of its even share until the next resize. Raise that floor, or resize when a shard fills from empty. | the first fill of a cold shard | BlueStore `_resize_shards()` | not posted; PR #73018 is open |

Tracing allocations in a build without frame pointers, in short:

| Step | Choice |
|---|---|
| probes | one uprobe per distinct allocator address, written to tracefs, not through `perf probe` |
| stacks | DWARF |
| recording | system-wide, filtered by cgroup |
| output | one perf reader thread per CPU, writing to tmpfs |

## 17. A case: a cache that can use its budget takes more of it

Section 13.4 let the data cache shards follow the data ([PR #73018](https://github.com/ceph/ceph/pull/73018)).

- **The prediction.** In review, Adam Kupczyk predicted a side effect: once
  the data cache can fill its budget, "this cache would asymptotically adapt
  to the load in the shards and in long term will drain other caches from
  space".
- **The option.** He asked for an on/off option. The option is there
  (`bluestore_cache_data_shard_weighted`, default true).
- **This section** shows the effect he predicted, with the autotuner's own
  calls traced while the option is switched on and off under load.

### 17.1 The claim, and why the autotuner is in it

The patch only changes how `data_alloc` is split among the 32 shards; the
limits still add up to `data_alloc`. So why would any other cache notice?

Because `data_alloc` is not a setting:

1. It is what the autotuner committed to the data cache at its last
   `balance()`.
2. The autotuner's input is how many bytes the cache holds.
3. The split decides how many bytes the cache can hold.

That closes a loop.

Two quantities run through it, both for the data cache of one OSD:

- **D, the committed size**: the bytes the autotuner assigned to the data
  cache at its last `balance()`, plus the 64 MiB headroom, rounded up to a
  chunk (§6.3). `commit_cache_size()` stores it and `get_committed_size()`
  returns it; `_resize_shards()` reads it into `data_alloc` and hands it
  out as the 32 shard limits. In the log lines of this section it is
  `data_alloc`, in the `perf dump` counters `committed_bytes`, in the
  tables below "data committed". D is a budget: nothing is allocated when
  it changes.
- **H, the bytes held**: what the shards actually hold, the sum of
  `buffer_bytes` over the 32 shards. It is also the sum of the data cache's
  age bins as long as no buffer is older than the last bin (12 minutes);
  older buffers are requested at `LAST` (§18.2). H is what the cache asks the autotuner for at the next
  `balance()`, so it is the input that produces the next D. In the log it
  is `data_used`, in the tables "data held".

Under stock, H can only reach D when every shard has enough data to fill
its even share. The loop:

```mermaid
flowchart LR
    C["committed size D<br/>(get_committed_size)"] -->|"_resize_shards: limits sum to D"| L["shard limits"]
    L -->|"trim keeps each shard<br/>under its limit"| H["bytes held H"]
    H -->|"request_cache_bytes:<br/>what I hold, by age bin"| R["request = H"]
    R -->|"balance: H granted by age,<br/>+ 64 MiB headroom,<br/>+ ratio share of the leftover"| C
```

| | even split (stock, option off) | weighted split (option on) | where in the code |
|---|---|---|---|
| shards with no PG | hold nothing, their part of D is never used | get a floor of 1/8 of the even share | [`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699): `data_alloc / buffer_shards` in stock, the weighted split of PR #73018 with the option on |
| bytes held H | 47 % of D with 17 of 32 shards empty (osd.1 in run 2) | D, if the working set is larger | [`TwoQBufferCacheShard::_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1521) keeps each shard under its limit |
| request next round | 0.47 D | D | [`MempoolCache::request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618) returns [`DataCache::_sum_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2790) for each priority: what is held, by age |
| the unused 0.53 D | leftover, split 30/30/4/36 between meta, kv, kv_onode and data (this test's ratios) | gone | [`balance_priority()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L398), the `LAST` branch: the fair share by ratio |
| D next round | 0.47 D + 64 MiB + share of leftover: a fixed point (128 MiB here) | D + 64 MiB + share of leftover: grows | [`balance()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L275) sums the grants, [`get_chunk()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L33) adds the headroom in [`commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2665), and the next `_resize_shards()` reads it back with [`get_committed_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2670) |

| Split | What happens |
|---|---|
| Even | The loop has a brake: what the empty shards strand is handed back every round, and meta and kv live on it. |
| Weighted | The brake is gone, and D grows every 5 s until the data working set is cached or memory runs out at some age priority (§6.2). |

That is the "asymptotic" adaptation and the "drain". Both are real. The rest
of this section measures how far they go and what stops them.

### 17.2 The test

| Setting | Value |
|---|---|
| Host | the c28 VM (8 vCPUs, 32 GiB), shared with another test cluster on other disks |
| Cluster | vstart: 1 mon, 1 mgr, 2 OSDs on vdc and vdd (virtual disks), pool size 1 |
| Build | `main` at 515db14d6be plus PR #73018 at ab36bcc2fd0 (the version with the option); RelWithDebInfo |
| Memory | `osd_memory_target` 2 GiB, `osd_memory_base` 256 MiB, meta and kv ratios 0.30 (so data gets 36 % of the leftover), the §13 settings |
| Data load | fio 4K random reads, 4 jobs x queue depth 8, over a 3 GiB hot region of a 4 GiB krbd image |
| Run 1, dense | image in a pool of 128 PGs: 64 per OSD, every one of the 32 data shards has PGs. Metadata load: `rados bench rand`, 16 threads, over 2.1 M 4 KiB objects (pool `smallobj`, 128 PGs); these reads also put the objects' data in the data cache. |
| Run 2, sparse | image in a pool of 32 PGs: 17 on osd.0 and 15 on osd.1, so 15 and 17 of the 32 data shards have no PG of it. Metadata load: random `stat` of the same 2.1 M objects, 32 in flight, about 18,000 per second alongside the fio load ([`statload.py`]({{ site.baseurl }}/code/ceph/statload.py)); a stat reads the onode and RocksDB, never the data, so those shards stay empty. |
| Timeline | 1080 s of both loads. The option is off for 360 s, switched on at runtime for 360 s, switched off for 360 s. No restart, so the caches carry their contents across each switch. |

What is traced, with bpftrace uprobes on the OSD binary (the probes are
placed by address from `nm`, because bpftrace resolves some of these
exported C++ names to the wrong place):

| Probe | Records |
|---|---|
| `PriorityCache::Manager::balance()` | one balance round starts (every 5 s) |
| `request_cache_bytes()` of the BlueStore caches and the RocksDB caches, return | what each cache asks for at each priority |
| `commit_cache_size()`, return | what each cache is committed |
| `DataCache::_get_used_bytes()`, `MetaCache::_get_used_bytes()`, return | bytes held; inlined away in this build, so held bytes come from the `_resize_shards` debug log (`debug_bluestore 5`) and the shard probe below |
| `TwoQBufferCacheShard::_trim_to(max)` | each data shard's limit and, from the object, its `buffer_bytes` |
| `_resize_shards(true)` | the pass after a balance; the shard maps are printed here |

Every 5 s a `perf dump` of each OSD adds the per-priority bytes the
tuner granted, the onode count and the buffer hit and miss bytes. fio logs
IOPS per 5 s; `rados bench` prints its per-second counts.

### 17.3 Run 1: when every shard is full, the option changes nothing

With 64 PGs per OSD and the small-object reads spreading 4 KiB buffers
over all shards, every shard sits at its limit under the even split:

| phase | osd | data committed | data held | shards at limit | meta committed | kv committed | onodes | buffer hits | fio IOPS (4 jobs) | rados IOPS |
|---|---|---|---|---|---|---|---|---|---|---|
| off | osd.0 | 619 MiB | 618 MiB | 32 of 32 | 197 MiB | 136 MiB | 242 k | 16 % | 29,725 | 10,615 |
| off | osd.1 | 918 MiB | 916 MiB | 32 of 32 | 174 MiB | 128 MiB | 175 k | 32 % | | |
| on | osd.0 | 629 MiB | 632 MiB | 32 of 32 | 200 MiB | 136 MiB | 245 k | 17 % | 29,976 | 10,634 |
| on | osd.1 | 945 MiB | 946 MiB | 32 of 32 | 176 MiB | 128 MiB | 176 k | 32 % | | |
| off | osd.0 | 642 MiB | 645 MiB | 32 of 32 | 205 MiB | 136 MiB | 253 k | 17 % | 35,090 | 11,970 |
| off | osd.1 | 931 MiB | 924 MiB | 32 of 32 | 162 MiB | 128 MiB | 168 k | 31 % | | |

- **Held equals committed in every phase**, so the request equals the budget,
  and the weighted limits come out even (a full shard holding its even share
  is the fixed point of §13.4).
- The data cache is already at the point the drain would lead to: it took
  what age priority gives it, and the leftover at `LAST` is zero on both
  OSDs.
- The switch moves nothing, within the drift of the run.

Take away: this is the brake-less loop in its end state, and it is where
stock already is whenever the shards are dense.

### 17.4 Run 2: the drain, one balance at a time

With 15 PGs of the image on osd.1, 15 of its shards hold data and 17 hold
none. Under the even split each of the 15 is capped at 4 MiB, so the
cache holds 60 MiB of a 128 MiB commit, and the commit is the floor the
headroom sets (§6.3). This is the stranded state of §13.3 in miniature.

At t = 0 the option is switched on at runtime on both OSDs. One row per
`balance()` of osd.1, from the trace (MiB; "held" is the sum of the data
cache's age bins, which is what it asks the tuner for; "total" is the pool
the tuner hands out, `tuned_mem`; "mapped" is the OSD's heap against a
2048 MiB target):

| t (s) | data held | data committed | meta committed | kv_onode committed | kv committed | total | mapped |
|---|---|---|---|---|---|---|---|
| -3 | 60 | 128 | 456 | 560 | 176 | 1485 | 1987 |
| +2 | 119 | 184 | 456 | 560 | 176 | 1424 | 2106 |
| +7 | 172 | 240 | 456 | 424 | 176 | 1424 | 2106 |
| +12 | 224 | 296 | 432 | 128 | 176 | 1152 | 2159 |
| +17 | 276 | 344 | 400 | 128 | 144 | 1043 | 2053 |
| +22 | 321 | 392 | 360 | 128 | 128 | 1033 | 2052 |
| +27 | 366 | 432 | 324 | 128 | 128 | 1025 | 2052 |
| +32 | 403 | 468 | 280 | 128 | 128 | 1017 | 2052 |
| +37 | 437 | 496 | 212 | 128 | 128 | 985 | 2071 |
| +42 | 416 | 428 | 188 | 128 | 128 | 902 | 2097 |
| +52 | 343 | 320 | 144 | 128 | 128 | 734 | 2092 |
| +62 | 265 | 256 | 120 | 128 | 128 | 645 | 2076 |
| +148 | 198 | 252 | 132 | 128 | 128 | 653 | 2045 |
| +243 | 347 | 404 | 180 | 128 | 128 | 854 | 2039 |
| +303 | 430 | 476 | 184 | 128 | 128 | 929 | 2048 |

Three things happen in order.

1. **The ratchet.** Within one trim interval the 15 shards take nearly the whole
   128 MiB. At the next balance the cache asks for 119 MiB instead of 60
   and is committed 184: its request plus the 64 MiB headroom. Then 240,
   296, 344, 392, 432, 468, 496: a step of 56 MiB every 5 s at first (the 64
   MiB headroom, less the 1/8 floors the 17 empty shards still strand),
   smaller once the pool itself starts to shrink, for as long as the shards can fill what they are given. That is the loop of §17.1 with the brake removed, and it is
   the "asymptotic adaptation" of the review comment, measured.
2. **The other caches pay, oldest bins first.** The RocksDB onode block
   cache drops from 560 to 128 MiB in two rounds, then the onode cache from
   456 to 120 MiB over the next ten. Nothing is taken from them directly:
   each round the tuner grants the youngest age bins of every cache first,
   and the data cache's bins are young because the cache is far smaller
   than the stream fio pulls through it: whatever it holds was read in the
   last few seconds. Memory now runs out at `PRI4`, so the older bins of
   meta and kv go unfunded (§17.5). The RocksDB onode block cache goes
   first because its bin table puts all of its entries in `PRI10` (§6.1),
   behind everything the other caches touched in the last 12 minutes. This is the "drain", and it is also
   real.
3. **The memory tuner overshoots.** The stranded 68 MiB had been committed
   but never allocated; the kv_onode cache's 560 MiB had. As the data cache
   fills real memory faster than RocksDB returns it, mapped memory crosses
   the target (2106, then 2159 MiB), and `tune_memory()` (§5) cuts the pool
   hard, from 1485 to 645 MiB in a minute. Every cache shrinks, the data
   cache included. The pool then grows back slowly (the §5 loop approaches
   the target slowly and backs off quickly), and most of what it gives back
   goes to the data cache again: 476 of 929 MiB at the end of the phase,
   against 128 of 1485 before.

Switching the option off at +360 s reverses all of it: the shards go back
to 4 MiB, the data cache asks for 60 MiB again, kv_onode is back at 536
MiB and the pool at 1424 MiB within 60 s, and meta is back at 448 MiB
within five minutes.

### 17.5 Where the memory came from

The per-priority view at the end of each phase, osd.1, in MiB
wanted/granted (`request_cache_bytes()` from the trace, the `pri*_bytes`
counters from `perf dump`):

| phase | cache | pri1 | pri2 | pri3 | pri4 | pri5 | pri6 | LAST |
|---|---|---|---|---|---|---|---|---|
| off | data | 11/3 | 21/7 | 4/22 | 16/21 | 9/7 | 0/0 | 0/0 |
| off | meta | 2/1 | 6/2 | 18/12 | 78/91 | 216/215 | 71/69 | 390/0 |
| off | kv | 0/0 | 0/0 | 0/0 | 0/0 | 0/0 | 48/48 | 0/0 |
| on | data | 35/35 | 50/50 | 158/158 | 209/175 | 0/0 | 0/0 | 0/0 |
| on | meta | 4/4 | 6/6 | 23/23 | 89/89 | 0/0 | 0/0 | 0/0 |
| on | kv | 0/0 | 0/0 | 0/0 | 0/0 | 0/0 | 0/0 | 0/0 |

| Option | Data cache's bins | How far the age priorities are funded |
|---|---|---|
| off | tiny, because its shards are capped | meta is funded down to `PRI6`, bins up to 12 minutes old |
| on | 452 MiB | memory runs out while `PRI4` (6 to 24 s) is being served: data gets 175 of the 209 it asked for there, and nothing older than 24 s is funded for anyone |

The `LAST` row shows the leftover share of §6.2: zero in both phases. There
is no spare memory in this OSD; **every byte the data cache gains, another
cache loses**.

The onode cache's request also shrinks with its size. The stat storm
cycles through whatever onodes are cached every few seconds, so all of
them sit in the youngest bins, and a smaller cache asks for less. The same
loop that lets the data cache grow keeps a cache that was cut from asking
for more: the tuner only knows what a cache holds, never what it misses.

### 17.6 The shards

Per data shard of each OSD, from the `_trim_to()` probe, MiB:

| phase | osd | shards with data | sum of limits | sum held | smallest limit | largest limit | committed | committed − held |
|---|---|---|---|---|---|---|---|---|
| off | osd.0 | 17 of 32 | 140 | 74 | 4 | 4 | 140 | 66 |
| off | osd.1 | 15 of 32 | 128 | 60 | 4 | 4 | 128 | 68 |
| on | osd.0 | 17 of 32 | 312 | 282 | 1 | 17 | 312 | 30 |
| on | osd.1 | 15 of 32 | 492 | 459 | 2 | 31 | 480 | 21 |
| off | osd.0 | 17 of 32 | 140 | 74 | 4 | 4 | 140 | 66 |
| off | osd.1 | 15 of 32 | 128 | 60 | 4 | 4 | 128 | 68 |

The limits sum to the commit, as the patch promises, in every row but one
(osd.1 with the option on: 492 against 480). What
changes is how much of that sum can be used: 47 to 53 % with the even split, 90
to 96 % with the weighted one. The empty shards keep the 1/8 floor (1 to 2
MiB) and nothing else.

### 17.7 What it cost, and what it did not

Means over the last two minutes of each phase:

| phase | osd | data held | onodes | onode hits | buffer hits | fio IOPS (4 jobs) | stats/s |
|---|---|---|---|---|---|---|---|
| off | osd.0 | 73 MiB | 388 k | 76 % | 3 % | 17,680 | 14,963 |
| off | osd.1 | 60 MiB | 526 k | 89 % | 3 % | | |
| on | osd.0 | 257 MiB | 209 k | 73 % | 12 % | 24,253 | 18,173 |
| on | osd.1 | 425 MiB | 210 k | 79 % | 21 % | | |
| off | osd.0 | 74 MiB | 519 k | 79 % | 3 % | 24,846 | 18,604 |
| off | osd.1 | 60 MiB | 510 k | 89 % | 3 % | | |

The caches moved as predicted:

| Cache | Change |
|---|---|
| data | held three and a half to seven times more; its hit rate went from 3 % to 12 to 21 % |
| onode | lost half to 60 % of its onodes and 3 to 10 points of hit rate |

**Throughput did not follow.**

- The lower numbers of the first phase come from a dip that hit both loads
  together at the end of that phase, and the third phase has a smaller one at
  its 120 s mark: the virtual disk, not the caches.
- Outside those minutes, fio ran at 21,000 to 25,500 IOPS and the stats at
  17,700 to 19,000 per second in all three phases.
- On this VM the virtual disks sit behind the hypervisor's cache, so a miss
  costs little on either side.

On other hardware the same trade does show:

| Disks | Effect |
|---|---|
| the slower disks of the §13 cluster | cost small-object reads 13 % (PR #73018 discussion) |
| an NVMe OSD | gained 7 % |

Which side wins depends on which bytes are worth more, and that is what the
option is for.

### 17.8 What bounds the drain

The review comment reads as if the data cache could take everything. The
trace shows three stops.

| Stop | Where it is in the code | What it did here |
|---|---|---|
| The working set | `request_cache_bytes()` asks for held bytes only | the 3 GiB hot region is 1.5 GiB per OSD, more than the pool; this stop was not reached |
| Age before ratio | `balance_priority()` serves `PRI1` of every cache before `PRI2` of any | every cache kept its bins under 6 s in full and its 6 to 24 s bin in part; everything older went unfunded, and that is where meta's and kv_onode's memory was |
| The memory target | `tune_memory()` shrinks the pool when mapped memory exceeds the target | the pool fell from 1485 to 645 MiB and recovered to 929; the data cache ended at 476 MiB, not at the 1485 the pool had |

So the end state is not "the data cache has everything". It is:

- the data cache has what its young bins hold,
- the other caches keep their young bins,
- the old bins of everyone are gone.

That is what the autotuner does for any cache that can use its budget; the
patch only lets the data cache be one of them. Whether that is the right
split for a given OSD depends on the workload, which is why
`bluestore_cache_data_shard_weighted` exists.

Two things the comment got wrong, for the record:

- **No proportional hand-back.** The tuner does not redistribute a cache's
  "unutilized budget" back to it in proportion; it rebuilds every grant from
  zero at each `balance()`. The ratios only split memory when the caches at
  one priority together ask for more than is left (`PRI4` here, §17.5), and
  split the leftover at `LAST`, which was zero here.
- **No frozen uneven split.** A weighted split cannot freeze at an uneven
  state while every shard is full: a full shard below its even share always
  has limit > held, so it grows at the next trim, and the only fixed point
  with all shards full is the even split (§13.4, and run 1).

### 17.9 Takeaways

- A sharded cache's budget is only a budget if the shards can use it.
  With the even split, 53 % of the data cache's commit was never held on
  this OSD. With the weighted split, 95 % was.
- The autotuner funds occupancy. A cache that can hold what it is given
  asks for it again, plus 64 MiB. That ratchet is the whole "drain": 56
  MiB per 5 s here, until memory ran out at a priority.
- The losers are the oldest bins of the other caches, never the youngest.
  Here that was the RocksDB onode block cache first and the onode cache
  second.
- The memory target is enforced on mapped memory, not on commits. A cache
  that starts to use a budget it had only on paper can push the OSD over
  its target, and the tuner then cuts every cache for minutes.
- The runtime option makes the trade reversible: switching it off returned
  kv_onode and the pool to their previous size within a minute, and the
  onode cache within five (§17.4).

Scripts: [`drainrun.sh`]({{ site.baseurl }}/code/ceph/drainrun.sh) (the
run), [`drain-probes.sh`]({{ site.baseurl }}/code/ceph/drain-probes.sh)
(the bpftrace script, generated from `nm` addresses),
[`statload.py`]({{ site.baseurl }}/code/ceph/statload.py) (the stat storm),
[`drainstat.py`]({{ site.baseurl }}/code/ceph/drainstat.py) (the tables).

## 18. A case: who gets the memory at the last priority

Step 6 of §6.2 describes a bug: what the rounds grant at `LAST` is
overwritten, and those bytes belong to no cache.

| Fix | What it does |
|---|---|
| [PR #73570](https://github.com/ceph/ceph/pull/73570) | Keeps the grant. |
| Adam Kupczyk's proposal in review | "this block should be executed only when `pri != LAST`", that is, skip the rounds at `LAST` and split everything by ratio. |

Both stop the loss. They differ in one thing, and this section measures it.
The PR is still under review.

### 18.1 The case in one view

At `LAST`, does a cache's request count?

| | Rounds at `LAST` | Then | A request at `LAST` is |
|---|---|---|---|
| `main` | run | ratio share **overwrites** the grant | granted, then lost |
| PR #73570 | run | ratio share is **added** to the grant | granted and kept |
| Adam's variant | skipped | ratio share is set | never read |

1. Since Cache Age Binning, every cache asks at `LAST` for the entries it
   holds that are older than its last age bin (§18.2).
2. On `main` that grant is erased: 193 to 241 MiB per OSD in this test
   belonged to no cache (§18.4).
3. The PR keeps the grant, so old entries stay when memory is left. Adam's
   variant ignores the request, so a cache keeps old entries only up to its
   ratio share (§18.3).
4. With many small objects the old entries are onodes. The PR cut onode
   misses by 62 %, Adam's variant by 15 % (§18.4).
5. Adam's variant is simpler and matches the manager's own comments; the PR
   matches what the caches ask for (§18.5, §18.6).

### 18.2 What a cache asks for at `LAST`

An entry whose age bin has shifted off the end (older than 12 minutes with
the defaults, §6.1) is not evicted. It stays in the cache and is no longer
counted in any bin. The request at `LAST` is everything held minus
everything still in a bin
([BlueStore.h:2618](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618);
the RocksDB cache does the same in
[BinnedLRUCache.cc:776](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L776)):

```cpp
case PriorityCache::Priority::LAST:
  {
    uint32_t max = get_bin_count();
    int64_t request = _get_used_bytes() - _sum_bins(0, max);
    return(request > assigned) ? request - assigned : 0;
  }
```

Example: an onode cache holds 1000 MiB. Clients read a hot set; the rest
was loaded an hour ago.

| Last used | Bytes | Asked for at |
|---|---|---|
| under 1 s ago | 100 MiB | PRI1 |
| 1 to 24 s ago | 150 MiB | PRI2 to PRI4 |
| 24 s to 12 min ago | 250 MiB | PRI5, PRI6 |
| an hour ago | 500 MiB | `LAST` |

The 500 MiB at `LAST` are real onodes: a client that comes back to them
gets a cache hit.

### 18.3 The two fixes on one example

The PR changes the `LAST` branch of
[`balance_priority()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L398):

```diff
-        it->second->set_cache_bytes(Priority::LAST, fair_share);
-        total_assigned += fair_share;
+        if (fair_share > 0) {
+          it->second->add_cache_bytes(Priority::LAST, fair_share);
+          total_assigned += fair_share;
+        }
```

Adam's variant changes the loop condition instead and keeps
`set_cache_bytes`:

```diff
-    while (!tmp_caches.empty() && ...
+    while (pri != Priority::LAST && !tmp_caches.empty() && ...
```

Take 600 MiB left at `LAST` and three caches with ratios 0.30 / 0.40 /
0.30 (kv_onode left out to keep the numbers small):

| MiB | onode | data | RocksDB | owned by no cache |
|---|---|---|---|---|
| asks for | 400 | 50 | 50 | |
| `main` | 30 | 40 | 30 | 500 |
| Adam's variant | 180 | 240 | 180 | 0 |
| PR #73570 | 400 + 30 | 50 + 40 | 50 + 30 | 0 |

How the PR gets there, by the rounds of §6.2:

| Step | `mem_avail` | onode | data | RocksDB |
|---|---|---|---|---|
| Round 0, fair share = 600 × ratio | 600 | wants 400 > 180: gets 180, stays | wants 50: gets 50, leaves | wants 50: gets 50, leaves |
| Round 1, onode alone, ratio 1 | 320 | wants 220: gets 220, leaves | | |
| `LAST` branch, 100 × ratio added | 100 | +30 | +40 | +30 |

With Adam's variant the onode cache evicts 220 MiB while the data cache is
given 190 MiB it did not ask for. `main` runs the same rounds as the PR and
then overwrites the three grants with 30 / 40 / 30.

The two fixes give the same result in two cases: when nobody asks at
`LAST`, and when every cache asks for more than its ratio share, because
the rounds also hand out by ratio under contention. They differ only when
one cache wants more than its share and another wants less.

### 18.4 The measurement

| Setting | Value |
|---|---|
| Cluster | 4 OSDs, vstart, one disk each, pool of 64 PGs, size 2 |
| Code | `main` at `08c87641499`, plus each fix |
| Memory | `osd_memory_target` 2 GiB, `osd_memory_base` 256 MiB, meta and kv ratio 0.30 |
| Data | 698,316 objects of 4 KiB (`rados bench`) |
| Load | random 4 KiB reads, 800/s for 30 minutes, same seed in every run |
| Runs | one per variant |

All three runs ended with the same cache pool on every OSD (1484 MiB), so
they differ only in the code. Ranges are over the four OSDs, at the end of
the run; hit rate and misses cover the last 6 minutes.

| per OSD | `main` | Adam's variant | PR #73570 |
|---|---|---|---|
| owned by no cache | 193 to 241 MiB | 0 | 0 |
| onode cache committed | 312 to 336 MiB | 376 to 400 MiB | 592 to 696 MiB |
| onode cache granted at `LAST` | 134 to 201 MiB | 183 to 253 MiB | 395 to 472 MiB |
| onodes cached | 211k to 326k | 218k to 334k | 241k to 395k |
| onode hit rate | 86.9 to 91.4 % | 88.8 to 92.8 % | 95.1 to 96.8 % |
| onode misses, all OSDs | 92,203 | 78,405 | 34,580 |
| data cache committed | 408 to 464 MiB | 496 to 576 MiB | 328 to 408 MiB |
| data cache held | 108 to 238 MiB | 129 to 297 MiB | 98 to 213 MiB |
| RocksDB block cache committed | 264 to 336 MiB | 312 to 384 MiB | 240 to 312 MiB |

Reading it:

- Adam's variant gives the onode and RocksDB caches the same `LAST` grant on
  every OSD (199 / 199, 183 / 183, 253 / 253 MiB). Both have ratio 0.30, so
  that is the ratio split with the requests ignored. The recovered memory
  goes mostly to the data and RocksDB caches.
- With the PR the onode cache's request is granted and it commits 200 to
  300 MiB more than with Adam's variant.
- The PR's cost: the data cache gets less than on `main`.
- Client latency was the same in all three (1.14 to 1.18 ms average). At
  this read rate the difference shows only in the cache counters.

"Owned by no cache" is `cache_bytes` minus the sum of each cache's
`committed_bytes − reserved_bytes`, minus the 288 MiB that `reserve_extra`
sets aside for four caches at this pool size (§6.3).

### 18.5 The trade

| | PR #73570: grant, then split the rest | Adam's variant: split everything |
|---|---|---|
| Who gets the memory | the cache that asked | every cache, by its ratio |
| Unused grants | none: only what nobody asked for is split | a cache can be given memory it does not use (data: 496 to 576 MiB committed, 129 to 297 held) |
| Measured gain over `main` | 62 % fewer onode misses | 15 % fewer |
| What a `LAST` request proves | little: "old entries I already hold", so the cache that filled first is favoured | not used |
| When the load moves to another cache | the new cache grows through its PRI1 to PRI6 requests | every cache already has spare room |
| Predictability | sizes follow occupancy | sizes follow the configured ratios |
| Size of the change | the `LAST` branch | one condition on the loop |

The measurement favours the PR by design of the workload: small objects
and wide random reads make almost all old entries onodes. A load that
switches between cache types is the case where Adam's variant could come
out ahead, and it was not measured.

### 18.6 What the code says about the intent

It says two things.

| | Manager ([`PriorityCache.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L332)) | Caches |
|---|---|---|
| Written | 2019, [`75ed3b09cad`](https://github.com/ceph/ceph/commit/75ed3b09cad) | 2020, [`56351838337`](https://github.com/ceph/ceph/commit/5635183833727b09a645399dd098bc3118ddd4ba) (Cache Age Binning) |
| Says | "For other priorities, loop until caches are satisfied"; "If this is the last priority, divide up any remaining memory based solely on the ratios" | an explicit `LAST` case in both `request_cache_bytes()` implementations |
| Agrees with | Adam's variant | the PR |

1. **Before age binning** nothing asked at `LAST`: a BlueStore cache asked
   for everything it held at PRI1. The rounds were never guarded against
   `LAST`, but they did nothing there, so `set_cache_bytes` was harmless.
2. **Age binning** moved the old part of each request to `LAST` and left
   `balance_priority()` as it was.

That mismatch is the bug, and the code does not say which side was meant to
give way. With Adam's variant the two `LAST` cases in the caches are never
called.

### 18.7 Takeaways

- An entry older than the last age bin is still in the cache. `LAST` is
  where a cache asks to keep it.
- On `main` that request costs memory: the grant is subtracted from the
  pool and then erased, 13 to 16 % of the pool in this test.
- Either fix returns the memory. Which cache it goes to is a policy choice:
  the one that asked, or all of them by ratio.
- The policies differ only when one cache wants more than its ratio share
  and another wants less. An OSD full of small objects is that case.
- Read the counters before the code: equal `pri11_bytes` for two caches
  with equal ratios shows that the requests were not used.

## Glossary

| Term | Meaning here |
|---|---|
| OSD | Object Storage Daemon, the Ceph process that owns one disk. |
| BlueStore | The OSD's storage backend. It writes object data to a raw block device and all metadata to RocksDB. |
| RocksDB | An embedded key-value database. BlueStore keeps object metadata, allocation state and more in it. |
| column family | A separate key space inside one RocksDB database. BlueStore uses several; `O` holds onodes. |
| block cache | RocksDB's in-memory cache of file blocks. Ceph's version is `BinnedLRUCache`. |
| onode | BlueStore's in-memory record of one object: its extents, blobs, checksums and attributes. |
| blob | One allocated region on disk that an onode's extents point to. |
| buffer | A cached range of one object's data in BlueStore's data cache. |
| shard | One of N independent slices of a cache, each with its own lock and limit; a collection maps to one shard. |
| collection | The set of objects of one placement group (PG) on one OSD. |
| LRU | Least recently used: evict the entry that went longest without being touched. |
| 2Q | A cache with a probation list (`warm_in`), a ghost list (`warm_out`) and a main list (`hot`), so one-time reads do not evict repeatedly used data. |
| age bin | A counter of bytes (or onodes) last touched during one interval; bins shift every `bluestore_cache_age_bin_interval`. |
| priority (PRI0 to PRI11) | The tuner's twelve levels. PRI0 is the RocksDB caches' high-priority pool plus 64 MiB of headroom, rounded up to a chunk; PRI1 to PRI10 are age ranges; PRI11 (`LAST`) is everything older. |
| PriorityCache | The tuner (`src/common/PriorityCache.cc`) that measures mapped memory and splits a total among caches by priority and ratio. |
| mapped memory | Memory the allocator holds from the kernel: `generic.heap_size − tcmalloc.pageheap_unmapped_bytes`. |
| tcmalloc | The memory allocator Ceph is built with. The tuner needs it for its statistics and to release free pages. |
| mempool | A named allocation pool with byte and item counters; `dump_mempools` prints them. |
| chunk | The rounding unit for a committed cache size: the total rounded to a power of two over 256, clamped to 4 to 64 MiB. |
| cephadm | Ceph's orchestrator for container deployments; it can set `osd_memory_target` per host. |
| perf counter | A named statistic a daemon exposes through `perf dump`. |
| uprobe | A kernel breakpoint on a user-space function. perf and bpftrace use it to record each call, and perf can unwind the call stack from DWARF when the binary has no frame pointers. |
| memtable | RocksDB's in-memory sorted table of recent writes, one active per column family. It keeps every version of a key until a flush. |
| WAL | RocksDB's write-ahead log: each write batch is appended to it on disk first. A WAL file is deleted once every column family has flushed the keys in it. |
| SST file | RocksDB's sorted, read-only table file on disk. |
| flush | Writing memtables out as one SST file, keeping only the newest version of each key, and freeing their memory. |
| compaction | RocksDB merging SST files into fewer, larger ones; a manual compaction flushes the memtables first. |
| WriteBufferManager | RocksDB's optional memory budget for the memtables of all column families (`db_write_buffer_size`). |
| deferred write | A small write that BlueStore first stores in RocksDB (column family `L`) and copies to the data disk later. On an HDD OSD this applies to writes below 64 KiB. |
| pg log | Each PG's list of recent writes. It lets a PG copy catch up by replaying entries, and it detects resent client requests. |
| dup | A trimmed pg log entry reduced to request id, version and return code, kept to detect resent requests. |
| recovery, backfill | Bringing a PG copy up to date from the log (recovery) or by copying every object (backfill). |
| push, pull | The primary sends an object to another OSD (push), or fetches one it is missing (pull). |
| DONTNEED | `CEPH_OSD_OP_FLAG_FADVISE_DONTNEED`, a read or write flag that tells BlueStore not to keep the data in its cache. |
| central free list | tcmalloc's per-size pool of freed small objects. Memory goes back to the OS only when every object on a page run is free. |
| krbd | The Linux kernel's RBD client; it shows an RBD image as a block device. |
| vstart | Ceph's script that starts a development cluster from a build tree. |
| cgroup | A Linux control group; here each OSD runs in one with a memory limit. |

## Code references

All links point at tag `v21.3.0` of `ceph/ceph`; RocksDB links point at the
`ceph/rocksdb` commit that v21.3.0 pins (24ea358, RocksDB 7.9.2).

| Symbol | Role |
|---|---|
| [`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5548) | The loop: age bins, balance, tune, resize, sleep |
| [`MempoolThread::_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699) | Committed bytes to per-shard limits |
| [`MempoolThread::_update_cache_settings()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5765) | Runtime min/max/target recompute |
| [`BlueStore::_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6155) | Reads options at mount, validates ratios |
| [`BlueStore::_update_osd_memory_options()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6122) | Flags a config change for the thread |
| [`BlueStore::set_cache_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L9405) | Creates onode and buffer shards |
| [`MempoolCache`, `MetaCache`, `DataCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2606) | BlueStore's two tuner participants |
| [`CacheShard::set_max()` / `_trim_some()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1537) | Limit and gradual eviction per shard |
| [`LruOnodeCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1093) | Onode LRU with pinning |
| [`TwoQBufferCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1343) | Data 2Q cache |
| [`PriorityCache::Manager::tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119) | Measure mapped memory, move the total |
| [`PriorityCache::Manager::balance()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L275) | Split the total by priority |
| [`PriorityCache::get_chunk()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L33) | Commit rounding and 64 MiB headroom |
| [`BinnedLRUCache::commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L803) | Resize the RocksDB block cache |
| [`RocksDBStore::create_block_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L468) | Block cache by `rocksdb_cache_type` |
| [`md_config_t::parse_env()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.cc#L475) | Container memory limit to target |
| [`MemoryAutotuner.tune()`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/autotune.py#L32) | cephadm per-host target |
| [`DEFINE_MEMORY_POOLS_HELPER`](https://github.com/ceph/ceph/blob/v21.3.0/src/include/mempool.h#L154) | The mempool list |
| [`Collection::get_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5388) | Onode miss: `create_decode()` (L4953), then `add_onode()` |
| [`OnodeSpace::add_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2064) | Insert into the shard, then `_trim_some()` inline |
| [`Onode::put()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4917) | Last reference drops: `delete`, with the onode's buffers |
| [`_reap_collections()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L12537) | `OnodeSpace::clear()` when a collection is removed |
| [`BufferSpace::did_read()` / `write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L514) | `_discard()`, `_add_buffer()`, `cache->_trim()` |
| [`BufferSpace::_discard()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1781) / [`__rm_buffer()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1752) | Buffer freed by overlap or by trim |
| [`BlueStore::_collection_list()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L13897) | RocksDB iterator over the onode column family (backfill scans) |
| [`ShardedCache::Insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/ShardedCache.cc#L46) | The RocksDB cache entry point BlueStore's reads reach |
| [`BinnedLRUCacheShard::Insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L422) / [`EvictFromLRU()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L277) / [`FreeDeleted()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L296) / [`SetCapacity()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L307) | Insert with eviction; the tuner's resize |
| [`Manager::tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119) | Grows the cache budget toward `max` while mapped < target and shrinks it toward `min` while mapped > target, by the relative gap (§5, §14.3) |
| [`get_cgroup_memory_limit()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/util.cc#L173) / [`POD_MEMORY_LIMIT` in `config.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/config.cc#L553) | Where a container limit becomes the default target (§14.3) |
| [`RocksDBStore::submit_common()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L1607) | One BlueStore transaction, one RocksDB write batch (§15.3) |
| [`RocksDBStore::verify_sharding()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.cc#L1034) | Column-family options come from the definition stored at mkfs (§15.3) |
| [`WriteBufferManager::ShouldFlush()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/include/rocksdb/write_buffer_manager.h#L94) | Memtable budget test: active memtables only (§15.3.5) |
| [`DBImpl::SwitchWAL()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/db_impl/db_impl_write.cc#L1559) / [`MemTableList::IsFlushPending()`](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/db/memtable_list.cc#L370) | The WAL-full switch, and the merge-count gate on scheduling a flush (§15.3.2) |
| [`PrimaryLogPG::recover_replicas()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.cc#L13984) / [`recover_backfill()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PrimaryLogPG.cc#L14152) | Background recovery; never sets `cache_dont_need` (§15.4) |
| [`ReplicatedBackend::start_pushes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L2611) / [`build_push_op()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ReplicatedBackend.cc#L2238) | Push read with or without DONTNEED (§15.4) |
| [`BlueStore::_do_readv()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L13562) | Buffered unless DONTNEED or NOCACHE (§15.4) |
| [`ECBackend::handle_sub_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/ECBackend.cc#L517) | EC shard read with the request's flags (§15.4) |
| [`pg_log_entry_t`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L4525) / [`pg_log_t`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/osd_types.h#L4733) | Log entry and the mempool lists (§15.5) |
| [`PGLog::IndexedLog`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.h#L172) / [`get_request()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.h#L404) | Hash indexes outside the mempool, built on lookup (§15.5) |
| [`OSDService::get_target_pg_log_entries()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/OSD.cc#L9750) / [`IndexedLog::trim()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/PGLog.cc#L56) | Entries per PG; entries to dups (§15.5) |
| [`Message::clear_buffers()`](https://github.com/ceph/ceph/blob/v21.3.0/src/msg/Message.h#L416) / [`OpRequest::_unregistered()`](https://github.com/ceph/ceph/blob/v21.3.0/src/osd/OpRequest.cc#L96) | What a finished op drops; `MOSDPGPush` keeps its decoded pushes (§16.5) |
| [`OpHistory::cleanup()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/TrackedOp.cc#L136) | The op history: 600 s, then the 20 slowest (§16.5) |
| [`KernelDevice::aio_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/blk/kernel/KernelDevice.cc#L1143) | Copies data that is not block aligned before the I/O (§16.4, §16.5) |
| [`RGWRados::Object::prepare_atomic_modification()`](https://github.com/ceph/ceph/blob/v21.3.0/src/rgw/driver/rados/rgw_rados.cc#L7534) | Adds the tag xattrs ahead of the head's `write_full` (§16.4) |
| [`create_write_raw()`](https://github.com/ceph/ceph/blob/v21.3.0/src/librbd/librbd.cc#L103) | librbd's copy of the caller's buffer (§16.3) |

{% include mermaid.html %}
