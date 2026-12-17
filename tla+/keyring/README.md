# keyring: keys of an identity and sealed entries

`Keyring.tla` models the keyring of an identity and the encrypted entries of the repository database in `elykseer-ml` 0.12.0 (`elykseer-utils/keyring.ml`, `metacrypt.ml`). It asks what a reader trusts, and what a removed recipient, an attacker who can write to the database, and a rollback can do. Actors and trust: [`../csi/THREAT_MODEL.md`](../csi/THREAT_MODEL.md). Run with `make keyring` in [`..`](../README.md).

![overview](../out/keyring/Keyring%20overview.png)

Statuses come from **reading the code** (0.12.0, 89622a7); no fault-injection test was run.

## The model

| real | model |
|---|---|
| keyring of identity `i` (`<i>/keyring/keys`) | `db[<<i, keyring>>]`: signer, recipients `to`, `myid`, the kid inside the message (`mkid`), the kid of the entry |
| data key, `kid` | a number; the keys of a keyring are named by their kid |
| entry sealed with `Metacrypt.seal` | `kind = sealed`: kid, the path it was sealed for (`aad`), who wrote it, its version `v` |
| owner | `OwnerWrite` (needs `okey[cur] # 0`: Metacrypt raises without keys), `Remove` |
| recipients | `rd` (the reader) and `g` (removed later); a recipient that is in `to` has seen the kid (`kn`) |
| attacker | `Plant(i)` (a keyring of its own, signed by itself, to the reader), `Move` (copies an entry to another path), `Junk` (an entry that is not sealed), `Restore` (an older state of the whole database) |
| reader `Keyring.load` | `Load(i)`: decrypts if it is a recipient, signer pinned, `my_id` and `kid` of the payload equal those of the entry |
| `Metacrypt.unseal` | `Read(l)`: sealed, kid of the loaded keys, path authenticates |

Cryptography is ideal: only a holder of a key makes a valid message or entry, and an entry cannot be changed, only copied or replaced.

| switch | values |
|---|---|
| `Pinned` | the reader accepts only the signer it pinned |
| `AadPath` | the path is authenticated with the entry |
| `OnRemoval` | `same_keys` (`set_recipients`, the 0.12.0 rule: the removed keeps the data key it saw), `new_identity` (new keys, written there from now on: the advice of the ROADMAP) |
| `Rollback` | the attacker can restore an older state of the whole database |

## Properties

| name | kind | says |
|---|---|---|
| `TypeOK` | invariant | types |
| `NoPlantedKeys` | invariant | the reader holds no keys that the attacker made |
| `KeysOfMyId` | invariant | the keys loaded for identity `i` are those the owner made for `i`: a keyring copied from another identity is refused |
| `StoredWithKeys` | invariant | nothing the owner wrote lacks keys |
| `NoRemovedInKeyring` | invariant | a keyring written after a removal is not encrypted to the removed |
| `RemovedCannotRead` | invariant | an entry written after a removal is under keys the removed has not seen |
| `ReadInPlace` | invariant | what the reader accepted was written for the path it was read at |
| `ReadFresh` | invariant | ... and is the last version the owner wrote (a copy that was moved is excluded: a replay of one entry is the same limit as `Restore`) |

## Configs and results

Base instance: two identities, two writes, two actions of the attacker. All configs have the same size; the negative ones stop at the first violation.

| config | setting | result | distinct states | diagram |
|---|---|---|---|---|
| [`Keyring`](./Keyring.cfg) | pinned, path authenticated, removal by a new identity, no rollback | all hold | 107,296 | [view](../out/keyring_configs/Keyring.png) |
| [`Keyring_unpinned`](./Keyring_unpinned.cfg) | `Pinned = FALSE` | `NoPlantedKeys` violated: the attacker plants a keyring and receives everything the owner then writes | | [view](../out/keyring_configs/Keyring_unpinned.png) |
| [`Keyring_revoke`](./Keyring_revoke.cfg) | `OnRemoval = same_keys` | `RemovedCannotRead` violated: a removed recipient still reads under the data key it has seen (ROADMAP: "removing a recipient does not revoke a data key that was already seen") | | [view](../out/keyring_configs/Keyring_revoke.png) |
| [`Keyring_rollback`](./Keyring_rollback.cfg) | `Rollback = TRUE` | `ReadFresh` violated: the reader accepts an older state of the whole database (ROADMAP: "a rollback of the whole database is not detected") | | [view](../out/keyring_configs/Keyring_rollback.png) |
| [`Keyring_moved`](./Keyring_moved.cfg) | `AadPath = FALSE` | `ReadInPlace` violated: why the path is additional data of the entry | | [view](../out/keyring_configs/Keyring_moved.png) |

Overview: [`../out/keyring_configs/overview.png`](../out/keyring_configs/overview.png).

## What the model shows

* **The pin is what keeps the attacker out.** Anyone who can write to the database can plant a keyring signed by itself; without the pinned signer the reader loads it. With it, the reader refuses (`Load` needs `signer = owner`). The `my_id` and the `kid` in the payload keep a copy under another identity or entry from being taken.
* **A new identity revokes, `set_recipients` does not.** After `set_recipients` the removed recipient has no copy of the keyring written later, but it holds the data key (`kn`), and the entries are readable with it, also those written later. A new identity has new keys (`Remove` with `new_identity`) and the entries of the old one stay readable for the removed. This is the ROADMAP advice: use a new identity and back up again.
* **Rollback is outside.** The tree has no counter or signature over the state of the database; whatever the attacker can restore, the reader takes. Nothing in the model prevents it (`Keyring_rollback`).

## Not modelled

The strength of AES-GCM, OpenPGP and SHA-3; a forgery by a removed recipient (with `same_keys` it can seal entries as well as read them: `RemovedCannotRead` covers reading); the names of the entries (`Metacrypt.name`, an HMAC; assumed injective, `name_injective_assumption`); the list of recipients being at least two; GnuPG (an assumption, `gpg_signed_by`); two owners that start at the same time (the `shortcut` in `Keyring.init`); that the removed recipient and the attacker are the same party.

## Link to the Rocq theories

| TLA+ action | Rocq function | Theorem |
|---|---|---|
| `Keyring!Load` | `KeyringRules.accept` | `accept_pinned` (new, under `gpg_signed_by`) |

`Metacrypt.seal`, `unseal` are tested by `aead_correct`, `aead_wrong_aad`; the model takes them as ideal. Refinement is argued, not mechanised.
