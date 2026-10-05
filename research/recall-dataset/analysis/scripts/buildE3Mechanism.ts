// CLI: writes analysis/e3-mechanism.json from committed files and the recorded chain reads (no RPC).
//   node --experimental-strip-types --no-warnings analysis/scripts/buildE3Mechanism.ts          # write
//   node --experimental-strip-types --no-warnings analysis/scripts/buildE3Mechanism.ts --check  # compare, exit 1 on a difference

import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { buildE3Mechanism, MECHANISM_JSON } from './e3Mechanism.ts';

export function serialize(x: unknown): string {
  return JSON.stringify(x, null, 1) + '\n';
}

async function main(): Promise<void> {
  const out = serialize(await buildE3Mechanism());
  if (process.argv.includes('--check')) {
    const have = readFileSync(MECHANISM_JSON, 'utf8');
    if (have !== out) { process.stderr.write('e3-mechanism.json is not current: re-run buildE3Mechanism.ts\n'); process.exit(1); }
    process.stderr.write('e3-mechanism.json is current\n');
    return;
  }
  writeFileSync(MECHANISM_JSON, out);
  process.stderr.write(`wrote ${MECHANISM_JSON} (${out.length} bytes)\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((e) => { process.stderr.write(`${(e as Error).stack ?? e}\n`); process.exit(1); });
}
