# csi: the node plugin of the CSI driver

`CsiNode.tla` models `NodePublishVolume` and `NodeUnpublishVolume` of the plugin in `elykseer-ml` 0.12.0 (`csi/driver.go`): policies, the lock per target, the keys in the state directory, the mount process, a restart of the plugin. What it models, and who is trusted, is written in [`THREAT_MODEL.md`](./THREAT_MODEL.md) first; the model follows that text. Run with `make csi` in [`..`](../README.md).

![overview](../out/csi/CsiNode%20overview.png)

Statuses come from **reading the code** (0.12.0, 89622a7); no fault-injection test was run.

## The model

| real | model |
|---|---|
| kubelet | `Publish(t, rq, h)`, `Unpublish(t, h)`: at most `MaxReq` calls, repeated, out of order, concurrent for the same and for different targets |
| a call of the plugin | a handler `h` of `Handlers`; its steps are `Resolve`, `Lock`, `PubClean`, `PubStart`, `PubDone`/`PubFail`, `PubIdem`, `UnpubBody` |
| the pod (untrusted) | the request: repository, snapshot (`0` = `latest`), and whether it carries direct attributes instead of a `repositoryRef` |
| the namespace of the pod | the target itself: one pod and one namespace per target; the kubelet passes the right one |
| `LxrAccessPolicy` | `pol`: records (repository, namespace, snapshot or `*` = `0`); sub paths are not modelled (`Policy.v` proves them) |
| admin | `AddPolicy`, `RemovePolicy`, at most `MaxAdmin` changes |
| `lxr_backup` | `NewSnapshot`: the next snapshot of the repository; `latest` is the newest one when the process opens it |
| `d.lock(target)`, `d.mounts` | `lk`, `mounts` (memory of the plugin) |
| state directory (emptyDir, memory) | `sec[t]`: the key files of the target; they survive a restart of the plugin |
| `lxr_mount` | a process `pst[p]`: `starting`, `ready` (the mount exists), `dead`; it ends at once if the snapshot does not exist (`NoSnapshot`) |
| mount point | `mnt[t]`: stays when the process dies (a FUSE mount without its process) |
| restart of the plugin | `Restart`: calls, locks and `mounts` are gone, the children end; mounts and key files stay |

| switch | values |
|---|---|
| `DirectVolumes` | `--direct-volumes` (chart default: on): a request without `repositoryRef` is accepted without a policy |
| `StateByTarget` | `release` removes the key files of a target also without an entry in `mounts` (the rule; 0.12.0 does not, see below) |
| `Locked` | one call at a time per target |

## Properties

| name | kind | says |
|---|---|---|
| `TypeOK` | invariant | types |
| `NoMountWithoutPolicy` | invariant | every mount was covered by a policy when it was made (repository, namespace of the target, snapshot) |
| `MountCoveredNow` | invariant | ... and still is: **not** a property of the plugin (policies are read at publish) |
| `OneMountPerTarget` | invariant | at most one live mount process per target |
| `SecretGoneAfterUnpublish` | invariant | after an unpublish: no key files, no mount, no process |
| `PublishIdempotent` | action | a publish that finds the target mounted with a live process answers with that process |
| `PublishOkLive` | action | a publish answered with success has the mount and a live process |
| `SnapshotFixed` | action | a mount keeps its snapshot, also when the backup adds one |
| `RestartKeepsMounts` | action | a restart does not end the mount processes: **not** a property of the plugin |
| `Answered` | liveness | every call is answered (refused, done, or lost in a restart) |

An unpublish that is answered leaves the target unmounted (`SecretGoneAfterUnpublish`). `Answered` needs the plugin and the mount processes to make progress; the kubelet, the admin and the faults need not.

## Configs and results

Base instance: 2 targets (two pods, two namespaces), 1 repository, 1 snapshot at most, one policy at the start (the first target may mount snapshots `*`), 2 handlers, 3 calls, one change of the policies, one restart, no crash of a mount process.

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`CsiNode`](./CsiNode.cfg) | `DirectVolumes = FALSE`, `StateByTarget`, locked | all invariants and properties above (not `MountCoveredNow`, `RestartKeepsMounts`) hold | 208,135 | [view](../out/csi_configs/CsiNode.png) |
| [`CsiNode_revoke`](./CsiNode_revoke.cfg) | same | `MountCoveredNow` violated: an existing mount outlives its policy (ROADMAP: "a policy applies at the next mount") | | [view](../out/csi_configs/CsiNode_revoke.png) |
| [`CsiNode_restart`](./CsiNode_restart.cfg) | same | `RestartKeepsMounts` violated: the mount processes are children of the plugin (ROADMAP: "a restart of the plugin ends the mounts"); becomes a positive config with ROADMAP "Next" 3, one mount pod per volume | | [view](../out/csi_configs/CsiNode_restart.png) |
| [`CsiNode_direct`](./CsiNode_direct.cfg) | `DirectVolumes = TRUE` | `NoMountWithoutPolicy` violated: a volume with direct attributes bypasses the policies | | [view](../out/csi_configs/CsiNode_direct.png) |
| [`CsiNode_secret`](./CsiNode_secret.cfg) | `StateByTarget = FALSE` (0.12.0) | `SecretGoneAfterUnpublish` violated: restart, then unpublish | | [view](../out/csi_configs/CsiNode_secret.png) |
| [`CsiNode_nolock`](./CsiNode_nolock.cfg) | `Locked = FALSE` | `OneMountPerTarget` violated: two publishes of one target start two processes | | [view](../out/csi_configs/CsiNode_nolock.png) |

Overview: [`../out/csi_configs/overview.png`](../out/csi_configs/overview.png).

## Findings from reading the code

* **Key files stay after a restart** (`CsiNode_secret`, not tested). `NodeUnpublishVolume` with no entry in `mounts` uses an empty `mount{}`; `release` removes `m.state` and `m.cache` only if they are not `""`, so `reader.asc` and `signer.asc` of the earlier mount stay in the state directory (an emptyDir in memory) until the plugin pod is replaced. `dirID(target)` gives the directory; removing it by target is the rule the positive config assumes. A one-line change in `NodeUnpublishVolume`.
* **Direct volumes** are on by default in the chart. With them a pod that may create a volume names any repository whose secret it can give; the policies do not apply. `directVolumes: false` makes `repositoryRef` the only way.
* **The check is before the lock.** A policy that is removed between the check and the mount is not seen; modelled (`Resolve` before `Lock`), harmless next to `MountCoveredNow`.

## Not modelled

Sub paths and snapshot patterns (`Policy.v`, vectors in `csi/testdata`); the secret of a repository (only that the key files exist); `LxrSnapshot` objects (only that the backup adds snapshots; `syncSnapshots` mirrors branches and deletes what is gone); the controller; a failed unmount; a failed write of the key files; the time out of a mount (`mountWait`); a crash of the plugin in the middle of a call is a `Restart` (the call is lost, the partial state stays); a mount process that dies between the mount and the answer (the answer then needs a live process, as `PublishOkLive`); several nodes.

## Link to the Rocq theories

| TLA+ action | Rocq function | Theorem |
|---|---|---|
| `CsiNode!Resolve` (the policy check of `Publish`) | `Policy.allowed` | `default_deny`, `no_escape` (new) |

The model abstracts a policy to (repository, namespace, snapshot); `Policy.v` has patterns and sub paths. Refinement is argued, not mechanised. Assumption both tools share: an irmin commit is atomic.
