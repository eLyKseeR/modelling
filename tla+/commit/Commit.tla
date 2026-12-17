----------------------------- MODULE Commit -----------------------------
(* Commit ordering and crash consistency of the write path (plan002).
   A backup run fills assemblies with blocks, extracts each one chunk by chunk,
   and commits the keys and the file metadata. The writer may crash between any
   two durable steps and start again. Chunks are then copied to sinks, each sink
   its share, and the local copies or old assemblies may be removed. A sink may
   fail for good; its share then goes to other sinks.

   Abstraction: a block is a unit, an assembly holds K blocks, its chunks are
   numbered 1..NC and written locally in this order. All assemblies share one
   placement. Privacy is a rule on the first distribution: no sink gets all
   chunks. It assumes that a sink cannot tell which chunks belong together (the
   chunk ids are hashes over the secret assembly id), so a repair that completes
   a sink's set is accepted.
   Assembly ids are 1, 2, ... and never reused (the code draws random ids).
   The model starts with the files in Initial active in version 1, all stored in
   assembly 1. Each run backs up every file in the next version. *)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS Files, Initial,
          NB,          \* blocks per file
          K,           \* blocks per assembly
          NC,          \* chunks per assembly
          NAids,       \* assembly ids available (too few shows as a deadlock)
          Sinks, R,    \* sinks and replication target
          W,           \* first distribution: chunks of an assembly per sink
          MaxLoss,     \* sinks that may fail for good
          Runs,        \* complete backup runs wanted
          MaxCrashes, MaxFails,
          Order,       \* "keys_first" | "files_first" | "atomic"
          KeyPersist,  \* "at_end" | "per_assembly"
          WriteMode,   \* "atomic_replace" | "in_place"
          GuardRefs,   \* write references only to assemblies with durable key and chunks
          FailExtract, \* writing a chunk may fail
          Distribute,  \* "none" | "after_commit"
          LocalGC,     \* "never" | "after_r_replicas" | "eager"
          Dedup,       \* an unchanged block keeps its old reference
          Retire,      \* "never" | "by_age" | "unreferenced" | "unreferenced_snaps"
          Snapshots    \* a snapshot of the active versions after every complete commit (0.12)

ASSUME Initial \subseteq Files /\ NB \in Nat \ {0} /\ K \in Nat \ {0} /\ NC \in Nat \ {0}
ASSUME R \in Nat \ {0} /\ R <= Cardinality(Sinks) /\ Runs \in Nat \ {0}
ASSUME W \in Nat \ {0} /\ W < NC                       \* privacy: no sink starts with all chunks
ASSUME Distribute = "after_commit" => Cardinality(Sinks) * W >= R * NC
ASSUME MaxLoss \in 0..(Cardinality(Sinks) - R)
ASSUME Order \in {"keys_first", "files_first", "atomic"}
ASSUME KeyPersist \in {"at_end", "per_assembly"}
ASSUME WriteMode \in {"atomic_replace", "in_place"}
ASSUME GuardRefs \in BOOLEAN /\ FailExtract \in BOOLEAN /\ Dedup \in BOOLEAN
ASSUME Distribute \in {"none", "after_commit"}
ASSUME LocalGC \in {"never", "after_r_replicas", "eager"}
ASSUME Retire \in {"never", "by_age", "unreferenced", "unreferenced_snaps"}
ASSUME Snapshots \in BOOLEAN

VARIABLES
  \* volatile: lost in a crash
  phase,      \* "run" | "closing" | "commit" | "snap" | "done" | "down"
  todo,       \* files of this run not yet read completely
  cur,        \* file being read, or NoFile
  memRefs,    \* file -> references collected in this run
  wAid,       \* writable assembly, 0 = none
  wFill,      \* blocks in it
  extracting, \* its chunks are being written
  pending,    \* assembly whose key must be persisted now (per_assembly), 0 = none
  kMem,       \* keys held in memory
  keysDone,   \* the key commit of this run happened
  handled,    \* files whose metadata step is over
  skipped,    \* files refused by GuardRefs
  writing,    \* file being overwritten in place, or NoFile
  \* durable
  chunksDisk, \* assembly -> chunks in the local chunk directory
  localGone,  \* assemblies whose local chunks were removed
  keysDB,     \* relkeys
  filesDB,    \* relfiles: file -> [v |-> version (0 = none), refs |-> sequence]
  torn,       \* files whose metadata is half written
  sinkHas,    \* sink -> <<assembly, chunk number>> stored there
  share,      \* the recorded placement: sink -> chunk numbers it is to hold
  dead,       \* sinks lost for good
  born,       \* assembly -> version of the run that created it
  nA,         \* assembly ids used
  runs,       \* complete runs
  snaps,      \* the snapshots: the metadata of all files at the end of a run (branch at the head)
  crashes, fails

