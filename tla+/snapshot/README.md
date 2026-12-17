# snapshot: backup runs, snapshots and mounts

`Snapshot.tla` models what a backup run commits to the repository database, the snapshot it takes, and what a mount sees (`elykseer-ml` 0.12.0: `bin/lxr_backup.ml`, `elykseer-utils/relfiles.ml`, `reldirs.ml`, `bin/lxr_mount.ml`). It asks whether a mount sees listings and file relations of one commit, whether a snapshot stays restorable while later runs and retirement go on, and what two runs at the same time can do. Run with `make snapshot` in [`..`](../README.md). `Restorable` is the one of [`../commit`](../commit/README.md) for one listing entry.

![overview](../out/snapshot/Snapshot%20overview.png)

Statuses come from **reading the code** (0.12.0, 89622a7); no fault-injection test was run.

## What the code does

* `lxr_backup` writes the keys first (`output_rel_keys`, `bin/lxr_backup.ml:91,100`), then `Relfiles.add_all ~changes rels` (`:48`): the relations of the changed files **and** the listing changes of `Reldirs.changes` in **one** irmin commit (`with_tree_exn`; the commit moves a git ref by renaming a file; both tools assume that it is atomic). Then `Relfiles.snapshot`: a branch `snapshot/<id>/<time>` at `Head.find` of that moment (`relfiles.ml:158`).
* The head of that moment can be the commit of **another run** that finished in the meantime: the snapshot of a run names a consistent commit, not necessarily its own.
* `lxr_mount` takes `Relfiles.at_snapshot`: a tree that does not change, reads the listing of a directory once, and the relation of a file when it is opened.
* A file that cannot be read keeps its previous entry (`Listing.decide`, phase 4); an unreadable listing is an error unless `--repair`.
* No tool retires assemblies yet (see `commit/`); the model has a retention policy to see what it must respect.

## The model

| real | model |
|---|---|
| tree of the identity | `Tree`: the listing `list` (file -> version, 0 = absent) and the relations `rels` (hashes `<<file, version>>`) |
| irmin commit | one atomic change of `hd`, applied to the head of that moment |
| snapshot | `snaps`: trees (values); a snapshot never changes |
| assembly of a file version | `asm`: the hash whose key and chunks are durable; each changed file is one assembly |
| user | `Edit` (new content or a new file), `Delete`, at most `MaxEdits` |
| backup run `r` | `Scan`, `Upload`, `CommitAll` (or `CommitList` then `CommitRels`), `TakeSnapshot`, `Again`; `Crash` loses the run (its uploads stay) |
| a file that fails to be read | `ReadFail`: the scan keeps the entry of the head |
| retention | `RetireAsm`: only while no run is active; it drops the relation from the head as well (else dedup reuses a relation whose chunks are gone) |

| switch | values |
|---|---|
| `Runs` | the runs that may overlap, `{a}` or `{a, b}` |
| `OneCommit` | listing and relations in one commit (0.12.0), or listing first, relations after |
| `Retire` | `never`, `unreferenced` (no snapshot and not the head names it), `by_head` (the head does not name it) |
| `ReadFail` | a file may fail to be read |

## Properties

| name | kind | says |
|---|---|---|
| `TypeOK` | invariant | types |
| `MountConsistent` | invariant | in every snapshot every listing entry has its relation: a mount sees listings and relations of one commit |
| `SnapshotRestorable` | invariant | every entry of every snapshot has its relation and a durable assembly (`Restorable`, also after later runs, removals and retirement); a file removed in a later run is still in the older snapshot |
| `HeadRelated` | invariant | the same for the head, at every moment (one commit) |
| `SnapshotsStay` | action | a snapshot never changes and none is lost |

## Configs and results

Base instance: 2 files, versions up to 2, two changes by the user, two overlapping runs, one crash, a file may fail to be read.

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`Snapshot`](./Snapshot.cfg) | one commit, retire unreferenced | all hold | 992,882 | [view](../out/snapshot_configs/Snapshot.png) |
| [`Snapshot_split_commit`](./Snapshot_split_commit.cfg) | `OneCommit = FALSE` | `MountConsistent` violated: the snapshot of the second run lands between the two commits of the first and names a listing without its relation | | [view](../out/snapshot_configs/Snapshot_split_commit.png) |
| [`Snapshot_retire`](./Snapshot_retire.cfg) | `Retire = by_head` | `SnapshotRestorable` violated: retiring an assembly that the head no longer names breaks an older snapshot | | [view](../out/snapshot_configs/Snapshot_retire.png) |

Overview: [`../out/snapshot_configs/overview.png`](../out/snapshot_configs/overview.png).

## What the model shows

* **One commit is what makes a snapshot consistent.** With two commits there is a head that has a listing entry whose relation is not yet there. Alone this is harmless (no snapshot is taken at that moment); with a second run, its snapshot names that head. The same holds for a crash between the commits if another run follows.
* **Retention must look at snapshots.** The rule of `commit/` ("retire only what no active file references") becomes: not referenced by the head **nor by any snapshot**. Then a file removed in a later run stays restorable from the older snapshot.
* **A stale run can move the listing back.** A run that scanned early commits its listing over the one of a run that finished first (the listing is replaced by what the run saw). Every state stays consistent; "latest" may show older content than an earlier snapshot. Not a violation of anything above, and not checked.

## Not modelled

Directories below the top and the tree invariant of `Listing.v` (parent lists the child as `Dir`); symlinks, empty files, kinds; sub paths of a mount; the blocks of a relation (an assembly per file version stands for them; `Commit.tla` has the blocks, chunks and sinks); sinks and the keyring (`../keyring`); a git `gc` (packed refs); a snapshot that is deleted; how irmin merges two commits (an assumption: each is applied to the head of that moment).

## Link to the Rocq theories

| TLA+ action | Rocq function | Theorem |
|---|---|---|
| `Snapshot!CommitAll` | `Listing.changes` | tree invariant, `walked_exact` (new) |
| `Snapshot!Scan` (a file that fails keeps its entry) | `ListingRules.decide` | exists (phase 4) |
| mount of a snapshot (`MountConsistent`) | `Reader.read_plan` | `read_plan_slice` (new) |
| `Snapshot!RetireAsm`, `Commit.tla` `Restorable` | | `Commit.tla` |

Assumption both tools share: an irmin commit is atomic (git ref update by rename). Refinement is argued, not mechanised.
