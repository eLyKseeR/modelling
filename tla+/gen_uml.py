#!/usr/bin/env python3
"""Generate PlantUML diagrams for every TLC config: what is modelled (deviations on/off)
and what was validated. Reads the pos/*.cfg, econ/*.cfg, commit/*.cfg, csi/*.cfg, keyring/*.cfg, snapshot/*.cfg and transfer/*.cfg files; as in the Makefile, the
module is the cfg name up to the first "_", and a cfg whose first line says "violation expected" is a negative test.
Output: uml/<dir>_configs.puml (one @startuml per config + an overview).
Fails loudly (exit 1) when a cfg does not parse, lacks a constant a diagram needs, names a module without a
diagram template, or (--check) when the committed uml/*.puml differ from what the cfgs say."""
import re, os, sys, glob
CHECK = '--check' in sys.argv   # compare with the files on disk instead of writing them (make uml-check)
def die(msg): sys.exit('gen_uml: ' + msg)
here = os.path.dirname(os.path.abspath(__file__))

class Cfg(dict):
    """Constants of one cfg; a constant the diagram needs but the cfg lacks is an error, not ''."""
    def __init__(self, path, pairs): super().__init__(pairs); self.path = path
    def __missing__(self, k): die('%s has no constant %s (needed for its diagram)' % (self.path, k))

def num(c, k):
    try: return int(c[k])
    except ValueError: die('%s: constant %s = %r is not a number' % (c.path, k, c[k]))

def parse_cfg(path):
    txt = open(path).read()
    comment = re.match(r'\\\*\s*(.*)', txt.splitlines()[0]).group(1) if txt.startswith('\\*') else ''
    consts = Cfg(path, re.findall(r'^\s+(\w+)\s*=\s*(.*)$', txt, re.M))
    props = []
    for kw in ('INVARIANTS', 'PROPERTY'):
        for m in re.finditer(r'^%s\s+(.*)$' % kw, txt, re.M):
            props += [(kw[0], p) for p in m.group(1).split()]
    if not consts: die('%s: no "Name = value" constants found' % path)
    if not props: die('%s: no INVARIANTS or PROPERTY line found' % path)
    return comment, consts, props

def q(s): return s.replace('"', "'")

# ---- per-module flow templates: (nodes, edges); node = (id, label, kind, enabled)
def pos_flow(c):
    n = lambda k: c[k]
    nodes = [
        ('probe', 'Probe\\n(broker, coverage first)', 'core', True),
        ('respond', 'Respond\\n(SP holds the chunk)', 'core', True),
        ('verify', 'Verify\\n(HMAC + deadline)', 'core', True),
        ('timeout', 'Timeout\\n(no answer within Budget=%s)' % n('Budget'), 'core', True),
        ('close', 'Close period\\nproof = rep>=Thr & probes & coverage', 'core', True),
        ('lost', 'Lost chunk\\nHeldInit=%s' % n('HeldInit'), 'dev', n('HeldInit') != n('Chunks')),
        ('slow', 'Slow SP\\nMaxLat=%s > Budget=%s' % (n('MaxLat'), n('Budget')), 'dev', num(c, 'MaxLat') > num(c, 'Budget')),
        ('facade', 'Facade relay\\nOther=%s RelayLat=%s' % (n('Other'), n('RelayLat')), 'dev', n('Other') not in ('', '{}')),
        ('drop', 'DropChunk\\n(AllowDrop)', 'dev', n('AllowDrop') == 'TRUE'),
        ('cut', 'Partition\\nPartLen=%s' % n('PartLen'), 'dev', n('PartLen') not in ('', '0')),
        ('part', 'Partial holder\\nHeldRanges=%s' % n('HeldRanges'), 'dev', n('HeldRanges') != n('Ranges')),
    ]
    edges = [('probe', 'respond'), ('respond', 'verify'), ('probe', 'timeout'), ('verify', 'probe'),
             ('timeout', 'probe'), ('verify', 'close'), ('timeout', 'close'),
             ('lost', 'respond'), ('slow', 'respond'), ('facade', 'verify'), ('drop', 'respond'), ('cut', 'respond'), ('part', 'respond')]
    return nodes, edges

