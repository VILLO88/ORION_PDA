"""Every .stamp under a folder must hold the size of the .lua next to it.

tools/luacomp writes the stamp with the .luac. A stamp that no longer
matches means the source was edited after the bytecode was made: on the
device the loader would compile the source instead, and for a big module
(the Mesh app) that does not fit. Run luacomp again.
"""
import os
import sys

bad = 0
for root, _, files in os.walk(sys.argv[1]):
    for f in files:
        if not f.endswith('.stamp'):
            continue
        st = os.path.join(root, f)
        src = st[:-len('.stamp')] + '.lua'
        want = open(st).read().strip()
        have = str(os.path.getsize(src)) if os.path.exists(src) else 'missing'
        if want != have:
            print('%s: changed after its .luac, run tools/luacomp %s %s'
                  % (src, src, st[:-len('.stamp')] + '.luac'))
            bad = 1
sys.exit(bad)