volatile == <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
              keysDone, handled, skipped, writing>>
placement == <<share, dead>>
durable  == <<chunksDisk, localGone, keysDB, filesDB, torn, sinkHas, born, nA,
              runs, crashes, fails, placement>>
vars == <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
          keysDone, handled, skipped, writing, chunksDisk, localGone, keysDB,
          filesDB, torn, sinkHas, born, nA, runs, snaps, crashes, fails, share, dead>>

NoFile == "nofile"
Aids == 1..NAids
Chunks == 1..NC
NS == Cardinality(Sinks)
\* the share of the i-th sink as distribute_by_weight plans it for equal weights W:
\* a window of W consecutive chunks on a ring
SinkNo == CHOOSE n \in [Sinks -> 1..NS] : \A s, t \in Sinks : n[s] = n[t] => s = t
FirstShare == [s \in Sinks |-> {(((SinkNo[s] - 1) * W + j) % NC) + 1 : j \in 0..(W - 1)}]
Ref == [a : Aids, d : BOOLEAN]       \* d: carried over by dedup
Refs == UNION {[1..n -> Ref] : n \in 0..NB}
Absent == [v |-> 0, refs |-> <<>>]
Version == runs + 2                  \* the version the current run writes

\* ---- predicates over the durable state
Replicas(a, c) == {s \in Sinks : <<a, c>> \in sinkHas[s]}
LocalFull(a) == chunksDisk[a] = NC /\ a \notin localGone
HasChunks(a) == LocalFull(a) \/ \A c \in Chunks : Replicas(a, c) # {}
Spread(a) == \A c \in Chunks : Cardinality(Replicas(a, c)) >= R
Live(a) == a \in keysDB /\ HasChunks(a)
\* what the storage protocol hands to the economic model (econ/): paying may start
Stored(a) == a \in keysDB /\ Spread(a)
AidsOf(refs) == {refs[i].a : i \in DOMAIN refs}
Active(f) == filesDB[f].v > 0 /\ f \notin torn
Referenced == UNION {AidsOf(filesDB[f].refs) : f \in {g \in Files : Active(g)}}
\* what the snapshots reference
SnapReferenced == UNION {AidsOf(s[f].refs) : s \in snaps, f \in Files}
Restorable(f) == Active(f) /\ \A a \in AidsOf(filesDB[f].refs) : Live(a)

----------------------------------------------------------------------
FreshRun == /\ todo' = Files /\ cur' = NoFile
            /\ memRefs' = [f \in Files |-> <<>>]
            /\ wAid' = 0 /\ wFill' = 0 /\ extracting' = FALSE /\ pending' = 0
            /\ kMem' = {} /\ keysDone' = FALSE /\ handled' = {} /\ skipped' = {}
            /\ writing' = NoFile

InitFiles == [f \in Files |->
        IF f \in Initial THEN [v |-> 1, refs |-> [i \in 1..NB |-> [a |-> 1, d |-> FALSE]]]
        ELSE Absent]