def econ_flow(c):
    n = lambda k: c[k]
    nodes = [
        ('pay', 'Pay\\nwriter -> escrow', 'core', True),
        ('prove', 'Prove\\nverdict pass|fail', 'core', True),
        ('settle', 'Settle\\nfee to broker', 'core', True),
        ('paid', 'paid: SP gets price-fee', 'core', True),
        ('refund', 'refunded: writer gets price-fee', 'core', True),
        ('collude', 'Broker pays SP\\ndespite failed proof', 'dev', n('BrokerPaysAnyway') == 'TRUE'),
        ('cancel', 'Cancel account\\n(writer withdraws)', 'core', True),
        ('park', 'ParkRefund\\nunclaimed -> Claim', 'def', n('ParkRefund') == 'TRUE'),
        ('burn', 'Refund lost\\n(naive)', 'dev', n('ParkRefund') == 'FALSE'),
    ]
    edges = [('pay', 'prove'), ('prove', 'settle'), ('settle', 'paid'), ('settle', 'refund'),
             ('collude', 'settle'), ('cancel', 'refund'), ('refund', 'park'), ('refund', 'burn')]
    return nodes, edges

def econpos_flow(c):
    nodes, edges = pos_flow(c)
    nodes = [x for x in nodes if x[0] != 'close']
    nodes += [
        ('pay', 'Pay\\nprice + SP stake=%s -> escrow' % c['Stake'], 'core', True),
        ('pos', 'PoS period (pos/PoS.tla)\\nprobes until closed', 'core', True),
        ('prove', 'Prove\\nverdict = PoS proof', 'core', True),
        ('settle', 'Settle', 'core', True),
        ('paid', 'pass: SP gets price-fee + stake', 'core', True),
        ('refund', 'fail: writer gets price-fee + stake', 'core', True),
    ]
    edges = [e for e in edges if 'close' not in e]
    edges += [('pay', 'probe'), ('verify', 'pos'), ('timeout', 'pos'), ('pos', 'prove'), ('prove', 'settle'),
              ('settle', 'paid'), ('settle', 'refund')]
    return nodes, edges

def restore_flow(c):
    n = lambda k: c[k]
    p = n('Policy').strip('"')
    nodes = [
        ('req', 'Request\\nreader escrows N=%s x price + fee' % n('N'), 'core', True),
        ('ask', 'Ask SP for chunk', 'core', True),
        ('deliver', 'Deliver chunk + note\\n(perchunk: after previous ack)', 'core', True),
        ('ack', 'Ack\\n(perchunk: releases price)', 'core', True),
        ('nack', 'Nack -> Judge\\n(broker probes the SP)', 'core', True),
        ('rel', 'Release\\n(policy "%s")' % p, 'core', True),
        ('timeout', 'Timeout after Window=%s\\nboth reputations lowered' % n('Window'), 'core', True),
        ('close', 'Close\\nrest of escrow -> reader', 'core', True),
        ('sp', 'Faulty SP\\ndelivers nothing', 'dev', n('SpFaulty') == 'TRUE'),
        ('bad', 'Corrupt SP\\nbad chunks, probe %s' % ('passes' if n('SpHolds') == 'TRUE' else 'fails'),
         'dev', n('SpCorrupt') == 'TRUE'),
        ('rd', 'Reader withholds acks', 'dev', n('ReaderWithholds') == 'TRUE'),
        ('idle', 'Reader idle\\nnever asks the SP', 'dev', n('ReaderIdle') == 'TRUE'),
        ('lie', 'Reader lies\\nnacks good chunks', 'dev', n('ReaderLies') == 'TRUE'),
        ('refund', 'Fee refunded', 'dev', n('FeeRefundable') == 'TRUE'),
        ('pol', 'Policy: %s' % p, 'def', p == 'perchunk'),
        ('probe', 'Probe on nack', 'def', n('Probe') == 'TRUE'),
        ('sig', 'Signed deliveries', 'def', n('Signed') == 'TRUE'),
        ('pen', 'Timeout penalty', 'def', n('Penalty') == 'TRUE'),
    ]
    edges = [('req', 'ask'), ('ask', 'deliver'), ('deliver', 'ack'), ('deliver', 'nack'), ('ack', 'rel'),
             ('rel', 'close'), ('nack', 'close'), ('timeout', 'close'), ('sp', 'deliver'), ('bad', 'nack'),
             ('rd', 'ack'), ('idle', 'ask'), ('lie', 'nack'), ('refund', 'close'), ('probe', 'nack'), ('sig', 'nack'),
             ('pen', 'timeout')]
    return nodes, edges

