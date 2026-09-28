'use strict';
/* Demo-only controls. These do NOT exist in the on-chain build — they let you
   feel the whole loop (hunger arc, training curve, tier ladder) in minutes
   instead of waiting on real time and real training sessions. */
(function () {
  const D = RPC._demo;
  const byId = (id) => document.getElementById(id);

  async function after(msg) {
    await refreshPet();
    await refreshBrain();
    renderAll();
    if (msg) toast(msg);
  }

  // The built demo/index.html appends #demoBar at </body>, AFTER this script
  // tag, so the buttons don't exist yet at execute time — wire on DOM ready.
  function wire() {

  if (byId('dYield')) byId('dYield').onclick = async () => {
    // Treasury.harvestYield stand-in: the real pot fills from the Transmuter
    // sink's yield (not live yet); here 5 practice USDC lands in `unassigned`.
    DEMO_EXT.harvestYield(5);
    toast('💵 +5 USDC of Treasury yield harvested into the Monday pot.');
    if (window.CAMPAIGN && document.getElementById('tab-worlds').style.display !== 'none') CAMPAIGN.render();
  };
  byId('dWarp').onclick = async () => {
    D.warp(30 * 60);
    await after('⏩ 30 minutes pass… check the mood.');
  };

  byId('dTrain40').onclick = async () => {
    const btn = byId('dTrain40');
    btn.disabled = true;
    btn.textContent = '🧠 training…';
    // pick the highest unlocked tier so the button stays useful up the ladder
    let tier = 0;
    const prog = (typeof PROG !== 'undefined' && PROG) ? PROG.trophies : [0,0,0,0,0,0,0,0];
    for (let i = 1; i < 5; i++) if (prog[i - 1] > 0) tier = i;
    setTimeout(async () => {
      try {
        D.trainMany(tier, 40);
      } catch (e) {
        btn.disabled = false;
        btn.textContent = '🧠 Train ×40 (instant)';
        toast('⚠️ train failed: ' + e.message);
        return;
      }
      btn.disabled = false;
      btn.textContent = '🧠 Train ×40 (instant)';
      await after(`🧠 40 practice runs on ${TIER_META[tier].name}.`);
    }, 30);
  };

  byId('dGrant').onclick = async () => { D.grant(500); await after('🪙 +500 Bytes'); };

  byId('dReset').onclick = () => {
    if (confirm('Wipe the demo save and start from a fresh egg?')) {
      // also clear the tutorial so a fresh egg re-runs the story/tour (stranger test)
      try { localStorage.removeItem('pgp-tut'); } catch (e) {}
      D.reset();
    }
  };

  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', wire);
  } else {
    wire();
  }
})();