Init ==
  /\ phase = "run" /\ todo = Files /\ cur = NoFile
  /\ memRefs = [f \in Files |-> <<>>]
  /\ wAid = 0 /\ wFill = 0 /\ extracting = FALSE /\ pending = 0
  /\ kMem = {} /\ keysDone = FALSE /\ handled = {} /\ skipped = {} /\ writing = NoFile
  /\ chunksDisk = [a \in Aids |-> IF a = 1 /\ Initial # {} THEN NC ELSE 0]
  /\ localGone = {}
  /\ keysDB = IF Initial # {} THEN {1} ELSE {}
  /\ filesDB = InitFiles
  /\ snaps = IF Snapshots /\ Initial # {} THEN {InitFiles} ELSE {}      \* the earlier backup had one
  /\ torn = {}
  /\ sinkHas = [s \in Sinks |-> {}]
  /\ born = [a \in Aids |-> IF a = 1 /\ Initial # {} THEN 1 ELSE 0]
  /\ nA = IF Initial # {} THEN 1 ELSE 0
  /\ runs = 0 /\ crashes = 0 /\ fails = 0
  /\ share = FirstShare /\ dead = {}

TypeOK ==
  /\ phase \in {"run", "closing", "commit", "snap", "done", "down"}
  /\ snaps \subseteq [Files -> [v : 0..(Runs + 1), refs : Refs]]
  /\ todo \subseteq Files /\ cur \in Files \cup {NoFile}
  /\ memRefs \in [Files -> Refs]
  /\ wAid \in 0..NAids /\ wFill \in 0..K /\ extracting \in BOOLEAN /\ pending \in 0..NAids
  /\ kMem \subseteq Aids /\ keysDone \in BOOLEAN
  /\ handled \subseteq Files /\ skipped \subseteq handled /\ writing \in Files \cup {NoFile}
  /\ chunksDisk \in [Aids -> 0..NC] /\ localGone \subseteq Aids /\ keysDB \subseteq Aids
  /\ filesDB \in [Files -> [v : 0..(Runs + 1), refs : Refs]]
  /\ torn \subseteq Files /\ sinkHas \in [Sinks -> SUBSET (Aids \X Chunks)]
  /\ share \in [Sinks -> SUBSET Chunks] /\ dead \subseteq Sinks
  /\ born \in [Aids -> 0..(Runs + 1)] /\ nA \in 0..NAids
  /\ runs \in 0..Runs /\ crashes \in 0..MaxCrashes /\ fails \in 0..MaxFails

----------------------------------------------------------------------
\* ---- step 1 and 3: read files, add blocks (memory only)
Busy == extracting \/ pending # 0    \* the writer is one thread

PickFile(f) ==
  /\ phase = "run" /\ ~Busy /\ cur = NoFile /\ f \in todo
  /\ cur' = f
  /\ UNCHANGED <<phase, todo, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

Reading == phase = "run" /\ ~Busy /\ cur # NoFile /\ Len(memRefs[cur]) < NB

\* a changed block goes into the writable assembly
AddBlock ==
  /\ Reading
  /\ IF wAid = 0
       THEN /\ nA < NAids
            /\ nA' = nA + 1 /\ wAid' = nA + 1 /\ wFill' = 1
            /\ born' = [born EXCEPT ![nA + 1] = Version]
       ELSE /\ wFill < K
            /\ wFill' = wFill + 1 /\ UNCHANGED <<nA, wAid, born>>
  /\ memRefs' = [memRefs EXCEPT ![cur] = Append(@, [a |-> wAid', d |-> FALSE])]
  /\ UNCHANGED <<phase, todo, cur, extracting, pending, kMem, keysDone, handled,
                 skipped, writing, chunksDisk, localGone, keysDB, filesDB, torn,
                 sinkHas, runs, crashes, fails, placement>>

\* an unchanged block keeps the reference of the active version (H7)
ReuseBlock ==
  /\ Reading /\ Dedup /\ Active(cur)
  /\ LET old == filesDB[cur].refs[Len(memRefs[cur]) + 1]
     IN memRefs' = [memRefs EXCEPT ![cur] = Append(@, [a |-> old.a, d |-> TRUE])]
  /\ UNCHANGED <<phase, todo, cur, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

FileDone ==
  /\ phase = "run" /\ ~Busy /\ cur # NoFile /\ Len(memRefs[cur]) = NB
  /\ todo' = todo \ {cur} /\ cur' = NoFile
  /\ UNCHANGED <<phase, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

\* ---- step 2 and 4: finalise an assembly: encrypt, write the chunks one by one
StartFinalise ==
  /\ ~Busy /\ wAid # 0
  /\ \/ phase = "run" /\ wFill = K /\ cur # NoFile /\ Len(memRefs[cur]) < NB
     \/ phase = "closing"
  /\ extracting' = TRUE
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, pending, kMem, keysDone,
                 handled, skipped, writing, durable>>

