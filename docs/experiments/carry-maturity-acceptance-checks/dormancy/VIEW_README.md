# Isolated candidate dormancy view

Candidate remains unadopted. Contracts are the 190 frozen source-manifest-pinned candidate files. Deployment scripts and the checker are exact canonical tracked bytes at 7c0ef5c255ce4f5dd035b0a7eaee8c054af3daa3. All production roots in checker line 109 are represented. Source-manifest historical HEAD is 8e7c98516ea08d4ce9737b216120df17c125a97c; this view deliberately combines its pinned candidate contracts with current canonical deployment/checker bytes.

MANIFEST.json SHA256: 96da5dfc8ba2fd01b86bc623c2856a810ea09bd2f2a4b25b17907733627c1dd7

Intended commands for the parent (not executed during preparation):

```sh
cd /private/tmp/carry-dormancy-native-candidate-20261016-f3c7ee30-d11e-44d3-8ff2-db8b05b85586
python3 scripts/check-carry-dormant-boundaries.py --self-test
python3 scripts/check-carry-dormant-boundaries.py
```

No versions/config/source modified. No symlinks/hardlinks or overwrites. Exact exclusions and per-file byte hashes/provenance are in MANIFEST.json. Canonical HEAD/status and all copied source bytes rechecked after copying; unchanged.
