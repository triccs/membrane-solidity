'use strict';
const DIRS = [[0,-1],[0,1],[-1,0],[1,0]];
function optimalDir(track, t) {
  let best = -1, bd = t.dist;
  for (let i = 0; i < 4; i++) {
    const nx = t.x + DIRS[i][0], ny = t.y + DIRS[i][1];
    if (nx < 0 || ny < 0 || nx >= track.width || ny >= track.height) continue;
    const n = track.layout[ny][nx];
    if (n.p.wall) continue;
    if (n.dist < bd) { bd = n.dist; best = i; }
  }
  return best;
}
function aliasScore(track, E) {
  const byHash = new Map();
  const cells = [];
  for (const row of track.layout) for (const t of row) {
    if (t.p.wall || t.dist === Infinity || t.p.finish) continue;
    const d = optimalDir(track, t);
    if (d < 0) continue;
    const h = E.generateStateHash(track.layout, t.x, t.y, 1);
    if (!byHash.has(h)) byHash.set(h, new Set());
    byHash.get(h).add(d);
    cells.push([h, d]);
  }
  if (!cells.length) return 1;
  let conflicted = 0;
  for (const [h] of cells) if (byHash.get(h).size > 1) conflicted++;
  return conflicted / cells.length;
}
module.exports = { aliasScore };