def replicas_flow(c):
    n = lambda k: c[k]
    p = n('Policy').strip('"')
    nodes = [
        ('fail', 'Fail / Recover\\nF=%s at once, %s events' % (n('F'), n('MaxEvents')), 'dev', True),
        ('check', 'Check\\nstrikes += 1 if down', 'core', True),
        ('repl', 'Replicate\\nafter %s failed check(s)' % ('1' if p == 'naive' else n('K')), 'core', True),
        ('prune', 'Prune surplus copy', 'def', p == 'hysteresis'),
        ('live', 'only while live copies < R=%s' % n('R'), 'def', p == 'hysteresis'),
        ('dup', 'Copies pile up\\n(never removed)', 'dev', p == 'naive'),
    ]
    edges = [('fail', 'check'), ('check', 'repl'), ('live', 'repl'), ('repl', 'prune'), ('repl', 'dup')]
    return nodes, edges

def sybil_flow(c):
    n = lambda k: c[k]
    nodes = [
        ('place', 'Place replica\\nR=%s, MaxShare=%s' % (n('R'), n('MaxShare')), 'core', True),
        ('store', 'Store physical copy', 'core', True),
        ('paid', 'Probe answered -> paid', 'core', True),
        ('syb', 'Sybil operator\\nSybils=%s' % n('Sybils'), 'dev', n('Sybils') not in ('', '{}')),
        ('att', 'Attested\\nrules per operator', 'def', n('Attested') == 'TRUE'),
        ('bnd', 'ReplicaBound proofs\\none copy per identity', 'def', n('ReplicaBound') == 'TRUE'),
    ]
    edges = [('place', 'store'), ('store', 'paid'), ('syb', 'place'), ('att', 'place'), ('bnd', 'store')]
    return nodes, edges

def commit_flow(c):
    n = lambda k: c[k].strip('"')
    order, gc, retire = n('Order'), n('LocalGC'), n('Retire')
    nodes = [
        ('add', 'Add blocks\\nK=%s per assembly' % n('K'), 'core', True),
        ('ext', 'Extract chunks\\nNC=%s, one at a time' % n('NC'), 'core', True),
        ('keys', 'Commit keys', 'core', True),
        ('files', 'Commit file metadata', 'core', True),
        ('per', 'Persist key\\nper assembly', 'def', n('KeyPersist') == 'per_assembly'),
        ('ff', 'Files before keys', 'dev', order == 'files_first'),
        ('atom', 'Atomic commit\\nkeys + files', 'def', order == 'atomic'),
        ('inpl', 'Overwrite in place', 'dev', n('WriteMode') == 'in_place'),
        ('guard', 'Guard references\\nkey and chunks durable', 'def', n('GuardRefs') == 'TRUE'),
        ('fail', 'Chunk write fails\\nMaxFails=%s' % n('MaxFails'), 'dev', n('FailExtract') == 'TRUE'),
        ('crash', 'Crash + restart\\nMaxCrashes=%s' % n('MaxCrashes'), 'dev', n('MaxCrashes') != '0'),
        ('put', 'Distribute\\nR=%s copies, %s of %s chunks per sink' % (n('R'), n('W'), n('NC')), 'def',
         n('Distribute') == 'after_commit'),
        ('loss', 'Sink lost\\nMaxLoss=%s, share reassigned' % n('MaxLoss'), 'dev', n('MaxLoss') != '0'),
        ('gcr', 'Remove local chunks\\nafter R copies', 'def', gc == 'after_r_replicas'),
        ('gce', 'Remove local chunks\\neagerly', 'dev', gc == 'eager'),
        ('dedup', 'Dedup\\nRuns=%s' % n('Runs'), 'def', n('Dedup') == 'TRUE'),
        ('ret', 'Retire by age', 'dev', retire == 'by_age'),
        ('retu', 'Retire unreferenced', 'def', retire == 'unreferenced'),
        ('rets', 'Retire unreferenced\\nby metadata and snapshots', 'def', retire == 'unreferenced_snaps'),
        ('snap', 'Snapshot after the commit\\n(branch at the head)', 'def', n('Snapshots') == 'TRUE'),
    ]
    edges = [('add', 'ext'), ('ext', 'keys'), ('keys', 'files'), ('ext', 'per'), ('per', 'keys'), ('ff', 'files'),
             ('atom', 'files'), ('inpl', 'files'), ('guard', 'files'), ('fail', 'ext'), ('crash', 'ext'),
             ('files', 'put'), ('loss', 'put'), ('put', 'gcr'), ('files', 'gce'), ('dedup', 'add'), ('files', 'ret'), ('files', 'retu'), ('files', 'rets'), ('files', 'snap'), ('snap', 'rets')]
    return nodes, edges

