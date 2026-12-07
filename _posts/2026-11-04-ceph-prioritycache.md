---
layout: post
title: "Ceph OSD Memory Management: BlueStore Caches and PriorityCache"
description: "How a Ceph OSD decides what to keep in memory: BlueStore caches, the PriorityCache manager, age bins, 2Q ghost lists and onode pinning"
category: storage
date: 2026-11-04
tags: [ceph, bluestore, memory, cache]
---

* TOC
{:toc}

How a Ceph OSD decides what to keep in memory: the BlueStore caches, the
`PriorityCache` manager that sizes and splits them, age bins, 2Q ghost lists
and onode pinning.

> Code references are pinned to **ceph v21.3.0** (Tentacle):
> [`src/common/PriorityCache.{h,cc}`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc),
> [`src/os/bluestore/BlueStore.{h,cc}`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc),
> [`src/kv/rocksdb_cache/BinnedLRUCache.cc`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc),
> [`src/common/options/global.yaml.in`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in) for defaults, and cephadm's
> [`autotune.py`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/autotune.py). Every function name links to its definition at that
> tag; quoted defaults are that tag's. Names and defaults move between
> releases; check against your tree.


## 1. Overview

BlueStore uses `O_DIRECT`, so the kernel page cache is out of the picture and
the OSD manages all caching itself. One memory target per OSD process is cut
down level by level until it reaches many small, independent LRU lists:

![OSD memory hierarchy from osd_memory_target down to cache shards]({{ '/assets/images/ceph-prioritycache/cache-hierarchy.svg' | relative_url }})

| Cache | Unit | Policy | Holds |
|---|---|---|---|
| Onode cache (`meta`) | `Onode` | LRU + pinning | `onode_t`, xattrs, lazily loaded extent-map shards |
| Buffer cache (`data`) | `Buffer` on a blob | 2Q with ghost list | Object data |
| RocksDB block cache (`kv`) | SST data, index, filter blocks | BinnedLRUCache | KV blocks |
| RocksDB onode block cache (`kv_onode`) | SST blocks of the `O` (onode) column family | BinnedLRUCache | Onode KV blocks |

