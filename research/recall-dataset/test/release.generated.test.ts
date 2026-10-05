// The generated bulk tables are not committed; MANIFEST.json (committed) records each one's sha256. When a table is
// present, it must be the one MANIFEST describes, so a regenerated copy can be checked against the release.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { DATA, GENERATED_TABLES } from './_generated.ts';

const manifest = JSON.parse(readFileSync(join(DATA, 'MANIFEST.json'), 'utf8')) as {
  tables: Record<string, { files: { path: string; bytes: number; sha256: string }[] }>;
};

test('the generated tables are gitignored and MANIFEST.json records their size and sha256', () => {
  const ignore = readFileSync(join(DATA, '..', '.gitignore'), 'utf8');
  for (const f of GENERATED_TABLES) {
    assert.ok(ignore.split('\n').includes(`data/${f}`), `.gitignore lists data/${f}`);
    const entry = Object.values(manifest.tables).flatMap((t) => t.files).find((x) => x.path === f);
    assert.ok(entry && /^[0-9a-f]{64}$/.test(entry.sha256) && entry.bytes > 0, `MANIFEST records ${f}`);
  }
});

for (const f of GENERATED_TABLES) {
  const path = join(DATA, f);
  test(`${f}, when present, is the file MANIFEST.json describes`, { skip: existsSync(path) ? false : `${f} is not built (run npm run build)` }, () => {
    const entry = Object.values(manifest.tables).flatMap((t) => t.files).find((x) => x.path === f)!;
    const buf = readFileSync(path);
    assert.equal(buf.length, entry.bytes);
    assert.equal(createHash('sha256').update(buf).digest('hex'), entry.sha256);
  });
}
