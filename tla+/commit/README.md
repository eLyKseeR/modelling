# commit: commit ordering and crash consistency

`Commit.tla` models the write path from "block accepted" to "metadata active and chunks replicated", with crash, restart, retry and the loss of a sink. It asks which ordering and atomicity assumptions the protocol needs so that a crash or a failed write cannot destroy an active file version. The protocol is described in [`../../07-Commit.md`](../../07-Commit.md). Run with `make commit` in [`..`](../README.md). Updated for `elykseer-ml` 0.12.0 (snapshot step, encrypted entries): see [Update for 0.12.0](#update-for-0120).

![overview](../out/commit/Commit%20overview.png)

## What the code does (step C0)

Read on 2026-12-03: `elykseer-ml` at `f2d6999` (v0.10.3-7) and `elykseer-rs` at `bb8a0c7`. All statuses come from **reading the code**; no fault-injection test was run.

| # | hypothesis | status | evidence |
|---|---|---|---|
| H1 | keys live only in memory until the end of the run | confirmed | ml `bin/lxr_backup.ml:194-195` (`close`, then `output_relations`); rs `src/bin/lxr_backup.rs:307-311` |
| H2 | keys are written before file metadata | confirmed (the order); the model confirms it is the safe one | ml `bin/lxr_backup.ml:85-87`; rs `src/bin/lxr_backup.rs:310-317` |
| H3 | rs overwrites metadata in place | confirmed | rs `src/common/fsutils.rs:37-52` (`truncate(true)`, no temporary file, rename or sync), used by `src/common/metadata.rs:316-321` |
| H4 | failures do not stop the metadata write | confirmed | ml `bin/lxr_backup.ml:77-87` (a failed key commit is counted, files follow); rs `src/bin/lxr_backup.rs:310-317` |
| H5 | failed extraction in the middle of a run | confirmed, differs between ml and rs, see below | ml `theories/Environment.v:95-96`; rs `src/environment.rs:162,170` |
| H6 | metadata is active before the chunks are replicated | confirmed | `lxr_distribute` is a separate tool; rs has none (`src/bin`) |
| H7 | dedup carries old references forward | confirmed | ml `theories/Processor.v:106-107`; rs `src/processor.rs:210-211` |
| H8 | two stores, no common commit | confirmed; in 0.12.0 both are in one database, still two commits | ml: two commits (`elykseer-utils/relkeys.ml`, `relfiles.ml`, each `with_tree_exn`); rs: one file per entry |

**H5 in detail.** After `finalise` returns `None` the writable environment is kept and the block is appended to the assembly that had no room.

* rs: `assembly_add_content` returns 0 if the block does not fit (`src/assembly.rs:231-241`). `backup` still records a block of size 0 that references this assembly (`src/assembly.rs:254-265`), and the file metadata is written. The restore of that file comes up short. The finalise warning makes the run exit with 1.
* ml: `add_content` raises `Content_error` (`elykseer-base/assembly.ml`). `lxr_backup` fails the file and continues with the processor from before it (`bin/lxr_backup.ml:127-130`).
* Both: `store_chunk_to_path` refuses an existing path (ml `theories/Assembly.v:315`, rs `src/assembly.rs:412`). Once one chunk file of an assembly exists, a later finalise of the same assembly cannot succeed, so the earlier blocks in it never get a usable key.
* ml, **found while reading, not in the plan, not tested**: if an assembly was finalised successfully *during* the failed file, going back to the earlier processor drops its key and restores the same assembly as writable. Its chunks are already on disk, so it cannot be finalised again, and files backed up earlier in the run reference an assembly whose key is lost. `check_keys` reports it after the metadata is active. This deserves a test in `elykseer-ml`.

**Open questions of plan002.**

1. `Relfiles.add_all` is one commit (`elykseer-utils/relfiles.ml:62-70`). git-unix 3.16.1 moves the ref by writing a temporary file and renaming it (`atomic_wr`), without sync. A re-backup *replaces* the block list (`Tree.add` on the same path). The temporary file is in the system temporary directory; what happens if that is another filesystem than the database was not checked.
2. rs `write_private_json` is truncate-and-write. A torn or empty relfile fails to parse: backup then treats the file as new (`src/bin/lxr_backup.rs:193`), restore reports "no meta data found" (`src/bin/lxr_restore.rs:179`).
3. Chunk files are created at their final path (no temporary file, rename or sync). A crash can leave a short chunk file; `recall` rejects the assembly. A new run draws new random assembly ids and does not collide with it.
4. See H5.
5. No tool deletes local chunks. The removals found are restored target files, verify directories, test directories and a partly downloaded file on GET (`elykseer-base/s3access.ml:74`).
6. `lxr_distribute` is always a separate run; `lxr_backup` does not call it.
7. Restore reads only the local chunk directory (ml `theories/Assembly.v:288`, rs `src/assembly.rs:369`). Chunks that exist only on sinks need a `GET` first. In the model "has chunks" means local *or* on a sink, so it assumes that `GET`.
8. `check_keys` only reports and makes the exit code non-zero. The reference stays (ml `bin/lxr_backup.ml:139-152`, rs `src/bin/lxr_backup.rs:231`).

## Update for 0.12.0

Read on 2026-12-14: `elykseer-ml` at 89622a7 (0.12.0). H1 to H8 above were read at 0.10.3-7; what 0.12.0 changes:

| # | change | status | evidence |
|---|---|---|---|
| U1 | a snapshot after the commit of the metadata: a branch `snapshot/<id>/<time>` at the head | confirmed; modelled (`Snapshots`) | ml `bin/lxr_backup.ml:86`, `elykseer-utils/relfiles.ml:158` |
| U2 | file metadata **and** the listing changes of the directories (`Reldirs.changes`) in one commit (`Relfiles.add_all ~changes`) | confirmed; `Snapshot.tla` models it | ml `elykseer-utils/relfiles.ml:65`, `bin/lxr_backup.ml:48` |
| U3 | the keys of the assemblies (relkeys) are still committed first, at the end of the run (H1, H2 stand): `output_relations`: `output_rel_keys`, then `output_rel_files` | confirmed | ml `bin/lxr_backup.ml:99-101,246` |
| U4 | **H4, H5 changed in ml**: an assembly that cannot be written aborts the run, `no meta data saved` (`Backup_aborted`); no reference to an unwritten assembly is committed. This is rule 4 and 5 below for ml; a failed commit of the keys is still only counted (`fail`), the files follow | confirmed (the abort); not tested | ml `bin/lxr_backup.ml:131-136,239-246` |
| U5 | every entry of the database is sealed (AES-256-GCM, the path as additional data), its name is a keyed hash; a writer without the keys of the identity stores nothing (`Metacrypt.seal` raises). The keys are in the **keyring** of the identity: encrypted to several recipients, signed, read with a pinned signer | confirmed; the model takes sealed entries as the entries; see [`../keyring`](../keyring/README.md) | ml `elykseer-utils/metacrypt.ml`, `keyring.ml` |
| U6 | the damaged listing is an error unless `--repair` (phase 4); an unreadable file keeps its previous entry | confirmed in the Rocq part | `Listing.v` |

What the model got: `Snapshots` (a snapshot of the metadata of all files after every complete run, `TakeSnap`; the earlier backup has one) and the retention `Retire = unreferenced_snaps`: an assembly is retired only if no active metadata **and no snapshot** references it. `SnapshotsRestorable`: every file of every snapshot has its keys and chunks. A crash between the commit and the branch (`SnapCrash`) leaves a run without a snapshot. `Snapshot.tla` has the run, the second run at the same time and a mount.

## The model

| real | model |
|---|---|
| block | a unit; a file has `NB` blocks, an assembly holds `K` |
| chunks of an assembly | numbers `1..NC`; the local directory has a counter, so a crash can leave a partial extraction |
| assembly id, key | a number `1..NAids`, never reused; `keysDB` is a set of ids |
| relkeys, relfiles | `keysDB`; `filesDB[f]` (version and references); `torn` (interrupted write in place) |
| local chunk directory, sinks | `chunksDisk`, `localGone`; per sink the (assembly, chunk) pairs it holds |
| distribution plan | `share`: chunk numbers per sink, one placement for all assemblies, recorded durably; initially `W` consecutive chunks on a ring, as `distribute_by_weight` does for equal weights |
| lost sink | `dead`; its copies are gone, and the numbers of its share move one by one to sinks that lack them |
| crash | loses the volatile variables; at most `MaxCrashes` |
| earlier backups | the files in `Initial` are active in version 1, all in assembly 1, not yet on any sink |

| switch | values |
|---|---|
| `Order` | `keys_first` (today), `files_first`, `atomic` (one commit for both) |
| `KeyPersist` | `at_end` (today), `per_assembly` (right after the chunks) |
| `WriteMode` | `atomic_replace` (ml), `in_place` (rs: truncate, then write) |
| `GuardRefs` | write a file's metadata only if every referenced assembly has a durable key and its chunks |
| `FailExtract` | writing a chunk may fail (at most `MaxFails`); the assembly is given up, its references stay |
| `Distribute`, `LocalGC` | `none` / `after_commit`; `never` / `after_r_replicas` / `eager` |
| `W` | chunks of an assembly per sink on the first distribution, `W < NC`; without distribution it has no effect |
| `MaxLoss` | sinks that may be lost, at most (number of sinks - `R`) |
| `Dedup` | a block may be unchanged and keep the reference of the active version |
| `Retire` | `never`, `by_age` (older than the last complete run), `unreferenced` (by active metadata), `unreferenced_snaps` (also by no snapshot) |
| `Snapshots` | a snapshot of the metadata after every complete run (0.12); `FALSE` keeps the model of 0.10.3 |

A run that refused a file (`GuardRefs`) may be started again.

## Properties

| name | kind | says |
|---|---|---|
| `TypeOK` | invariant | types |
| `KeyBeforeRef` | invariant | every active reference has its key |
| `ActiveRestorable` | invariant | every active version has keys and chunks |
| `NoTornActive` | invariant | half-written metadata exists only while the writer is writing it |
| `OrphanBound1` | invariant | after a crash, at most one assembly per crash has chunks but no key |
| `NeverLoseLastCopy` | invariant | every referenced assembly has a local or a sink copy |
| `DedupRefsLive` | invariant | carried-over references point to assemblies with key and chunks |
| `PrevVersionIntact` | action | a restorable file never stops being restorable |
| `NoSinkComplete` | invariant | no sink has all chunks of an assembly |
| `StoredStable` | action | `Stored(a)` never becomes false |
| `Converges` | liveness | in the end every file is active in the last version and restorable |
| `Replicated` | liveness | in the end every referenced assembly is `Stored` |
| `SnapshotsRestorable` | invariant | every file of every snapshot has the keys and chunks of what it references |

`PrevVersionIntact` is strict: the moment of truncation already violates it, since a restore at that moment fails. `NoTornActive` shows that a crash makes the damage permanent.

## Distribution and privacy

An SP must not learn about a complete assembly. The model takes this as a rule on the **first distribution**: each sink gets a share, never all chunks (`ASSUME W < NC`). With `R = 2` this needs at least three sinks.

A repair after a lost sink copies each chunk of the dead share to a sink that lacks it, so that two replicas never share a sink. With three sinks and one lost, both survivors then hold everything (`Commit_dist_loss_full`). This is accepted under an **assumption**: a sink cannot tell which of its chunks belong to one assembly, so a complete set does not show.

| support for the assumption | status |
|---|---|
| a chunk id is `sha3_256(my_id, chunk number, aid)`: ml `theories/MakeML.v:103`, rs `src/assembly.rs:338` | read in the code; how secret and random `my_id` and `aid` are was not checked |
| neither upload nor timing groups the chunks of a repair with older ones | assumed |
| a restore (`lxr_distribute -d GET -a <aid>`) asks for the chunks of one assembly together | a possible way to link them; the sink still has only ciphertext and no key |
| the content of a chunk file does not reveal the assembly | not checked |

Found while reading `elykseer-ml` at `f2d6999`, not tested; `elykseer-rs` has no distribution:

* The plan is computed anew on every run from the weights on the command line and the order of `sinks.json` (`bin/lxr_distribute.ml`). A second run with other values is a second first distribution and can give a sink all chunks: swap two sinks with weights 8 and 8 of 16 chunks.
* `valid_weights` (`theories/Distribution.v:477-478`) checks only one weight per sink and a sum of at least the number of chunks. A weight of that number or more gives a sink the whole assembly.

## Configs and results

Base instance: 2 files (one already active), `NB = K = NC = 2`, `R = 2`, 2 sinks (unused without distribution), one run, at most one crash. The `dedup*` configs use `NB = K = 1` and two runs. The distribution configs (`dist_*`, `gc_eager`) have 3 sinks, `NC = 3` and `W = 2`.

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`Commit_keysfirst`](./Commit_keysfirst.cfg) | today, ml | all safety properties, `PrevVersionIntact`, `Converges` hold | 679 | [view](../out/commit_configs/Commit_keysfirst.png) |
| [`Commit_filesfirst`](./Commit_filesfirst.cfg) | `files_first` | `KeyBeforeRef` violated (H2) | | [view](../out/commit_configs/Commit_filesfirst.png) |
| [`Commit_inplace`](./Commit_inplace.cfg) | `in_place` (rs) | `PrevVersionIntact` violated (H3) | | [view](../out/commit_configs/Commit_inplace.png) |
| [`Commit_inplace_torn`](./Commit_inplace_torn.cfg) | same | `NoTornActive` violated: truncate, crash | | [view](../out/commit_configs/Commit_inplace_torn.png) |
| [`Commit_failextract`](./Commit_failextract.cfg) | a chunk write fails | `ActiveRestorable` violated (H4, H5) | | [view](../out/commit_configs/Commit_failextract.png) |
| [`Commit_failextract_guard`](./Commit_failextract_guard.cfg) | same, `GuardRefs` | holds, `Converges` by a retry | 10,295 | [view](../out/commit_configs/Commit_failextract_guard.png) |
| [`Commit_keys_at_end`](./Commit_keys_at_end.cfg) | today | `OrphanBound1` violated: a crash during the second assembly orphans both (H1) | | [view](../out/commit_configs/Commit_keys_at_end.png) |
| [`Commit_keys_per_assembly`](./Commit_keys_per_assembly.cfg) | `per_assembly` | holds | 791 | [view](../out/commit_configs/Commit_keys_per_assembly.png) |
| [`Commit_atomic`](./Commit_atomic.cfg) | `atomic`, `per_assembly` | all hold, also with `in_place` (one commit has no half-written state in this model) | 543 | [view](../out/commit_configs/Commit_atomic.png) |
| [`Commit_rsdesign`](./Commit_rsdesign.cfg) | the rules below, with a crash and a failed chunk write | all hold | 11,959 | [view](../out/commit_configs/Commit_rsdesign.png) |
| [`Commit_dist_lag`](./Commit_dist_lag.cfg) | distribute after commit, remove local chunks after `R` copies; 1 file, `NB = K = 1` | `NoSinkComplete`, `NeverLoseLastCopy`, `StoredStable`, `Replicated` hold (H6) | 4,293 | [view](../out/commit_configs/Commit_dist_lag.png) |
| [`Commit_dist_fail`](./Commit_dist_fail.cfg) | same with a failed chunk write (guarded), 1 file, `NB = K = 2` | same, all hold | 28,629 | [view](../out/commit_configs/Commit_dist_fail.png) |
| [`Commit_dist_loss`](./Commit_dist_loss.cfg) | one sink lost; 1 file, `NB = K = 1` | `NeverLoseLastCopy`, `PrevVersionIntact`, `Replicated` hold; `StoredStable` cannot | 41,727 | [view](../out/commit_configs/Commit_dist_loss.png) |
| [`Commit_dist_loss_full`](./Commit_dist_loss_full.cfg) | same | `NoSinkComplete` violated: the repair completes a survivor | | [view](../out/commit_configs/Commit_dist_loss_full.png) |
| [`Commit_gc_eager`](./Commit_gc_eager.cfg) | remove local chunks at once | `NeverLoseLastCopy` violated: the not yet distributed initial assembly is deleted | | [view](../out/commit_configs/Commit_gc_eager.png) |
| [`Commit_dedup`](./Commit_dedup.cfg) | two runs with dedup | `DedupRefsLive` holds | 10,262 | [view](../out/commit_configs/Commit_dedup.png) |
| [`Commit_dedup_retire`](./Commit_dedup_retire.cfg) | retire by age | `DedupRefsLive` violated (H7) | | [view](../out/commit_configs/Commit_dedup_retire.png) |
| [`Commit_dedup_retire_refs`](./Commit_dedup_retire_refs.cfg) | retire only unreferenced | holds | 19,815 | [view](../out/commit_configs/Commit_dedup_retire_refs.png) |
| [`Commit_snap`](./Commit_snap.cfg) | a snapshot after every run, retire what no metadata and no snapshot references | `DedupRefsLive`, `SnapshotsRestorable`, `Converges` hold | 13,218 | [view](../out/commit_configs/Commit_snap.png) |
| [`Commit_snap_retire`](./Commit_snap_retire.cfg) | a snapshot after every run, retire by active metadata only | `SnapshotsRestorable` violated: the earlier snapshot loses its assembly | | [view](../out/commit_configs/Commit_snap_retire.png) |