def csinode_flow(c):
    n = lambda k: c[k]
    nodes = [
        ('pub', 'Publish\\n(kubelet: repeated, out of order,\\nMaxReq=%s calls)' % n('MaxReq'), 'core', True),
        ('res', 'Resolve\\npolicy check, default deny\\n(before the lock)', 'core', True),
        ('lock', 'Lock per target', 'def', n('Locked') == 'TRUE'),
        ('nolock', 'No lock\\nconcurrent calls on one target', 'dev', n('Locked') == 'FALSE'),
        ('mount', 'Keys into state, start lxr_mount\\nready or fails (no snapshot)', 'core', True),
        ('unpub', 'Unpublish\\nunmount, end process, remove keys', 'core', True),
        ('direct', 'Direct volumes\\nno policy check', 'dev', n('DirectVolumes') == 'TRUE'),
        ('adm', 'Admin adds or removes a policy\\nMaxAdmin=%s' % n('MaxAdmin'), 'dev', n('MaxAdmin') != '0'),
        ('snap', 'Backup adds a snapshot\\nMaxSnaps=%s' % n('MaxSnaps'), 'core', True),
        ('rst', 'Plugin restart\\nMaxRestarts=%s: children end, map lost' % n('MaxRestarts'), 'dev', n('MaxRestarts') != '0'),
        ('crash', 'Mount process crashes\\nMaxDeaths=%s' % n('MaxDeaths'), 'dev', n('MaxDeaths') != '0'),
        ('bytarget', 'Keys removed by target\\nalso after a restart', 'def', n('StateByTarget') == 'TRUE'),
        ('leak', 'Keys stay after a restart\\n(0.12.0)', 'dev', n('StateByTarget') == 'FALSE'),
    ]
    edges = [('pub', 'res'), ('res', 'lock'), ('res', 'nolock'), ('lock', 'mount'), ('nolock', 'mount'),
             ('direct', 'res'), ('adm', 'res'), ('snap', 'mount'), ('rst', 'mount'), ('crash', 'mount'),
             ('unpub', 'bytarget'), ('unpub', 'leak')]
    return nodes, edges

def keyring_flow(c):
    n = lambda k: c[k].strip('"')
    nodes = [
        ('own', 'Owner: init, set_recipients\\nkeyring signed, encrypted to the recipients', 'core', True),
        ('write', 'Owner seals entries\\nAES-GCM, needs loaded keys', 'core', True),
        ('load', 'Reader loads the keyring\\nmy_id and kid must match', 'core', True),
        ('read', 'Reader reads an entry\\nkid and path authenticate', 'core', True),
        ('pin', 'Pinned signer\\nonly its signature counts', 'def', n('Pinned') == 'TRUE'),
        ('unpin', 'Any signer accepted', 'dev', n('Pinned') == 'FALSE'),
        ('aad', 'Path is additional data', 'def', n('AadPath') == 'TRUE'),
        ('noaad', 'Path not authenticated', 'dev', n('AadPath') == 'FALSE'),
        ('newid', 'Removal: new identity, new keys', 'def', n('OnRemoval') == 'new_identity'),
        ('same', 'Removal: set_recipients, same keys', 'dev', n('OnRemoval') == 'same_keys'),
        ('att', 'Attacker writes to the database\\nplants a keyring, moves, junk\\nMaxAttacks=%s' % n('MaxAttacks'), 'dev', n('MaxAttacks') != '0'),
        ('roll', 'Attacker restores an older\\nstate of the database', 'dev', n('Rollback') == 'TRUE'),
    ]
    edges = [('own', 'load'), ('own', 'write'), ('load', 'read'), ('write', 'read'), ('pin', 'load'), ('unpin', 'load'),
             ('aad', 'read'), ('noaad', 'read'), ('newid', 'own'), ('same', 'own'), ('att', 'load'), ('att', 'read'),
             ('roll', 'read')]
    return nodes, edges