ExtractChunk ==
  /\ extracting /\ chunksDisk[wAid] < NC
  /\ chunksDisk' = [chunksDisk EXCEPT ![wAid] = @ + 1]
  /\ UNCHANGED <<volatile, localGone, keysDB, filesDB, torn, sinkHas, born, nA,
                 runs, crashes, fails, placement>>

ExtractDone ==
  /\ extracting /\ chunksDisk[wAid] = NC
  /\ kMem' = kMem \cup {wAid}
  /\ pending' = IF KeyPersist = "per_assembly" THEN wAid ELSE 0
  /\ extracting' = FALSE /\ wAid' = 0 /\ wFill' = 0
  /\ UNCHANGED <<phase, todo, cur, memRefs, keysDone, handled, skipped, writing, durable>>

\* a chunk cannot be written: no key; the run goes on and keeps the references (H4)
ExtractFail ==
  /\ FailExtract /\ fails < MaxFails /\ extracting /\ chunksDisk[wAid] < NC
  /\ fails' = fails + 1
  /\ extracting' = FALSE /\ wAid' = 0 /\ wFill' = 0
  /\ UNCHANGED <<phase, todo, cur, memRefs, pending, kMem, keysDone, handled,
                 skipped, writing, chunksDisk, localGone, keysDB, filesDB, torn,
                 sinkHas, born, nA, runs, crashes, placement>>

PersistKey ==
  /\ pending # 0
  /\ keysDB' = keysDB \cup {pending} /\ pending' = 0
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, kMem,
                 keysDone, handled, skipped, writing, chunksDisk, localGone,
                 filesDB, torn, sinkHas, born, nA, runs, crashes, fails, placement>>

Close ==
  /\ phase = "run" /\ ~Busy /\ cur = NoFile /\ todo = {}
  /\ phase' = "closing"
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

BeginCommit ==
  /\ phase = "closing" /\ ~Busy /\ wAid = 0
  /\ phase' = "commit"
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

\* ---- step 5: commit keys (5a) and file metadata (5b)
NewMeta(f) == [v |-> Version, refs |-> memRefs[f]]
Refused(f, keys) == GuardRefs /\ \E a \in AidsOf(memRefs[f]) : ~(a \in keys /\ HasChunks(a))

CommitKeys ==
  /\ phase = "commit" /\ Order # "atomic" /\ ~keysDone
  /\ Order = "files_first" => handled = Files
  /\ keysDB' = keysDB \cup kMem /\ keysDone' = TRUE
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, handled, skipped, writing, chunksDisk, localGone, filesDB,
                 torn, sinkHas, born, nA, runs, crashes, fails, placement>>

FilesTurn(f) == /\ phase = "commit" /\ Order # "atomic" /\ f \notin handled
                /\ Order = "keys_first" => keysDone

SkipFile(f) ==
  /\ FilesTurn(f) /\ writing = NoFile /\ Refused(f, keysDB)
  /\ handled' = handled \cup {f} /\ skipped' = skipped \cup {f}
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, keysDone, writing, durable>>

ReplaceFile(f) ==
  /\ FilesTurn(f) /\ WriteMode = "atomic_replace" /\ ~Refused(f, keysDB)
  /\ filesDB' = [filesDB EXCEPT ![f] = NewMeta(f)] /\ torn' = torn \ {f}
  /\ handled' = handled \cup {f}
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, keysDone, skipped, writing, chunksDisk, localGone, keysDB,
                 sinkHas, born, nA, runs, crashes, fails, placement>>

\* in place: truncate, then write (H3)
Truncate(f) ==
  /\ FilesTurn(f) /\ WriteMode = "in_place" /\ writing = NoFile /\ ~Refused(f, keysDB)
  /\ torn' = torn \cup {f} /\ writing' = f
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, keysDone, handled, skipped, chunksDisk, localGone, keysDB,
                 filesDB, sinkHas, born, nA, runs, crashes, fails, placement>>

WriteFile ==
  /\ writing # NoFile
  /\ filesDB' = [filesDB EXCEPT ![writing] = NewMeta(writing)]
  /\ torn' = torn \ {writing} /\ handled' = handled \cup {writing}
  /\ writing' = NoFile
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, keysDone, skipped, chunksDisk, localGone, keysDB, sinkHas,
                 born, nA, runs, crashes, fails, placement>>