Larger instances (`make big`, same expectations, all pass):

| config | larger in | distinct states | diagram |
|---|---|---|---|
| [`Commit_keysfirst_big`](./Commit_keysfirst_big.cfg) | 3 files, 2 crashes | 162,239 | [view](../out/commit_configs/Commit_keysfirst_big.png) |
| [`Commit_keys_per_assembly_big`](./Commit_keys_per_assembly_big.cfg) | 3 files, 2 crashes | 210,041 | [view](../out/commit_configs/Commit_keys_per_assembly_big.png) |
| [`Commit_failextract_guard_big`](./Commit_failextract_guard_big.cfg) | 3 files | 306,941 | [view](../out/commit_configs/Commit_failextract_guard_big.png) |
| [`Commit_dedup_big`](./Commit_dedup_big.cfg) | `NB = K = 2` | 156,173 | [view](../out/commit_configs/Commit_dedup_big.png) |
| [`Commit_dist_lag_big`](./Commit_dist_lag_big.cfg) | 2 files, one already active | 401,823 | [view](../out/commit_configs/Commit_dist_lag_big.png) |

Without a crash, `Commit_keysfirst` has 47 distinct states. The configs before `Commit_snap` have `Snapshots = FALSE`: same models, same state counts as at 0.10.3.

## Which design for rs

