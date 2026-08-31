'use strict';
/* Rejection is expensive. What generator shape produces LOW-aliasing mazes in
   the first place? Sweep openness (braid) and size. */
const E = require('./../engine.js');
const A = require('./aliaslib.js');
for (const [w,h] of [[11,11],[13,11],[9,9]]) {
  for (const braid of [0.6, 0.85, 1.0]) {
    for (const extra of [0, 0.10, 0.20]) {
      let pass = 0, sum = 0, n = 0;
      for (let seed = 1; seed < 120; seed += 3) {
        let track;
        try {
          const grid = E.generateMaze(w, h, seed, { braid, goo: 3, boost: 2 });
          if (extra > 0) {
            // knock out extra interior walls -> more open, fewer identical corridors
            let s = seed >>> 0;
            const rnd = () => ((s = (Math.imul(s, 1103515245) + 12345) >>> 0) / 4294967296);
            for (let y = 1; y < grid.length - 1; y++)
              for (let x = 1; x < grid[0].length - 1; x++)
                if (grid[y][x].wall && rnd() < extra) grid[y][x] = E.Tile.normal();
          }
          track = E.buildTrack(grid, 's', seed);
        } catch (e) { continue; }
        if (track.startingTiles.length < 4) continue;
        const a = A.aliasScore(track, E);
        sum += a; n++;
        if (a <= 0.25) pass++;
      }
      if (n) console.log(`${w}x${h} braid ${braid.toFixed(2)} extraOpen ${(extra*100).toFixed(0).padStart(2)}%  ->  pass ${String(Math.round(pass/n*100)).padStart(3)}%  avgAlias ${Math.round(sum/n*100)}%`);
    }
  }
}
