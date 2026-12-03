# Commit

The _Commit_ is the order of the durable steps of a backup run: when does a new file version become active, and what survives a crash or a failed write. It is checked with TLA+ in [`tla+/commit`](./tla+/commit/README.md), which also records what `elykseer-ml` and `elykseer-rs` do today.

## What makes a version restorable

A file version is active once its metadata is written. It is restorable if every assembly it references has its key and all its chunks, in the local chunk directory or on the sinks. With deduplication a new version also references assemblies of earlier runs.

![overview](./tla+/out/commit/Commit%20overview.png)

## Write path

The sequence below is the recommended protocol. Today both implementations differ: keys are persisted only at the end of the run, file metadata is written even after a failure, and `elykseer-rs` overwrites it in place.

![write path](./tla+/out/commit/Commit%20write%20path.png)

## Distribution and privacy

The chunks of an assembly are spread over the sinks on the first distribution. Each sink gets a share, never all chunks, and every chunk goes to `R` sinks; with `R = 2` this needs at least three sinks. An assembly is _stored_ once its key is durable and every chunk is on `R` sinks.

When a sink is lost, its share is copied to sinks that do not yet have those chunks. A sink may then end up with all chunks of an assembly. This is accepted under an assumption: **a sink cannot tell which of its chunks belong together**. The chunk identifiers are hashes over the secret assembly id, and the upload of a repaired share is not expected to give the grouping away. A restore is a possible exception, as it asks for the chunks of one assembly at the same time. In any case a sink only holds ciphertext and never a key.

This needs two things which `lxr_distribute` does not do today:

* the placement is decided once: today the plan is computed anew from the weights on the command line and the order in `sinks.json`, and a second run with other values can give a sink all chunks;
* a weight that covers all chunks is refused: today it is accepted.

## What a crash or a failed write can do

| situation | effect on active versions | leak |
|---|---|---|
| crash before the keys are written (today) | none | all assemblies of the run: chunks nobody can decrypt |
| crash with keys persisted per assembly | none | at most one assembly |
| crash between keys and file metadata | none | keys and chunks without references |
| file metadata written before the keys | references without a key | |
| crash while metadata is overwritten in place | the previous version of that file is lost | |
| a chunk write fails, metadata written anyway | the new version is not restorable | |
| local chunks removed before replication | the only copy is lost | |
| one sink lost, `R = 2` | none; its share has to be copied again | |
| assembly retired although a deduplicated version references it | that version is lost | |

The rules that follow from this are listed in [`tla+/commit`](./tla+/commit/README.md#rules-for-the-write-path).

## Limits

The model assumes that a completed step is durable (process crash, not power loss), has a single writer, and abstracts chunks to numbers. All assemblies share one placement, and what a sink can learn from chunks is not modelled: privacy rests on the assumption above and on the encryption. The statements about the implementations come from reading the code; fault-injection tests are still to be written.