def snapshot_flow(c):
    n = lambda k: c[k].strip('"')
    nodes = [
        ('edit', 'Files change\\nMaxEdits=%s' % n('MaxEdits'), 'core', True),
        ('scan', 'Scan\\nlisting of what is seen', 'core', True),
        ('up', 'Upload assemblies\\nkey and chunks durable', 'core', True),
        ('one', 'ONE commit\\nlisting changes + relations', 'def', n('OneCommit') == 'TRUE'),
        ('two', 'Two commits\\nlisting, then relations', 'dev', n('OneCommit') == 'FALSE'),
        ('snap', 'Snapshot at the head\\nof this moment', 'core', True),
        ('mount', 'Mount reads one snapshot', 'core', True),
        ('two_runs', 'A second run at the same time\\nRuns=%s' % n('Runs'), 'dev', n('Runs') not in ('{a}', '{b}')),
        ('fail', 'A file cannot be read\\nits entry is kept', 'dev', n('ReadFail') == 'TRUE'),
        ('crash', 'Crash of a run\\nMaxCrashes=%s' % n('MaxCrashes'), 'dev', n('MaxCrashes') != '0'),
        ('retu', 'Retire unreferenced assemblies\\nno snapshot names them', 'def', n('Retire') == 'unreferenced'),
        ('reth', 'Retire what the head\\nno longer names', 'dev', n('Retire') == 'by_head'),
    ]
    edges = [('edit', 'scan'), ('scan', 'up'), ('up', 'one'), ('up', 'two'), ('one', 'snap'), ('two', 'snap'),
             ('snap', 'mount'), ('two_runs', 'snap'), ('fail', 'scan'), ('crash', 'up'), ('snap', 'retu'),
             ('snap', 'reth')]
    return nodes, edges

def fetch_flow(c):
    n = lambda k: c[k].strip('"')
    nodes = [
        ('ann', 'Announce the assembly\\nSourcing.on_demand', 'def', n('AnnounceFirst') == 'TRUE'),
        ('read', 'Cache reads\\nthe hook fetches what was announced', 'core', True),
        ('early', 'Read before the announcement\\nthe hook fetches nothing', 'dev', n('AnnounceFirst') == 'FALSE'),
        ('start', 'Start a transfer\\nhedge: a second sink after a delay', 'core', True),
        ('part', 'Part file per run and sink', 'def', n('UniqueTags') == 'TRUE'),
        ('shared', 'One part file for all runs\\n(%s processes)' % len(n('Procs').strip('{}').split(',')), 'dev', n('UniqueTags') == 'FALSE'),
        ('verify', 'Verify against the recorded hash', 'core', True),
        ('inst', 'Install: rename, atomic\\na damaged chunk is renamed *.corrupt', 'core', True),
        ('cancel', 'First ok cancels the other transfer', 'core', True),
        ('retry', 'Transient failure\\nretry, MaxAttempts=%s' % n('MaxAttempts'), 'dev', n('MaxFlaky') != '0'),
        ('bad', 'Damaged sink\\nBadSinks=%s' % n('BadSinks'), 'dev', n('BadSinks') not in ('', '{}')),
        ('down', 'Sink down\\nDownSinks=%s' % n('DownSinks'), 'dev', n('DownSinks') not in ('', '{}')),
        ('local', 'Damaged chunk file at the start', 'dev', n('LocalBad') == 'TRUE'),
        ('crash', 'Crash of a fetch\\nMaxCrashes=%s' % n('MaxCrashes'), 'dev', n('MaxCrashes') != '0'),
        ('miss', 'Missing\\nthe retries ran out', 'core', True),
    ]
    edges = [('ann', 'read'), ('early', 'read'), ('read', 'start'), ('part', 'start'), ('shared', 'start'),
             ('start', 'verify'), ('verify', 'inst'), ('inst', 'cancel'), ('retry', 'start'), ('bad', 'verify'),
             ('down', 'start'), ('local', 'inst'), ('crash', 'start'), ('start', 'miss')]
    return nodes, edges

def challenge_flow(c):
    n = lambda k: c[k].strip('"')
    nodes = [
        ('make', 'Make\\nnew numbers after last_challenge\\n(lxr_distribute -D PUT)', 'core', True),
        ('take', 'Take\\nthe audit reads the record,\\nremoves one challenge', 'core', True),
        ('store', 'Store the record', 'core', True),
        ('send', 'Send the challenge\\nto the responder', 'core', True),
        ('sf', 'Store first, then send', 'def', n('Order') == 'store_first'),
        ('nf', 'Send first, then store', 'dev', n('Order') == 'send_first'),
        ('two', 'Two audits at the same time', 'dev', 'a2' in n('Audits')),
        ('ov', 'A PUT while an audit holds a challenge', 'dev', n('Overlap') == 'TRUE'),
        ('crash', 'Crash\\nMaxCrashes=%s' % n('MaxCrashes'), 'dev', n('MaxCrashes') != '0'),
    ]
    edges = [('make', 'take'), ('take', 'store'), ('take', 'send'), ('sf', 'store'), ('nf', 'send'), ('store', 'send'),
             ('two', 'take'), ('ov', 'make'), ('crash', 'store')]
    return nodes, edges