\* one commit for keys and metadata, as a snapshot would give
CommitAtomic ==
  /\ phase = "commit" /\ Order = "atomic" /\ handled # Files
  /\ LET keys == keysDB \cup kMem
         no == {f \in Files : Refused(f, keys)}
     IN /\ keysDB' = keys /\ keysDone' = TRUE /\ skipped' = no /\ handled' = Files
        /\ filesDB' = [f \in Files |-> IF f \in no THEN filesDB[f] ELSE NewMeta(f)]
        /\ torn' = torn \cap no
  /\ UNCHANGED <<phase, todo, cur, memRefs, wAid, wFill, extracting, pending,
                 kMem, writing, chunksDisk, localGone, sinkHas, born, nA, runs,
                 crashes, fails, placement>>

Finish ==
  /\ phase = "commit" /\ keysDone /\ handled = Files
  /\ phase' = IF Snapshots THEN "snap" ELSE "done"
  /\ runs' = IF skipped = {} THEN runs + 1 ELSE runs
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, chunksDisk, localGone,
                 keysDB, filesDB, torn, sinkHas, born, nA, crashes, fails, placement>>

\* the next run, or a retry of a run that refused files
NewRun ==
  /\ phase = "done" /\ runs < Runs
  /\ phase' = "run" /\ FreshRun
  /\ UNCHANGED durable

\* ---- faults
Crash ==
  /\ phase \in {"run", "closing", "commit"} /\ crashes < MaxCrashes
  /\ crashes' = crashes + 1
  /\ phase' = "down" /\ FreshRun
  /\ UNCHANGED <<chunksDisk, localGone, keysDB, filesDB, torn, sinkHas, born, nA,
                 runs, fails, placement>>

Restart ==
  /\ phase = "down" /\ phase' = "run"
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem,
                 keysDone, handled, skipped, writing, durable>>

\* ---- step 7 and after: distribution, local cleanup, retirement
\* sink s gets what it lacks of its share, from the local directory or from other sinks
Put(a, s) ==
  /\ Distribute = "after_commit" /\ a \in Referenced /\ s \notin dead
  /\ LET want == ({a} \X share[s]) \ sinkHas[s]
     IN /\ want # {}
        /\ LocalFull(a) \/ \A x \in want : Replicas(a, x[2]) # {}
        /\ sinkHas' = [sinkHas EXCEPT ![s] = @ \cup want]
  /\ UNCHANGED <<volatile, chunksDisk, localGone, keysDB, filesDB, torn, born, nA,
                 runs, crashes, fails, placement>>

\* repair: a chunk number of a dead sink goes to a sink that does not have it, so
\* that two replicas never share a sink. That sink may end up with all chunks.
Reassign(s, c, t) ==
  /\ s \in dead /\ t \notin dead /\ c \in share[s] /\ c \notin share[t]
  /\ share' = [share EXCEPT ![s] = @ \ {c}, ![t] = @ \cup {c}]
  /\ UNCHANGED <<volatile, chunksDisk, localGone, keysDB, filesDB, torn, sinkHas,
                 born, nA, runs, crashes, fails, dead>>

GC(a) ==
  /\ a \in Referenced /\ LocalFull(a)
  /\ \/ LocalGC = "eager"
     \/ LocalGC = "after_r_replicas" /\ Spread(a)
  /\ localGone' = localGone \cup {a}
  /\ UNCHANGED <<volatile, chunksDisk, keysDB, filesDB, torn, sinkHas, born, nA,
                 runs, crashes, fails, placement>>

\* first cut of key rotation and retention, between runs: drop key and chunks
RetireAid(a) ==
  /\ phase = "done" /\ a \in keysDB
  /\ \/ Retire = "by_age" /\ born[a] < runs + 1       \* older than the last complete run
     \/ Retire = "unreferenced" /\ a \notin Referenced
     \/ Retire = "unreferenced_snaps" /\ a \notin Referenced /\ a \notin SnapReferenced
  /\ keysDB' = keysDB \ {a} /\ localGone' = localGone \cup {a}
  /\ sinkHas' = [s \in Sinks |-> {x \in sinkHas[s] : x[1] # a}]
  /\ UNCHANGED <<volatile, chunksDisk, filesDB, torn, born, nA, runs, crashes, fails,
                 placement>>

