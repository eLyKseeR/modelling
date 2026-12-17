------------------------------- MODULE Fetch -------------------------------
(* Fetching a chunk from the sinks (elykseer-utils/sourcing.ml, elykseer-base/parallel.ml,
   Distribution.get_verified, Distribution.install), as read in elykseer-ml 0.12.0.

   A fetch process gets one chunk. The sinks are tried with a hedge: a second sink is asked
   when the first is slow (Parallel.race), the first result that is ok cancels the other.
   Every transfer goes to a part file of its own (target.<tag>.<hash of the sink>.part). The
   received file is checked against the recorded hash; only then install renames it to the
   chunk file: a good chunk that is there stays, one that differs is renamed to *.corrupt
   first. A transfer may fail (it is retried up to MaxAttempts per sink; a file that fails
   the hash is not retried) and the process may crash (the part file stays).

   Sourcing.on_demand: the cache announces an assembly (the record and the number of
   chunks are looked up and kept in `waiting`) before it reads it; Source_hook, which the
   cache calls when it reads, fetches only an assembly that was announced. Without an
   announcement the read finds no chunk file and fails, although the sinks have the chunks.

   Abstraction: one chunk; every sink has it, a bad sink delivers a damaged copy, a down
   sink never answers; time is the interleaving. Procs are processes that fetch the same
   chunk (more than one: a second mount process or thread). *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Procs,        \* fetch processes
  Reader,       \* the one the cache waits for
  Sinks,
  BadSinks,     \* deliver a damaged copy
  DownSinks,    \* never answer
  MaxAttempts,  \* per sink
  MaxFlaky,     \* transient failures in all
  MaxCrashes,
  LocalBad,     \* a damaged chunk file is there at the start
  UniqueTags,   \* the part file has a tag of the run: no two processes write one
  AnnounceFirst \* the cache announces the assembly before it reads it

ASSUME Reader \in Procs /\ BadSinks \subseteq Sinks /\ DownSinks \subseteq Sinks
ASSUME UniqueTags \in BOOLEAN /\ LocalBad \in BOOLEAN /\ AnnounceFirst \in BOOLEAN
ASSUME MaxFlaky < MaxAttempts

Tag(p) == IF UniqueTags THEN p ELSE "shared"
PartName(p, s) == <<Tag(p), s>>
Names == {PartName(p, s) : p \in Procs, s \in Sinks}
GoodSink == Sinks \ (BadSinks \cup DownSinks)

VARIABLES
  dir,     \* the chunk file: "absent" | "good" | "bad" | "partial"
  corrupt, \* a damaged chunk file was renamed to *.corrupt
  pf,      \* part file -> "none" | "partial" | "good" | "bad"
  wr,      \* part file -> transfers that write it
  tr,      \* process -> sink -> "idle" | "run" | "done" | "fail" | "bad" | "cancel"
  att,     \* process -> sink -> transfers started
  res,     \* process -> "idle" | "run" | "ok" | "missing"
  ann,     \* the assembly was announced
  rd,      \* the cache: "none" | "asked" | "ok" | "fail"
  flaky, crashes

vars == <<dir, corrupt, pf, wr, tr, att, res, ann, rd, flaky, crashes>>

Running(p) == {s \in Sinks : tr[p][s] = "run"}

Init ==
  /\ dir = (IF LocalBad THEN "bad" ELSE "absent") /\ corrupt = FALSE
  /\ pf = [n \in Names |-> "none"] /\ wr = [n \in Names |-> 0]
  /\ tr = [p \in Procs |-> [s \in Sinks |-> "idle"]] /\ att = [p \in Procs |-> [s \in Sinks |-> 0]]
  /\ res = [p \in Procs |-> "idle"] /\ ann = FALSE /\ rd = "none" /\ flaky = 0 /\ crashes = 0

TypeOK ==
  /\ dir \in {"absent", "good", "bad", "partial"} /\ corrupt \in BOOLEAN
  /\ pf \in [Names -> {"none", "partial", "good", "bad"}] /\ wr \in [Names -> 0..Cardinality(Procs)]
  /\ tr \in [Procs -> [Sinks -> {"idle", "run", "done", "fail", "bad", "cancel"}]]
  /\ att \in [Procs -> [Sinks -> 0..MaxAttempts]] /\ res \in [Procs -> {"idle", "run", "ok", "missing"}]
  /\ ann \in BOOLEAN /\ rd \in {"none", "asked", "ok", "fail"}
  /\ flaky \in 0..MaxFlaky /\ crashes \in 0..MaxCrashes

----------------------------------------------------------------------
\* ---- the cache and the hook
Announce ==
  /\ ~ann /\ ann' = TRUE
  /\ UNCHANGED <<dir, corrupt, pf, wr, tr, att, res, rd, flaky, crashes>>

\* the cache reads the assembly; the hook fetches it if it was announced
Read ==
  /\ rd = "none" /\ (ann \/ ~AnnounceFirst)
  /\ IF ann THEN rd' = "asked"
     ELSE rd' = IF dir = "good" THEN "ok" ELSE "fail"      \* the hook finds nothing waiting
  /\ UNCHANGED <<dir, corrupt, pf, wr, tr, att, res, ann, flaky, crashes>>

Answer ==
  /\ rd = "asked" /\ res[Reader] \in {"ok", "missing"}
  /\ rd' = IF res[Reader] = "ok" THEN "ok" ELSE "fail"
  /\ UNCHANGED <<dir, corrupt, pf, wr, tr, att, res, ann, flaky, crashes>>

\* ---- a fetch process
Begin(p) ==
  /\ res[p] = "idle" /\ ann /\ (p # Reader \/ rd = "asked")
  /\ res' = [res EXCEPT ![p] = "run"]
  /\ UNCHANGED <<dir, corrupt, pf, wr, tr, att, ann, rd, flaky, crashes>>

\* a transfer starts: the primary, or the hedge when one is running; the part file is cleared first
Start(p, s) ==
  /\ res[p] = "run" /\ tr[p][s] \in {"idle", "fail"} /\ att[p][s] < MaxAttempts
  /\ Cardinality(Running(p)) < 2
  /\ LET n == PartName(p, s) IN
     /\ pf' = [pf EXCEPT ![n] = "none"] /\ wr' = [wr EXCEPT ![n] = @ + 1]
  /\ tr' = [tr EXCEPT ![p][s] = "run"] /\ att' = [att EXCEPT ![p][s] = @ + 1]
  /\ UNCHANGED <<dir, corrupt, res, ann, rd, flaky, crashes>>

Write(p, s) ==
  /\ tr[p][s] = "run" /\ s \notin DownSinks /\ pf[PartName(p, s)] # "partial"
  /\ pf' = [pf EXCEPT ![PartName(p, s)] = "partial"]
  /\ UNCHANGED <<dir, corrupt, wr, tr, att, res, ann, rd, flaky, crashes>>

\* the transfer ends with the copy of the sink
Finish(p, s) ==
  /\ tr[p][s] = "run" /\ s \notin DownSinks
  /\ LET n == PartName(p, s) IN
     \* two writers on one file mix their bytes
     /\ pf' = [pf EXCEPT ![n] = IF s \in BadSinks \/ wr[n] > 1 THEN "bad" ELSE "good"]
     /\ wr' = [wr EXCEPT ![n] = @ - 1]
  /\ tr' = [tr EXCEPT ![p][s] = "done"]
  /\ UNCHANGED <<dir, corrupt, att, res, ann, rd, flaky, crashes>>

\* it fails: transient (a budget), or the sink is down; the part file is removed
Fail(p, s) ==
  /\ tr[p][s] = "run"
  /\ \/ s \in DownSinks /\ UNCHANGED flaky
     \/ s \notin DownSinks /\ flaky < MaxFlaky /\ flaky' = flaky + 1
  /\ LET n == PartName(p, s) IN
     /\ pf' = [pf EXCEPT ![n] = "none"] /\ wr' = [wr EXCEPT ![n] = @ - 1]
  /\ tr' = [tr EXCEPT ![p][s] = "fail"]
  /\ UNCHANGED <<dir, corrupt, att, res, ann, rd, crashes>>

\* get_verified: the hash decides; a damaged copy is discarded and not retried; a good one is installed
Verify(p, s) ==
  /\ tr[p][s] = "done"
  /\ LET n == PartName(p, s) IN
     /\ pf[n] \in {"good", "bad"}
     /\ pf' = [pf EXCEPT ![n] = "none"]
     /\ IF pf[n] = "bad"
          THEN /\ tr' = [tr EXCEPT ![p][s] = "bad"]
               /\ UNCHANGED <<dir, corrupt, res>>
          ELSE /\ tr' = [tr EXCEPT ![p][s] = "idle"]
               /\ res' = [res EXCEPT ![p] = "ok"]
               \* install: rename, atomic; a chunk that is there and good stays
               /\ IF dir = "bad" THEN /\ dir' = "good" /\ corrupt' = TRUE
                  ELSE /\ dir' = "good" /\ UNCHANGED corrupt
  /\ UNCHANGED <<wr, att, ann, rd, flaky, crashes>>

\* the first ok result cancels the other transfer: it writes nothing more
Cancel(p, s) ==
  /\ res[p] = "ok" /\ tr[p][s] = "run"
  /\ LET n == PartName(p, s) IN
     /\ pf' = [pf EXCEPT ![n] = "none"] /\ wr' = [wr EXCEPT ![n] = @ - 1]
  /\ tr' = [tr EXCEPT ![p][s] = "cancel"]
  /\ UNCHANGED <<dir, corrupt, att, res, ann, rd, flaky, crashes>>

\* every sink was tried or is out: the chunk is reported missing
Missing(p) ==
  /\ res[p] = "run"
  /\ \A s \in Sinks : tr[p][s] = "bad" \/ (tr[p][s] \in {"idle", "fail"} /\ att[p][s] = MaxAttempts)
  /\ res' = [res EXCEPT ![p] = "missing"]
  /\ UNCHANGED <<dir, corrupt, pf, wr, tr, att, ann, rd, flaky, crashes>>

\* the process ends: running transfers stop, their part files stay; a new run starts afresh
Crash(p) ==
  /\ crashes < MaxCrashes /\ res[p] = "run"
  /\ crashes' = crashes + 1
  /\ wr' = [n \in Names |-> wr[n] - Cardinality({s \in Sinks : tr[p][s] = "run" /\ PartName(p, s) = n})]
  /\ tr' = [tr EXCEPT ![p] = [s \in Sinks |-> "idle"]] /\ att' = [att EXCEPT ![p] = [s \in Sinks |-> 0]]
  /\ res' = [res EXCEPT ![p] = "idle"]
  /\ UNCHANGED <<dir, corrupt, pf, ann, rd, flaky>>

Work ==
  \/ \E p \in Procs : Begin(p) \/ Missing(p)
  \/ \E p \in Procs, s \in Sinks : Start(p, s) \/ Write(p, s) \/ Finish(p, s) \/ Fail(p, s) \/ Verify(p, s) \/ Cancel(p, s)
  \/ Announce \/ Read \/ Answer

Next == Work \/ (\E p \in Procs : Crash(p)) \/ UNCHANGED vars   \* the end: no deadlock report

Spec == Init /\ [][Next]_vars /\ WF_vars(Work)

----------------------------------------------------------------------
\* the chunk file is whole and has the recorded hash, or it is the damaged one from the start
InstalledVerified == dir # "partial" /\ (dir = "bad" => LocalBad)

\* a part file has at most one writer
OneWriter == \A n \in Names : wr[n] <= 1

\* a read is reported as failed only if no sink could have given the chunk
NoFalseMiss == rd = "fail" => GoodSink = {}

\* every fetch ends: the chunk is installed or reported missing (the retries ran out)
Resolved == \A p \in Procs : (res[p] = "run") ~> (res[p] \in {"ok", "missing"})

\* a chunk that a good sink has is installed in the end
Installed == (ann /\ GoodSink # {}) => <>(dir = "good")
=============================================================================
