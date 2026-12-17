----------------------------- MODULE Snapshot -----------------------------
(* Backup runs, snapshots and mounts of elykseer-ml 0.12.0 (bin/lxr_backup.ml,
   elykseer-utils/relfiles.ml, reldirs.ml, bin/lxr_mount.ml).

   The database is a tree of the identity: the listing of every directory (name -> hash of
   the version of the file) and the relation of every file hash (its blocks: here the
   assembly that holds it). A commit changes the tree atomically (an irmin commit moves
   a git ref by renaming a file; both models assume it) and is applied to the head at that
   moment (irmin retries a conflicting commit on the new head). A snapshot is a branch at the
   head of that moment: a tree, which never changes. A mount reads the listings and
   the relations of one snapshot.

   A backup run: scan the files (a file that cannot be read keeps its entry), upload an
   assembly for every changed file (its key and chunks are durable before the commit),
   then ONE commit: Relfiles.add_all with the listing changes (Reldirs.changes), then the
   snapshot. Two runs may overlap; a run may crash between any two steps.

   Abstraction: one directory with files Files; a file version is a number; the hash of a
   version is <<file, version>> and names its relation and its assembly; each changed
   file is one assembly. Assemblies are retired by a retention policy. Commit.tla has the
   write path in detail; Restorable here is its Restorable for one entry. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Files,
  MaxV,        \* versions a file can reach
  MaxEdits,    \* changes of the files by the user (edit, create, remove)
  Runs,        \* the backup runs that may overlap
  MaxCrashes,
  ReadFail,    \* a file may fail to be read in a run: its entry is kept
  OneCommit,   \* listing changes and relations in one commit (0.12.0), or two
  Retire       \* "never" | "unreferenced" | "by_head"

ASSUME OneCommit \in BOOLEAN /\ ReadFail \in BOOLEAN
ASSUME Retire \in {"never", "unreferenced", "by_head"}

Vs == 0..MaxV
Hash == Files \X Vs                         \* <<file, version>>
Tree == [list : [Files -> Vs], rels : SUBSET Hash]
Pcs == {"idle", "scanned", "uploaded", "listed", "committed", "done"}

VARIABLES
  hd,        \* the head: a tree
  snaps,     \* the snapshots: trees
  asm,       \* hashes whose assembly is durable (key and chunks)
  fs,        \* the files now: file -> version, 0 = absent
  top,       \* file -> highest version made
  pc,        \* run -> step
  seen,      \* run -> what its scan saw: file -> version
  fresh,     \* run -> hashes whose assembly it uploaded
  edits, crashes

vars == <<hd, snaps, asm, fs, top, pc, seen, fresh, edits, crashes>>
run == <<pc, seen, fresh>>

Empty == [list |-> [f \in Files |-> 0], rels |-> {}]
Entry(t) == {<<f, t.list[f]>> : f \in {g \in Files : t.list[g] > 0}}   \* the hashes a listing names

Init ==
  /\ hd = Empty /\ snaps = {} /\ asm = {}
  /\ fs = [f \in Files |-> 0] /\ top = [f \in Files |-> 0]
  /\ pc = [r \in Runs |-> "idle"] /\ seen = [r \in Runs |-> [f \in Files |-> 0]]
  /\ fresh = [r \in Runs |-> {}]
  /\ edits = 0 /\ crashes = 0

TypeOK ==
  /\ hd \in Tree /\ snaps \subseteq Tree /\ asm \subseteq Hash
  /\ fs \in [Files -> Vs] /\ top \in [Files -> Vs]
  /\ pc \in [Runs -> Pcs] /\ seen \in [Runs -> [Files -> Vs]] /\ fresh \in [Runs -> SUBSET Hash]
  /\ edits \in 0..MaxEdits /\ crashes \in 0..MaxCrashes

----------------------------------------------------------------------
\* ---- the user
Edit(f) ==                                     \* new content, or a new file
  /\ edits < MaxEdits /\ top[f] < MaxV
  /\ fs' = [fs EXCEPT ![f] = top[f] + 1] /\ top' = [top EXCEPT ![f] = top[f] + 1]
  /\ edits' = edits + 1
  /\ UNCHANGED <<hd, snaps, asm, run, crashes>>

Delete(f) ==
  /\ edits < MaxEdits /\ fs[f] > 0
  /\ fs' = [fs EXCEPT ![f] = 0] /\ edits' = edits + 1
  /\ UNCHANGED <<hd, snaps, asm, top, run, crashes>>

\* ---- a backup run
Scan(r) ==
  /\ pc[r] = "idle"
  /\ \E s \in [Files -> Vs] :
       /\ \A f \in Files : s[f] = fs[f] \/ (ReadFail /\ s[f] = hd.list[f] /\ fs[f] > 0)
       /\ seen' = [seen EXCEPT ![r] = s]
  /\ pc' = [pc EXCEPT ![r] = "scanned"]
  /\ UNCHANGED <<hd, snaps, asm, fs, top, fresh, edits, crashes>>

\* the assemblies of the changed files: key and chunks durable, no reference yet
Upload(r) ==
  /\ pc[r] = "scanned"
  /\ LET new == {<<f, seen[r][f]>> : f \in {g \in Files : seen[r][g] > 0 /\ <<g, seen[r][g]>> \notin hd.rels}}
     IN /\ asm' = asm \cup new /\ fresh' = [fresh EXCEPT ![r] = new]
  /\ pc' = [pc EXCEPT ![r] = "uploaded"]
  /\ UNCHANGED <<hd, snaps, fs, top, seen, edits, crashes>>

\* the entries of the directory as the run saw it; what was not seen is gone from the listing
NewList(r) == seen[r]

\* Relfiles.add_all with the changes: one commit
CommitAll(r) ==
  /\ OneCommit /\ pc[r] = "uploaded"
  /\ hd' = [list |-> NewList(r), rels |-> hd.rels \cup fresh[r]]
  /\ pc' = [pc EXCEPT ![r] = "committed"]
  /\ UNCHANGED <<snaps, asm, fs, top, seen, fresh, edits, crashes>>

\* two commits (what 0.12.0 does not do): the listing, then the relations
CommitList(r) ==
  /\ ~OneCommit /\ pc[r] = "uploaded"
  /\ hd' = [hd EXCEPT !.list = NewList(r)]
  /\ pc' = [pc EXCEPT ![r] = "listed"]
  /\ UNCHANGED <<snaps, asm, fs, top, seen, fresh, edits, crashes>>

CommitRels(r) ==
  /\ ~OneCommit /\ pc[r] = "listed"
  /\ hd' = [hd EXCEPT !.rels = @ \cup fresh[r]]
  /\ pc' = [pc EXCEPT ![r] = "committed"]
  /\ UNCHANGED <<snaps, asm, fs, top, seen, fresh, edits, crashes>>

\* Relfiles.snapshot: a branch at the head of this moment, which may be the commit of another run
TakeSnapshot(r) ==
  /\ pc[r] = "committed"
  /\ snaps' = snaps \cup {hd}
  /\ pc' = [pc EXCEPT ![r] = "done"]
  /\ UNCHANGED <<hd, asm, fs, top, seen, fresh, edits, crashes>>

\* a run starts again after it ended (the next backup)
Again(r) ==
  /\ pc[r] = "done"
  /\ pc' = [pc EXCEPT ![r] = "idle"] /\ fresh' = [fresh EXCEPT ![r] = {}]
  /\ UNCHANGED <<hd, snaps, asm, fs, top, seen, edits, crashes>>

Crash(r) ==
  /\ crashes < MaxCrashes /\ pc[r] \notin {"idle", "done"}
  /\ crashes' = crashes + 1
  /\ pc' = [pc EXCEPT ![r] = "idle"] /\ fresh' = [fresh EXCEPT ![r] = {}]
  /\ UNCHANGED <<hd, snaps, asm, fs, top, seen, edits>>

\* ---- retirement of assemblies (key rotation, retention); only between runs, as Commit.tla
Referenced ==
  UNION {Entry(t) : t \in snaps \cup {hd}}
Retirable(h) ==
  /\ h \in asm /\ \A r \in Runs : pc[r] \in {"idle", "done"}
  /\ CASE Retire = "unreferenced" -> h \notin Referenced
       [] Retire = "by_head" -> h \notin Entry(hd)
       [] OTHER -> FALSE

RetireAsm(h) ==
  /\ Retirable(h)
  /\ asm' = asm \ {h}
  /\ hd' = [hd EXCEPT !.rels = @ \ {h}]      \* the relation goes too, or dedup would reuse it
  /\ UNCHANGED <<snaps, fs, top, run, edits, crashes>>

Progress ==
  \/ \E f \in Files : Edit(f) \/ Delete(f)
  \/ \E r \in Runs : Scan(r) \/ Upload(r) \/ CommitAll(r) \/ CommitList(r) \/ CommitRels(r)
                     \/ TakeSnapshot(r) \/ Again(r)
  \/ \E h \in Hash : RetireAsm(h)

Next == Progress \/ (\E r \in Runs : Crash(r)) \/ UNCHANGED vars   \* the end: no deadlock report

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------
\* a listing entry has its relation, and the assembly of the relation is durable (Commit.tla: Restorable)
Related(t) == \A f \in Files : t.list[f] > 0 => <<f, t.list[f]>> \in t.rels
Restorable(t, f) == t.list[f] > 0 /\ <<f, t.list[f]>> \in t.rels /\ <<f, t.list[f]>> \in asm

\* a mount sees listings and relations of one commit: no listing without its relation
MountConsistent == \A t \in snaps : Related(t)

\* every entry of a snapshot is restorable, also after later runs and removals
SnapshotRestorable == \A t \in snaps : \A f \in Files : t.list[f] > 0 => Restorable(t, f)

\* the head too, between the commit of a run and its end
HeadRelated == Related(hd)

\* a snapshot never changes, and none is lost
SnapshotsStay == [][snaps \subseteq snaps']_vars
=============================================================================
