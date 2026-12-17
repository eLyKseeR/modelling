# transfer: fetching chunks, challenging sinks

Two models of the transfer code of `elykseer-ml` 0.12.0. [`Fetch.tla`](./Fetch.tla): a chunk is fetched from several sinks (hedged GET, part files, cancel, retries) and installed; the cache announces an assembly before it reads it. [`Challenge.tla`](./Challenge.tla): `lxr_audit` takes a challenge from the chunk record, stores the record and sends the challenge, with crashes between. Run with `make transfer` in [`..`](../README.md).

![overview](../out/transfer/Transfer%20overview.png)

Statuses come from **reading the code** (0.12.0, 89622a7; `elykseer-utils/sourcing.ml`, `elykseer-base/parallel.ml`, `theories/Distribution.v`, `bin/lxr_audit.ml`, `elykseer-utils/relchunks.ml`); no fault-injection test was run.

## Fetch

| real | model |
|---|---|
| fetch process | `p` of `Procs` (more than one: a second mount process or thread on the same chunk directory); `Reader` is the one the cache waits for |
| `Distribution.get_file` to `part_file tag s target` | a transfer `tr[p][s]` writing the part file `PartName(p, s)`; `Tag(p)` is the tag of the run, or one tag for all (`UniqueTags`) |
| `Parallel.race` | `Start` of a second sink while one runs (the hedge); `Cancel` of the other when one is ok |
| `check_received` | `Verify`: a damaged file is discarded and not retried (`tr = bad`); a good one goes on |
| `install` | the rename of the part file to the chunk file: atomic, so `dir` is `absent`, `bad` or `good`, never partial; a damaged chunk file is renamed to `*.corrupt` first |
| retry policy | `MaxAttempts` per sink; transient failures (`MaxFlaky`) and a sink that is down |
| `Sourcing.on_demand` | `Announce` (the record is looked up and kept in `waiting`), `Read` (the cache; the hook fetches what is announced), `Answer` |

| switch | values |
|---|---|
| `AnnounceFirst` | the cache announces the assembly before it reads it |
| `UniqueTags` | the part file has a tag of the run |
| `LocalBad` | a damaged chunk file is there at the start |
| `BadSinks`, `DownSinks` | sinks that deliver a damaged copy, sinks that never answer |

| name | kind | says |
|---|---|---|
| `InstalledVerified` | invariant | the chunk file in the chunk directory is whole and has the recorded hash (or is the damaged one from the start) |
| `OneWriter` | invariant | a part file has at most one writer |
| `NoFalseMiss` | invariant | a read is reported as failed only if no sink could give the chunk |
| `Resolved` | liveness | every fetch ends: installed or reported missing once the retries ran out |
| `Installed` | liveness | a chunk that a good sink has is installed in the end |

Base instance: 2 sinks, one damaged (the damaged copy is a hash failure, not retried) and one good, a damaged chunk file at the start, 2 attempts per sink, one transient failure, one crash.

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`Fetch`](./Fetch.cfg) | as above | all hold | 319 | [view](../out/transfer_configs/Fetch.png) |
| [`Fetch_missing`](./Fetch_missing.cfg) | one sink damaged, one down | all hold: the chunk is reported missing after the retries, and no good sink was skipped | 70 | [view](../out/transfer_configs/Fetch_missing.png) |
| [`Fetch_no_announce`](./Fetch_no_announce.cfg) | `AnnounceFirst = FALSE` | `NoFalseMiss` violated: a read before the announce fails although the sinks hold the chunks | | [view](../out/transfer_configs/Fetch_no_announce.png) |
| [`Fetch_shared_part`](./Fetch_shared_part.cfg) | two processes, `UniqueTags = FALSE` | `OneWriter` violated: why the part file carries the tag of the run (pid and random) | | [view](../out/transfer_configs/Fetch_shared_part.png) |

`InstalledVerified` holds in `Fetch_shared_part` too: two writers mix their bytes in the model, but the hash check discards the file. The tag protects the time, not the data.

## Challenge

