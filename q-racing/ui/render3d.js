'use strict';
/* Maze Runners: Pocket GP — optional three.js 3D race view.
 *
 * A pure VIEW of the same global replay state `R` that drawRace() paints in 2D:
 * it never touches the engine, replay decoding, timing, or game logic. app.js
 * calls three tiny hooks (all optional-chained, so the 2D build works with this
 * file absent):
 *   Render3D.mount(R)    end of renderRacePanel() — adds the 2D/3D toggle and
 *                        (if 3D is chosen) builds the scene for this track
 *   Render3D.frame(R)    top of drawRace() — renders one 3D frame and returns
 *                        true (drawRace then skips the 2D paint), or false when
 *                        3D is off / not ready / failed, so 2D paints as usual
 *   Render3D.raceEnd(R)  onReplayDone() — lets the final frame settle, then
 *                        stops re-rendering (resources freed on next mount)
 *
 * three.js is loaded LAZILY with dynamic import() the first time 3D is turned
 * on, so the default 2D build keeps zero dependencies. Default source is the
 * pinned jsDelivr ES module; a vendored copy under ui/vendor/ is the fallback
 * (and can be forced with ?three=local for offline testing).
 */
(function () {
  const THREE_VER = '0.186.1';
  const CDN_URL = `https://cdn.jsdelivr.net/npm/three@${THREE_VER}/build/three.module.js`;
  const SELF = (document.currentScript && document.currentScript.src) || location.href;
  const VENDOR_URL = new URL(`vendor/three@${THREE_VER}/three.module.js`, SELF).href;
  const LS_VIEW = 'pgp-race-view', LS_CHASE = 'pgp-race-chase';

  const store = {
    get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch (e) { /* private mode */ } },
  };

  let THREE = null, loadP = null;
  let want3d = store.get(LS_VIEW) === '3d';
  let chase = store.get(LS_CHASE) === '1';
  let S = null;            // live scene state (one per mounted race panel)
  let mountedR = null;     // the R the current panel belongs to
  let failNote = '';

  // ---------------------------------------------------------------- loading
  function webglOK() {
    try {
      const c = document.createElement('canvas');
      return !!(window.WebGLRenderingContext && (c.getContext('webgl2') || c.getContext('webgl')));
    } catch (e) { return false; }
  }
  function loadThree() {
    if (THREE) return Promise.resolve(THREE);
    if (loadP) return loadP;
    let forceLocal = false;
    try { forceLocal = new URLSearchParams(location.search).get('three') === 'local'; } catch (e) {}
    const first = forceLocal ? VENDOR_URL : CDN_URL;
    loadP = import(first)
      .catch((e) => {
        if (first === VENDOR_URL) throw e;
        console.warn('[render3d] three.js CDN import failed, trying vendored copy:', e && e.message);
        return import(VENDOR_URL);
      })
      .then((m) => { THREE = m; return m; })
      .catch((e) => { loadP = null; throw e; });
    return loadP;
  }

  // ---------------------------------------------------------------- palette
  const PAL = {
    bg: '#070b18', slab: '#0a1128', trim: '#59d5ff',
    road0: '#1a2754', road1: '#16224b',
    wallSide: '#232e5c', wallTop: '#30407e', wallBase: '#0c1130',
    mint: '#4ef0b2', amber: '#ffc94d', cyan: '#59d5ff', violet: '#b48bff',
    crate: '#8a5a2b', crateDark: '#5f3d1c', hurdle: '#c9a24d', hurdleBar: '#e6c268',
    goo: '#b48bff', item: '#ffd23a', beam: '#ffc94d', flash: '#fff2c9',
  };
  const RESERVED = {
    0x50: { c: '#8a93a8', label: '◆' }, 0x60: { c: '#59d5ff', label: '⌁' },
    0x70: { c: '#ff8a3a', label: '≈' }, 0x80: { c: '#ff5a5a', label: '△' },
    0xB0: { c: '#b98a4d', label: '⛏' }, 0xC0: { c: '#ffd23a', label: '⚠' },
  };
  const CAR_SCALE = 1.28;
  const DIRS = [[0, -1], [0, 1], [-1, 0], [1, 0]];
  const YAW = DIRS.map(([dx, dz]) => Math.atan2(-dz, dx)); // car local +X faces the move dir

  // ---------------------------------------------------------------- DOM / toggle
  function $(id) { return document.getElementById(id); }

  function mount(R) {
    teardown();
    mountedR = R;
    failNote = '';
    const cv = $('raceCanvas'), top = document.querySelector('#raceCanvasBox .raceTop');
    if (!cv || !top) return;
    // stage wrapper so the WebGL canvas + countdown overlay sit exactly where the 2D canvas is
    const stage = document.createElement('div');
    stage.className = 'r3dStage';
    cv.parentNode.insertBefore(stage, cv);
    stage.appendChild(cv);
    const seg = document.createElement('div');
    seg.className = 'viewSeg';
    seg.innerHTML = '<button data-v3="2d" title="Classic top-down view">2D</button>'
      + '<button data-v3="3d" title="3D grandstand view (loads three.js on first use)">3D</button>'
      + '<button data-v3="chase" class="chaseBtn" title="Follow your car">🎥</button>'
      + '<span class="r3dNote"></span>';
    const sb = top.querySelector('.speedBtns');
    top.insertBefore(seg, sb || null);
    seg.addEventListener('click', (e) => {
      const btn = e.target.closest('button'); if (!btn) return;
      const v = btn.dataset.v3;
      if (v === 'chase') { chase = !chase; store.set(LS_CHASE, chase ? '1' : '0'); wake(); syncUI(); return; }
      want3d = v === '3d';
      store.set(LS_VIEW, want3d ? '3d' : '2d');
      if (want3d) enable3d(R); else show2d();
      syncUI();
    });
    syncUI();
    if (want3d) enable3d(R);
  }

  function syncUI() {
    const seg = document.querySelector('#raceCanvasBox .viewSeg'); if (!seg) return;
    const on3 = !!(S && S.active);
    seg.querySelector('[data-v3="2d"]').classList.toggle('on', !on3);
    seg.querySelector('[data-v3="3d"]').classList.toggle('on', on3);
    seg.querySelector('[data-v3="3d"]').classList.toggle('pending', want3d && !on3 && !failNote);
    const cb = seg.querySelector('.chaseBtn');
    cb.style.display = on3 ? '' : 'none';
    cb.classList.toggle('on', chase);
    seg.querySelector('.r3dNote').textContent = failNote;
  }

  function show2d() {
    const cv = $('raceCanvas');
    if (cv) cv.style.display = '';
    if (S) { S.active = false; S.canvas.style.display = 'none'; S.count.style.display = 'none'; }
  }

  function fallback(msg, err) {
    console.warn('[render3d] 3D view unavailable, falling back to 2D:', msg, err || '');
    failNote = '3D unavailable, showing 2D';
    teardownScene();
    show2d();
    syncUI();
  }

  function enable3d(R) {
    if (!webglOK()) { fallback('WebGL not supported'); return; }
    syncUI();
    loadThree().then(() => {
      if (mountedR !== R || !want3d) return;          // user moved on / toggled back meanwhile
      try {
        if (!S) buildScene(R);
        S.active = true;
        S.canvas.style.display = '';
        $('raceCanvas').style.display = 'none';
        resize();
        frame(R);
        syncUI();
      } catch (e) { fallback('scene build failed', e); }
    }).catch((e) => fallback('three.js module failed to load', e));
  }

  // ---------------------------------------------------------------- textures
  function canvasTex(size, paint) {
    const c = document.createElement('canvas'); c.width = c.height = size;
    const g = c.getContext('2d'); paint(g, size);
    const t = new THREE.CanvasTexture(c);
    t.colorSpace = THREE.SRGBColorSpace;
    t.anisotropy = 4;
    S.textures.push(t);
    return t;
  }
  function decalMat(tex, opts = {}) {
    const m = new THREE.MeshStandardMaterial(Object.assign({
      map: tex, transparent: true, roughness: 0.7, metalness: 0, depthWrite: false,
      polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -1,
    }, opts));
    S.materials.push(m);
    return m;
  }
  function makeDecals() {
    const D = {};
    D.finish = decalMat(canvasTex(64, (g, s) => {
      const q = s / 4;
      for (let a = 0; a < 4; a++) for (let b = 0; b < 4; b++) {
        g.fillStyle = (a + b) % 2 ? '#e8ecf8' : '#11182f'; g.fillRect(a * q, b * q, q, q);
      }
    }), { transparent: false, depthWrite: true, roughness: 0.5 });
    D.finish.map.magFilter = THREE.NearestFilter;
    D.start = decalMat(canvasTex(128, (g, s) => {
      g.fillStyle = 'rgba(78,240,178,.18)'; g.fillRect(0, 0, s, s);
      g.fillStyle = '#4ef0b2'; g.fillRect(0, s - 12, s, 8);
      g.strokeStyle = 'rgba(78,240,178,.35)'; g.lineWidth = 3; g.strokeRect(6, 6, s - 12, s - 24);
    }), { emissive: new THREE.Color(PAL.mint), emissiveIntensity: 0.25 });
    D.boost = decalMat(canvasTex(128, (g, s) => {
      g.strokeStyle = '#59d5ff'; g.lineWidth = s * 0.06; g.lineCap = 'round'; g.lineJoin = 'round';
      g.shadowColor = '#59d5ff'; g.shadowBlur = s * 0.08;
      for (const off of [-0.16, 0.1]) {
        g.beginPath();
        g.moveTo(s * (0.3 + off), s * 0.3); g.lineTo(s * (0.54 + off), s * 0.5); g.lineTo(s * (0.3 + off), s * 0.7);
        g.stroke();
      }
    }), { emissive: new THREE.Color(PAL.cyan), emissiveIntensity: 0.9, emissiveMap: null });
    D.boost.emissiveMap = D.boost.map;
    D.goo = decalMat(canvasTex(128, (g, s) => {
      g.fillStyle = 'rgba(180,139,255,.85)';
      g.beginPath(); g.ellipse(s / 2, s / 2, s * 0.36, s * 0.27, 0.4, 0, 7); g.fill();
      g.fillStyle = 'rgba(140,100,230,.9)';
      for (const [x, y, r] of [[0.26, 0.64, 0.07], [0.74, 0.34, 0.06], [0.62, 0.7, 0.05]]) { g.beginPath(); g.arc(s * x, s * y, s * r, 0, 7); g.fill(); }
      g.fillStyle = 'rgba(230,215,255,.7)';
      g.beginPath(); g.arc(s * 0.4, s * 0.43, s * 0.07, 0, 7); g.fill();
    }), { roughness: 0.15, metalness: 0.1, emissive: new THREE.Color(PAL.goo), emissiveIntensity: 0.25 });
    D.goo.emissiveMap = D.goo.map;
    D.deposit = decalMat(canvasTex(128, (g, s) => {
      const c = s / 2;
      g.fillStyle = 'rgba(78,240,178,.16)'; g.fillRect(s * 0.1, s * 0.1, s * 0.8, s * 0.8);
      g.strokeStyle = '#4ef0b2'; g.lineWidth = s * 0.05;
      g.strokeRect(s * 0.16, s * 0.16, s * 0.68, s * 0.68);
      g.beginPath(); g.arc(c, c, s * 0.14, 0, 7); g.stroke();
      g.fillStyle = '#4ef0b2';
      g.beginPath(); g.moveTo(c, c - s * 0.28); g.lineTo(c - s * 0.09, c - s * 0.14); g.lineTo(c + s * 0.09, c - s * 0.14); g.fill();
    }), { emissive: new THREE.Color(PAL.mint), emissiveIntensity: 0.6 });
    D.deposit.emissiveMap = D.deposit.map;
    // plot: untended / tended / ripe / harvested soil decals (crop stalks are 3D)
    const plotPaint = [
      (g, s) => { g.fillStyle = '#5a4326'; g.fillRect(s * .14, s * .14, s * .72, s * .72); g.fillStyle = 'rgba(120,92,52,.7)'; for (const f of [.34, .52, .7]) g.fillRect(s * .14, s * f, s * .72, s * .03); },
      (g, s) => { g.fillStyle = '#3a2c18'; g.fillRect(s * .14, s * .14, s * .72, s * .72); g.strokeStyle = 'rgba(110,86,50,.9)'; g.lineWidth = s * .04; for (const f of [.32, .5, .68]) { g.beginPath(); g.moveTo(s * .14, s * f); g.lineTo(s * .86, s * f); g.stroke(); } },
      (g, s) => { g.fillStyle = '#2c2010'; g.fillRect(s * .14, s * .14, s * .72, s * .72); },
      (g, s) => { g.fillStyle = '#4a3a22'; g.fillRect(s * .14, s * .14, s * .72, s * .72); g.strokeStyle = 'rgba(180,150,90,.8)'; g.lineWidth = s * .035; g.lineCap = 'round'; for (const x of [.3, .42, .54, .66]) for (const y of [.3, .5, .7]) { g.beginPath(); g.moveTo(s * x, s * y + 5); g.lineTo(s * x, s * y - 3); g.stroke(); } },
    ];
    D.plot = plotPaint.map((p) => decalMat(canvasTex(128, p)));
    D.reserved = {};
    for (const k of Object.keys(RESERVED)) {
      const rt = RESERVED[k];
      D.reserved[k] = decalMat(canvasTex(128, (g, s) => {
        g.globalAlpha = 0.22; g.fillStyle = rt.c; g.fillRect(s * .12, s * .12, s * .76, s * .76);
        g.globalAlpha = 0.7; g.strokeStyle = rt.c; g.lineWidth = s * .035; g.setLineDash([s * .1, s * .08]);
        g.strokeRect(s * .14, s * .14, s * .72, s * .72); g.setLineDash([]);
        g.globalAlpha = 0.75; g.fillStyle = rt.c; g.font = `${Math.round(s * .38)}px sans-serif`;
        g.textAlign = 'center'; g.textBaseline = 'middle'; g.fillText(rt.label, s / 2, s / 2 + 2);
      }), { emissive: new THREE.Color(rt.c), emissiveIntensity: 0.3 });
      D.reserved[k].emissiveMap = D.reserved[k].map;
    }
    return D;
  }

  // ---------------------------------------------------------------- scene build
  function track(R) { return R.track; }
  function wx(x) { return x - S.W / 2 + 0.5; }
  function wz(y) { return y - S.H / 2 + 0.5; }

  function reg(o) { // collect geometries/materials for disposal
    if (o.geometry && !S.geoms.includes(o.geometry)) S.geoms.push(o.geometry);
    const ms = Array.isArray(o.material) ? o.material : o.material ? [o.material] : [];
    for (const m of ms) if (!S.materials.includes(m)) S.materials.push(m);
    return o;
  }
  function mesh(geo, mat, cast = true, receive = true) {
    const m = new THREE.Mesh(geo, mat); m.castShadow = cast; m.receiveShadow = receive; return reg(m);
  }
  function obj(o, cast, receive) { o.castShadow = cast; o.receiveShadow = receive; return reg(o); }
  function std(color, o = {}) { return new THREE.MeshStandardMaterial(Object.assign({ color, roughness: 0.6, metalness: 0.05 }, o)); }

  function buildScene(R) {
    const tr = track(R);
    const canvas = document.createElement('canvas');
    canvas.id = 'raceCanvas3d';
    const cv = $('raceCanvas');
    canvas.style.aspectRatio = `${cv.width} / ${cv.height}`;
    cv.parentNode.appendChild(canvas);
    const count = document.createElement('div');
    count.className = 'r3dCount';
    cv.parentNode.appendChild(count);

    let renderer;
    try {
      renderer = new THREE.WebGLRenderer({ canvas, antialias: true, powerPreference: 'high-performance' });
    } catch (e) { canvas.remove(); count.remove(); throw e; }
    renderer.setPixelRatio(Math.min(2, window.devicePixelRatio || 1));
    renderer.shadowMap.enabled = true;
    renderer.shadowMap.type = THREE.PCFShadowMap; // r18x: PCF is soft (PCFSoft was removed)
    renderer.toneMapping = THREE.ACESFilmicToneMapping;
    renderer.toneMappingExposure = 1.0;

    const scene = new THREE.Scene();
    scene.background = new THREE.Color(PAL.bg);
    const W = tr.w, H = tr.h, M = Math.max(W, H);
    scene.fog = new THREE.Fog(PAL.bg, M * 1.6, M * 3.4);
    const camera = new THREE.PerspectiveCamera(38, cv.width / cv.height, 0.1, 400);

    S = {
      R, canvas, count, renderer, scene, camera, W, H, M,
      geoms: [], materials: [], textures: [],
      active: false, frozenAt: 0, wakeUntil: 0, last: performance.now(),
      crates: new Map(), items: new Map(), plots: new Map(), cars: [], beams: [],
      parts: null, rings: [], shake: 0, fxTs: 0,
      camPos: new THREE.Vector3(), camLook: new THREE.Vector3(), camInit: false,
      ovPos: new THREE.Vector3(), ovLook: new THREE.Vector3(),
      tmpM: new THREE.Matrix4(), tmpQ: new THREE.Quaternion(), tmpV: new THREE.Vector3(), tmpS: new THREE.Vector3(),
      tmpE: new THREE.Euler(), tmpColor: new THREE.Color(), policy: null, policyAt: 0,
    };

    // --- lights
    scene.add(new THREE.HemisphereLight('#aebfff', '#141a38', 0.75));
    const sun = new THREE.DirectionalLight('#fff1dc', 2.7);
    sun.position.set(-M * 0.45, M * 1.1, M * 0.55);
    sun.castShadow = true;
    sun.shadow.mapSize.set(2048, 2048);
    const sc = sun.shadow.camera; const e = M * 0.72;
    sc.left = -e; sc.right = e; sc.top = e; sc.bottom = -e; sc.near = 0.5; sc.far = M * 3;
    sun.shadow.bias = -0.0004; sun.shadow.normalBias = 0.02; sun.shadow.radius = 4;
    scene.add(sun); scene.add(sun.target);
    const rim = new THREE.DirectionalLight('#59d5ff', 0.55);
    rim.position.set(M * 0.6, M * 0.4, -M * 0.8); scene.add(rim);

    // --- ground: outer apron + raised track slab with glowing trim
    const apron = mesh(new THREE.PlaneGeometry(M * 8, M * 8), std('#0b1230', { roughness: 1 }), false, true);
    apron.rotation.x = -Math.PI / 2; apron.position.y = -0.3; scene.add(apron);
    const grid = new THREE.GridHelper(M * 8, M * 8, '#1c2960', '#16204c');
    grid.position.y = -0.295; reg(grid); scene.add(grid);
    const slab = mesh(new THREE.BoxGeometry(W + 0.5, 0.3, H + 0.5), std(PAL.slab, { roughness: 0.9 }), false, true);
    slab.position.y = -0.15; scene.add(slab);
    const trimMat = new THREE.MeshBasicMaterial({ color: PAL.trim, transparent: true, opacity: 0.55 });
    for (const [sx, sz, px, pz] of [[W + 0.56, 0.05, 0, (H + 0.5) / 2], [W + 0.56, 0.05, 0, -(H + 0.5) / 2], [0.05, H + 0.56, (W + 0.5) / 2, 0], [0.05, H + 0.56, -(W + 0.5) / 2, 0]]) {
      const t = mesh(new THREE.BoxGeometry(sx, 0.04, sz), trimMat, false, false);
      t.position.set(px, -0.02, pz); scene.add(t);
    }

    const D = makeDecals();
    const plane = new THREE.PlaneGeometry(0.96, 0.96); plane.rotateX(-Math.PI / 2); S.geoms.push(plane);
    const FLOOR_Y = 0.05;
    function decal(mat, x, y, lift = 0.002) {
      const m = new THREE.Mesh(plane, mat); m.receiveShadow = true;
      m.position.set(wx(x), FLOOR_Y + lift, wz(y)); scene.add(m); return m;
    }

    // --- floor tiles: one InstancedMesh, per-instance color
    let nFloor = 0, nWall = 0;
    for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) (tr.grid[y][x].wall ? nWall++ : nFloor++);
    const floorGeo = new THREE.BoxGeometry(0.96, FLOOR_Y, 0.96); floorGeo.translate(0, FLOOR_Y / 2, 0);
    const floor = obj(new THREE.InstancedMesh(floorGeo, std('#ffffff', { roughness: 0.82 }), Math.max(1, nFloor)), false, true);
    // --- walls: one InstancedMesh of extruded blocks; top face lighter via vertex colors
    const WALL_H = 0.5;
    const wallGeo = new THREE.BoxGeometry(1, WALL_H, 1); wallGeo.translate(0, WALL_H / 2, 0);
    {
      const pos = wallGeo.attributes.position, nrm = wallGeo.attributes.normal, col = new Float32Array(pos.count * 3);
      const top = new THREE.Color(PAL.wallTop), side = new THREE.Color(PAL.wallSide), base = new THREE.Color(PAL.wallBase);
      for (let i = 0; i < pos.count; i++) {
        const c = nrm.getY(i) > 0.5 ? top : (pos.getY(i) < 0.01 ? base : side); // sides fade to dark at the foot (cheap AO)
        col[i * 3] = c.r; col[i * 3 + 1] = c.g; col[i * 3 + 2] = c.b;
      }
      wallGeo.setAttribute('color', new THREE.BufferAttribute(col, 3));
    }
    const walls = obj(new THREE.InstancedMesh(wallGeo, std('#ffffff', { vertexColors: true, roughness: 0.55 }), Math.max(1, nWall)), true, true);
    const col = new THREE.Color(), mt = new THREE.Matrix4();
    const road = [new THREE.Color(PAL.road0), new THREE.Color(PAL.road1)];
    let fi = 0, wi = 0;
    const isWall = (x, y) => x < 0 || y < 0 || x >= W || y >= H || tr.grid[y][x].wall;
    for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
      const t = tr.grid[y][x], cell = y * W + x;
      if (t.wall) {
        mt.makeTranslation(wx(x), 0, wz(y));
        walls.setMatrixAt(wi, mt); wi++;
        continue;
      }
      mt.makeTranslation(wx(x), 0, wz(y));
      col.copy(road[(x + y) % 2]);
      if (t.start) col.lerp(new THREE.Color(PAL.mint), 0.14);
      if (t.deposit) col.lerp(new THREE.Color(PAL.mint), 0.08);
      if (t.speed > 1 && !t.reserved) col.lerp(new THREE.Color(PAL.cyan), 0.1);
      floor.setMatrixAt(fi, mt); floor.setColorAt(fi, col); fi++;
      // decorations
      if (t.finish) { decal(D.finish, x, y); finishGantry(x, y, isWall); }
      else if (t.start) decal(D.start, x, y);
      if (t.sticky) decal(D.goo, x, y, 0.004);
      if (t.speed > 1 && !t.crate && !t.hurdle && !t.plot && !t.reserved) decal(D.boost, x, y, 0.004);
      if (t.deposit) {
        decal(D.deposit, x, y, 0.003);
        const ring = mesh(new THREE.TorusGeometry(0.3, 0.025, 8, 32), new THREE.MeshBasicMaterial({ color: PAL.mint, transparent: true, opacity: 0.8 }), false, false);
        ring.rotation.x = Math.PI / 2; ring.position.set(wx(x), FLOOR_Y + 0.05, wz(y)); scene.add(ring);
        (S.pads = S.pads || []).push(ring);
      } else if (t.reserved && !t.item && RESERVED[t.rbyte]) decal(D.reserved[t.rbyte], x, y, 0.003);
      if (t.crate) {
        const g = new THREE.Group();
        const box = mesh(new THREE.BoxGeometry(0.72, 0.62, 0.72), [0, 0, 0, 0, 0, 0].map(() => S.crateMat || (S.crateMat = crateMaterial())));
        box.position.y = FLOOR_Y + 0.31; g.add(box);
        g.position.set(wx(x), 0, wz(y)); g.rotation.y = ((x * 31 + y * 17) % 7 - 3) * 0.04;
        scene.add(g); S.crates.set(cell, g);
      }
      if (t.hurdle) {
        const g = new THREE.Group();
        const postM = S.hPost || (S.hPost = std(PAL.hurdle, { roughness: 0.4, metalness: 0.3 }));
        const barM = S.hBar || (S.hBar = std(PAL.hurdleBar, { roughness: 0.35, metalness: 0.25, emissive: new THREE.Color('#5a4410'), emissiveIntensity: 0.4 }));
        for (const s of [-1, 1]) { const p = mesh(new THREE.BoxGeometry(0.08, 0.46, 0.08), postM); p.position.set(s * 0.36, FLOOR_Y + 0.23, 0); g.add(p); }
        const bar = mesh(new THREE.BoxGeometry(0.82, 0.09, 0.07), barM); bar.position.set(0, FLOOR_Y + 0.4, 0); g.add(bar);
        const rail = mesh(new THREE.BoxGeometry(0.76, 0.05, 0.05), barM); rail.position.set(0, FLOOR_Y + 0.2, 0); g.add(rail);
        // the bar spans ACROSS the corridor: if the lane runs vertically (walls left+right), span x; else z
        const laneVertical = isWall(x - 1, y) && isWall(x + 1, y);
        const laneHorizontal = isWall(x, y - 1) && isWall(x, y + 1);
        if (laneHorizontal && !laneVertical) g.rotation.y = Math.PI / 2;
        g.position.set(wx(x), 0, wz(y)); scene.add(g);
      }
      if (t.item) {
        const g = new THREE.Group();
        const im = S.itemMat || (S.itemMat = std(PAL.item, { emissive: new THREE.Color('#ffb400'), emissiveIntensity: 0.45, roughness: 0.3, metalness: 0.2 }));
        const cube = mesh(new THREE.BoxGeometry(0.34, 0.34, 0.34), im); g.add(cube);
        const strap = mesh(new THREE.BoxGeometry(0.36, 0.36, 0.07), std('#7a5014', { roughness: 0.6 })); g.add(strap);
        const halo = mesh(new THREE.RingGeometry(0.26, 0.36, 32), new THREE.MeshBasicMaterial({ color: PAL.cyan, transparent: true, opacity: 0.45, side: THREE.DoubleSide, depthWrite: false }), false, false);
        halo.rotation.x = -Math.PI / 2; halo.position.y = -0.3;
        g.add(halo);
        g.position.set(wx(x), FLOOR_Y + 0.42, wz(y)); scene.add(g); S.items.set(cell, g);
      }
      if (t.plot) {
        const soil = decal(D.plot[0], x, y, 0.003);
        const crop = new THREE.Group();
        const stem = S.stemMat || (S.stemMat = std('#4ecb6a', { roughness: 0.6 }));
        const head = S.headMat || (S.headMat = std('#7ff0a0', { emissive: new THREE.Color('#2e9e4e'), emissiveIntensity: 0.4 }));
        for (const [sx, sz] of [[-0.18, -0.12], [0, 0.08], [0.18, -0.1], [-0.08, 0.2], [0.14, 0.2]]) {
          const st = mesh(new THREE.CylinderGeometry(0.02, 0.03, 0.3, 5), stem); st.position.set(sx, 0.15, sz); crop.add(st);
          const hd = mesh(new THREE.IcosahedronGeometry(0.07, 0), head); hd.position.set(sx, 0.32, sz); crop.add(hd);
        }
        crop.position.set(wx(x), FLOOR_Y, wz(y)); crop.visible = false; scene.add(crop);
        S.plots.set(cell, { soil, crop, D });
      }
    }
    floor.count = fi; walls.count = wi;
    floor.instanceMatrix.needsUpdate = true; if (floor.instanceColor) floor.instanceColor.needsUpdate = true;
    walls.instanceMatrix.needsUpdate = true;
    scene.add(floor, walls);
    S.decals = D;

    // --- cars
    const n = R.lr.numCars;
    for (let ci = 0; ci < n; ci++) S.cars.push(buildCar(R, ci));
    // --- fire beams (one per car)
    for (let ci = 0; ci < n; ci++) {
      const g = new THREE.Group();
      const beam = mesh(new THREE.BoxGeometry(1, 0.07, 0.07), new THREE.MeshBasicMaterial({ color: PAL.beam, transparent: true, blending: THREE.AdditiveBlending, depthWrite: false }), false, false);
      const core = mesh(new THREE.BoxGeometry(1, 0.025, 0.025), new THREE.MeshBasicMaterial({ color: '#fffbe8', transparent: true, depthWrite: false }), false, false);
      const flash = mesh(new THREE.SphereGeometry(0.1, 12, 8), new THREE.MeshBasicMaterial({ color: PAL.flash, transparent: true, blending: THREE.AdditiveBlending, depthWrite: false }), false, false);
      g.add(beam, core, flash); g.visible = false; scene.add(g);
      S.beams.push({ g, beam, core, flash });
    }
    // --- particles
    S.parts = {
      solid: makePool(new THREE.BoxGeometry(1, 1, 1), new THREE.MeshStandardMaterial({ roughness: 0.7 }), 520),
      glow: makePool(new THREE.BoxGeometry(1, 1, 1), new THREE.MeshBasicMaterial({ transparent: true, blending: THREE.AdditiveBlending, depthWrite: false }), 420),
      dust: makePool(new THREE.IcosahedronGeometry(0.5, 0), new THREE.MeshBasicMaterial({ transparent: true, opacity: 0.35, depthWrite: false }), 240),
    };
    for (let i = 0; i < 14; i++) {
      const r = mesh(new THREE.RingGeometry(0.8, 1, 40), new THREE.MeshBasicMaterial({ transparent: true, side: THREE.DoubleSide, depthWrite: false, blending: THREE.AdditiveBlending }), false, false);
      r.rotation.x = -Math.PI / 2; r.visible = false; scene.add(r);
      S.rings.push({ m: r, life: 0 });
    }

    fitOverhead();
    S.ro = new ResizeObserver(() => resize());
    S.ro.observe(canvas);
  }

  // checkered banner on two posts over the finish tile, spanning across the lane
  function finishGantry(x, y, isWall) {
    const g = new THREE.Group();
    const postM = S.gPost || (S.gPost = std('#c9d1e6', { roughness: 0.35, metalness: 0.6 }));
    for (const s of [-1, 1]) { const p = mesh(new THREE.CylinderGeometry(0.03, 0.03, 1.05, 8), postM); p.position.set(s * 0.46, 0.55, 0); g.add(p); }
    const tex = canvasTex(128, (c, n) => {
      const q = n / 8;
      for (let a = 0; a < 8; a++) for (let b = 0; b < 2; b++) { c.fillStyle = (a + b) % 2 ? '#e8ecf8' : '#11182f'; c.fillRect(a * q, b * n / 2, q, n / 2); }
    });
    tex.magFilter = THREE.NearestFilter;
    const bm = new THREE.MeshStandardMaterial({ map: tex, side: THREE.DoubleSide, roughness: 0.6, emissive: new THREE.Color('#ffffff'), emissiveMap: tex, emissiveIntensity: 0.25 });
    const banner = mesh(new THREE.PlaneGeometry(0.96, 0.2), bm); banner.position.set(0, 1.0, 0); g.add(banner);
    const laneHorizontal = isWall(x, y - 1) && isWall(x, y + 1);
    if (laneHorizontal) g.rotation.y = Math.PI / 2;
    g.position.set(wx(x), 0, wz(y)); S.scene.add(g);
  }

  function crateMaterial() {
    const tex = canvasTex(128, (g, s) => {
      g.fillStyle = PAL.crate; g.fillRect(0, 0, s, s);
      g.fillStyle = 'rgba(0,0,0,.12)'; for (let i = 0; i < 5; i++) g.fillRect(0, i * s / 5 + 2, s, 2);
      g.strokeStyle = PAL.crateDark; g.lineWidth = s * 0.09; g.strokeRect(s * 0.045, s * 0.045, s * 0.91, s * 0.91);
      g.lineWidth = s * 0.08; g.beginPath(); g.moveTo(s * .1, s * .1); g.lineTo(s * .9, s * .9); g.moveTo(s * .9, s * .1); g.lineTo(s * .1, s * .9); g.stroke();
      g.fillStyle = 'rgba(255,220,160,.22)'; g.fillRect(s * .05, s * .05, s * .9, s * .06);
    });
    return new THREE.MeshStandardMaterial({ map: tex, roughness: 0.85 });
  }

  function makePool(geo, mat, cap) {
    const im = new THREE.InstancedMesh(geo, mat, cap);
    im.instanceMatrix.setUsage(THREE.DynamicDrawUsage);
    im.setColorAt(0, new THREE.Color('#fff'));
    im.instanceColor.setUsage(THREE.DynamicDrawUsage);
    im.count = 0; im.frustumCulled = false;
    reg(im); S.scene.add(im);
    return { im, cap, list: [] };
  }

  function buildCar(R, ci) {
    const m = (R.meta && R.meta[ci]) || { color: '#c9d1e6' };
    const isPlayer = ci === 0 && !R.exhibition;
    const color = new THREE.Color(m.color);
    const root = new THREE.Group();          // world position + yaw
    const body = new THREE.Group();          // hop / wobble / pitch
    root.add(body);
    const mats = [];
    const M = (c, o) => { const x = std(c, o); mats.push(x); return x; };
    const paint = M(color, { roughness: 0.35, metalness: 0.25 });
    const paintLight = M(color.clone().offsetHSL(0, -0.05, 0.08), { roughness: 0.3, metalness: 0.2 });
    const dark = M('#0b1020', { roughness: 0.25, metalness: 0.5 });
    const tire = M('#14161f', { roughness: 0.9 });
    const white = M('#ffffff', { roughness: 0.3, emissive: new THREE.Color('#ffffff'), emissiveIntensity: 0.15 });
    const lamp = M('#fff6cf', { emissive: new THREE.Color('#ffe9a0'), emissiveIntensity: 1.4 });
    const tail = M('#ff4d5e', { emissive: new THREE.Color('#ff2d44'), emissiveIntensity: 0.9 });
    const chassis = mesh(new THREE.BoxGeometry(0.66, 0.16, 0.46), paint); chassis.position.y = 0.16; body.add(chassis);
    const nose = mesh(new THREE.BoxGeometry(0.16, 0.1, 0.4), paint); nose.position.set(0.36, 0.13, 0); body.add(nose);
    const cabin = mesh(new THREE.BoxGeometry(0.34, 0.15, 0.38), paintLight); cabin.position.set(-0.04, 0.315, 0); body.add(cabin);
    const glass = mesh(new THREE.BoxGeometry(0.02, 0.11, 0.34), dark); glass.position.set(0.135, 0.315, 0); body.add(glass);
    // googly eyes on the windshield — the 2D cars' signature
    const eyes = [];
    for (const s of [-1, 1]) {
      const eye = mesh(new THREE.SphereGeometry(0.068, 14, 10), white, false, false); eye.position.set(0.15, 0.33, s * 0.09); body.add(eye);
      const pupil = mesh(new THREE.SphereGeometry(0.034, 10, 8), dark, false, false); pupil.position.set(0.205, 0.33, s * 0.09); body.add(pupil);
      eyes.push(pupil);
    }
    for (const s of [-1, 1]) {
      const hl = mesh(new THREE.BoxGeometry(0.02, 0.04, 0.08), lamp, false, false); hl.position.set(0.445, 0.14, s * 0.13); body.add(hl);
      const tl = mesh(new THREE.BoxGeometry(0.02, 0.04, 0.1), tail, false, false); tl.position.set(-0.335, 0.18, s * 0.14); body.add(tl);
    }
    const spoiler = mesh(new THREE.BoxGeometry(0.08, 0.025, 0.46), paintLight); spoiler.position.set(-0.31, 0.32, 0); body.add(spoiler);
    for (const s of [-1, 1]) { const st = mesh(new THREE.BoxGeometry(0.03, 0.08, 0.03), dark); st.position.set(-0.31, 0.27, s * 0.16); body.add(st); }
    const wheels = [];
    const wGeo = new THREE.CylinderGeometry(0.1, 0.1, 0.08, 14); wGeo.rotateX(Math.PI / 2);
    for (const [px, pz] of [[0.22, 0.24], [0.22, -0.24], [-0.2, 0.24], [-0.2, -0.24]]) {
      const w = mesh(wGeo, tire); w.position.set(px, 0.1, pz); body.add(w); wheels.push(w);
    }
    // ground marker ring in the car color (player: brighter + pulsing)
    const ringMat = new THREE.MeshBasicMaterial({ color, transparent: true, opacity: isPlayer ? 0.7 : 0.35, depthWrite: false, blending: THREE.AdditiveBlending });
    mats.push(ringMat);
    const ring = mesh(new THREE.RingGeometry(0.36, 0.44, 36), ringMat, false, false);
    ring.rotation.x = -Math.PI / 2; ring.position.y = 0.06; root.add(ring);
    // blob shadow stays on the ground during a jump (the sun shadow also does)
    const blobMat = new THREE.MeshBasicMaterial({ color: '#000', transparent: true, opacity: 0.35, depthWrite: false });
    mats.push(blobMat);
    const blob = mesh(new THREE.CircleGeometry(0.34, 24), blobMat, false, false);
    blob.rotation.x = -Math.PI / 2; blob.position.y = 0.056; root.add(blob);
    // player marker: floating chevron
    let marker = null;
    if (isPlayer) {
      const mm = new THREE.MeshBasicMaterial({ color: '#ffffff' }); mats.push(mm);
      marker = mesh(new THREE.ConeGeometry(0.1, 0.18, 4), mm, false, false);
      marker.rotation.x = Math.PI; marker.position.y = 0.85; root.add(marker);
    }
    // carried-item marker + finished flag
    const carry = mesh(new THREE.BoxGeometry(0.2, 0.2, 0.2), S.itemMat || (S.itemMat = std(PAL.item, { emissive: new THREE.Color('#ffb400'), emissiveIntensity: 0.45 })), true, false);
    carry.position.y = 0.62; carry.visible = false; body.add(carry);
    const flag = new THREE.Group();
    const pole = mesh(new THREE.CylinderGeometry(0.012, 0.012, 0.42, 5), dark, false, false); pole.position.y = 0.21; flag.add(pole);
    const cloth = mesh(new THREE.PlaneGeometry(0.22, 0.15), new THREE.MeshBasicMaterial({ map: S.decals.finish.map, side: THREE.DoubleSide }), false, false);
    mats.push(cloth.material);
    cloth.position.set(0.11, 0.35, 0); flag.add(cloth);
    flag.position.set(-0.18, 0.24, 0); flag.visible = false; body.add(flag);
    for (const x of mats) if (!S.materials.includes(x)) S.materials.push(x);
    root.scale.setScalar(CAR_SCALE);
    S.scene.add(root);
    root.traverse((o) => { if (o.isMesh) o.userData.baseOpacity = o.material.opacity; });
    return { root, body, wheels, ring, blob, marker, carry, flag, mats, isPlayer, color, yaw: YAW[1], roll: 0, dist: 0, lastX: null, lastZ: null };
  }

  // ---------------------------------------------------------------- per-frame
  function frame(R) {
    if (!S || !S.active || S.R !== R) return false;
    if (!S.canvas.isConnected) { teardown(); return false; }
    const now = performance.now();
    const dt = Math.min(0.1, Math.max(0, (now - S.last) / 1000)); S.last = now;
    // after the race ends and FX settle, stop re-rendering (the last frame stays on screen)
    if (S.lastOverlay !== !!R.overlay) { S.lastOverlay = !!R.overlay; wake(); }
    if (S.frozenAt && now > S.frozenAt && now > S.wakeUntil && !hasLiveFx()) return true;
    try {
      updateWorld(R, now);
      updateCars(R, now, dt);
      consumeFx(R);
      updateFx(dt);
      updatePolicy(R, now);
      updateCamera(R, dt);
      updateCountdown(R);
      S.renderer.render(S.scene, S.camera);
    } catch (e) {
      fallback('render error', e);
      return false;
    }
    return true;
  }

  function hasLiveFx() {
    const p = S.parts;
    return p.solid.list.length || p.glow.list.length || p.dust.list.length || S.rings.some((r) => r.life > 0) || S.shake > 0.01;
  }

  function updateWorld(R, now) {
    for (const [cell, g] of S.crates) g.visible = R.crateAlive.has(cell);
    const tsec = now / 1000;
    for (const [cell, g] of S.items) {
      g.visible = !R.itemAlive || R.itemAlive.has(cell);
      if (g.visible) {
        g.children[0].rotation.y = g.children[1].rotation.y = tsec * 1.4 + cell;
        g.children[0].position.y = g.children[1].position.y = Math.sin(tsec * 3.3 + cell) * 0.05;
      }
    }
    if (S.plots.size) {
      const at = Math.max(0, Math.floor(R.t));
      const pds = typeof window.plotDisplayState === 'function' ? window.plotDisplayState
        : (e, a, rt) => (!e ? 0 : (e.st === 1 && a >= e.tendTick + rt) ? 2 : e.st);
      for (const [cell, p] of S.plots) {
        const st = pds(R.plotState.get(cell), at, R.ripenTicks);
        p.soil.material = p.D.plot[st] || p.D.plot[0];
        p.crop.visible = st === 2;
        if (st === 2) p.crop.rotation.z = Math.sin(tsec * 2 + cell) * 0.06;
      }
    }
    if (S.pads) for (const r of S.pads) { const k = 1 + Math.sin(tsec * 3) * 0.08; r.scale.set(k, k, k); }
    if (S.decals.boost) S.decals.boost.emissiveIntensity = 0.75 + Math.sin(tsec * 6) * 0.25;
  }

  function lerpAngle(a, b, t) {
    let d = b - a; while (d > Math.PI) d -= 2 * Math.PI; while (d < -Math.PI) d += 2 * Math.PI;
    return a + d * t;
  }

  // Same tick-interpolation as drawRace(): tick i, fraction frac, eased tween,
  // wall-bonk nudge along heading, sin-arc hop for JUMP (action 8).
  function carPose(R, ci) {
    const T = R.lr.ticks;
    const i = Math.max(0, Math.min(Math.floor(R.t), T - 1));
    const frac = R.t < 0 ? 0 : Math.min(1, R.t - i);
    const a = R.snapshots[Math.max(0, R.t < 0 ? 0 : i)];
    const nb = R.snapshots[Math.max(0, Math.min(R.t < 0 ? 0 : i + 1, T))];
    const c0 = a[ci], c1 = nb[ci];
    const ease = frac < 0.5 ? 2 * frac * frac : 1 - Math.pow(-2 * frac + 2, 2) / 2;
    let px = c0.x + (c1.x - c0.x) * ease, py = c0.y + (c1.y - c0.y) * ease;
    if (c1.hitWall && c0.x === c1.x && c0.y === c1.y) {
      const d = DIRS[c1.heading] || [0, 0];
      const sh = Math.sin(frac * Math.PI) * 0.22;
      px += d[0] * sh; py += d[1] * sh;
    }
    const jumping = c1.lastAction === 8 && (c0.x !== c1.x || c0.y !== c1.y);
    const hop = jumping ? Math.sin(Math.min(1, Math.max(0, frac)) * Math.PI) : 0;
    return { c0, c1, frac, ease, px, py, hop, jumping, moving: c0.x !== c1.x || c0.y !== c1.y };
  }

  function updateCars(R, now, dt) {
    const tsec = now / 1000;
    for (let ci = 0; ci < S.cars.length; ci++) {
      const car = S.cars[ci];
      const P = carPose(R, ci), { c0, c1, frac } = P;
      const x = wx(P.px), z = wz(P.py);
      car.root.position.set(x, 0, z);
      // heading: turn toward c1.heading over the first ~40% of the tween (2D snaps)
      const from = YAW[c0.heading] ?? YAW[1], to = YAW[c1.heading] ?? from;
      const tt = Math.min(1, frac / 0.4), te = tt * tt * (3 - 2 * tt);
      const yaw = R.t < 0 ? YAW[c0.heading] ?? YAW[1] : lerpAngle(from, to, te);
      car.root.rotation.y = yaw;
      // hop arc + nose pitch
      car.body.position.y = P.hop * 0.85;
      const sc = 1 + P.hop * 0.18; car.body.scale.set(sc, sc, sc);
      car.body.rotation.z = P.jumping ? Math.cos(frac * Math.PI) * 0.35 : 0;
      car.body.rotation.x = c1.stuck ? Math.sin(R.t * 9) * 0.2 : 0;
      const bs = 1 - P.hop * 0.4; car.blob.scale.set(bs, bs, bs);
      car.blob.material.opacity = 0.35 * (1 - P.hop * 0.5);
      // wheels roll with distance travelled (cosmetic)
      if (car.lastX !== null) car.dist += Math.hypot(x - car.lastX, z - car.lastZ);
      car.lastX = x; car.lastZ = z;
      for (const w of car.wheels) w.rotation.z = -car.dist / 0.1;
      // finished cars ghost out like the 2D alpha .45
      const ghost = c0.finished && c1.finished;
      if (ghost !== car.ghost) {
        car.ghost = ghost;
        car.root.traverse((o) => {
          if (!o.isMesh) return;
          const base = o.userData.baseOpacity ?? 1;
          o.material.transparent = ghost || base < 1 || o.material.blending === THREE.AdditiveBlending;
          o.material.opacity = ghost ? base * 0.45 : base;
          o.material.needsUpdate = true;
        });
      }
      car.flag.visible = !!c0.finished;
      car.carry.visible = !!(R.carrying && R.carrying[ci]);
      if (car.carry.visible) car.carry.rotation.y = tsec * 2;
      if (car.marker) { car.marker.position.y = 0.85 + P.hop * 0.85 + Math.sin(tsec * 4) * 0.05; car.marker.rotation.y = tsec * 2; }
      if (car.isPlayer && !ghost) car.ring.material.opacity = 0.55 + Math.sin(tsec * 4) * 0.2;
      const live = R.t > 0 && !ghost;
      // dust + boost streaks (view-only emitters, like drawRace's dust)
      if (P.moving && live && dt > 0) {
        const fwd = DIRS[c1.heading] || [1, 0];
        if (Math.random() < 0.35) emit('dust', x - fwd[0] * 0.35, 0.08, z - fwd[1] * 0.35, (Math.random() - 0.5) * 0.4, 0.3 + Math.random() * 0.3, (Math.random() - 0.5) * 0.4, '#c8cde6', 0.06 + Math.random() * 0.05, 0.5);
        if (c1.speedTile > 1 && Math.random() < 0.8) emit('glow', x - fwd[0] * 0.38 + (Math.random() - 0.5) * 0.2, 0.18 + Math.random() * 0.1, z - fwd[1] * 0.38 + (Math.random() - 0.5) * 0.2, -fwd[0] * 1.5, 0.1, -fwd[1] * 1.5, PAL.cyan, 0.05, 0.4, 0);
      }
      if (c1.stuck && live && Math.random() < 0.12) emit('glow', x, 0.5, z, (Math.random() - 0.5) * 0.6, 0.8, (Math.random() - 0.5) * 0.6, PAL.violet, 0.05, 0.6, 0);
      // strafe-fire beam: anchored at c0's cell along fireHeading, first half of the tween
      const bm = S.beams[ci];
      if (c1.fireHeading != null && frac < 0.5 && R.t > 0) {
        const fd = DIRS[c1.fireHeading], fade = 1 - frac * 2;
        const x0 = wx(c0.x), z0 = wz(c0.y);
        // clip the (cosmetic) beam at the first wall/hurdle so it never pokes through blocks
        let reach = 2.4;
        for (let k = 1; k <= 3; k++) {
          const tx = c0.x + fd[0] * k, ty = c0.y + fd[1] * k;
          const t = tx >= 0 && ty >= 0 && tx < S.W && ty < S.H ? R.track.grid[ty][tx] : null;
          if (!t || t.wall || t.hurdle) { reach = Math.min(reach, k - 0.5); break; }
        }
        const L = Math.max(0.15, reach - 0.3);
        bm.g.visible = true;
        bm.g.position.set(x0 + fd[0] * (0.3 + L / 2), 0.26, z0 + fd[1] * (0.3 + L / 2));
        bm.g.rotation.y = YAW[c1.fireHeading];
        bm.beam.scale.x = bm.core.scale.x = L * (0.5 + 0.5 * Math.min(1, frac * 6));
        bm.beam.material.opacity = 0.85 * fade; bm.core.material.opacity = fade;
        bm.flash.position.set(-L / 2, 0, 0);
        const fs = 1 + frac * 1.2; bm.flash.scale.set(fs, fs, fs); bm.flash.material.opacity = fade;
      } else bm.g.visible = false;
    }
  }

  // ---------------------------------------------------------------- particles
  function emit(pool, x, y, z, vx, vy, vz, color, size, life, grav = 1) {
    const P = S.parts[pool]; if (P.list.length >= P.cap) return;
    P.list.push({ x, y, z, vx, vy, vz, c: new THREE.Color(color), size, life, max: life, grav, rx: Math.random() * 6, ry: Math.random() * 6, vr: (Math.random() - 0.5) * 12, flat: false });
  }
  function ringFx(x, z, color, grow, life, lw) {
    const r = S.rings.find((q) => q.life <= 0) || S.rings[0];
    r.life = r.max = life; r.grow = grow; r.size = 0.12;
    r.m.material.color.set(color); r.m.visible = true;
    r.m.position.set(x, 0.09, z);
    r.lw = lw;
  }

  // Consume the 2D FX pools (R.fx / R.confetti are the 2D particle buffers the
  // spawn* helpers push to in canvas pixels; drawRace drains them in 2D mode —
  // here the 3D view drains them instead and re-emits each burst in world space).
  function consumeFx(R) {
    const cv = $('raceCanvas'); const ts = cv ? +cv.dataset.ts || 32 : 32;
    if (R.fx && R.fx.length) {
      for (const p of R.fx) {
        const x = p.x / ts - S.W / 2, z = p.y / ts - S.H / 2;
        const a = Math.random() * Math.PI * 2;
        const hs = Math.hypot(p.vx || 0, p.vy || 0) / ts * 40;
        const vx = Math.cos(a) * hs, vz = Math.sin(a) * hs;
        const up = Math.max(0.6, -(p.vy || 0) / ts * 60);
        switch (p.kind) {
          case 'spark': emit('glow', x, 0.3, z, vx * 1.4, up + 1.5, vz * 1.4, '#eaf6ff', 0.045, 0.6, 1); break;
          case 'splinter': emit('solid', x, 0.35, z, vx, up + 1.8, vz, p.c, Math.max(0.05, (p.size || 3) / ts * 1.6), 0.9, 1); break;
          case 'flame': emit('glow', x, 0.3, z, vx * 0.3, 0.8, vz * 0.3, p.hot ? PAL.cyan : PAL.amber, 0.07, 0.5, -0.2); break;
          case 'ring':
            ringFx(x, z, p.c || '#fff', (p.grow || 2) / ts * 26, 0.5, p.lw);
            if (p.c === '#ffffff') S.shake = Math.min(0.25, S.shake + 0.16); // ram impact
            break;
          default: emit('dust', x, 0.15, z, vx * 0.5, up * 0.4 + 0.3, vz * 0.5, '#c8cde6', 0.12 + Math.random() * 0.1, 0.8, -0.1);
        }
      }
      R.fx.length = 0;
    }
    if (R.confetti && R.confetti.length) {
      const colors = R.confetti.map((p) => p.c);
      R.confetti.length = 0;
      const target = S.cars[0] ? S.cars[0].root.position : new THREE.Vector3();
      for (let k = 0; k < colors.length; k++) {
        const a = Math.random() * Math.PI * 2, r = Math.random() * 2.2;
        const P = S.parts.solid; if (P.list.length >= P.cap) break;
        P.list.push({ x: target.x + Math.cos(a) * r, y: 2.2 + Math.random() * 2.5, z: target.z + Math.sin(a) * r,
          vx: (Math.random() - 0.5) * 1.2, vy: 1.5 + Math.random() * 2, vz: (Math.random() - 0.5) * 1.2,
          c: new THREE.Color(colors[k]), size: 0.09, life: 2.6, max: 2.6, grav: 0.18, rx: Math.random() * 6, ry: Math.random() * 6, vr: (Math.random() - 0.5) * 10, flat: true });
      }
    }
  }

  function updateFx(dt) {
    const G = 9;
    for (const key of ['solid', 'glow', 'dust']) {
      const P = S.parts[key], im = P.im;
      let n = 0;
      const keep = [];
      for (const p of P.list) {
        p.life -= dt; if (p.life <= 0) continue;
        p.vy -= G * p.grav * dt;
        const drag = key === 'dust' ? 0.9 : (p.flat ? 0.7 : 0.98);
        p.vx *= Math.pow(drag, dt * 10); p.vz *= Math.pow(drag, dt * 10);
        if (p.flat) p.vy = Math.max(p.vy, -0.9);
        p.x += p.vx * dt; p.y += p.vy * dt; p.z += p.vz * dt;
        if (p.y < 0.07 && !p.flat) { p.y = 0.07; p.vy *= -0.3; p.vx *= 0.6; p.vz *= 0.6; }
        if (p.y < 0.06) p.y = 0.06;
        p.rx += p.vr * dt; p.ry += p.vr * 0.7 * dt;
        const k = p.life / p.max;
        let s = p.size;
        if (key === 'dust') s *= 1 + (1 - k) * 1.6; else if (key === 'glow') s *= 0.4 + k;
        S.tmpE.set(p.rx, p.ry, 0);
        S.tmpQ.setFromEuler(S.tmpE);
        if (p.flat) S.tmpS.set(s, s * 0.12, s * 1.6); else if (key === 'solid') S.tmpS.set(s * 2, s * 0.6, s); else S.tmpS.set(s, s, s);
        if (key === 'solid' && k < 0.25) S.tmpS.multiplyScalar(k / 0.25);
        S.tmpM.compose(S.tmpV.set(p.x, p.y, p.z), S.tmpQ, S.tmpS);
        im.setMatrixAt(n, S.tmpM);
        im.setColorAt(n, key === 'glow' ? S.tmpColor.copy(p.c).multiplyScalar(Math.min(1, k * 1.6)) : p.c);
        n++; keep.push(p);
      }
      P.list = keep; im.count = n;
      im.instanceMatrix.needsUpdate = true; if (im.instanceColor) im.instanceColor.needsUpdate = true;
    }
    for (const r of S.rings) {
      if (r.life <= 0) { r.m.visible = false; continue; }
      r.life -= dt; r.size += r.grow * dt;
      const k = Math.max(0, r.life / r.max);
      r.m.scale.set(r.size, r.size, r.size);
      r.m.material.opacity = k;
    }
  }

  // ---------------------------------------------------------------- 🧠 overlay
  function updatePolicy(R, now) {
    const on = !!R.overlay && typeof window.drawPolicyOverlay === 'function';
    if (!on) { if (S.policy) S.policy.mesh.visible = false; return; }
    if (!S.policy) {
      const ts = 48, c = document.createElement('canvas'); c.width = S.W * ts; c.height = S.H * ts;
      const tex = new THREE.CanvasTexture(c); tex.colorSpace = THREE.SRGBColorSpace; S.textures.push(tex);
      const mat = new THREE.MeshBasicMaterial({ map: tex, transparent: true, depthWrite: false }); S.materials.push(mat);
      const geo = new THREE.PlaneGeometry(S.W, S.H); geo.rotateX(-Math.PI / 2); S.geoms.push(geo);
      const m = new THREE.Mesh(geo, mat); m.position.y = 0.075; m.renderOrder = 5; S.scene.add(m);
      S.policy = { c, ts, tex, mesh: m };
    }
    S.policy.mesh.visible = true;
    if (now - S.policyAt > (R.overlayPulse ? 60 : 500)) {
      S.policyAt = now;
      const g = S.policy.c.getContext('2d');
      g.clearRect(0, 0, S.policy.c.width, S.policy.c.height);
      try { window.drawPolicyOverlay(g, S.policy.ts); } catch (e) { /* overlay is best-effort */ }
      S.policy.tex.needsUpdate = true;
    }
  }

  // ---------------------------------------------------------------- camera
  function fitOverhead() {
    const cam = S.camera, W = S.W, H = S.H;
    const elev = 60 * Math.PI / 180;
    const dir = new THREE.Vector3(0, Math.sin(elev), Math.cos(elev));
    const corners = [];
    for (const x of [-W / 2 - 0.25, W / 2 + 0.25]) for (const z of [-H / 2 - 0.25, H / 2 + 0.25]) for (const y of [0, 0.7]) corners.push(new THREE.Vector3(x, y, z));
    const target = new THREE.Vector3(0, 0, 0), v = new THREE.Vector3();
    let d = 10;
    for (let pass = 0; pass < 4; pass++) {
      let lo = 1, hi = 300;
      for (let it = 0; it < 40; it++) {
        const mid = (lo + hi) / 2;
        cam.position.copy(target).addScaledVector(dir, mid); cam.lookAt(target); cam.updateMatrixWorld();
        let ok = true;
        for (const c of corners) { v.copy(c).project(cam); if (Math.abs(v.x) > 0.95 || Math.abs(v.y) > 0.93) { ok = false; break; } }
        if (ok) hi = mid; else lo = mid;
      }
      d = hi;
      cam.position.copy(target).addScaledVector(dir, d); cam.lookAt(target); cam.updateMatrixWorld();
      let mn = 9, mx = -9;
      for (const c of corners) { v.copy(c).project(cam); mn = Math.min(mn, v.y); mx = Math.max(mx, v.y); }
      target.z -= ((mn + mx) / 2) * H * 0.5;
    }
    S.ovLook.copy(target);
    S.ovPos.copy(target).addScaledVector(dir, d);
    if (!S.camInit) { S.camPos.copy(S.ovPos); S.camLook.copy(S.ovLook); S.camInit = true; }
  }

  function updateCamera(R, dt) {
    let pos = S.ovPos, look = S.ovLook;
    const car = S.cars[0];
    if (chase && car) {
      const yaw = car.root.rotation.y;
      const fx = Math.cos(yaw), fz = -Math.sin(yaw);
      const p = car.root.position;
      pos = S.tmpV.set(p.x - fx * 2.4, 2.1 + car.body.position.y * 0.3, p.z - fz * 2.4);
      look = new THREE.Vector3(p.x + fx * 1.4, 0.2, p.z + fz * 1.4);
    }
    const k = 1 - Math.exp(-dt * (chase ? 4 : 3));
    S.camPos.lerp(pos, dt ? k : 1); S.camLook.lerp(look, dt ? k : 1);
    S.camera.position.copy(S.camPos);
    if (S.shake > 0.005) {
      S.camera.position.x += (Math.random() - 0.5) * S.shake;
      S.camera.position.y += (Math.random() - 0.5) * S.shake;
      S.shake *= Math.pow(0.02, dt);
    } else S.shake = 0;
    S.camera.lookAt(S.camLook);
  }

  function updateCountdown(R) {
    const el = S.count;
    if (R.t < 0) {
      el.style.display = ''; el.className = 'r3dCount veil';
      el.innerHTML = `<span style="color:#ffc94d">${Math.ceil(-R.t)}</span>`;
      el.style.opacity = 1;
    } else if (R.t < 0.6 && R.playing) {
      el.style.display = ''; el.className = 'r3dCount';
      el.innerHTML = '<span style="color:#4ef0b2">GO!</span>';
      el.style.opacity = String(1 - R.t / 0.6);
    } else el.style.display = 'none';
  }

  function resize() {
    if (!S) return;
    const c = S.canvas, w = c.clientWidth, h = c.clientHeight;
    if (!w || !h) return;
    S.renderer.setPixelRatio(Math.min(2, window.devicePixelRatio || 1));
    S.renderer.setSize(w, h, false);
    S.camera.aspect = w / h; S.camera.updateProjectionMatrix();
    wake(1200);
    const wasInit = S.camInit;
    fitOverhead();
    if (wasInit && !chase) { S.camPos.copy(S.ovPos); S.camLook.copy(S.ovLook); }
    if (S.active && S.R) {
      // re-render once so a resize after the race froze doesn't leave a stretched frame
      S.camera.position.copy(S.camPos); S.camera.lookAt(S.camLook);
      try { S.renderer.render(S.scene, S.camera); } catch (e) {}
    }
  }

  // ---------------------------------------------------------------- lifecycle
  // after raceEnd, any view interaction (chase toggle, 🧠 overlay, resize) renders for a bit again
  function wake(ms = 2500) { if (S) S.wakeUntil = performance.now() + ms; }

  function raceEnd(R) {
    if (S && S.R === R) S.frozenAt = performance.now() + 4000; // let confetti & FX play out
  }

  function teardownScene() {
    if (!S) return;
    const s = S; S = null;
    try { s.ro && s.ro.disconnect(); } catch (e) {}
    try {
      s.scene.traverse((o) => {
        if (o.geometry && !s.geoms.includes(o.geometry)) s.geoms.push(o.geometry);
        const ms = Array.isArray(o.material) ? o.material : o.material ? [o.material] : [];
        for (const m of ms) if (!s.materials.includes(m)) s.materials.push(m);
      });
      for (const g of s.geoms) g.dispose();
      for (const m of s.materials) { if (m.map && !s.textures.includes(m.map)) m.map.dispose(); m.dispose(); }
      for (const t of s.textures) t.dispose();
      s.renderer.renderLists.dispose();
      s.renderer.dispose();
      s.renderer.forceContextLoss();
    } catch (e) { console.warn('[render3d] dispose error', e); }
    s.canvas.remove(); s.count.remove();
  }
  function teardown() { teardownScene(); mountedR = null; }

  window.addEventListener('pagehide', teardown);

  window.Render3D = {
    version: THREE_VER, cdn: CDN_URL, vendor: VENDOR_URL,
    mount, frame, raceEnd, dispose: teardown,
    get active() { return !!(S && S.active); },
    get chase() { return chase; },
    setChase(v) { chase = !!v; store.set(LS_CHASE, chase ? '1' : '0'); syncUI(); },
    get threeLoaded() { return !!THREE; },
    _debug() { return S; },   // test/inspection hook (read-only use)
  };
})();
