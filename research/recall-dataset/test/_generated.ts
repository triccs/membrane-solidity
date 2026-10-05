// The bulk tables that the release does not commit (owner decision, 2026-10-05): `npm run build` regenerates them,
// deterministically, from committed inputs. Tests that read them skip, with this message, until they exist.
import { existsSync } from 'node:fs';
import { join } from 'node:path';

export const DATA = join(import.meta.dirname, '..', 'data');
export const GENERATED_TABLES = ['replays.csv.gz', 'hypotheses.csv.gz'] as const;

/** false when every generated table is present; otherwise the skip reason. */
export function generatedMissing(): string | false {
  const missing = GENERATED_TABLES.filter((f) => !existsSync(join(DATA, f)));
  return missing.length ? `generated tables are not in git (${missing.join(', ')}): run npm run build first` : false;
}