Same instance (one crash, `atomic_replace`, no failures):

| design | distinct states | `OrphanBound1` | other safety, `PrevVersionIntact`, `Converges` |
|---|---|---|---|
| keys first, at end (today's order) | 679 | violated | hold |
| keys first, per assembly | 791 | holds | hold |
| atomic, at end | 415 | violated | hold |
| atomic, per assembly | 543 | holds | hold |

The two choices are independent: the order or atomicity of the commit decides safety, the moment of key persistence decides how much a crash leaks. A single atomic commit removes the ordering rule and has fewer interleavings, but needs a new store format (a snapshot). It is not needed for safety. For elykseer-rs the smaller change is enough, checked by `Commit_rsdesign`:

## Rules for the write path

1. Replace metadata atomically: temporary file, sync, rename. Never truncate the previous version (`Commit_inplace`).
2. Make keys durable before any metadata that references them (`Commit_filesfirst`).
3. Persist each key right after its chunks are written (`Commit_keys_at_end`).
4. Commit a file's metadata only if every referenced assembly has a durable key and all its chunks; otherwise keep the previous version and report (`Commit_failextract`).
5. After a failed extraction give the assembly up: no more blocks into it, no references to it (H5).
6. Remove local chunks only after `R` sink copies are confirmed (`Commit_gc_eager`).
7. Retire an assembly (rotation, retention) only if no active file metadata **and no snapshot** references it (`Commit_dedup_retire`, `Commit_snap_retire`). The model retires between runs; retiring while a backup runs is not checked.

For the distribution:

8. Decide the placement of an assembly once and record it; retries and repairs follow the record.
9. On the first distribution give no sink all chunks: refuse a weight that covers them.
10. In a repair copy a chunk only to a sink that does not have it.

## Interface to the economic model

`Stored(a)`: the key of `a` is durable and every chunk of `a` is on `R` sinks. `Econ.tla` has no such condition: `Pay` is enabled by funds and an open account only, and assumes that something is stored. `Pay` for a request on assembly `a` should start only once `Stored(a)`; `StoredStable` and `Replicated` show that this point is reached and kept, as long as nothing retires the assembly and no sink is lost. After a loss it is reached again once the repair is done (`Commit_dist_loss`).

## Not modelled

Bytes, encryption and positions (Coq); latency, queues, LRU; money; several writers; a failed key or metadata write (only chunk writes fail); failed or partial PUTs; unequal weights and a placement that differs between assemblies; the loss of single copies on a live sink; more than one lost sink; how a loss is noticed (see `econ/Replicas.tla`); several sinks of one provider, colluding providers and what a sink can infer (see the assumption above); power loss and sync ordering (a completed step is durable); the details of H5 (rs blocks of size 0, ml going back to an earlier processor). Keys are committed in one step (rs writes one file per key; a partial set has no references yet), and metadata file by file (ml's single commit is one of these orders).

## Next

One fault-injection test per counterexample, in elykseer-rs (start: `tests/environment_tests.rs::finalise_fails_if_a_chunk_cannot_be_written`) and for the ml finding under H5: fail the n-th chunk or metadata write, or stop the process at a named step, then restore the *previous* version.

Diagram per config: [`../out/commit_configs`](../out/commit_configs/overview.png).