A chunk record keeps the unused challenges (a number and the expected answer) and `last_challenge`. A challenge asks a sink for a MAC under a key derived from its number; a number that is sent twice lets a sink answer from what it kept. `Make` (`lxr_distribute -D PUT`, `Distribution.new_challenges`) adds the numbers after `last_challenge`; `Take` (`Relchunks.take_challenge`) removes one; `Store` writes the record (`Relchunks.add`); `Send` gives it to the responder. `Audit.take_challenges` stores before it sends.

| switch | values |
|---|---|
| `Order` | `store_first` (the code), `send_first` |
| `Audits` | the audit processes at the same time |
| `Overlap` | a PUT may run while an audit holds a challenge |

| name | kind | says |
|---|---|---|
| `UnusedUnsent` | invariant | a challenge that is in the record was never sent |
| `NeverSentTwice` | invariant | a number is never sent twice |
| `LastGrows` | action | `last_challenge` only grows, so that new numbers are new |

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`Challenge`](./Challenge.cfg) | one audit, store first, 3 numbers, 2 crashes | all hold | 396 | [view](../out/transfer_configs/Challenge.png) |
| [`Challenge_send_first`](./Challenge_send_first.cfg) | `Order = send_first` | `UnusedUnsent` violated: a crash after the send and before the store lets the next audit take the same number | | [view](../out/transfer_configs/Challenge_send_first.png) |
| [`Challenge_two_audits`](./Challenge_two_audits.cfg) | two audits | `NeverSentTwice` violated (finding, below) | | [view](../out/transfer_configs/Challenge_two_audits.png) |
| [`Challenge_put_overlap`](./Challenge_put_overlap.cfg) | `Overlap = TRUE` | `LastGrows` violated (finding, below) | | [view](../out/transfer_configs/Challenge_put_overlap.png) |

Overview: [`../out/transfer_configs/overview.png`](../out/transfer_configs/overview.png).

## Findings from reading the code

* **No lock around the record** (`Challenge_two_audits`, `Challenge_put_overlap`, not tested). `take_challenges` and `save_record` read the record, change it in memory and write all of it (`Relchunks.add aid chunks`). Two audits at the same time can take the same challenge and send it twice. A PUT (`record_copies` with `-D`) between the read and the write of an audit is overwritten: the numbers it added are gone and `last_challenge` goes back, so the next PUT makes numbers that were sent already. The rule that the positive config assumes: one tool at a time on one identity (or a lock, or a commit that checks the record has not changed).
* **The hook needs the announcement** (`Fetch_no_announce`). `Source_hook` fetches only an assembly in `waiting`, and `on_demand` fills `waiting` when the key information is looked up. A read that comes first finds no chunk file. The positive config takes the order of the code as an assumption (`AnnounceFirst`).
* **The tag protects the part file** (`Fetch_shared_part`): `lxr_mount` fetches in one process; the tag (pid and random) matters if two processes use one chunk directory.

## Not modelled

Bytes and tags (`get_tags`, `check_tags`: the model has the recorded hash only); the sources' statistics and the choice of the first sink (`Distribution.assign`, `select_source`: any sink can be first); the time that the hedge waits (any time); a copy between file systems that cannot be cancelled (`shortcut` in `Parallel.race`: the loser then runs to its end and its file is discarded); several chunks and the parallel fetch of an assembly (one chunk stands for them); `*.corrupt` files piling up; unequal sinks and costs; the answer of the responder and its check (`challenge_verdict`); the clock in `add_challenges`.

## Link to the Rocq theories

| TLA+ action | Rocq function | Theorem |
|---|---|---|
| `Fetch!Verify` and the rename (`InstalledVerified`) | `Distribution.get_verified`, `install` | `get_verified_ok` (exists) |
| `Fetch!Start` (the choice of the sink) | `Distribution.assign`, `select_source` | `assign_only_holders`, `assign_breaker` (exist) |
| `Fetch!Cancel` | `Distribution.race` | `race_spec` (an axiom of the Rocq side, `race_cancel_spec`) |
| `Challenge!Make` | `Distribution.new_challenges` | `new_challenges_fresh` (exists) |
| `Challenge!Take` | `Relchunks.take_challenge` | `take_challenge_one` (new) |

Refinement is argued, not mechanised.