FLOW = {'PoS': pos_flow, 'Econ': econ_flow, 'EconPoS': econpos_flow, 'Restore': restore_flow,
        'Replicas': replicas_flow, 'Sybil': sybil_flow, 'Commit': commit_flow,
        'CsiNode': csinode_flow, 'Keyring': keyring_flow,
        'Snapshot': snapshot_flow, 'Fetch': fetch_flow, 'Challenge': challenge_flow}
COLOR = {('core', True): '#DDEEFF', ('dev', True): '#FFB3B3', ('def', True): '#BBEEBB'}
OFF = '#F2F2F2'

def diagram(name, module, comment, consts, props, bad):
    nodes, edges = FLOW[module](consts)
    out = ['@startuml %s' % name, 'left to right direction', 'skinparam shadowing false',
           'skinparam roundCorner 12',
           'title %s  (%s.tla) - %s' % (name, module, 'negative test: a violation is expected' if bad else 'all checks must hold')]
    if comment: out.append('header %s' % q(comment))
    for i, l, k, on in nodes:
        col = COLOR.get((k, True), '#DDEEFF') if on else OFF
        if not on and k == 'core': col = '#DDEEFF'
        line = '' if on or k == 'core' else ';line.dotted;line:grey'
        txt = l if (on or k == 'core') else l + '\\n(off)'
        out.append('rectangle "%s" as %s %s%s' % (q(txt), i, col, line))
    for a, b in edges:
        on = {i: o or k == 'core' for i, _, k, o in nodes}
        if a in on and b in on:
            out.append('%s %s %s' % (a, '-->' if on[a] and on[b] else '..>', b))
    rows = []
    first = True
    for kind, p in props:
        if bad:
            mark = '<color:red><b>violated (expected)</b></color>' if first else 'not reached'
            first = False
        else:
            mark = '<color:green><b>holds</b></color>'
        rows.append('| %s | %s | %s |' % ('invariant' if kind == 'I' else 'property', p, mark))
    out.append('legend bottom')
    out.append('|= kind |= name |= TLC result |')
    out += rows
    out.append('endlegend')
    out.append('@enduml')
    return '\n'.join(out)

def overview(title, rows):
    out = ['@startuml overview', 'title %s' % title, 'note as N', '|= config |= module |= modelled behaviour |= result |']
    out += rows + ['end note', '@enduml']
    return '\n'.join(out)

def behaviour(module, c):
    nodes, _ = FLOW[module](c)
    on = [l.split('\\n')[0] for _, l, k, o in nodes if k in ('dev', 'def') and o]
    return ', '.join(on) if on else 'honest'

DIRS = ('pos', 'econ', 'commit', 'csi', 'keyring', 'snapshot', 'transfer')
blocks = {d + '_configs': [] for d in DIRS}
overview_rows = {g: [] for g in blocks}
stale = []
for g in blocks:
    d = g.split('_')[0]
    cfgs = []
    for f in glob.glob(os.path.join(here, d, '*.cfg')):
        cfg = os.path.basename(f)[:-4]
        module = cfg.split('_')[0]
        if module not in FLOW: die('%s: module %s has no diagram template in gen_uml.py' % (f, module))
        comment, consts, props = parse_cfg(f)
        bad = 'violation expected' in comment
        cfgs.append((list(FLOW).index(module), bad, cfg, module, comment, consts, props))
    for _, bad, cfg, module, comment, consts, props in sorted(cfgs, key=lambda x: x[:3]):
        blocks[g].append(diagram(cfg, module, comment, consts, props, bad))
        res = ('<color:red>violates %s</color>' % props[0][1]) if bad else '<color:green>all hold</color>'
        overview_rows[g].append('| %s | %s | %s | %s |' % (cfg, module, q(behaviour(module, consts)), res))
for g, b in blocks.items():
    if not b: continue   # a directory without configs has no file
    ov = overview('%s: configurations and results' % g.split('_')[0], overview_rows[g])
    path, text = os.path.join(here, 'uml', g + '.puml'), '\n\n'.join([ov] + b) + '\n'
    if CHECK:
        if not os.path.exists(path) or open(path).read() != text: stale.append('uml/%s.puml' % g)
    else:
        open(path, 'w').write(text)
        print('wrote uml/%s.puml: %d configs' % (g, len(b)))
if stale: die('%s out of date with the cfgs: run `make diagrams` and commit' % ', '.join(stale))