SinkLoss(s) ==
  /\ s \notin dead /\ Cardinality(dead) < MaxLoss
  /\ dead' = dead \cup {s} /\ sinkHas' = [sinkHas EXCEPT ![s] = {}]
  /\ UNCHANGED <<volatile, chunksDisk, localGone, keysDB, filesDB, torn, born, nA,
                 runs, crashes, fails, share>>

\* everything except the faults
Progress ==
  \/ \E f \in Files : PickFile(f) \/ SkipFile(f) \/ ReplaceFile(f) \/ Truncate(f)
  \/ AddBlock \/ ReuseBlock \/ FileDone \/ StartFinalise \/ ExtractChunk \/ ExtractDone
  \/ PersistKey \/ Close \/ BeginCommit \/ CommitKeys \/ WriteFile \/ CommitAtomic
  \/ Finish \/ NewRun \/ Restart
  \/ \E a \in Aids : GC(a) \/ RetireAid(a) \/ \E s \in Sinks : Put(a, s)
  \/ \E s, t \in Sinks, c \in Chunks : Reassign(s, c, t)

\* the end: no deadlock report for it
Terminated == phase = "done" /\ runs = Runs /\ UNCHANGED vars

\* ---- Relfiles.snapshot: a branch at the head, after the commit of the metadata
TakeSnap ==
  /\ phase = "snap"
  /\ snaps' = snaps \cup {filesDB} /\ phase' = "done"
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem, keysDone,
                 handled, skipped, writing, durable>>

\* a crash after the commit and before the branch: this run has no snapshot
SnapCrash ==
  /\ phase = "snap" /\ crashes < MaxCrashes
  /\ crashes' = crashes + 1 /\ phase' = "done"
  /\ UNCHANGED <<todo, cur, memRefs, wAid, wFill, extracting, pending, kMem, keysDone,
                 handled, skipped, writing, chunksDisk, localGone, keysDB, filesDB, torn,
                 sinkHas, born, nA, runs, fails, placement>>

Steps == Progress \/ SnapCrash \/ Crash \/ ExtractFail \/ (\E s \in Sinks : SinkLoss(s)) \/ Terminated

\* the other actions leave the snapshots alone
Next == (Steps /\ UNCHANGED snaps) \/ TakeSnap

\* no state repeats except by stuttering, so one fairness condition is enough
Spec == Init /\ [][Next]_vars /\ WF_vars((Progress /\ UNCHANGED snaps) \/ TakeSnap)

----------------------------------------------------------------------
\* every active reference has its key
KeyBeforeRef == Referenced \subseteq keysDB

ActiveRestorable == \A f \in Files : Active(f) => Restorable(f)

\* half-written metadata exists only while the writer is writing it
NoTornActive == \A f \in torn : writing = f

\* after a crash: at most one assembly per crash has chunks but no key
Orphans == {a \in Aids : chunksDisk[a] > 0 /\ a \notin keysDB}
OrphanBound1 == phase = "down" => Cardinality(Orphans) <= crashes

NeverLoseLastCopy == \A a \in Referenced : HasChunks(a)

DedupRefsLive ==
  \A f \in Files : Active(f) =>
    \A i \in DOMAIN filesDB[f].refs : filesDB[f].refs[i].d => Live(filesDB[f].refs[i].a)

\* a restorable file never stops being restorable (old version, or a restorable successor)
PrevVersionIntact == [][\A f \in Files : Restorable(f) => Restorable(f)']_vars

\* no sink has all chunks of an assembly (holds without sink loss)
NoSinkComplete ==
  \A s \in Sinks, a \in Aids : \E c \in Chunks : <<a, c>> \notin sinkHas[s]

\* once stored (every chunk on R sinks, and a key), an assembly stays stored
StoredStable == [][\A a \in Aids : Stored(a) => Stored(a)']_vars

\* in the end every file is active in the last version and restorable
Converges == <>[](\A f \in Files : filesDB[f].v = Runs + 1 /\ Restorable(f))

\* in the end every referenced assembly is stored
Replicated == <>[](\A a \in Referenced : Stored(a))
\* every file of a snapshot is restorable: the keys and chunks of what it references are there
\* (retention must look at the snapshots, not only at the active metadata)
SnapshotsRestorable ==
  \A s \in snaps, f \in Files : s[f].v > 0 => \A a \in AidsOf(s[f].refs) : Live(a)
=============================================================================
