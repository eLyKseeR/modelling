----------------------------- MODULE CsiNode -----------------------------
(* The node plugin of the CSI driver of elykseer-ml 0.12.0 (csi/driver.go), as the threat
   model THREAT_MODEL.md describes it.

   Actors: the kubelet publishes and unpublishes targets, repeated, out of order, at the
   same time; the plugin serves each call in a handler (a slot of Handlers) and starts
   lxr_mount processes; an admin adds and removes policies; a backup run adds snapshots.
   Faults: the plugin restarts (its processes end, its map of mounts is gone, the mounts
   stay in the kernel), a mount process crashes.

   Abstraction: a target is the volume of one pod, and the namespace of the pod is the
   target itself (the kubelet passes the right one). A policy names a repository, a
   namespace and one snapshot or "*" (a policy with several patterns is several of
   these). Sub paths are not modelled: Policy.v proves them. A request asks for a
   repository and a snapshot or "latest", by a reference (policies decide) or with direct
   attributes (policies are bypassed if the plugin allows direct volumes). A snapshot is a
   number; the backup adds the next one. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Targets,         \* target paths, one pod and namespace each
  Repos,
  MaxSnaps,        \* snapshots per repository at most
  P0Repo, P0Ns, P0Snap,   \* the policy that exists at the start
  Handlers,        \* calls that the plugin serves at the same time
  MaxReq,          \* calls of the kubelet
  MaxAdmin,        \* changes of the policies
  MaxRestarts, MaxDeaths,
  DirectVolumes,   \* --direct-volumes: volumes without a repository reference are accepted
  StateByTarget,   \* release removes the keys of a target after a restart (0.12.0: FALSE)
  Locked           \* one call at a time per target (d.lock)

ASSUME P0Repo \in Repos /\ P0Ns \in Targets
ASSUME MaxSnaps \in Nat \ {0} /\ MaxReq \in Nat \ {0}
ASSUME DirectVolumes \in BOOLEAN /\ StateByTarget \in BOOLEAN /\ Locked \in BOOLEAN

Snaps == 1..MaxSnaps
Pids == 1..MaxReq                    \* a call starts at most one process
\* snapshot numbers; 0 is "latest" in a request and "*" in a policy
Rq == [repo : Repos, snap : 0..MaxSnaps, direct : BOOLEAN]
PolicyUniv == [repo : Repos, ns : Targets, snap : 0..MaxSnaps]
Rq0 == [repo |-> P0Repo, snap |-> 0, direct |-> FALSE]
Idle == [t |-> CHOOSE t \in Targets : TRUE, kind |-> "idle", rq |-> Rq0, pc |-> "none", cov |-> FALSE, pid |-> 0]
None == "none"
NoMount == [pid |-> 0]
Alive(s) == s \in {"starting", "ready"}

VARIABLES
  \* the cluster
  pol,        \* LxrAccessPolicy objects
  nsnap,      \* repository -> number of snapshots (the LxrSnapshot objects follow the branches)
  \* the plugin (memory)
  slot,       \* handler -> Idle or the call being served
  lk,         \* target -> handler that holds its lock, or None
  mounts,     \* target -> [pid], pid 0 = no entry (d.mounts)
  \* the node (what survives a restart of the plugin)
  mnt,        \* target is a mount point
  sec,        \* the key files of the target are in the state directory
  pst,        \* process -> "none" | "starting" | "ready" | "dead"
  ptgt, prq, pcov,   \* process -> its target, its request, whether a policy covered the request
  np,         \* processes started
  \* what was mounted last (checks only)
  mcov, mreq, msnap,
  \* the kubelet's view
  pubd,       \* the volume was published and not unpublished since
  lastDone,   \* "none" | "busy" | "pub" | "unpub": the last call that ended on the target
  okCnt, okPid,      \* publish answers: count and process
  \* bounds
  nreq, adm, restarts, deaths

plugin == <<slot, lk, mounts>>
node == <<mnt, sec, pst, ptgt, prq, pcov, np>>
last == <<mcov, mreq, msnap>>
kube == <<pubd, lastDone, okCnt, okPid>>
bounds == <<nreq, adm, restarts, deaths>>
vars == <<pol, nsnap, plugin, node, last, kube, bounds>>

Covers(p, rq, ns) == p.repo = rq.repo /\ p.ns = ns /\ (p.snap = 0 \/ p.snap = rq.snap)
Covered(rq, ns, ps) == \E p \in ps : Covers(p, rq, ns)
\* the snapshot a process opens: "latest" is the newest at that time; 0 = there is none
Resolved(rq) == IF rq.snap = 0 THEN nsnap[rq.repo] ELSE IF rq.snap <= nsnap[rq.repo] THEN rq.snap ELSE 0

Init ==
  /\ pol = {[repo |-> P0Repo, ns |-> P0Ns, snap |-> P0Snap]}
  /\ nsnap = [r \in Repos |-> 0]
  /\ slot = [h \in Handlers |-> Idle] /\ lk = [t \in Targets |-> None]
  /\ mounts = [t \in Targets |-> NoMount]
  /\ mnt = [t \in Targets |-> FALSE] /\ sec = [t \in Targets |-> FALSE]
  /\ pst = [p \in Pids |-> "none"] /\ ptgt = [p \in Pids |-> CHOOSE t \in Targets : TRUE]
  /\ prq = [p \in Pids |-> Rq0] /\ pcov = [p \in Pids |-> FALSE] /\ np = 0
  /\ mcov = [t \in Targets |-> FALSE] /\ mreq = [t \in Targets |-> Rq0] /\ msnap = [t \in Targets |-> 0]
  /\ pubd = [t \in Targets |-> FALSE] /\ lastDone = [t \in Targets |-> "none"]
  /\ okCnt = [t \in Targets |-> 0] /\ okPid = [t \in Targets |-> 0]
  /\ nreq = 0 /\ adm = 0 /\ restarts = 0 /\ deaths = 0

TypeOK ==
  /\ pol \subseteq PolicyUniv
  /\ nsnap \in [Repos -> 0..MaxSnaps]
  /\ \A h \in Handlers : slot[h] = Idle \/ (slot[h].t \in Targets /\ slot[h].kind \in {"pub", "unpub"})
  /\ lk \in [Targets -> Handlers \cup {None}]
  /\ mounts \in [Targets -> {NoMount} \cup [pid : Pids]]
  /\ mnt \in [Targets -> BOOLEAN] /\ sec \in [Targets -> BOOLEAN]
  /\ pst \in [Pids -> {"none", "starting", "ready", "dead"}]
  /\ ptgt \in [Pids -> Targets] /\ prq \in [Pids -> Rq] /\ pcov \in [Pids -> BOOLEAN] /\ np \in 0..MaxReq
  /\ mcov \in [Targets -> BOOLEAN] /\ mreq \in [Targets -> Rq] /\ msnap \in [Targets -> 0..MaxSnaps]
  /\ pubd \in [Targets -> BOOLEAN] /\ lastDone \in [Targets -> {"none", "busy", "pub", "unpub"}]
  /\ okCnt \in [Targets -> Nat] /\ okPid \in [Targets -> 0..MaxReq]
  /\ nreq \in 0..MaxReq /\ adm \in 0..MaxAdmin /\ restarts \in 0..MaxRestarts /\ deaths \in 0..MaxDeaths

----------------------------------------------------------------------
\* ---- the kubelet
Publish(t, rq, h) ==
  /\ nreq < MaxReq /\ slot[h] = Idle
  /\ slot' = [slot EXCEPT ![h] = [t |-> t, kind |-> "pub", rq |-> rq, pc |-> "resolve", cov |-> FALSE, pid |-> 0]]
  /\ nreq' = nreq + 1
  /\ UNCHANGED <<pol, nsnap, lk, mounts, node, last, kube, adm, restarts, deaths>>

Unpublish(t, h) ==
  /\ nreq < MaxReq /\ slot[h] = Idle
  /\ slot' = [slot EXCEPT ![h] = [t |-> t, kind |-> "unpub", rq |-> Rq0, pc |-> "lock", cov |-> FALSE, pid |-> 0]]
  /\ nreq' = nreq + 1
  /\ UNCHANGED <<pol, nsnap, lk, mounts, node, last, kube, adm, restarts, deaths>>

\* ---- the plugin
\* a call ends: the answer, the lock
Finish(h, t) == /\ slot' = [slot EXCEPT ![h] = Idle]
                /\ lk' = [lk EXCEPT ![t] = IF lk[t] = h THEN None ELSE @]

\* resolveRef / the direct check: before the lock, on the policies as they are now
Resolve(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "resolve"
  /\ LET r == slot[h]
         c == Covered(r.rq, r.t, pol)
         ok == IF r.rq.direct THEN DirectVolumes ELSE c
     IN IF ok THEN slot' = [slot EXCEPT ![h].pc = "lock", ![h].cov = c]
        ELSE slot' = [slot EXCEPT ![h] = Idle]          \* refused: an error to the kubelet
  /\ UNCHANGED <<pol, nsnap, lk, mounts, node, last, kube, bounds>>

Lock(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "lock"
  /\ LET t == slot[h].t IN
     /\ ~Locked \/ lk[t] = None
     /\ lk' = IF Locked THEN [lk EXCEPT ![t] = h] ELSE lk
     /\ slot' = [slot EXCEPT ![h].pc = IF slot[h].kind = "pub" THEN "body" ELSE "ubody"]
     /\ lastDone' = [lastDone EXCEPT ![t] = "busy"]
  /\ UNCHANGED <<pol, nsnap, mounts, node, last, pubd, okCnt, okPid, bounds>>

\* idempotent: the entry, the mount and a process that has not ended
PubIdem(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "body"
  /\ LET t == slot[h].t m == mounts[t] IN
     /\ m # NoMount /\ mnt[t] /\ pst[m.pid] = "ready"
     /\ Finish(h, t)
     /\ okCnt' = [okCnt EXCEPT ![t] = @ + 1] /\ okPid' = [okPid EXCEPT ![t] = m.pid]
     /\ pubd' = [pubd EXCEPT ![t] = TRUE] /\ lastDone' = [lastDone EXCEPT ![t] = "pub"]
  /\ UNCHANGED <<pol, nsnap, mounts, node, last, bounds>>

\* an entry of a dead process is released; a mount left behind is unmounted
PubClean(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "body"
  /\ LET t == slot[h].t m == mounts[t] IN
     /\ ~(m # NoMount /\ mnt[t] /\ pst[m.pid] = "ready")
     /\ mnt' = [mnt EXCEPT ![t] = FALSE]
     /\ IF m # NoMount
          THEN /\ sec' = [sec EXCEPT ![t] = FALSE]
               /\ pst' = [pst EXCEPT ![m.pid] = IF Alive(@) THEN "dead" ELSE @]
               /\ mounts' = [mounts EXCEPT ![t] = NoMount]
          ELSE UNCHANGED <<sec, pst, mounts>>
     /\ slot' = [slot EXCEPT ![h].pc = "mk"]
  /\ UNCHANGED <<pol, nsnap, lk, ptgt, prq, pcov, np, last, kube, bounds>>

\* the keys into the state directory, lxr_mount started
PubStart(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "mk" /\ np < MaxReq
  /\ LET t == slot[h].t p == np + 1 IN
     /\ sec' = [sec EXCEPT ![t] = TRUE]
     /\ pst' = [pst EXCEPT ![p] = "starting"] /\ ptgt' = [ptgt EXCEPT ![p] = t]
     /\ prq' = [prq EXCEPT ![p] = slot[h].rq] /\ pcov' = [pcov EXCEPT ![p] = slot[h].cov]
     /\ np' = p
     /\ slot' = [slot EXCEPT ![h].pc = "wait", ![h].pid = p]
  /\ UNCHANGED <<pol, nsnap, lk, mounts, mnt, last, kube, bounds>>

\* the mount appeared, with a live process: the entry, the answer
PubDone(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "wait"
  /\ LET t == slot[h].t p == slot[h].pid IN
     /\ mnt[t] /\ pst[p] = "ready"
     /\ mounts' = [mounts EXCEPT ![t] = [pid |-> p]]
     /\ Finish(h, t)
     /\ okCnt' = [okCnt EXCEPT ![t] = @ + 1] /\ okPid' = [okPid EXCEPT ![t] = p]
     /\ pubd' = [pubd EXCEPT ![t] = TRUE] /\ lastDone' = [lastDone EXCEPT ![t] = "pub"]
  /\ UNCHANGED <<pol, nsnap, node, last, bounds>>

\* the process ended before the mount: release, an error to the kubelet
PubFail(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "wait"
  /\ LET t == slot[h].t p == slot[h].pid IN
     /\ pst[p] = "dead"
     /\ mnt' = [mnt EXCEPT ![t] = FALSE] /\ sec' = [sec EXCEPT ![t] = FALSE]
     /\ mounts' = [mounts EXCEPT ![t] = NoMount]
     /\ Finish(h, t)
     /\ lastDone' = [lastDone EXCEPT ![t] = "pub"]
  /\ UNCHANGED <<pol, nsnap, pst, ptgt, prq, pcov, np, last, pubd, okCnt, okPid, bounds>>

\* NodeUnpublishVolume: with an entry release removes the keys; without one (after a restart)
\* it unmounts the leftover and, as 0.12.0 does, removes no keys (m.state is "")
UnpubBody(h) ==
  /\ slot[h] # Idle /\ slot[h].pc = "ubody"
  /\ LET t == slot[h].t m == mounts[t] IN
     /\ mnt' = [mnt EXCEPT ![t] = FALSE]
     /\ sec' = IF m # NoMount \/ StateByTarget THEN [sec EXCEPT ![t] = FALSE] ELSE sec
     /\ pst' = IF m # NoMount THEN [pst EXCEPT ![m.pid] = IF Alive(@) THEN "dead" ELSE @] ELSE pst
     /\ mounts' = [mounts EXCEPT ![t] = NoMount]
     /\ Finish(h, t)
     /\ pubd' = [pubd EXCEPT ![t] = FALSE] /\ lastDone' = [lastDone EXCEPT ![t] = "unpub"]
  /\ UNCHANGED <<pol, nsnap, ptgt, prq, pcov, np, last, okCnt, okPid, bounds>>

\* ---- the mount process: opens the snapshot and mounts, or ends
Ready(p) ==
  /\ pst[p] = "starting" /\ Resolved(prq[p]) > 0
  /\ LET t == ptgt[p] IN
     /\ pst' = [pst EXCEPT ![p] = "ready"] /\ mnt' = [mnt EXCEPT ![t] = TRUE]
     /\ mcov' = [mcov EXCEPT ![t] = pcov[p]] /\ mreq' = [mreq EXCEPT ![t] = prq[p]]
     /\ msnap' = [msnap EXCEPT ![t] = Resolved(prq[p])]
  /\ UNCHANGED <<pol, nsnap, plugin, sec, ptgt, prq, pcov, np, kube, bounds>>

NoSnapshot(p) ==
  /\ pst[p] = "starting" /\ Resolved(prq[p]) = 0
  /\ pst' = [pst EXCEPT ![p] = "dead"]
  /\ UNCHANGED <<pol, nsnap, plugin, mnt, sec, ptgt, prq, pcov, np, last, kube, bounds>>

\* ---- the others: admin, backup, faults
AddPolicy(p) ==
  /\ adm < MaxAdmin /\ p \in PolicyUniv \ pol
  /\ pol' = pol \cup {p} /\ adm' = adm + 1
  /\ UNCHANGED <<nsnap, plugin, node, last, kube, nreq, restarts, deaths>>

RemovePolicy(p) ==
  /\ adm < MaxAdmin /\ p \in pol
  /\ pol' = pol \ {p} /\ adm' = adm + 1
  /\ UNCHANGED <<nsnap, plugin, node, last, kube, nreq, restarts, deaths>>

NewSnapshot(r) ==
  /\ nsnap[r] < MaxSnaps
  /\ nsnap' = [nsnap EXCEPT ![r] = @ + 1]
  /\ UNCHANGED <<pol, plugin, node, last, kube, bounds>>

\* the plugin starts again: its calls and its map are gone, its children end; mounts and
\* the state directory stay
Restart ==
  /\ restarts < MaxRestarts
  /\ restarts' = restarts + 1
  /\ slot' = [h \in Handlers |-> Idle] /\ lk' = [t \in Targets |-> None]
  /\ mounts' = [t \in Targets |-> NoMount]
  /\ pst' = [p \in Pids |-> IF Alive(pst[p]) THEN "dead" ELSE pst[p]]
  /\ UNCHANGED <<pol, nsnap, mnt, sec, ptgt, prq, pcov, np, last, kube, nreq, adm, deaths>>

\* a mount process dies; its mount stays (a FUSE mount without its process)
Crash(p) ==
  /\ deaths < MaxDeaths /\ Alive(pst[p])
  /\ deaths' = deaths + 1
  /\ pst' = [pst EXCEPT ![p] = "dead"]
  /\ UNCHANGED <<pol, nsnap, plugin, mnt, sec, ptgt, prq, pcov, np, last, kube, nreq, adm, restarts>>

Serve ==
  \/ \E h \in Handlers : Resolve(h) \/ Lock(h) \/ PubIdem(h) \/ PubClean(h) \/ PubStart(h)
                         \/ PubDone(h) \/ PubFail(h) \/ UnpubBody(h)
  \/ \E p \in Pids : Ready(p) \/ NoSnapshot(p)
  \/ \E r \in Repos : NewSnapshot(r)
Faults == Restart \/ \E p \in Pids : Crash(p)
Callers == \/ \E t \in Targets, h \in Handlers : (Unpublish(t, h) \/ \E rq \in Rq : Publish(t, rq, h))
           \/ \E p \in PolicyUniv : (AddPolicy(p) \/ RemovePolicy(p))

\* the end: no deadlock report for it
Terminated == nreq = MaxReq /\ \A h \in Handlers : slot[h] = Idle /\ UNCHANGED vars

Next == Serve \/ Faults \/ Callers \/ Terminated

\* the plugin and the processes make progress; the kubelet, the admin and the faults need not
Spec == Init /\ [][Next]_vars /\ WF_vars(\E h \in Handlers : Resolve(h) \/ Lock(h) \/ PubIdem(h) \/ PubClean(h)
                                           \/ PubStart(h) \/ PubDone(h) \/ PubFail(h) \/ UnpubBody(h))
                           /\ WF_vars(\E p \in Pids : Ready(p) \/ NoSnapshot(p))

----------------------------------------------------------------------
\* every mount was covered by a policy when it was made (with DirectVolumes = FALSE)
NoMountWithoutPolicy == \A t \in Targets : mnt[t] => mcov[t]

\* ... and is still: a policy that is removed ends nothing (ROADMAP: it applies at the next mount)
MountCoveredNow == \A t \in Targets : mnt[t] => Covered(mreq[t], t, pol)

\* one process per target
OneMountPerTarget ==
  \A t \in Targets : Cardinality({p \in Pids : ptgt[p] = t /\ Alive(pst[p])}) <= 1

\* after an unpublish answered: no keys, no mount, no process
SecretGoneAfterUnpublish ==
  \A t \in Targets : lastDone[t] = "unpub" =>
    ~sec[t] /\ ~mnt[t] /\ \A p \in Pids : ptgt[p] = t => ~Alive(pst[p])

\* a publish that finds the volume mounted and its process alive answers with the same process
PublishIdempotent ==
  [][\A t \in Targets : okCnt'[t] # okCnt[t] =>
       (pubd[t] /\ mnt[t] /\ pst[okPid[t]] = "ready" => okPid'[t] = okPid[t])]_vars

\* a publish answered with success has the mount and a live process (also after a restart)
PublishOkLive ==
  [][\A t \in Targets : okCnt'[t] # okCnt[t] => (mnt'[t] /\ pst'[okPid'[t]] = "ready")]_vars

\* a mounted snapshot does not change
SnapshotFixed == [][\A t \in Targets : (mnt[t] /\ mnt'[t]) => msnap'[t] = msnap[t]]_vars

\* a restart does not end the processes of the pods (ROADMAP "Next" 3: one mount pod per volume)
RestartKeepsMounts == [][restarts' # restarts => \A p \in Pids : pst[p] = "ready" => pst'[p] = "ready"]_vars

\* every call is answered (an unpublish ends with the target unmounted: SecretGoneAfterUnpublish)
Answered == \A h \in Handlers : (slot[h] # Idle) ~> (slot[h] = Idle)
=============================================================================
