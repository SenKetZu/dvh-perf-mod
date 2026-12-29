"""Summarize a sample-thread.py JSON profile: symbolicate the top entries and
aggregate by function. Usage: python scripts/summarize-profile.py logs/sample.json [topN]"""
import json
import subprocess
import sys
import collections

SYMBOLIZER = r'C:\blood-ci-tools\llvm-21.1.8\bin\llvm-symbolizer.exe'
EXE = (r'C:\Program Files (x86)\Steam\steamapps\common\Drive Beyond Horizons'
       r'\DriveBeyondHorizons\Binaries\Win64\DriveBeyondHorizons-Win64-Shipping.exe')

path = sys.argv[1]
topn = int(sys.argv[2]) if len(sys.argv) > 2 else 30

d = json.load(open(path))
tid = sys.argv[3] if len(sys.argv) > 3 else None
threads = d['threads']
if tid is None:
    tid = max(threads, key=lambda t: threads[t]['samples'])
t = threads[tid]
total = t['samples']
entries = t['top']

addrs = ['0x%x' % e['rva'] for e in entries if e['module'].startswith('DriveBeyond')]
p = subprocess.run([SYMBOLIZER, '--obj=' + EXE, '--relative-address', '--output-style=JSON'],
                   input='\n'.join(addrs), capture_output=True, text=True)
names = {}
for line in p.stdout.splitlines():
    try:
        j = json.loads(line)
    except Exception:
        continue
    fn = j['Symbol'][0]['FunctionName'] if j.get('Symbol') else '?'
    names[j['Address'].lower().replace('0x', '')] = fn

agg = collections.defaultdict(lambda: [0, ''])
other_modules = collections.Counter()
for e in entries:
    if e['module'].startswith('DriveBeyond'):
        k = '%x' % e['rva']
        fn = names.get(k, '?')
        # strip arg list for aggregation
        base = fn.split('(')[0]
        agg[base][0] += e['count']
        if not agg[base][1]:
            agg[base][1] = fn
    else:
        other_modules[e['module']] += e['count']

print('thread %s: %d samples (top entries shown: %d)' % (tid, total, len(entries)))
covered = sum(e['count'] for e in entries)
print('covered by top-%d: %.1f%%' % (len(entries), 100.0 * covered / total))
print()
print('%-64s %6s %6s %9s' % ('function (aggregated by address hits)', 'hits', 'pct', 'ms@21ms'))
for base, (cnt, full) in sorted(agg.items(), key=lambda kv: -kv[1][0])[:topn]:
    print('%-64s %6d %5.2f%% %8.2f' % (base[:64], cnt, 100.0 * cnt / total, 21.0 * cnt / total))
print()
print('non-exe modules:')
for m, c in other_modules.most_common(8):
    print('  %-30s %5d %5.2f%%' % (m, c, 100.0 * c / total))
