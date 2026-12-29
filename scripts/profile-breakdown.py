"""Bucket a sample-thread.py JSON profile into subsystems and print how
concentrated the game-thread time is (top1 / top10 / long tail).

Usage: python scripts/profile-breakdown.py logs/sample_now.json [tid]
"""
import json
import subprocess
import sys
import collections

SYMBOLIZER = r'C:\blood-ci-tools\llvm-21.1.8\bin\llvm-symbolizer.exe'
EXE = (r'C:\Program Files (x86)\Steam\steamapps\common\Drive Beyond Horizons'
       r'\DriveBeyondHorizons\Binaries\Win64\DriveBeyondHorizons-Win64-Shipping.exe')

path = sys.argv[1]
d = json.load(open(path))
tid = sys.argv[2] if len(sys.argv) > 2 else max(d['threads'], key=lambda t: d['threads'][t]['samples'])
t = d['threads'][tid]
total = t['samples']
top = t['top']

exe_entries = [e for e in top if e['module'].startswith('DriveBeyond')]
addrs = ['0x%x' % e['rva'] for e in exe_entries]
p = subprocess.run([SYMBOLIZER, '--obj=' + EXE, '--relative-address', '--output-style=JSON'],
                   input='\n'.join(addrs), capture_output=True, text=True)
names = {}
for line in p.stdout.splitlines():
    try:
        j = json.loads(line)
    except Exception:
        continue
    names[j['Address'].lower().replace('0x', '')] = j['Symbol'][0]['FunctionName'] if j.get('Symbol') else '?'

BUCKETS = [
    ('frame sync / wait (ntdll)', lambda f: False),
    ('Blueprint VM', lambda f: any(k in f for k in ('execLocalVariable', 'execInstanceVariable', 'ProcessLocalScriptFunction',
                                                    'ProcessScriptFunction', 'ProcessContextOpcode', 'execCallMathFunction',
                                                    'execDynamicCast', 'execLet', 'CallFunction', 'Invoke', 'execSelf',
                                                    'execVariable', 'execContext', 'execJump', 'execReturn'))),
    ('reflection (cached ones)', lambda f: any(k in f for k in ('FindComponentByClass', 'GetComponentsByInterface',
                                                                'ForEachAttachedActors', 'ForEachComponent_Internal',
                                                                'FindFunctionByName', 'ImplementsInterface',
                                                                'StaticFindObjectFast'))),
    ('allocator (FMallocBinned2)', lambda f: 'FMallocBinned2' in f or 'LockFreeLinkAllocator' in f),
    ('tick machinery', lambda f: any(k in f for k in ('FTickFunction', 'FTickTaskSequencer', 'FTickFunctionTask',
                                                      'ExecuteTask', 'ExecuteTick', 'GraphEvent', 'DispatchSubsequents',
                                                      'FStallingTaskQueue', 'QueueTickFunction'))),
    ('transforms', lambda f: 'UpdateChildTransforms' in f or 'PropagateTransform' in f or 'UpdateComponentToWorld' in f or 'AppendDescendants' in f),
    ('physics / Chaos', lambda f: 'Chaos' in f or 'Phys' in f or 'BodyInstance' in f or 'AABBTree' in f),
    ('GC / object lifetime', lambda f: any(k in f for k in ('ConditionalBeginDestroy', 'Garbage', 'Reachab', 'MarkObject',
                                                           'MarkStream', 'AllocateSerialNumber', 'UObjectArray'))),
    ('net / replication', lambda f: any(k in f for k in ('NetDriver', 'Replicat', 'FObjectReplicator', 'Net::', 'FBitWriter',
                                                         'NetProperty', 'FNetProperty'))),
    ('landscape / PCG', lambda f: 'SLLandscape' in f or 'Landscape' in f or 'DrawPMC' in f or 'QuadTree' in f),
    ('audio', lambda f: 'Audio' in f or 'Sound' in f or 'Wwise' in f),
    ('animation', lambda f: 'Anim' in f or 'Skel' in f),
    ('property / serializer', lambda f: any(k in f for k in ('Property', 'ImportText', 'Serialize', 'GetUnsigned', 'WeakObjectPtr'))),
    ('latent actions / timers', lambda f: 'LatentAction' in f or 'Timer' in f),
]

buckets = collections.Counter()
bucket_detail = collections.defaultdict(collections.Counter)
tail_only = 0

for e in top:
    c = e['count']
    if e['module'].startswith('DriveBeyond'):
        fn = names.get('%x' % e['rva'], '?')
    else:
        fn = '<' + e['module'] + '>'
    for name, pred in BUCKETS:
        if name.startswith('frame sync'):
            if e['module'].lower().startswith('ntdll'):
                buckets[name] += c
                break
            continue
        if pred(fn):
            buckets[name] += c
            bucket_detail[name][fn.split('(')[0][:60]] += c
            break
    else:
        if e['module'].startswith('DriveBeyond'):
            buckets['other exe functions'] += c
        else:
            buckets['other modules'] += c

print('thread %s: %d samples; top-%d entries cover %.1f%% of them' % (
    tid, total, len(top), 100.0 * sum(e['count'] for e in top) / total))
print()
print('%-28s %6s %6s %9s' % ('bucket', 'samples', 'pct', 'ms@frame'))
frame_ms = 21.0
for name, c in buckets.most_common():
    print('%-28s %6d %5.1f%% %8.2f' % (name, c, 100.0 * c / total, frame_ms * c / total))
    if name in bucket_detail:
        for fn, n in bucket_detail[name].most_common(4):
            print('      %5d  %s' % (n, fn))
print()
# concentration
counts = sorted([e['count'] for e in top], reverse=True)
if counts:
    print('top1 function-a ddress: %d (%.2f%%)' % (counts[0], 100.0 * counts[0] / total))
    print('top10 addresses    : %d (%.2f%%)' % (sum(counts[:10]), 100.0 * sum(counts[:10]) / total))
    print('addresses >= 1%%   : %d' % sum(1 for c in counts if c >= total * 0.01))
    print('addresses < 0.1%%  : %d' % sum(1 for c in counts if c < total * 0.001))