| Level | How it's split | Age-aware? |
|---|---|---|
| OSD → total cache | [`tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119) from tcmalloc heap stats | No |
| Total → each cache | [`balance()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L275) by age window, ratio at the boundary | **Yes** |
| Cache → its shards | Even split in [`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699): `limit / num_shards` | No |
| Inside a shard | Local LRU / 2Q trims its tail | Local order only |

### 1.1 Autotune switches

Two options with similar names work at different levels: cephadm decides each
OSD's memory target, and the OSD decides whether to size its caches to it.

![cephadm sets osd_memory_target; bluestore_cache_autotune makes the OSD follow it]({{ '/assets/images/ceph-prioritycache/autotune-switches.svg' | relative_url }})

| Option | Default | Read by | Controls |
|---|---|---|---|
| [`bluestore_cache_autotune`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5146) | `true` | OSD | Whether PriorityCache sizes the total cache to `osd_memory_target` (needs tcmalloc) and splits it by priority and age bins. Off: fixed `bluestore_cache_size*` split by `bluestore_cache_meta_ratio` / `kv_ratio`; `osd_memory_target` is ignored. |
| [`osd_memory_target_autotune`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3940) | `false` in the source; cephadm sets it `true` at bootstrap | cephadm | Whether cephadm writes `osd_memory_target` per host ([`_autotune_host_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/serve.py#L194)): [`autotune_memory_target_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/module.py#L358) (0.7) × RAM, minus non-autotuned daemons, ÷ number of OSDs ([`MemoryAutotuner.tune()`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/autotune.py#L32)). Overwrites manual targets. |

| cache autotune | target autotune | Result |
|---|---|---|
| on | on | cephadm sets the target from host RAM; OSD caches follow it |
| on | off | Target from config (4 GiB default); OSD caches follow it |
| off | on | cephadm writes a target the OSD ignores; fixed caches |
| off | off | Fixed caches |

- Pin one OSD: `ceph config set osd.N osd_memory_target_autotune false`, then set
  its own `osd_memory_target`. Exclude a host: add the
  [`_no_autotune_memory`](https://github.com/ceph/ceph/blob/v21.3.0/src/pybind/mgr/cephadm/utils.py#L65) label.
- Hyperconverged hosts: `ceph config set mgr mgr/cephadm/autotune_memory_target_ratio 0.2`.
- Neither option limits non-cache memory (PG log, osdmaps, op buffers). RSS above
  the target usually means the cache is already at `osd_memory_cache_min`.

---

## 2. BlueStore caches

### 2.1 The cache classes

Two interfaces root everything this post touches. `PriorityCache::PriCache`
is what the autotuner balances: one object per cache, answering "how much
do you want at this priority" and "here is your size". `rocksdb::Cache` is
RocksDB's block-cache interface. Ceph's `ShardedCache` implements both, so
the RocksDB block cache is a `PriCache` without an adapter. The BlueStore
caches instead put a thin `PriCache` adapter in front of their shards.

```
PriorityCache::PriCache                          the Manager's view of one cache
├─ BlueStore::MempoolThread::MempoolCache        abstract: ledger + request logic
│   ├─ MetaCache      → mempools; bins from      OnodeCacheShard  → LruOnodeCacheShard
│   └─ DataCache      → buffer_cache_shards[]    BufferCacheShard → LruBufferCacheShard
│                                                                 → TwoQBufferCacheShard
├─ rocksdb_cache::ShardedCache                   ledger + bins[]; also a rocksdb::Cache
│   └─ BinnedLRUCache → shards_[]                BinnedLRUCacheShard (BinnedLRUHandle)
├─ OSDMemCache                                   ceph-mon
│   ├─ IncCache       → inc_osd_cache            incremental OSDMaps
│   └─ FullCache      → full_osd_cache           full OSDMaps
└─ rbd::mirror::PriCache                         one per replayed journal; no cache object

rocksdb::Cache                                   RocksDB's block-cache interface
└─ rocksdb_cache::ShardedCache → BinnedLRUCache  the only implementation in Ceph
```

The shards are what hold the entries and run the eviction policy. They
share one base in BlueStore and one in the RocksDB wrapper:

```
BlueStore::CacheShard                lock, max, num, age_bins ring (4.2)
├─ OnodeCacheShard
│   └─ LruOnodeCacheShard            the only onode policy (2.3)
└─ BufferCacheShard
    ├─ LruBufferCacheShard           bluestore_cache_type = lru
    └─ TwoQBufferCacheShard          bluestore_cache_type = 2q, the default (2.4, 2.5)

rocksdb_cache::CacheShard
└─ BinnedLRUCacheShard               LRU + high-priority pool + age_bins ring (3.2.3)
```

Index, all at v21.3.0 (the RocksDB row at its submodule commit):

| Class | Role | Source |
|---|---|---|
| `PriorityCache::PriCache` | interface the `Manager` balances | [PriorityCache.h#L66](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L66) |
| `PriorityCache::Manager` | the autotuner: `tune_memory()`, `balance()`, `shift_bins()` | [PriorityCache.h#L118](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L118) |
| `BlueStore::MempoolThread::MempoolCache` | abstract adapter: ledger, bins, `request_cache_bytes()` | [BlueStore.h#L2606](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2606) |
| `MetaCache` | the eight BlueStore metadata mempools (3.2) | [BlueStore.h#L2720](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2720) |
| `DataCache` | buffer cache bytes | [BlueStore.h#L2767](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2767) |
| `rocksdb_cache::ShardedCache` | `rocksdb::Cache` + `PriCache`, shards by key hash | [ShardedCache.h#L63](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/ShardedCache.h#L63) |
| `rocksdb_cache::BinnedLRUCache` | the block cache Ceph builds for RocksDB | [BinnedLRUCache.h#L377](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L377) |
| `OSDMemCache` | mon base: PRI1 only | [OSDMonitor.cc#L166](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L166) |
| `IncCache`, `FullCache` | incremental / full OSDMap caches | [OSDMonitor.cc#L240](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L240), [#L256](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L256) |
| `rbd::mirror::PriCache` | journal replay memory | [Mirror.cc#L129](https://github.com/ceph/ceph/blob/v21.3.0/src/tools/rbd_mirror/Mirror.cc#L129) |
| `rocksdb::Cache` | RocksDB's block-cache interface (ceph/rocksdb fork) | [cache.h#L366](https://github.com/ceph/rocksdb/blob/24ea35870fe9b3ba15285ec8746ba97ed5d67ff3/include/rocksdb/cache.h#L366) |
| `BlueStore::CacheShard` | shard base: lock, limits, age bins | [BlueStore.h#L1520](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1520) |
| `OnodeCacheShard` | onode shard interface | [BlueStore.h#L1610](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1610) |
| `LruOnodeCacheShard` | onode LRU with lazy pinning | [BlueStore.cc#L1093](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1093) |
| `BufferCacheShard` | buffer shard interface | [BlueStore.h#L1632](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1632) |
| `LruBufferCacheShard` | plain LRU buffers | [BlueStore.cc#L1235](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1235) |
| `TwoQBufferCacheShard` | 2Q buffers: `warm_in`, `hot`, `warm_out` | [BlueStore.cc#L1343](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1343) |
| `rocksdb_cache::CacheShard` | RocksDB shard interface | [ShardedCache.h#L32](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/ShardedCache.h#L32) |
| `BinnedLRUCacheShard` | one RocksDB shard: LRU, high-priority pool, bins | [BinnedLRUCache.h#L225](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L225) |
| `BinnedLRUHandle`, `Onode`, `Buffer` | the entries the shards order | [BinnedLRUCache.h#L59](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L59), [BlueStore.h#L1379](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1379), [BlueStore.h#L320](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L320) |

### 2.2 Sharding and the object graph

The caches are split into [`osd_num_cache_shards`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/osd.yaml.in#L950)
shards (default 32, independent of the op shards), created by
[`set_cache_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L9405). Each shard
has an onode cache and a buffer cache with their own locks, so op threads
don't contend. Each collection (PG) maps to one
shard. The shard lists only order objects for eviction; the objects themselves
hang off collections and onodes:

![A BlueStore cache shard and the Collection, Onode, ExtentMap, Blob object graph]({{ '/assets/images/ceph-prioritycache/object-graph.svg' | relative_url }})

Buffers hang off blobs, so objects sharing a blob (clones, snapshots) share
cached data.

### 2.3 Onode cache: LRU and pinning

An onode is **cached** while `OnodeSpace` holds it. Inside the cache it is
either **on the LRU** or **unlinked** (pinned). Two counters drive this:
[`nref`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1382) owns the memory, [`pin_nref`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1383) tracks users;
`pin_nref == 1` means only the `OnodeSpace` map still refers to the onode.

![Onode cache states: in LRU, pinned, evicted, removed]({{ '/assets/images/ceph-prioritycache/onode-pin-states.svg' | relative_url }})

1. **Miss.** [`OnodeSpace::add_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2064) inserts the onode and
   calls [`_add()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1105). The caller still holds its `OnodeRef`, so
   `pin_nref ≥ 2`: the onode is counted in `num` but not linked to the LRU.
   Extent-map shards load later, only for byte ranges an op touches.
2. **Use.** [`get()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4912) only bumps the two counters. An onode
   already on the LRU stays there while in use; nothing moves it on lookup.
3. **Release.** When [`put()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4917) drops `pin_nref` to 1,
   [`maybe_unpin()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1129) takes the shard lock: an unlinked onode goes
   to the LRU **head**; one already linked is moved to the head and re-binned.
   This is the only LRU touch, so the list is ordered by when each onode was
   last released.
4. **Trim.** [`_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1172) pops from the tail. An onode with
   `pin_nref == 1` is dropped from `OnodeSpace`; one with users is only
   unlinked and kept: it is now pinned until its last `put()`.
5. **Deleted while in use.** If `exists == false` when the last user leaves,
   `maybe_unpin()` removes the onode right away instead of returning it to
   the LRU.

```cpp
void Onode::get() { ++nref; ++pin_nref; }              // no lock, no list change

void Onode::put() {
  if (--pin_nref == 1) c->get_onode_cache()->maybe_unpin(this);
  if (--nref == 0) delete this;
}

// LruOnodeCacheShard; bin(o) is shorthand for o->cache_age_bin
void _add(Onode* o, int level) {                        // under the shard lock
  o->set_cached();
  if (o->pin_nref == 1) {                               // nobody else holds it
    (level > 0) ? lru.push_front(*o) : lru.push_back(*o);
    bin(o) = age_bins.front(); *bin(o) += 1;
  }
  ++num;                                                // counts pinned AND unpinned
}

void maybe_unpin(Onode* o) {
  lock the shard o->c maps to now;                      // a PG split may have moved it
  if (o->is_cached() && o->pin_nref == 1) {
    if (!o->lru_item.is_linked()) {
      if (o->exists) { lru.push_front(*o); bin(o) = age_bins.front(); *bin(o) += 1; }
      else           { --num; o->clear_cached(); o->c->onode_space._remove(o->oid); }
    } else if (o->exists) {                             // touch: head of LRU, newest bin
      lru.erase(lru.iterator_to(*o)); lru.push_front(*o);
      if (bin(o) != age_bins.front()) { *bin(o) -= 1; bin(o) = age_bins.front(); *bin(o) += 1; }
    }
  }
  unlock;
}

void _trim_to(uint64_t new_size) {                      // onode COUNT, not bytes
  if (new_size >= lru.size()) return;
  uint64_t n = num - new_size;                          // LRU may empty before n == 0
  while (n-- > 0 && lru.size() > 0) {
    Onode* o = &lru.back(); lru.pop_back();
    *bin(o) -= 1;
    if (o->pin_nref > 1) continue;                      // in use: unlink only, keep cached
    --num; o->clear_cached();
    o->c->onode_space._remove(o->oid);                  // drops the cache's ref
  }
}
```

`get()` never takes the shard lock and `put()` only on the `pin_nref` 2→1
edge. Pinning is lazy: `_trim_to()` discovers it when it reaches an onode
that still has users. `onodes_pinned` in `perf dump` is
[`num − lru.size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1208).

**Who pins an onode:**

| Holder | Held until |
|---|---|
| An op reading or writing the object | The op finishes with it |
| `TransContext` | The transaction is committed and finished, including deferred writes |
| Unflushed writes (`flushing_count > 0`) | They reach RocksDB; readers `flush()` and wait |
| Iterators and listings holding `OnodeRef`s | Released |

Pinning protects state RocksDB doesn't have yet: evicting and reloading an
onode with an uncommitted transaction would read stale metadata.

**Accounting:**

- The limit is an onode **count**: `meta_bytes / num_shards /`
  [`bytes_per_onode`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2761).
- Pinned onodes use the limit but can't be trimmed. With many in-flight writes,
  a shard sits above its limit and evicts everything evictable.
- Age bins count onodes (+1 per LRU onode); the meta cache converts counts to
  bytes with `bytes_per_onode`. Pinned onodes are in no counter.

### 2.4 Buffer cache

| Buffer state | Meaning |
|---|---|
| `writing` | Data of an uncommitted transaction. Off the 2Q lists, tagged with its `txc` ([`Buffer`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L320)) |
| `clean` | Valid data matching disk. On the 2Q lists, evictable |
| `empty` | No data: a placeholder, or a ghost (see 2.5) |

```
READ  _do_read(onode, off, len)
  1. map range → extents → blobs              (may load an extent-map shard)
  2. BufferSpace::read() → cached pieces       (hit: copy, _touch())
  3. missing pieces → device read → csum verify → decompress
  4. if buffered → did_read() inserts clean buffers

WRITE _do_write(...)
  1. data lands in a new or reused blob
  2. if buffered → Buffer(state=writing, txc)
  3. txc commits → Onode::finish_write(txc) → _finish_write():
     writing → clean (or dropped if FLAG_NOCACHE)
```

Code: [`_do_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L13138), [`_do_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L17851),
[`BufferSpace::read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1861), [`did_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L514),
[`Onode::finish_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5045), [`_finish_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1933),
[`FLAG_NOCACHE`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L347).

**Admission (fadvise):** reads are buffered by default
([`bluestore_default_buffered_read`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5655) `= true`), writes are not
([`bluestore_default_buffered_write`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5663) `= false`). `FADVISE_WILLNEED` forces caching;
`FADVISE_DONTNEED` and `NOCACHE` keep data out. The pool flag
`write_fadvise_dontneed` adds `DONTNEED` to every write on that pool.

**2Q eviction** stops one-pass scans from flushing hot data:

| List (2Q paper) | Holds data? | Policy | Gets |
|---|---|---|---|
| `warm_in` (A1in) | Yes | FIFO | Data seen once, recently |
| `warm_out` (A1out), **ghost** | No, keys only | FIFO | Data evicted from `warm_in` |
| `hot` (Am) | Yes | LRU | Data seen again after it was evicted |

![BlueStore 2Q buffer lifecycle: warm_in, warm_out ghost list, hot]({{ '/assets/images/ceph-prioritycache/buffer-2q.svg' | relative_url }})

A hit in `warm_in` doesn't move the buffer ([`_touch()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1499) only
re-bins its age): one quick re-read isn't proof of reuse. Only a return after
eviction promotes to `hot`.

### 2.5 Ghost list (`warm_out`)

**Creation.** When `warm_in` is over its share,
[`TwoQBufferCacheShard::_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1521) turns the tail buffer into
a ghost in place:

```cpp
Buffer *b = &*warm_in.rbegin();
b->state = Buffer::STATE_EMPTY;
b->data.clear();                       // bytes freed
warm_in.erase(...); warm_out.push_front(*b);
b->cache_private = BUFFER_WARM_OUT;    // remembers it was evicted
```

The `Buffer` stays in its blob's `BufferSpace`, so a later access to the range
finds it.

**When it runs.** `_trim_to()` has no timer of its own. Three
[`CacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1520) wrappers reach it, all under the shard lock:

| Wrapper | Trims to | Called from |
|---|---|---|
| [`_trim()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1550) | `max` | The end of every `BufferSpace` mutation: [`did_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L514) after a buffered read, [`write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L491) for every write (an unbuffered write inserts a `FLAG_NOCACHE` buffer that `_finish_write` drops), [`discard()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L481), and [`_finish_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1962) when the transaction commits |
| [`set_max()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1537) → [`_trim_some()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1557) | `max(num − 10, max)` | [`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5760) on every `MempoolThread` tick (50 ms), while `bluestore_cache_meta_evict_in_autotune` is on |
| [`flush()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1569) | 0 | [`_shutdown_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L19557) at unmount |

So ghosts are made on the I/O path, by the thread that just inserted a
buffer, and a new budget from `balance()` is enforced within one tick.
`_trim_some()` is written for the onode cache (evict at most
[`bluestore_cache_meta_evict_limit`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5135) = 10 entries per call); on
a buffer shard it compares a buffer count with a byte budget, so it reduces
to `_trim_to(max)`.

Measured on a v21.3.0 OSD (three OSDs, `osd_num_cache_shards` = 32, a uprobe
on `_trim_to` keyed by its return address, 30 s: 10 s idle, 10 s of 64 KiB
`rados bench` writes, 8 s of random reads; script
[`trimto.bt`]({{ site.baseurl }}/code/ceph/trimto.bt)):

| Thread | Return address in | Calls | Reconciles with |
|---|---|---|---|
| `bstore_mempool` | `_resize_shards()` | 19,008 per OSD | 594 ticks × 32 shards; same rate idle or loaded |
| `tp_osd_tp` | [`_do_alloc_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L17547), `_buffer_cache_write()` and `write()` inlined | 7,641 per OSD | one per object written, on every replica |
| `bstore_kv_final` | `_finish_write()` | 7,641 per OSD | the same writes, at commit |
| `tp_osd_tp` | [`_generate_read_result_bl()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L13032), `did_read()` inlined | 42,438 in all | 212,518 reads served; the rest were cache hits |

![A read over a ghost range inherits the WARM_OUT tag and lands in hot]({{ '/assets/images/ceph-prioritycache/ghost-discard-hint.svg' | relative_url }})

**Use: the discard hint.** There is no explicit ghost lookup. Promotion is a
side effect of replacing the ghost with real data:

```cpp
// BufferSpace::did_read(), after a device read fills a gap
uint16_t cache_private = _discard(cache, offset, bl.length());   // highest tag among
_add_buffer(cache,                                                // overlapped buffers
            new Buffer(this, Buffer::STATE_CLEAN, 0, offset, std::move(bl), 0),
            cache_private, 1, nullptr);

// TwoQBufferCacheShard::_add(), the "hint from discard" branch
switch (b->cache_private) {
case BUFFER_NEW:      b->cache_private = BUFFER_WARM_IN; warm_in.push_front(*b); break;
case BUFFER_WARM_IN:  warm_in.push_front(*b); break;
case BUFFER_WARM_OUT: b->cache_private = BUFFER_HOT;     // ghost hit: promote
                      [[fallthrough]];
case BUFFER_HOT:      hot.push_front(*b); break;
}
```

Tags are ordered [`NEW < WARM_IN < WARM_OUT < HOT`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1354), and
[`_discard()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1781) returns the largest one it removes;
[`_add_buffer()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1705) passes it to [`_add()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1367). Writes go
through `_discard()` too, so rewriting a recently evicted range also counts as
a ghost hit when the write is buffered.

**Sizing** (in [`_trim_to(budget)`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1521)):

```cpp
kin   = budget * bluestore_2q_cache_kin_ratio;     // warm_in byte share, 0.5
khot  = budget - kin;                              // hot byte share
if (hot_bytes < khot)        kin  += khot - hot_bytes;   // lend unused share
else if (warm_in_bytes < kin) khot += kin - warm_in_bytes;
avg   = buffer_bytes / (hot.size() + warm_in.size());
kout  = (budget / avg) * bluestore_2q_cache_kout_ratio;  // ghost COUNT, 0.5
```

The ghost list remembers roughly half as many buffers as the cache can hold
([`bluestore_2q_cache_kin_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5069) and
[`_kout_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5075) both default to 0.5).

| Aspect | Ghost |
|---|---|
| Data | None |
| Memory | The `Buffer` struct + map entry + list hook (on the order of a hundred bytes) |
| In the cache budget / age bins | No |
| Lifetime | Until pushed out of `warm_out`, or until its blob goes away with the onode |

Limits: ghosts die with their onode, so objects that drop out of the onode
cache quickly lose their history; promotion is per overlapping range.

### 2.6 RocksDB block cache

[`BinnedLRUCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc) is RocksDB's LRU cache with age bins added. Its
[`request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L764) asks at `PRI0` for the high-priority
pool (index and filter blocks) and it has no ghost list;
[`commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L803) applies the grant with `SetCapacity()`.

The `O` (onode) column family has its own `binned_lru` block cache in the
default [`bluestore_rocksdb_cfs`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5407), so it joins as a fourth
participant, `kv_onode`, with ratio
[`bluestore_cache_kv_onode_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5128) (0.04) and its own age bins
(section 4.4).

---

## 3. PriorityCache

### 3.1 Two jobs, one interface

- **Size the pie:** how many bytes all caches together may use (`tune_memory`).
- **Cut the pie:** how to split them, giving recently used data first claim
  whichever cache holds it (`balance`).

The [`Manager`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L118) only talks to caches through
[`PriCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L66), so the same code serves BlueStore and the monitor's
RocksDB cache.

| `PriCache` method | Meaning |
|---|---|
| [`request_cache_bytes(pri, total)`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L72) | "At this priority I need N more bytes" |
| [`set/add_cache_bytes(pri, n)`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L81) | Manager records grants per priority |
| [`commit_cache_size(total)`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L89) | Sum grants, round to a chunk, apply as new size |
| [`get_cache_ratio()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L97) | Tie-breaker weight when a level doesn't fit |
| [`shift_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L106), [`import_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L109), [`get_bins(pri)`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L115) | Age-bin bookkeeping |

```cpp
// BlueStore::MempoolThread::entry()
uint64_t min = store->osd_memory_cache_min, max = min;
uint64_t ltarget = (1.0 - store->osd_memory_expected_fragmentation) * store->osd_memory_target;
if (ltarget > store->osd_memory_base + min) max = ltarget - store->osd_memory_base;

binned_kv_cache       = store->db->get_priority_cache();            // default CF
binned_kv_onode_cache = store->db->get_priority_cache(PREFIX_OBJ);  // "O" CF, if it has its own
if (store->cache_autotune && binned_kv_cache != nullptr) {
  pcm = std::make_shared<PriorityCache::Manager>(store->cct, min, max, target, true, "bluestore-pricache");
  pcm->insert("kv",   binned_kv_cache, true);
  pcm->insert("meta", meta_cache,      true);
  pcm->insert("data", data_cache,      true);
  if (binned_kv_onode_cache != nullptr) pcm->insert("kv_onode", binned_kv_onode_cache, true);
}
```

[`entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5548), [`Manager::insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L160). BlueStore's
adapters are [`MempoolCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2606) with
[`MetaCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2720) and [`DataCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2767).

### 3.2 Who implements `PriCache`

[`PriCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L66)
has four concrete families in v21.3.0 (class tree and source index in 2.1).
Three of them go through an abstract middle class that owns the per-priority
bookkeeping (`cache_bytes[]`, `cache_ratio`, the bins where used); the request
logic sits in that base for BlueStore and the monitor, in the leaf for RocksDB.

They are registered under three `Manager` instances in three daemons:

```
PriorityCache::Manager
├─ ceph-osd   "bluestore-pricache"   BlueStore::MempoolThread   (3.3)
│   ├─ kv        BinnedLRUCache   RocksDB block cache, default column family
│   ├─ kv_onode  BinnedLRUCache   RocksDB block cache, "O" column family (if split)
│   ├─ meta      MetaCache        the BlueStore metadata mempools
│   └─ data      DataCache        BlueStore buffer cache
├─ ceph-mon   OSDMonitor::pcm        mon_memory_autotune
│   ├─ kv        BinnedLRUCache   MonitorDBStore's RocksDB block cache
│   ├─ inc       IncCache         incremental OSDMaps  (inc_osd_cache)
│   └─ full      FullCache        full OSDMaps         (full_osd_cache)
└─ rbd-mirror CacheManagerHandler    rbd_mirror_memory_autotune
    └─ JournalPlayer/<pool>/<prefix>  PriCache   one per replayed journal
```

| Implementation | Where | Meters | `request_cache_bytes(pri)` | `commit_cache_size()` |
|---|---|---|---|---|
| [`MetaCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2720), [`DataCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2767) (base [`MempoolCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2606)) | OSD | mempool bytes / buffer bytes, age bins per shard | PRI0: none. PRI1–10: one age window each. `LAST`: the remainder (3.2.1) | Rounds the sum to a chunk and stores it; the limit is applied later by `_resize_shards()` (3.6) |
| [`BinnedLRUCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L377) (base [`ShardedCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/ShardedCache.h#L63)) | OSD, MON | RocksDB `GetUsage()`, high-priority pool usage, age bins per shard | PRI0: high-pri pool (index/filter blocks), chunk-rounded. PRI1–10: bin window. LAST: usage − high-pri − binned | **Enforces itself**: `SetCapacity(new)` and `SetHighPriPoolRatio(PRI0 / new)` |
| [`IncCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L240), [`FullCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L256) (base [`OSDMemCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L166)) | MON | `get_bytes()` of one `osdmap_cache_t` | PRI1: all used bytes. Every other priority: `-EOPNOTSUPP` (treated as 0). No bins | Stores the chunk-rounded sum; `tick()` applies it with `set_bytes()` |
| [`rbd::mirror::PriCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/tools/rbd_mirror/Mirror.cc#L129) | rbd-mirror | nothing: a fixed `min`/`max` claim | `min` at a sliding base priority (starts PRI10, moves toward PRI0); `max − min` at PRI10 | Never called: the `Manager` only commits caches registered with perf counters. `run_cache_manager()` reads `get_cache_bytes()` and passes it to `handle_cache_rebalanced()` |

**BlueStore** keeps the request logic in the base class (3.2.1) and the
measurement in two pure virtuals that each leaf fans out over its own shard
array:

| | [`MetaCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2720) | [`DataCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2767) |
|---|---|---|
| Shards | `onode_cache_shards` | `buffer_cache_shards` |
| [`_get_used_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2731) | Sum of the `bluestore_cache_{onode,meta,other,buffer}` and `bluestore_{blob,extent,shared_blob,inline_bl}` mempools | Sum of each shard's [`_get_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1652) |
| [`_sum_bins(start, end)`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2746) | Onode **count** in the window × [`get_bytes_per_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2761) (= used bytes / onodes, min 2) | Buffer **bytes** in the window |
| `shift_bins()`, `set_bin_count()` | Forwarded to every onode shard | Forwarded to every buffer shard |
| Name | "BlueStore Meta Cache" | "BlueStore Data Cache" |

So a blob or extent never has an age of its own: its bytes ride on the onode
that owns it, through the average bytes-per-onode.

**RocksDB** [`BinnedLRUCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L377)
uses PRI0 for RocksDB's high-priority pool (index and filter blocks) and is
the only implementation whose commit enforces the grant itself (3.2.3). The
OSD gets this cache through [`RocksDBStore::get_priority_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/RocksDBStore.h#L531),
the monitor through [`MonitorDBStore::get_priority_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/MonitorDBStore.h#L68);
both hold the same object that RocksDB uses as its block cache.

**Monitor** caches skip aging entirely:
[`OSDMemCache::request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L176)
asks for its full usage at PRI1 (minus what that round already granted) and
`shift_bins()` is empty, so `balance()` is a ratio split of
`mon_memory_target` across three caches. The ratios are fixed by [`_set_cache_ratios()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L1056):
kv = `rocksdb_cache_size / mon_memory_target`, inc = full = half of the rest.
[`register_cache_with_pcm()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L1006)
builds the `Manager` with the same `base + fragmentation` arithmetic as
BlueStore, and every [`OSDMonitor::tick()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L5157)
runs `tune_memory()`, `balance()` and
[`_set_new_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/mon/OSDMonitor.cc#L5330).

**rbd-mirror** uses the `Manager` as a fair-share allocator, not as a cache
meter. Each `JournalPlayer` [registers](https://github.com/ceph/ceph/blob/v21.3.0/src/journal/JournalPlayer.cc#L86)
one `PriCache` with `min = 32 KiB × splay_width` and
`max = 2 × object size × splay_width`; the daemon-wide
[`CacheManagerHandler`](https://github.com/ceph/ceph/blob/v21.3.0/src/tools/rbd_mirror/Mirror.cc#L358)
owns the `Manager` (`reserve_extra = false`, perf counters off). After every
`balance()`, [`run_cache_manager()`](https://github.com/ceph/ceph/blob/v21.3.0/src/tools/rbd_mirror/Mirror.cc#L436)
hands the granted bytes to the player, which divides by `splay_width` and
aligns down to 4 KiB for its per-object fetch size
([`handle_cache_rebalanced()`](https://github.com/ceph/ceph/blob/v21.3.0/src/journal/JournalPlayer.cc#L827)),
and calls
[`prioritize()`](https://github.com/ceph/ceph/blob/v21.3.0/src/tools/rbd_mirror/Mirror.cc#L147),
which moves the base priority one step toward PRI0. A journal that has been
replaying longer therefore gets its minimum served earlier than a newcomer:
seniority instead of recency.

Two things follow from the table. The `Manager` never reads usage itself; a
cache may answer `request_cache_bytes()` with a measurement, a fixed claim, or
anything in between, and `balance()` treats them alike. And "commit" is a
contract about a number, not an action: three of the four implementations
leave enforcement to a caller that runs after `balance()`.

#### 3.2.1 `MempoolCache`: from measurement to request

The whole conversation between a BlueStore cache and the `Manager` is two
measurements, one ledger, and `request_cache_bytes()`, which turns the first
into a request by subtracting the second.

```
measured by the cache (leaf-specific)        written by the Manager (base class)
──────────────────────────────────────       ───────────────────────────────────
_get_used_bytes()      total footprint now    cache_bytes[PRI0..LAST]  grants in this
_sum_bins(start, end)  bytes last touched                              balance() pass
                       start..end intervals   get_cache_bytes(pri)     read one slot
                       (1 s each) ago
                                              get_cache_bytes()        sum of all slots
```

`cache_bytes[]` is a ledger the cache never writes. `balance()` zeroes the
slot at the start of each priority level, then `add_cache_bytes()` adds each
grant of that level's water-fill rounds (3.5). At `LAST` the slot is then
overwritten with the cache's ratio share of whatever is left
([`set_cache_bytes`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L403)),
so the `LAST` request only decides how much of the leftover is eaten before
that split. `get_cache_bytes(pri)` is "what I hold at this level", and the
no-argument sum is what `commit_cache_size()` rounds up to a chunk.

[`request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618)
is asked once per cache, per level, per round, and must answer with a delta:

```cpp
int64_t assigned = get_cache_bytes(pri);              // granted so far at this level
int64_t request;
switch (pri) {
case PRI0:  return -EOPNOTSUPP;                       // no "always keep" class
case LAST:  request = _get_used_bytes() - _sum_bins(0, get_bin_count()); break;
default:    request = _sum_bins(get_bins(pri - 1), get_bins(pri));       break;  // PRI1..PRI10
}
return request > assigned ? request - assigned : 0;
```

With the default bins `1 2 6 24 120 720`:

```
PRI1   _sum_bins(0, 1)       touched < 1 s ago
PRI2   _sum_bins(1, 2)       1-2 s
PRI3   _sum_bins(2, 6)       2-6 s           ... PRI6  _sum_bins(120, 720)
PRI7-10  bound 0             empty window -> 0
LAST   used - _sum_bins(0, 720)   whatever no ring slot counts: expired bytes,
                                  pinned onodes, the bytes-per-onode error
```

Two things are new here. `LAST` is not a window but a remainder, served
after every cache's every other level and then replaced by the ratio split
above; the bytes its water-fill took from the pool are not re-granted, which
is
[tracker #82836]({{ site.baseurl }}/storage/ceph-tracker-notes#14-prioritycache--memory-granted-at-the-last-priority-is-taken-from-the-pool-but-credited-to-no-cache);
§7 measures it.
And `-EOPNOTSUPP` at PRI0 says "this cache has no PRI0 class"; the RocksDB
cache, which does, returns a real number there.

#### 3.2.2 Who feeds the counters: the op path

`MempoolCache` only reads. Every bin count it sums is written, under the
shard lock, by whichever thread holds the onode or buffer at that moment:
the OSD op thread for lookups, reads and write staging, BlueStore's
[`kv_finalize`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L15564) thread when a transaction finishes
([`_finish_write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1933)
and the transaction's last `put()`). The mempool thread never promotes or
re-bins an entry; it only evicts from the tail ([`set_max()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1537) → [`_trim_some()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1557),
3.3) and samples the rest.

The LRU mechanics are in 2.3 and 2.4 and the per-hook bin updates in 4.3.
What matters here is *when* each event reaches a bin:

```
event (code path)                                   bin effect
──────────────────────────────────────────────────  ──────────────────────────────
onode hit      lookup() → get()                     none: keeps its last bin
onode miss     add_onode() → _add()                 none until first put()
onode release  put(), pin_nref 2→1 → maybe_unpin()  link: +1 bin 0
                                                    move: −1 old, +1 bin 0
buffer hit     BufferSpace::read() → _touch()       −len old, +len bin 0
buffer miss    did_read() → _add()                  +len bin 0
buffer write   BufferSpace::write()                 none: writing buffers uncounted
txc finished   _finish_write() → _add()             +len bin 0
```

Code:
[`lookup()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2088),
[`add_onode()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L2064),
[`put()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L4917),
[`BufferSpace::read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1861),
[`did_read()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L514),
[`write()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L491).

Two timings matter for the request path of 3.2.1:

- **Onodes are binned by their last release, not their current use.** A
  newly loaded onode, or one [`_trim_to()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1172) unlinked while pinned, is in no
  bin until its holder's last `put()`; a cache-hit onode keeps the bin of
  its previous release until then. [`_sum_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2616) therefore ages in-flight
  metadata by its last release, and the unbinned part surfaces in the
  `LAST` remainder, because [`_get_used_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2731) counts the mempool bytes of
  every onode.
- **Buffers are re-binned on the read itself, but written data counts late.**
  A writing buffer is on no 2Q list and not in [`buffer_bytes`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1635), and the
  [`_discard()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1781) inside `write()` frees the old clean bytes at once. So
  [`DataCache::_get_used_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2778) dips on an overwrite and recovers only when
  the transaction finishes, one transaction lifetime after the write.

#### 3.2.3 `BinnedLRUCache`: request and commit

RocksDB's block cache keeps three meters per shard and the `Manager` turns
them into two knobs. A block is in exactly one of the first two, decided
each time it is inserted or released:

```
meter (read by request_cache_bytes)         knob (written by commit_cache_size)
──────────────────────────────────────────  ──────────────────────────────────────
high_pri_pool_usage_   HIGH blocks placed   capacity_             EvictFromLRU()
                       while the ratio > 0
                                            high_pri_pool_ratio_  pool capacity =
age_bins[i]            every other block,                         capacity × ratio;
                       by last touch                              MaintainPoolSize()
                                                                  demotes overflow
usage_                 both + pinned handles
```

[`LRU_Insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L224)
runs on [`Insert()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L422) and again on every [`Release()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L382) of a hit, because
[`Lookup()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L349) unlinks the block while it is referenced. Each time it puts a
high-priority block in the pool if the ratio is non-zero, otherwise at the
head of the low-priority region and in bin 0. That re-run is what makes
"by last touch" true, and it lets a demoted block return to the pool on its
next hit.
[`MaintainPoolSize()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L266)
only demotes, adding the block's charge to its bin as it leaves the pool.
High priority itself needs
[`rocksdb_cache_index_and_filter_blocks_with_high_priority`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3594)
(default false), so by default no block qualifies and the pool stays empty,
even though the ratio is non-zero after the first [`balance()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L275) (the 64 MiB
PRI0 headroom below, divided by the capacity).

[`request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L764)
has the same shape as 3.2.1 with two differences:

```cpp
case PRI0: request = get_chunk(GetHighPriPoolUsage(), total_cache);        break;
case LAST: request = GetUsage() - GetHighPriPoolUsage()
                   - sum_bins(0, get_bin_count());                          break;
default:   request = sum_bins(get_bins(pri - 1), get_bins(pri));            break;
return request > assigned ? request - assigned : 0;
```

- **PRI0 is the pool, not a window**, and it is never zero:
  [`get_chunk()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L33)
  adds 64 MiB of headroom and rounds up to a chunk (1/256 of the tuned
  total, clamped to 4–64 MiB), so an empty pool still claims 64 MiB at the
  top priority. Blocks in the pool are never aged.
- **`LAST` subtracts the pool too.** What remains is mostly pinned handles
  (iterators, open table readers), which are in `usage_` but in no bin,
  plus blocks whose bin rotated off the ring.

[`commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L803)
is the only commit that enforces on the spot:

```cpp
new_bytes = get_chunk(get_cache_bytes(), total_bytes);  // ledger sum, rounded up
SetCapacity(new_bytes);                                 // per shard: evict tail to fit
SetHighPriPoolRatio(get_cache_bytes(PRI0) / new_bytes); // per shard: demote overflow
return new_bytes;                                       // == get_committed_size()
```

Both calls take each shard's mutex in turn, on the thread that runs
`balance()` (the mempool thread in the OSD). If the grant shrank below
usage, blocks are evicted right there, not a moment later in
[`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699) as for `MempoolCache` (3.6). The pool ratio is re-derived
from the PRI0 slot every pass. When that request was granted in full, the
pool capacity is at least 64 MiB above its usage, which lets it admit new
index blocks between passes; a short grant demotes the oldest pool blocks on
the spot. The pool capacity is split evenly across shards, whatever each
shard holds.

### 3.3 Control loop

BlueStore's [`MempoolThread`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2595) drives everything:

![PriorityCache control loop: tune_memory, shift_bins, balance, commit, resize shards]({{ '/assets/images/ceph-prioritycache/prioritycache-loop.svg' | relative_url }})

One tick of [`entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5548), every
[`bluestore_cache_trim_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5048) (50 ms): rotate bins if due
(1 s), `balance()` if due (5 s), `tune_memory()` if due (1 s, tcmalloc only),
then `_resize_shards()` unconditionally.

### 3.4 `tune_memory()`: size the pie

```cpp
mapped   = heap_size - pageheap_unmapped_bytes;          // from tcmalloc
new_size = clamp(tuned_mem, min_mem, max_mem);
if (mapped < target_mem)    // under target: grow toward max, slowly
  new_size += (1 - mapped / target_mem) * (max_mem - new_size);
else                        // over target: shrink toward min, fast
  new_size -= (1 - target_mem / mapped) * (new_size - min_mem);
tuned_mem = new_size;
```

([`Manager::tune_memory()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L119).) BlueStore's bounds, set in
[`entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5552):

- `min_mem` = [`osd_memory_cache_min`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3990) (128 MiB)
- `max_mem = (1 − osd_memory_expected_fragmentation) × target − osd_memory_base`
  = 0.85 × 4 GiB − 768 MiB ≈ **2.65 GiB** with defaults
  ([`osd_memory_target`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3913) 4 GiB, [`osd_memory_base`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3960)
  768 MiB, [`osd_memory_expected_fragmentation`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3974) 0.15). If that
  is not above `min_mem + base`, `max_mem = min_mem`.

![Cache size and mapped memory over 30 ticks for three non-cache usage levels]({{ '/assets/images/ceph-prioritycache/tune-memory-curves.svg' | relative_url }})

Growth slows as usage nears the target; shrinking is proportional to the
overshoot. With little non-cache memory the cache stops at `max_mem` and mapped
stays below target. When non-cache usage approaches the target, the cache
collapses toward `min_mem`, and RSS can stay above target: the Manager can't
shrink PG logs or op buffers. Without tcmalloc this step is skipped and the
total stays fixed.

### 3.5 `balance()`: cut the pie

[`balance()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L275) subtracts a small reserve (one
[`get_chunk()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L33) per cache), then walks priorities `PRI0 → LAST`,
asking every cache what it wants at each level:

| Priority | What a cache requests |
|---|---|
| `PRI0` | Must-keep bytes (RocksDB high-pri pool, [`BinnedLRUCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L764)); onode and buffer caches request 0 ([`MempoolCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618)) |
| `PRI1`…`PRI10` | Bytes in that age window (section 4), minus what it already holds there |
| `LAST` | Bytes older than the whole ring: used bytes minus all ring counters |

![Budget granted column by column across priority windows; the boundary window is split by ratio]({{ '/assets/images/ceph-prioritycache/allocation-grid.svg' | relative_url }})

Within a level, [`balance_priority()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L332) water-fills by ratio:

```cpp
void Manager::balance_priority(int64_t *mem_avail, Priority pri) {
  auto hungry = caches;
  double cur_ratios = sum of ratios of hungry;
  while (!hungry.empty() && *mem_avail > hungry.size()) {
    uint64_t assigned = 0; double new_ratios = 0;
    for (auto it = hungry.begin(); it != hungry.end();) {
      int64_t wants = it->second->request_cache_bytes(pri, tuned_mem);
      double ratio = cur_ratios > 0 ? it->second->get_cache_ratio() / cur_ratios
                                    : 1.0 / hungry.size();
      int64_t share = *mem_avail * ratio;
      if (wants > share) {                 // take the share, stay hungry
        it->second->add_cache_bytes(pri, share); assigned += share;
        new_ratios += it->second->get_cache_ratio(); ++it;
      } else {                             // satisfied: take what it wants, leave
        it->second->add_cache_bytes(pri, wants); assigned += wants;
        it = hungry.erase(it);
      }
    }
    *mem_avail -= assigned; cur_ratios = new_ratios;
  }
  if (pri == LAST)                         // leftover goes out by ratio
    for (auto& c : caches) c.second->set_cache_bytes(LAST, *mem_avail * c.second->get_cache_ratio());  // overwrites the LAST water-fill
}
```

Worked example: 100 MB at one level, v21.3.0 default ratios kv 0.45, meta
0.45, kv_onode 0.04, data 0.06. The caches want 12, 60, 3 and 30 MB.

![Water-filling 100 MB across kv, meta, kv_onode and data over three rounds]({{ '/assets/images/ceph-prioritycache/waterfill.svg' | relative_url }})

Ratios only matter under contention: a cache that wants less than its share
gets exactly that, and the rest flows to hungrier caches.

### 3.6 Commit and enforce

| Cache | How the size takes effect |
|---|---|
| `kv`, `kv_onode` | [`commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L803) → `SetCapacity()` plus the high-pri pool ratio; RocksDB evicts internally |
| `meta` | [`commit_cache_size()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2665) rounds the grant to a chunk; [`_resize_shards()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5699): `meta_bytes / num_shards / avg_bytes_per_onode` → [`set_max()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1537) per shard |
| `data` | same; `_resize_shards()`: `data_bytes / num_shards` → `set_max()` per shard |

Shards trim to their new limits at once: `set_max()` calls
[`_trim_some()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1557) when
[`bluestore_cache_meta_evict_in_autotune`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5156) is on (the default);
otherwise at their next insert.

---

## 4. Age bins

Age binning is one commit:
[`5635183`](https://github.com/ceph/ceph/commit/5635183833727b09a645399dd098bc3118ddd4ba)
"common/PriorityCache: Implement Cache Age Binning" by Mark Nelson, written
in October 2020 and merged through
[PR #43299](https://github.com/ceph/ceph/pull/43299) into Quincy (v17.1.0).
It touches ten files for about 500 lines. This section reads that commit:
why it was needed (4.1), what an age bin is (4.2), how the commit builds it
(4.3) and the knobs it added (4.4). Line references are to v21.3.0; where
the code moved since, the text says so.

### 4.1 Motivation

**Before the commit, age did not exist for the Manager.** The onode and
buffer caches reported all of their bytes at PRI1, and the RocksDB cache
everything outside its high-priority pool; the comment the commit deletes
from `MempoolCache` says it plainly: *"All cache items are currently shoved
into the PRI1 priority"*.
With one level there is nothing to prioritise, so `balance()` could only
split the total by the fixed ratios `bluestore_cache_meta_ratio` /
`kv_ratio` / `data_ratio`:

```
before 5635183                           after 5635183
──────────────────────────────           ──────────────────────────────────────
cache → Manager:                         cache → Manager:
  "PRI1: everything I hold"                "PRI1: 20 MB   (touched < 1 s ago)
                                            PRI2:  8 MB   (1-2 s)
                                            PRI3: 13 MB   (2-6 s)
                                            ...
                                            LAST: everything older than 12 min"

Manager:                                 Manager:
  split PRI1 by ratio                      fill PRI1 of every cache, then PRI2
  meta .45 / kv .45 / kv_onode .04 / rest  of every cache, ...; the ratio only
                                           breaks the tie at the level that
                                           does not fit (§5)
```

**The problem a fixed ratio has.** Each cache keeps its own LRU, but nothing
compares the tail of the onode cache with the tail of the buffer cache. After
a workload shift the ratio keeps cold bytes in one cache while evicting hot
bytes from the other:

![Fixed 50/50 split evicts hot onodes and keeps cold data; age bins keep the hot onodes]({{ '/assets/images/ceph-prioritycache/fixed-vs-age-bins.svg' | relative_url }})

Operators tuned `bluestore_cache_meta_ratio` by hand, and onode misses were a
common performance complaint. The option text the commit adds states the
goal: group entries by when they were last used so that *"Ceph's priority
cache balancing code can make better decisions about which caches should
receive priority based on the relative ages of items in the caches"*.

**Why age is the right currency:**

- It **simulates one global LRU without merging caches**: memory goes first to
  the most recently used bytes, whichever cache holds them. Each cache keeps its
  own lists and locks.
- **Recency predicts hits** under LRU-like access, so allocating by recency
  approximately maximises total hit rate without measuring miss-ratio curves.
- It is **cache-agnostic**: any cache that can report bytes per age window can
  join. RocksDB's block cache, a foreign LRU, joined with the same commit.

**Why bins, not timestamps:**

| Operation | Cost |
|---|---|
| Insert or touch | O(1): point at newest counter, adjust two counters |
| Time passes | O(1): push one counter, drop the oldest |
| Manager query | O(number of priority levels) |

Bins are 1 s apart while rebalancing runs every 5 s, so finer timing would
not change decisions.

### 4.2 What an age bin is

An age bin is a **one-second bucket**. Every cached entry belongs to the
bucket of the second in which it was last inserted or touched. The bucket does not hold the entries; it holds one number: how many
bytes (for the onode cache, how many onodes) currently belong to it. A cache
can then answer "how much of me was last used 2 to 6 seconds ago" by adding
four numbers, without walking any list.

```
time ─────────────────────────────────────────────────────────────►  now
          │ bin 719 │  ...  │ bin 3 │ bin 2 │ bin 1 │ bin 0 │
age       │ ~12 min │       │ 3-4 s │ 2-3 s │ 1-2 s │ < 1 s │   of last touch
bytes     │  3 MB   │       │ 12 MB │  1 MB │  8 MB │ 20 MB │
          └─────────┴───────┴───────┴───────┴───────┴───────┘
      falls off ◄──                                   ◄── new empty bin
      once a second                                       pushed once a second

  entry inserted or touched   → leaves its old bin, joins bin 0
  entry evicted or resized    → its bin's number changes
  bin falls off the ring      → the bytes in it stop being counted anywhere
```

The ring is a `boost::circular_buffer` of counters
([`age_bins`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1530)),
one per
[`bluestore_cache_age_bin_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5180)
(1 s), as long as the largest bin bound: **720 counters** (12 minutes) with
defaults. Each entry keeps a `shared_ptr` to its counter
([`Onode::cache_age_bin`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1408),
[`Buffer::cache_age_bin`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L364),
[`BinnedLRUHandle::age_bin`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L60)).

```cpp
boost::circular_buffer<std::shared_ptr<int64_t>> age_bins;   // bin 0 = age_bins[0]

// insert, or move to head:
entry->age_bin = age_bins.front(); *entry->age_bin += entry->bytes;
// evict:
*entry->age_bin -= entry->bytes;
// shift_bins(), once per interval, O(1):
age_bins.push_front(make_shared<int64_t>(0));   // oldest counter falls off
// Manager asks for PRIn:
sum(age_bins[start .. end))
```

[`shift_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1576),
[`sum_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1588).

![Ring of per-interval counters, entries pointing at their counter, and the mapping to PRI1 through LAST]({{ '/assets/images/ceph-prioritycache/age-bins-ring.svg' | relative_url }})

The `shared_ptr` is the trick. When a counter falls off the ring, the entries
that point at it keep it alive, so their bytes simply stop being inside any
window. No entry carries a timestamp and nothing walks the cache; "older than
12 minutes" is whatever `_get_used_bytes()` has that the ring does not.

#### 4.2.1 Who owns the ring, who owns a counter

The ring is per **shard**, never per cache. `MempoolCache` owns no ring; it
owns only the window map that says where each priority's window ends.

```
MetaCache / DataCache      bins[PRI1..PRI10]       window END indexes (1 2 6 24 120 720)
  └─ onode / buffer shard  age_bins                 ring of counters, age_bins[0] = newest
       └─ Onode / Buffer   cache_age_bin            shared_ptr to one counter in a ring
BinnedLRUCache → BinnedLRUCacheShard.age_bins → BinnedLRUHandle::age_bin   same shape
```

| Layer | Written by | Read by |
|---|---|---|
| [`MempoolCache::bins[]`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2608) | [`import_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2694) once per second from the option vector ([`set_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2680) exists for the `Manager`, but nothing calls it) | [`request_cache_bytes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2618) to pick `[bins[pri-1], bins[pri])` |
| [`CacheShard::age_bins`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1530) | `set_bin_count(max)` → `set_capacity`; [`shift_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1576) → `push_front(make_shared(0))` | `sum_bins(start, end)` under the shard lock |
| [`Onode::cache_age_bin`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1408), [`Buffer::cache_age_bin`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L364) | re-pointed to `age_bins.front()` by [`_add`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1105) (onode: only when it links), buffer [`_touch`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1499), onode [`maybe_unpin`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1129) (after `−= n` on the old counter); decremented by [`_rm`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1117), [`_trim_to`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1172), [`_adjust_size`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1486) | nothing reads the pointer itself |

The counter is a heap `int64_t` (`uint64_t` in the RocksDB cache) with two
kinds of owner, the ring slot and every entry binned there. Entries hold the
counter, not a position, so rotation never visits an entry. Once the slot is
gone, a later `_rm` writes into an orphan counter that [`sum_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1588) never
reads; without the `shared_ptr` that would be a use-after-free. The counter
is freed when the slot is overwritten *and* the last entry pointing at it is
evicted or re-pointed.

Two edges. The ring starts with one slot and grows by one per `shift_bins()`
(nothing calls [`set_bin_count()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1584) before the mempool thread's first tick), so
for 12 minutes after mount the old windows read 0 and everything older than
the ring falls into `LAST`. And after a PG split,
[`TwoQBufferCacheShard::_move()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1456)
keeps the buffer's old pointer, so the moved bytes stay counted in the
*source* shard's ring and are later changed under the destination shard's
lock. The LRU buffer shard re-points through [`_add()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1246); a moved onode is
unlinked by [`_rm()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1117) and re-binned in the destination ring by the
[`maybe_unpin()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1129) that follows when [`split_cache()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5435) drops its references.

### 4.3 Design approach: what the commit adds

The commit changes four layers; the two other `PriCache` users get no-op stubs:

```
 PriCache interface  +shift_bins() +import_bins() +set_bins() +get_bins()     PriorityCache.h
 Manager             +shift_bins(): fan out to every registered cache          PriorityCache.cc
        ▲                                   ▲
        │                                   │ every bin interval (1 s), from MempoolThread
 ┌──────┴────────────────┬──────────────────┴──────┐
 │ MempoolCache          │ ShardedCache            │ OSDMemCache, rbd-mirror PriCache:
 │  bins[LAST+1]         │  bins[LAST+1]           │ four empty stubs, get_bins() = 0
 │  request_cache_bytes  │  (BinnedLRUCache:       │ (unchanged behaviour)
 │  rewritten per window │   request rewritten)    │
 └──────────┬────────────┴───────────┬─────────────┘
            ▼                        ▼
 CacheShard (onode, buffer)     BinnedLRUCacheShard          one ring per shard,
   age_bins ring                  age_bins ring              under the shard's own lock
   +shift_bins +sum_bins          +shift_bins +sum_bins
   +get/set_bin_count             +get/set_bin_count
            ▲                        ▲
 Onode::cache_age_bin           BinnedLRUHandle::age_bin     entry → its counter
 Buffer::cache_age_bin
```

**1. Interface.** Four pure virtuals on
[`PriCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.h#L106)
and a
[`Manager::shift_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L324)
that forwards to each cache. The Manager does not know what a bin is; it only
rotates them on request. Caches that do not age (the monitor's OSDMap caches,
rbd-mirror's journal budgets) implement the four as no-ops and keep working
as before.

**2. Per-shard ring.** One ring per
[`CacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L1520)
and per
[`BinnedLRUCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.h#L374),
under the lock the shard already has; the `PriCache` adapters fan out over
their shard arrays and add the results (4.2.1).

**3. Hooks in every cache.** Each place where an entry enters, leaves, moves
to the head of its list, or changes size now also updates a counter. The
table lists the commit's hooks:

| Cache | Counter unit | Hooks |
|---|---|---|
| [`LruOnodeCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1093) | onodes | `_add` +1 at bin 0, `_rm` −1, `_pin` −1 (a pinned onode leaves the ring), `_unpin` +1 at bin 0, `_trim_to` −1 |
| [`LruBufferCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1235) | bytes | `_add`, `_rm`, `_adjust_size` (±delta), `_touch` (move to bin 0), `_trim_to` |
| [`TwoQBufferCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1343) | bytes | same plus `_move`; only buffers with data count, so `warm_out` ghosts (§2.5) never enter a bin |
| [`BinnedLRUCacheShard`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L224) | charge | `LRU_Insert` / `LRU_Remove` for low-priority blocks only; `MaintainPoolSize` adds a block to its bin when it is demoted out of the high-priority pool |

Index and filter blocks are binned only while outside the high-priority
pool; inside it they are PRI0 (membership rules in 3.2.3).

v21.3.0 replaced `_pin`/`_unpin` with lazy pinning (§2.3): `_trim_to()` unlinks (−1) and
[`maybe_unpin()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L1129)
links (+1 at bin 0) or re-bins an already linked onode on release.

**4. `request_cache_bytes()` rewritten.** The one-level answer becomes the
per-window answer of 3.2.1. Before the commit the whole switch was:

```cpp
switch (pri) {
case PRI1: request = _get_used_bytes(); break;   // everything, at one level
default:   break;                                // every other level: -EOPNOTSUPP
}
```

[`BinnedLRUCache`](https://github.com/ceph/ceph/blob/v21.3.0/src/kv/rocksdb_cache/BinnedLRUCache.cc#L764)
gets the same rewrite with the high-priority pool subtracted.
Two side changes in the RocksDB cache: PRI0 is now requested as a whole chunk
so the high-priority pool can grow independently of the binned LRU below it,
and a "+10 % of reserved bytes" fudge in `commit_cache_size()` is dropped.

**5. Rotation and configuration.**
[`MempoolThread::entry()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5610)
gains one more timer beside balance and resize. Once per bin interval it
re-imports the four bin lists and calls `pcm->shift_bins()`:

```
every 50 ms tick of MempoolThread
  ├─ bin rotation due (1 s)?   import_bins(kv, kv_onode, meta, data); pcm->shift_bins()   ← new
  ├─ balance due (5 s)?        set ratios; pcm->balance()
  ├─ resize due (1 s)?         pcm->tune_memory()
  └─ _resize_shards()
```

Five options are added: the interval and one 10-element list per cache
(4.4). [`_set_cache_sizes()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6155)
parses the lists once at mount; a short list leaves the remaining priorities
at 0. The per-interval re-import therefore always imports the same vectors.
A runtime change is never picked up: the commit registers the tracked keys as
[`bluestore_cache_kv_age_bins`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L5902)
and so on, while the options are named `bluestore_cache_age_bins_kv`, and
`handle_conf_change()` has no branch for them anyway. Still so in v21.3.0.

**Design choices and why:**

| Choice | Why |
|---|---|
| A counter per bin, a `shared_ptr` per entry | No timestamp per entry and no cache walk; expiry is free (4.2). |
| One ring per shard, under the shard lock | No new lock on the hot path. `sum_bins()` takes each shard lock briefly, once per priority level and water-fill round of `balance()`. |
| Onode ring counts entries, buffer rings count bytes | The onode shard already counts entries; bytes per onode vary with blob and extent size, so the average is applied once at request time. |
| Bin bounds as end indexes, ten slots | Maps directly onto PRI1–PRI10; a 0 disables a level; ring capacity = largest bound, one pointer per second. |
| Bin interval (1 s) separate from balance interval (5 s) | Window resolution without more balancing work. |
| High-priority RocksDB blocks outside the ring | Index and filter blocks keep their own pool at PRI0; a demoted block joins the ring at that moment. |

### 4.4 Bin lists and defaults

Defaults for `kv`, `meta` and `data`: `1 2 6 24 120 720 0 0 0 0`
([options](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5199)), 1 s interval:

![All twelve priority levels and the counters each covers]({{ '/assets/images/ceph-prioritycache/age-bins-all.svg' | relative_url }})

The option is a list of **end indexes**; each window starts where the previous
one ended:

```
PRIn = counters [ bounds[n-2], bounds[n-1] )   (PRI1 starts at 0)
ring size = max(bounds)
```

Spare levels `PRI7`–`PRI10` can be used with a longer list, e.g.
`1 2 6 24 60 120 300 720 1800 3600` (ring of 3600 counters). Each cache has its
own list ([`bluestore_cache_age_bins_kv`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5199),
[`_kv_onode`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5219), [`_meta`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5239), [`_data`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5259)),
parsed by [`import_bins()`](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.h#L2694). `kv_onode` defaults to
`0 0 0 0 0 0 0 0 0 720`: one window at `PRI10` covering the whole 12-minute
ring, so onode KV blocks are served after every other cache's windows and
before `LAST`. Window length scales with the interval: at 2 s, the same 720
counters cover 24 minutes.

**Why growing windows (1, 2, 6, 24, 120, 720 s):** 1 s vs 2 s says a lot about
the hot working set; 300 s vs 310 s says nothing. Log-like windows give fine
resolution where it matters and cover 12 minutes with few levels.

**Why per-cache lists:** misses cost differently.

| Miss in | Cost |
|---|---|
| Data buffer | One device read |
| Onode | RocksDB lookup, decode, maybe more KV reads for extent-map shards |
| Index/filter block | Slows every KV lookup (kept at `PRI0`) |

Stretching meta's windows lets an older onode compete like a younger buffer.

**Limits:** scans look recent for a few seconds (2Q and fadvise handle that
inside the cache); bins count bytes, not value; the split reacts rather than
predicts.

---

## 5. Evicting the globally oldest bytes

PriorityCache never picks victims itself. The Manager hands out budgets window
by window, youngest first, until memory runs out; each cache trims its own LRU
tail to its budget. Together this approximates global oldest-first eviction.

### 5.1 Running sum (one cache)

Selection is by counter **index** (age), never by counter value. The running
sum at `n` is the total bytes `n` intervals old or younger: the memory needed
to keep everything touched in the last `n + 1` seconds. Budget 30 MB:

| n (age, s) | 0 | 1 | 2 | 3 | 4 | 5 |
|---|---|---|---|---|---|---|
| c[n] (MB) | 4 | 12 | 1 | 10 | 8 | 20 |
| Running sum | 4 | 16 | 17 | 27 | **35** | 55 |
| Decision | keep | keep | keep | keep | 3 of 8 | evict |

Picking the smallest `c[n]` would evict 1 MB of 2-second-old data and keep the
20 MB at age 5.

### 5.2 Multiple caches

Ages line up across caches because every cache rotates on the same tick. Sum
the caches at each age, take the running sum of the total, and find one
**global boundary**:

| Age (s) | 0 | 1 | 2 | 3 | 4 | 5 |
|---|---|---|---|---|---|---|
| kv | 2 | 5 | 1 | 4 | 2 | 6 |
| meta | 1 | 4 | 0 | 3 | 2 | 4 |
| kv_onode | 0 | 1 | 0 | 1 | 1 | 2 |
| data | 1 | 2 | 0 | 2 | 3 | 8 |
| **Total** | 4 | 12 | 1 | 10 | 8 | 20 |
| **Running sum** | 4 | 16 | 17 | 27 | **35** | 55 |

![Per-cache bytes by age, totals, running sum, and the global boundary at age 4]({{ '/assets/images/ceph-prioritycache/global-boundary.svg' | relative_url }})

Ages 0–3 cost 27 MB; the remaining 3 MB of age 4 is split by the default
ratios (0.45 / 0.45 / 0.04 / 0.06):

| Cache | Kept (ages 0–3) | Share of age 4 | Limit | Evicted |
|---|---|---|---|---|
| kv | 12 | 1.35 | 13.35 | 0.65 of age 4 + all of age 5+ (6.65) |
| meta | 8 | 1.35 | 9.35 | 0.65 of age 4 + all of age 5+ (4.65) |
| kv_onode | 2 | 0.12 | 2.12 | 0.88 of age 4 + all of age 5+ (2.88) |
| data | 5 | 0.18 | 5.18 | 2.82 of age 4 + all of age 5+ (10.82) |
| **Sum** | 27 | 3.00 | **30.00** | |

The evictions (6.65 / 4.65 / 2.88 / 10.82) are not in a 45:45:4:6
proportion: **age decides almost everything, ratio only breaks the tie at the
boundary**. (`kv_onode` is drawn with the same windows as the others; with
its default bin list it would request nothing before `PRI10`.) Ratios
matter in three places only: the boundary window, spare memory at `LAST`, and
fixed mode with autotune off.

All caches share one age cutoff, with four sources of difference:

| Source | Effect |
|---|---|
| The boundary is a window | Ratio decides how far into it each cache keeps data |
| Per-cache bin settings | Shared cutoff is a priority level: an *effective* age |
| `PRI0` | Kept regardless of age |
| Inexact trim | Pinned entries skipped, 2Q isn't strict LRU, limits change every 5 s |

### 5.3 From cache limits to shard limits

The 30 MB above is `tuned_mem`. With 4 shards:

```
30 MB total
 ├─ kv        13.35 MB → RocksDB capacity (its own internal shards)
 ├─ meta       9.35 MB → ÷ 4 = 2.34 MB per shard → onode count
 ├─ kv_onode   2.12 MB → capacity of the O column family's block cache
 └─ data       5.18 MB → ÷ 4 = 1.30 MB per shard → 2Q byte limit
```

The `c[n]` values were already cache-wide (summed over shards). The even shard
split is not age-aware: if meta's 8 MB of young data is spread 3.5 / 2 / 1.5 / 1
over the shards, shard 0 evicts about 1.2 MB of data younger than 4 s while
other shards keep older data. Load is usually even because PGs spread across
shards; this is the price of no cross-shard locking. Budgets are per OSD
process: OSDs on one host don't share memory.

### 5.4 Pseudocode

The cache side, the Manager's `balance()`, and the driver (`balance_priority`
is in 3.5):

```python
PRI0, PRI1, ..., PRI10, LAST = range(12)

class Counter:                    # one per interval, shared, ref-counted
    bytes = 0

class Cache:
    def __init__(self, bounds, ratio):
        self.bounds = bounds                     # [1, 2, 6, 24, 120, 720, 0, 0, 0, 0]
        self.ring = deque([Counter()], maxlen=max(bounds))
        self.lru = LinkedList()                  # head = most recently used
        self.used = 0; self.limit = 0
        self.grant = [0] * 12; self.ratio = ratio

    def _attach(self, e): e.bin = self.ring[0]; e.bin.bytes += e.size
    def _detach(self, e): e.bin.bytes -= e.size  # works after the counter left the ring

    def insert(self, e):
        self.lru.push_front(e); self.used += e.size; self._attach(e); self.trim()

    def touch(self, e):
        self.lru.move_to_front(e); self._detach(e); self._attach(e)

    def trim(self):                              # evict own oldest until under budget
        e = self.lru.tail()
        while self.used > self.limit and e is not None:
            prev = e.prev
            if not e.pinned:
                self.lru.remove(e); self._detach(e); self.used -= e.size; free(e)
            e = prev

    def shift_bins(self):
        self.ring.appendleft(Counter())

    def bytes_in(self, start, end):
        return sum(self.ring[i].bytes for i in range(start, min(end, len(self.ring))))

    def request(self, pri):
        if pri == PRI0:
            want = 0
        elif pri == LAST:
            want = self.used - self.bytes_in(0, len(self.ring))
        else:
            start = 0 if pri == PRI1 else self.bounds[pri - 2]
            end = self.bounds[pri - 1]
            want = self.bytes_in(start, end) if end > start else 0
        return max(0, want - self.grant[pri])

def balance(mgr):
    avail = mgr.tuned_mem - reserve(len(mgr.caches))
    for c in mgr.caches: c.grant = [0] * 12
    for pri in range(PRI0, LAST + 1):            # youngest windows first
        avail = mgr.balance_priority(pri, avail)
    for c in mgr.caches:
        c.limit = round_up_to_chunk(sum(c.grant))
        c.trim()

def mempool_thread(mgr):
    while running:
        now = clock()
        if due(now, "bins", 1.0):    [c.shift_bins() for c in mgr.caches]
        if due(now, "balance", 5.0): balance(mgr)
        if due(now, "resize", 1.0):  mgr.tune_memory()
        sleep(min_interval)
```

### 5.5 Why not evict globally directly

The exact approach compares cache tails at eviction time:

```python
def evict_globally_oldest(caches, bytes_needed):
    while bytes_needed > 0:
        victim = max(caches, key=oldest_nonempty_bin_index)
        with victim.lock:
            bytes_needed -= victim.evict_tail()
```

| Direct global eviction | Budget + local trim (Ceph) |
|---|---|
| Looks at every cache and shard: many locks on the I/O path | Each shard trims under its own lock |
| Decision on every insert under pressure | Decision every 5 s; eviction is a tail pop |
| Fast oscillation between caches | Smooth budgets; ratios damp the boundary |
| Needs a comparable per-entry age | Needs only per-window byte sums |

The price: one window of fuzziness at the boundary, and up to 5 s of lag after
a workload shift.

---

## 6. Tuning and observability

| Option | Default | Role |
|---|---|---|
| [`osd_memory_target`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3913) | 4 GiB | Total memory goal per OSD |
| [`bluestore_cache_autotune`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5146) | true | Enable PriorityCache |
| [`osd_memory_cache_min`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3990) | 128 MiB | Floor for the total cache |
| [`osd_memory_base`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3960) | 768 MiB | Assumed non-cache base usage |
| [`osd_memory_expected_fragmentation`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L3974) | 0.15 | Assumed allocator fragmentation |
| [`osd_memory_cache_resize_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L4005) | 1 s | `tune_memory` period |
| [`bluestore_cache_autotune_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5168) | 5 s | `balance` period |
| [`bluestore_cache_age_bin_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5180) | 1 s | Age-bin rotation |
| [`bluestore_cache_trim_interval`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5048) | 0.05 s | `MempoolThread` tick |
| [`bluestore_cache_age_bins_*`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5199) | `1 2 6 24 120 720 0 0 0 0` (kv, meta, data); `0 0 0 0 0 0 0 0 0 720` (kv_onode) | Window bounds per cache |
| [`bluestore_cache_kv_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5120), [`_meta_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5112), [`_kv_onode_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5128) | 0.45 / 0.45 / 0.04; data gets the rest | Tie-breaker ratios; fixed split when autotune is off |
| [`bluestore_cache_meta_evict_in_autotune`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5156) | true | Trim shards right at `set_max()` |
| [`bluestore_cache_size_hdd`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5092) / [`_ssd`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5102) | 1 GiB / 3 GiB | Fixed total, autotune off only |
| [`bluestore_2q_cache_kin_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5069) / [`_kout_ratio`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5075) | 0.5 / 0.5 | 2Q `warm_in` share / ghost count |
| [`bluestore_default_buffered_read`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5655) / [`_write`](https://github.com/ceph/ceph/blob/v21.3.0/src/common/options/global.yaml.in#L5663) | true / false | Buffer cache admission |

| Check | Command |
|---|---|
| Memory by pool | `ceph daemon osd.N dump_mempools` |
| Heap | `ceph tell osd.N heap stats` |
| PriorityCache grants | `ceph daemon osd.N perf dump`: sections `bluestore-pricache:kv`, `:meta`, `:data`, `:kv_onode` with `pri0_bytes` … `committed_bytes` ([names](https://github.com/ceph/ceph/blob/v21.3.0/src/common/PriorityCache.cc#L184)) |
| Onode cache | `bluestore.onodes`, `onodes_pinned`, `onode_hits` / `onode_misses` ([counters](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6558)) |
| Buffer cache | `bluestore.buffer_hit_bytes` / `buffer_miss_bytes` ([counters](https://github.com/ceph/ceph/blob/v21.3.0/src/os/bluestore/BlueStore.cc#L6590)) |
| cephadm targets | `ceph orch ps` (`MEM LIMIT` column) |

Reading the signals:

- Large `bluestore_cache_*` mempools are normal. Large `osd_pglog` or
  `buffer_anon` mean non-cache memory is squeezing the cache.
- High `onodes_pinned` with rising `onode_misses`: in-flight writes are taking
  the onode budget.
- Low onode hit ratio on RGW or CephFS metadata pools: the target is too small
  for the onode working set.

---

## 7. A case: who gets the memory at the last priority

At `LAST`, `balance_priority()` overwrites what its rounds granted (§3.5),
and those bytes belong to no cache
([tracker #82836]({{ site.baseurl }}/storage/ceph-tracker-notes#14-prioritycache--memory-granted-at-the-last-priority-is-taken-from-the-pool-but-credited-to-no-cache)).

| Fix | What it does |
|---|---|
| [PR #73570](https://github.com/ceph/ceph/pull/73570) | Keeps the grant. |
| Adam Kupczyk's proposal in review | "this block should be executed only when `pri != LAST`", that is, skip the rounds at `LAST` and split everything by ratio. |

Both stop the loss. They differ in one thing, and this section measures it.
The PR is still under review.

### 7.1 The case in one view

At `LAST`, does a cache's request count?

| | Rounds at `LAST` | Then | A request at `LAST` is |
|---|---|---|---|
| `main` | run | ratio share **overwrites** the grant | granted, then lost |
| PR #73570 | run | ratio share is **added** to the grant | granted and kept |
| Adam's variant | skipped | ratio share is set | never read |

1. Since Cache Age Binning, every cache asks at `LAST` for the entries it
   holds that are older than its last age bin (§7.2).
2. On `main` that grant is erased: 193 to 241 MiB per OSD in this test
   belonged to no cache (§7.4).
3. The PR keeps the grant, so old entries stay when memory is left. Adam's
   variant ignores the request, so a cache keeps old entries only up to its
   ratio share (§7.3).
4. With many small objects the old entries are onodes. The PR cut onode
   misses by 62 %, Adam's variant by 15 % (§7.4).
5. Adam's variant is simpler and matches the manager's own comments; the PR
   matches what the caches ask for (§7.5, §7.6).

### 7.2 What a cache asks for at `LAST`

An entry whose age bin has shifted off the end (older than 12 minutes with
the defaults, §4.4) is not evicted. It stays in the cache and is no longer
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

### 7.3 The two fixes on one example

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

How the PR gets there, by the rounds of §3.5:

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

### 7.4 The measurement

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
sets aside at this pool size: one `get_chunk()` per cache (§3.5), 64 MiB
plus one 8 MiB chunk, for four caches.

### 7.5 The trade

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

### 7.6 What the code says about the intent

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

### 7.7 Takeaways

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

---

## 8. References

**Replacement algorithms**

- T. Johnson, D. Shasha. *2Q: A Low Overhead High Performance Buffer Management
  Replacement Algorithm.* VLDB 1994.
  [PDF](https://www.vldb.org/conf/1994/P439.PDF)
- E. O'Neil, P. O'Neil, G. Weikum. *The LRU-K Page Replacement Algorithm for
  Database Disk Buffering.* SIGMOD 1993.
- N. Megiddo, D. Modha. *ARC: A Self-Tuning, Low Overhead Replacement Cache.*
  FAST 2003.
  [PDF](https://static.usenix.org/event/fast03/tech/full_papers/megiddo/megiddo.pdf)
- S. Jiang, X. Zhang. *LIRS: An Efficient Low Inter-reference Recency Set
  Replacement Policy to Improve Buffer Cache Performance.* SIGMETRICS 2002.
  [PDF](https://u.cs.biu.ac.il/~wisemay/2os/lru/lirs.pdf)
- S. Jiang, F. Chen, X. Zhang. *CLOCK-Pro: An Effective Improvement of the CLOCK
  Replacement.* USENIX ATC 2005.
- ZFS ARC source comments (variable-size cache under memory pressure).
  [FreeBSD review](https://reviews.freebsd.org/rS272708?diff=1)

**Ceph**

- Source for every code link in this post:
  [ceph v21.3.0](https://github.com/ceph/ceph/tree/v21.3.0).
- A. Aghayev, S. Weil, M. Kuchnik, M. Nelson, G. Ganger, G. Amvrosiadis.
  *File Systems Unfit as Distributed Storage Backends: Lessons from 10 Years of
  Ceph Evolution.* SOSP 2019.
  [;login: version](https://www.usenix.org/publications/login/mar20/aghayev)
- ceph/ceph PR 22970, *os/bluestore: limit OSD memory usage by tuning the cache
  size* (origin of `osd_memory_target`).
  [Tracker](https://bugzilla.redhat.com/show_bug.cgi?id=1611850)
- Early `PriorityCache.h` (PRI0–PRI3 only).
  [Commit](https://github.com/ceph/ceph/commit/8b61511692965684a50aca3605d67f6c81c9a7cb)
- Mark Nelson on age binning in Quincy (ceph-users).
  [Post](https://spinics.net/lists/ceph-users/msg71485.html)
- Mark Nelson on autotune on vs off (ceph-users).
  [Thread](https://mail-archive.com/ceph-users@ceph.io/msg15042.html)
- BlueStore configuration reference.
  [Docs](https://cephdocs.readthedocs.io/en/stable/rados/configuration/bluestore-config-ref/)
- cephadm OSD memory autotuning.
  [Docs](https://docs.ceph.com/en/pacific/cephadm/install/)
