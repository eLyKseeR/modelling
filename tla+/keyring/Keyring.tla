----------------------------- MODULE Keyring -----------------------------
(* The keyring of an identity and the sealed entries of the repository database of
   elykseer-ml 0.12.0 (elykseer-utils/keyring.ml, metacrypt.ml), as THREAT_MODEL.md
   (../csi) describes them.

   The keyring of identity i is one entry at <<i, keyring>>: a message signed by the
   owner and encrypted to the recipients; it holds the key id (kid) of the keys, the
   my_id they are for, and the recipients. Every other entry is sealed under the data key
   of its kid, with its path as additional data. A reader (a recipient) loads the keyring
   of an identity: it takes the message only if it can decrypt it, if the signer is the one it
   pinned, and if the message names this my_id and the kid of the entry. It then reads
   entries that carry its kid and authenticate at their path.

   Actors: the owner (init, set_recipients, writes entries with its keys), the recipients rd
   (reader) and g (removed later), an attacker who writes to the database (plants a
   keyring, moves entries, restores an older state of the database). Cryptography is
   ideal: only a holder of a key makes a valid message or entry; an entry cannot be
   changed, only copied or replaced. A key id stands for the data key of that keyring.

   Removing g: set_recipients encrypts the same keys to the others (OnRemoval =
   "same_keys", the 0.12.0 rule: g keeps the data key it has seen), or the owner makes a
   new identity with new keys and writes there from now on ("new_identity", the advice of
   the ROADMAP). *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  MaxWrites,   \* entries the owner writes
  MaxAttacks,  \* actions of the attacker
  Pinned,      \* the reader accepts only the signer it pinned
  AadPath,     \* the path is authenticated with the entry
  OnRemoval,   \* "same_keys" | "new_identity"
  Rollback     \* the attacker can restore an older state of the whole database

ASSUME Pinned \in BOOLEAN /\ AadPath \in BOOLEAN /\ Rollback \in BOOLEAN
ASSUME OnRemoval \in {"same_keys", "new_identity"}
ASSUME MaxWrites \in Nat /\ MaxAttacks \in Nat

Ids == 1..2
Kids == 1..4
Recipients == {"rd", "g"}
Kinds == {"keyring", "data", "aux"}      \* aux: a second path under the same keys
Loc == [id : Ids, k : Kinds]
Loc0 == [id |-> 0, k |-> "none"]
KR(i) == [id |-> i, k |-> "keyring"]
DT(i) == [id |-> i, k |-> "data"]
Locs == Loc

\* one shape for every entry; kind "empty" is no entry
E0 == [kind |-> "empty", kid |-> 0, aad |-> Loc0, by |-> "none", v |-> 0, gone |-> {},
       signer |-> "none", to |-> {}, myid |-> 0, mkid |-> 0, mv |-> FALSE]

VARIABLES
  db,         \* location -> entry
  hist,       \* earlier states of db (what a rollback can restore)
  okey,       \* identity -> the kid of the owner's keys, 0 = not made
  cur,        \* the identity the owner writes to
  gone,       \* recipients that were removed
  kn,         \* recipient -> kids whose data key it has seen
  planted,    \* kids the attacker made
  ver,        \* location -> version of the entry the owner wrote last
  ld,         \* reader: identity -> kid of the keys it loaded, 0 = none
  reads,      \* entries the reader accepted: [loc, e, fresh]
  nk, wr, at

vars == <<db, hist, okey, cur, gone, kn, planted, ver, ld, reads, nk, wr, at>>

Init ==
  /\ db = [l \in Loc |-> IF l = KR(1)
              THEN [E0 EXCEPT !.kind = "keyring", !.kid = 1, !.by = "owner", !.signer = "owner",
                              !.to = Recipients, !.myid = 1, !.mkid = 1]
              ELSE E0]
  /\ hist = {}
  /\ okey = [i \in Ids |-> IF i = 1 THEN 1 ELSE 0]
  /\ cur = 1 /\ gone = {}
  /\ kn = [p \in Recipients |-> {1}] /\ planted = {}
  /\ ver = [l \in Loc |-> 0] /\ ld = [i \in Ids |-> 0] /\ reads = {}
  /\ nk = 1 /\ wr = 0 /\ at = 0

TypeOK ==
  /\ db \in [Loc -> [kind : {"empty", "keyring", "sealed", "plain"}, kid : 0..4, aad : Loc \cup {Loc0},
                     by : {"none", "owner", "adv"}, v : 0..MaxWrites, gone : SUBSET Recipients,
                     signer : {"none", "owner", "adv"}, to : SUBSET Recipients, myid : 0..2, mkid : 0..4,
                     mv : BOOLEAN]]
  /\ okey \in [Ids -> 0..4] /\ cur \in Ids /\ gone \subseteq Recipients
  /\ kn \in [Recipients -> SUBSET Kids] /\ planted \subseteq Kids
  /\ ver \in [Loc -> 0..MaxWrites] /\ ld \in [Ids -> 0..4]
  /\ nk \in 0..4 /\ wr \in 0..MaxWrites /\ at \in 0..MaxAttacks

----------------------------------------------------------------------
\* ---- the owner
Sealed(l, v) == [E0 EXCEPT !.kind = "sealed", !.kid = okey[l.id], !.aad = l, !.by = "owner",
                           !.v = v, !.gone = gone]

\* lxr_backup: Metacrypt.seal needs loaded keys (okey # 0), else it raises and nothing is stored
OwnerWrite ==
  /\ wr < MaxWrites /\ okey[cur] # 0
  /\ LET l == DT(cur) IN
     /\ db' = [db EXCEPT ![l] = Sealed(l, ver[l] + 1)]
     /\ ver' = [ver EXCEPT ![l] = @ + 1]
  /\ hist' = hist \cup {db} /\ wr' = wr + 1
  /\ UNCHANGED <<okey, cur, gone, kn, planted, ld, reads, nk, at>>

KeyringEntry(i, kid, to) ==
  [E0 EXCEPT !.kind = "keyring", !.kid = kid, !.by = "owner", !.signer = "owner", !.to = to,
             !.gone = gone', !.myid = i, !.mkid = kid]

\* a recipient is removed, by set_recipients (same keys) or by a new identity (new keys)
Remove ==
  /\ gone = {} /\ "g" \in Recipients
  /\ gone' = {"g"}
  /\ IF OnRemoval = "same_keys"
       THEN /\ db' = [db EXCEPT ![KR(cur)] = KeyringEntry(cur, okey[cur], {"rd"})]
            /\ UNCHANGED <<okey, cur, kn, nk>>
       ELSE \E i \in Ids :
              /\ i # cur /\ db[KR(i)].kind = "empty"          \* init refuses an existing keyring
              /\ nk < 4
              /\ db' = [db EXCEPT ![KR(i)] = KeyringEntry(i, nk + 1, {"rd"})]
              /\ okey' = [okey EXCEPT ![i] = nk + 1] /\ nk' = nk + 1 /\ cur' = i
              /\ kn' = [kn EXCEPT !["rd"] = @ \cup {nk + 1}]
  /\ hist' = hist \cup {db}
  /\ UNCHANGED <<planted, ver, ld, reads, wr, at>>

\* ---- the attacker: writes to the database
Attacking == at < MaxAttacks

\* a keyring of its own, signed by itself, encrypted to the reader
Plant(i) ==
  /\ Attacking /\ nk < 4
  /\ db' = [db EXCEPT ![KR(i)] = [E0 EXCEPT !.kind = "keyring", !.kid = nk + 1, !.by = "adv",
                                            !.signer = "adv", !.to = Recipients, !.myid = i, !.mkid = nk + 1]]
  /\ planted' = planted \cup {nk + 1} /\ nk' = nk + 1 /\ at' = at + 1
  /\ UNCHANGED <<hist, okey, cur, gone, kn, ver, ld, reads, wr>>

\* copies an entry to another path (the copy is marked: mv)
Move(l1, l2) ==
  /\ Attacking /\ l1 # l2 /\ db[l1].kind # "empty"
  /\ db' = [db EXCEPT ![l2] = [db[l1] EXCEPT !.mv = TRUE]] /\ at' = at + 1
  /\ UNCHANGED <<hist, okey, cur, gone, kn, planted, ver, ld, reads, nk, wr>>

\* an entry that is not sealed
Junk(l) ==
  /\ Attacking
  /\ db' = [db EXCEPT ![l] = [E0 EXCEPT !.kind = "plain", !.by = "adv"]] /\ at' = at + 1
  /\ UNCHANGED <<hist, okey, cur, gone, kn, planted, ver, ld, reads, nk, wr>>

\* the whole database as it was
Restore ==
  /\ Rollback /\ Attacking
  /\ \E h \in hist : db' = h
  /\ at' = at + 1
  /\ UNCHANGED <<hist, okey, cur, gone, kn, planted, ver, ld, reads, nk, wr>>

\* ---- the reader rd
Load(i) ==
  /\ LET e == db[KR(i)] IN
     /\ e.kind = "keyring" /\ "rd" \in e.to
     /\ ~Pinned \/ e.signer = "owner"
     /\ e.myid = i /\ e.mkid = e.kid
     /\ ld' = [ld EXCEPT ![i] = e.kid]
  /\ UNCHANGED <<db, hist, okey, cur, gone, kn, planted, ver, reads, nk, wr, at>>

Read(l) ==
  /\ l.k # "keyring" /\ ld[l.id] # 0
  /\ LET e == db[l] IN
     /\ e.kind = "sealed" /\ e.kid = ld[l.id]
     /\ ~AadPath \/ e.aad = l
     /\ reads' = reads \cup {[loc |-> l, e |-> e, fresh |-> e.v = ver[l]]}
  /\ UNCHANGED <<db, hist, okey, cur, gone, kn, planted, ver, ld, nk, wr, at>>

Next ==
  \/ OwnerWrite \/ Remove
  \/ \E i \in Ids : Plant(i) \/ Load(i)
  \/ \E l1, l2 \in Loc : Move(l1, l2)
  \/ \E l \in Loc : Junk(l) \/ Read(l)
  \/ Restore
  \/ UNCHANGED vars      \* the end: no deadlock report

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------
\* the reader holds no key that the attacker made
NoPlantedKeys == \A i \in Ids : ld[i] \notin planted

\* the keys of identity i are the ones the owner made for i
KeysOfMyId == \A i \in Ids : ld[i] = 0 \/ ld[i] = okey[i]

\* nothing is stored without keys
StoredWithKeys == \A l \in Loc : db[l].by = "owner" => db[l].kid # 0

\* a keyring written after the removal is not encrypted to the removed
NoRemovedInKeyring == \A i \in Ids : (db[KR(i)].by = "owner") => db[KR(i)].to \cap db[KR(i)].gone = {}

\* an entry written after the removal is under keys that the removed has not seen
RemovedCannotRead ==
  \A l \in Loc : (db[l].kind = "sealed" /\ db[l].by = "owner") =>
    \A p \in db[l].gone : db[l].kid \notin kn[p]

\* what the reader accepted was written for the path it was read at
ReadInPlace == \A r \in reads : r.e.aad = r.loc

\* ... and was the last version of the owner. A copy that was moved (and so could be put back
\* on its path later) is a replay of one entry, the same limit as a restored database
\* that Restore shows: it is not claimed here
ReadFresh == \A r \in reads : r.fresh \/ r.e.mv
=============================================================================
