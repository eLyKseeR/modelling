# Threat model of the CSI node plugin and the keyring (paper 3)

Basis: `elykseer-ml` 0.12.0 (89622a7), read on 2026-12-14: `csi/driver.go`, `policy.go`, `volume.go`, `snapshots.go`, `elykseer-utils/keyring.ml`, `metacrypt.ml`. The models [`CsiNode.tla`](./CsiNode.tla) and [`../keyring/Keyring.tla`](../keyring/Keyring.tla) model exactly what is written here, and nothing else. Every status is from **reading the code**; no fault-injection test was run.

## Actors and trust

| actor | does | trust |
|---|---|---|
| kubelet | calls `NodePublishVolume` and `NodeUnpublishVolume`, repeated, out of order, for the same or different targets at the same time | trusted to pass the right target path and the right pod namespace (`csi.storage.k8s.io/pod.namespace`) |
| CSI plugin | privileged on the node: starts `lxr_mount`, writes the keys of a volume to files | trusted |
| cluster admin, API writer | creates `LxrRepository` and `LxrAccessPolicy`; adds and removes policies at any time | trusted |
| a pod, a namespace | names any repository, snapshot or sub path in the attributes of its volume | **untrusted** |
| a writer to the repository database | can plant a keyring and entries in the git repository | **untrusted** |
| a sink | sees ciphertext only | **untrusted** |
| a removed recipient of a keyring | held the private key of a recipient once; has seen the data keys that were current then | **untrusted** from its removal on |

## Security boundary

* **Policies limit the cluster.** `LxrAccessPolicy` says which namespaces may mount which snapshots and sub paths of a repository. Default deny. A policy is read when a volume is published.
* **The cryptographic separation is per identity.** Whoever holds the keys of an identity (a private key of a recipient of its keyring) reads all of it: every snapshot, every path. Neither a snapshot name nor a sub path is a cryptographic boundary.
* Consequence: a policy that excludes a snapshot or a sub path does not protect it against someone who has the keys; it protects it against a pod that asks the plugin for a mount. The models check the first (the plugin) and do not claim the second.

## Facts the models reflect

`NodePublishVolume`:

1. With `repositoryRef`, `resolveRef` checks the policies (default deny; the pod namespace is needed) and takes the secret of the repository. Otherwise the volume is accepted only if `--direct-volumes` is on (Helm default `directVolumes: true`): **a volume with direct attributes bypasses the policies entirely.** Both settings are modelled.
2. One request at a time per target (`d.lock(target)`), the map `mounts[target]`. The policy check comes before the lock.
3. Publish is idempotent when `mounts[target]` exists, the target is a mount point and the process has not ended. A dead process is released and started again. A mount that an earlier plugin left behind is unmounted first.
4. The keys (reader and signer) are written to files in `state` (an emptyDir in memory) and removed in `release`. `release` also unmounts, ends the process (SIGTERM, then SIGKILL) and removes the target directory.

Other facts:

5. The mount processes are children of the plugin. A restart of the plugin ends them; the mounts stay in the kernel (a mount of a dead FUSE process). `NodeUnpublishVolume` with no entry in `mounts` unmounts the leftover. ROADMAP "Next" 3 (one mount pod per volume) would change this.
6. Policies are read at publish only: removing a policy leaves existing mounts (ROADMAP: "a policy applies at the next mount").
7. `syncSnapshots` mirrors the branches `snapshot/<id>/<time>` as `LxrSnapshot` objects (read only) and deletes those that are gone.
8. **Found while reading, not tested:** `NodeUnpublishVolume` after a restart uses an empty `mount{}`; `release` removes only the directories named in it (`m.state`, `m.cache`), which are empty strings, so the key files of the earlier mount stay in `state` until the plugin pod is replaced. The positive config models the rule "remove by target" (`StateByTarget`), `CsiNode_secret` the code.

Keyring (`Keyring.load`, `Metacrypt`):

9. The keyring of an identity is one entry (`<my_id>/keyring/keys`): an OpenPGP message, encrypted to the recipients and signed, with the payload `version`, `my_id`, `kid`, `data_key`, `name_key`, `recipients`. A reader names the fingerprint of the signer it trusts (pinned) and accepts nothing else; the payload must name the `my_id` and the `kid` of the entry.
10. Every entry of the database is sealed with AES-256-GCM under the data key, with the path as additional data: an entry moved to another path does not authenticate. `Metacrypt.seal` raises when no keys are loaded: nothing is stored without keys.
11. `set_recipients` encrypts the same keys to a new list: a removed recipient does not get later copies, but keeps what it has seen. The data key does not change.
12. Nothing binds the state of the database to a point in time: an old copy of the whole database is read as it was.

## What is outside

Policy matching (patterns, sub paths): proven in `Policy.v` and tested by vectors. The cryptographic strength of AES-GCM, OpenPGP and SHA-3. GnuPG itself: a signature is accepted only from the pinned signer (`gpg_signed_by`, an assumption of the Rocq side). A malicious plugin or kubelet. Denial of service by a pod (many requests): the model bounds the number of requests.
