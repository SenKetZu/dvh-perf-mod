"""Print caller chains for the hottest leaf functions from a sample-thread.py profile.

Usage: python scripts/profile-chains.py logs/sample_now.json [tid] [leafFilter]
  leafFilter: substring of the leaf function name (default: all top leaves)
"""
import collections
import json
import subprocess
import sys

SYMBOLIZER = r'C:\blood-ci-tools\llvm-21.1.8\bin\llvm-symbolizer.exe'
EXE = (r'C:\Program Files (x86)\Steam\steamapps\common\Drive Beyond Horizons'
       r'\DriveBeyondHorizons\Binaries\Win64\DriveBeyondHorizons-Win64-Shipping.exe')

path = sys.argv[1]
d = json.load(open(path))
tid = sys.argv[2] if len(sys.argv) > 2 else max(d['threads'], key=lambda t: d['threads'][t]['samples'])
leaf_filter = sys.argv[3] if len(sys.argv) > 3 else ''
t = d['threads'][tid]
total = t['samples']
chains = t.get('chains') or []

if not chains:
    print('profile has no chains (older samples?)')
    sys.exit(0)

alladdrs = set()
for ch in chains:
    alladdrs.update(ch['addrs'])

p = subprocess.run([SYMBOLIZER, '--obj=' + EXE, '--relative-address', '--output-style=JSON'],
                   input='\n'.join('0x%x' % a for a in alladdrs), capture_output=True, text=True)
nm = {}
for line in p.stdout.splitlines():
    try:
        j = json.loads(line)
    except Exception:
        continue
    nm[int(j['Address'], 16)] = j['Symbol'][0]['FunctionName'] if j.get('Symbol') else '?'


def short(a, n=58):
    return nm.get(a, '?').split('(')[0][:n]


agg = collections.Counter()
for ch in chains:
    a = []
    for x in ch['addrs']:
        if not a or a[-1] != x:
            a.append(x)
    leaff = short(a[0], 80)
    if leaf_filter and leaf_filter.lower() not in leaff.lower():
        continue
    callers = tuple(short(x) for x in a[1:6])
    agg[(leaff, callers)] += ch['count']

print('thread %s: %d samples, %d chains, %d chain samples' % (
    tid, total, len(chains), sum(c['count'] for c in chains)))
print()
for (leaff, callers), v in agg.most_common(18):
    print('%5d %5.2f%%  %s' % (v, 100.0 * v / total, leaff))
    for c in callers:
        print('          <- %s' % c)
