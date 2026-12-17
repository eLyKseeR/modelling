---------------------------- MODULE Challenge ----------------------------
(* Challenges of lxr_audit (bin/lxr_audit.ml take_challenges, elykseer-utils/relchunks.ml,
   Distribution.new_challenges). A chunk record keeps a list of unused challenges, each with
   a number and the expected answer, and last_challenge. A challenge asks the sink for a
   MAC over the chunk with a key derived from the number: the sink cannot answer without
   the data, once. A number that is sent twice lets a sink answer from what it kept of the
   first answer, so a number must never be sent twice.

   Make (lxr_distribute -D PUT): adds numbers after last_challenge. Take: an audit run reads
   the record and removes one challenge. Store: it writes the record. Send: the challenge goes
   to the responder. Audit.take_challenges stores before it sends (Order = "store_first");
   a crash between the steps loses what the run holds in memory.
   Neither tool locks (found while reading, not tested): two audits at the same time, or a
   PUT during an audit (Overlap), are read-modify-write of the whole record: the record is
   overwritten as the run read it, minus its challenge. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Audits,      \* audit processes, at the same time
  MaxN,        \* challenge numbers that can be made
  MaxCrashes,
  Order,       \* "store_first" | "send_first"
  Overlap      \* a PUT (Make) may run while an audit holds a challenge

ASSUME Overlap \in BOOLEAN /\ Order \in {"store_first", "send_first"} /\ MaxN \in Nat \ {0}

Nums == 1..MaxN

VARIABLES
  avail,   \* the record on disk: unused challenge numbers
  last,    \* last_challenge on disk
  sent,    \* number -> times it was sent
  pc,      \* audit -> "idle" | "taken" | "stored" | "sent"
  tk,      \* audit -> the number it holds
  view,    \* audit -> record it read minus its number, as it will write it
  vlast,   \* audit -> last_challenge as it read it
  crashes

vars == <<avail, last, sent, pc, tk, view, vlast, crashes>>

Init ==
  /\ avail = {} /\ last = 0 /\ sent = [n \in Nums |-> 0]
  /\ pc = [a \in Audits |-> "idle"] /\ tk = [a \in Audits |-> 0]
  /\ view = [a \in Audits |-> {}] /\ vlast = [a \in Audits |-> 0] /\ crashes = 0

TypeOK ==
  /\ avail \subseteq Nums /\ last \in 0..MaxN /\ sent \in [Nums -> 0..2]
  /\ pc \in [Audits -> {"idle", "taken", "stored", "sent"}] /\ tk \in [Audits -> 0..MaxN]
  /\ view \in [Audits -> SUBSET Nums] /\ vlast \in [Audits -> 0..MaxN] /\ crashes \in 0..MaxCrashes

\* new_challenges: the numbers after the last one, written with the record
Make ==
  /\ last < MaxN /\ (Overlap \/ \A a \in Audits : pc[a] = "idle")
  /\ avail' = avail \cup {last + 1} /\ last' = last + 1
  /\ UNCHANGED <<sent, pc, tk, view, vlast, crashes>>

\* the audit reads the record and takes one challenge out of it
Take(a) ==
  /\ pc[a] = "idle" /\ avail # {}
  /\ \E n \in avail :
       /\ tk' = [tk EXCEPT ![a] = n] /\ view' = [view EXCEPT ![a] = avail \ {n}]
  /\ vlast' = [vlast EXCEPT ![a] = last]
  /\ pc' = [pc EXCEPT ![a] = "taken"]
  /\ UNCHANGED <<avail, last, sent, crashes>>

DoStore(a) ==
  /\ avail' = view[a] /\ last' = vlast[a]

DoSend(a) == sent' = [sent EXCEPT ![tk[a]] = IF @ < 2 THEN @ + 1 ELSE @]

Step1(a) ==      \* store, or send first
  /\ pc[a] = "taken"
  /\ IF Order = "store_first"
       THEN /\ DoStore(a) /\ UNCHANGED sent /\ pc' = [pc EXCEPT ![a] = "stored"]
       ELSE /\ DoSend(a) /\ UNCHANGED <<avail, last>> /\ pc' = [pc EXCEPT ![a] = "sent"]
  /\ UNCHANGED <<tk, view, vlast, crashes>>

Step2(a) ==
  /\ pc[a] \in {"stored", "sent"} /\ (pc[a] = "stored") = (Order = "store_first")
  /\ IF Order = "store_first"
       THEN /\ DoSend(a) /\ UNCHANGED <<avail, last>>
       ELSE /\ DoStore(a) /\ UNCHANGED sent
  /\ pc' = [pc EXCEPT ![a] = "idle"]
  /\ UNCHANGED <<tk, view, vlast, crashes>>

\* the process ends: what it holds in memory is gone
Crash(a) ==
  /\ crashes < MaxCrashes /\ pc[a] # "idle"
  /\ crashes' = crashes + 1
  /\ pc' = [pc EXCEPT ![a] = "idle"]
  /\ UNCHANGED <<avail, last, sent, tk, view, vlast>>

Next == Make \/ (\E a \in Audits : Take(a) \/ Step1(a) \/ Step2(a) \/ Crash(a)) \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------
\* a challenge that is in the record was never sent
UnusedUnsent == \A n \in avail : sent[n] = 0

\* a number is never sent twice
NeverSentTwice == \A n \in Nums : sent[n] <= 1

\* last_challenge only grows, so that new numbers are new
LastGrows == [][last' >= last]_vars
=============================================================================
