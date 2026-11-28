// StakeKit keeper: harvests every StakeKit splitter that has fees waiting (claims them from Pons, Ripples or FOBO, splits,
// streams the stakers' share, pays the creator) and collects each vault's builder share. Both calls are permissionless:
// anyone can run this, and a keeper only pays gas. Needs Node 18+ and Foundry's `cast` (it signs with cast).
//
//   STAKEKIT_KEYSTORE=~/keeper.keystore STAKEKIT_PASSWORD_FILE=~/keeper.pass node keeper/keeper.mjs
//   (an encrypted Foundry keystore and its password file: cast signs with them, so the key never sits on a command line)
//
// Env: STAKEKIT_RPC (default Robinhood Chain), STAKEKIT_STATE (last-run times), STAKEKIT_LOG, HARVEST_EVERY_H (6),
// BUILDER_EVERY_H (24), DRY=1 (read and log, send nothing). Every run is one pass; schedule it (cron every 30 min).
// FLYWHEEL=<splitter>:<router>[,…] adds $JAZZ's flywheel (JazzRevenueRouter config A): a StakeSplitterV2 deployed
// directly (not through a factory, so not discovered above) whose 20% goes to the router. Each pass harvests the splitter
// when fees wait for it, then calls the router's harvest() when it holds new funds, or holds USDG for the auction while
// FeeFlow runs a live epoch it hasn't released a tranche into yet (so held USDG goes out after an auction restarts even
// with no new fees). The router's sync() is a no-op on purpose: the splitter's harvest never depends on the router.
import {execFileSync} from 'node:child_process';
import {readFileSync, writeFileSync, appendFileSync, existsSync} from 'node:fs';
import {homedir} from 'node:os';

const RPC = process.env.STAKEKIT_RPC || 'https://rpc.mainnet.chain.robinhood.com';
const FACTORIES = [['v1', '0xEC877E26bc5c69A1045A247b8aD9DD127cb090f5'], ['v2', '0xd703c119466f217baba49812a7b042044a12f548'], ['v3', '0xF13723d3Bd3455a8A0Bc240f23295564f858bA86']];
// V3 vaults pay their builder share to this router, which splits it (70 New Jazz City / 20 bringer / 10 QHooks held).
const ROUTER = '0xa9eb5e076910915adf8f4121ebaa7c8ee0ba0298';
const STATE = process.env.STAKEKIT_STATE || `${homedir()}/.stakekit-keeper.json`;
const LOG = process.env.STAKEKIT_LOG || `${homedir()}/.stakekit-keeper.log`;
const HARVEST_MS = Number(process.env.HARVEST_EVERY_H || 6) * 3600e3, BUILDER_MS = Number(process.env.BUILDER_EVERY_H || 24) * 3600e3;
const DRY = process.env.DRY === '1';
const FOBO_HOOK = '0x0af57f62982d03066ef917acad87f771c06528ec';
const log = m => { const line = `${new Date().toISOString()} ${m}`; console.log(line); appendFileSync(LOG, line + '\n'); };

let id = 0;
async function eth(method, params) {
  const r = await (await fetch(RPC, {method: 'POST', headers: {'content-type': 'application/json', 'user-agent': 'stakekit-keeper'}, body: JSON.stringify({jsonrpc: '2.0', id: ++id, method, params}), signal: AbortSignal.timeout(20_000)})).json();
  if (r.error) throw Error(`${method}: ${r.error.message}`);
  return r.result;
}
const call = (to, data) => eth('eth_call', [{to, data}, 'latest']);
const words = h => (h || '0x').slice(2).match(/.{64}/g)?.map(w => BigInt('0x' + w)) || [];
const addr = w => '0x' + w.toString(16).padStart(40, '0').slice(-40);
const pad = n => BigInt(n).toString(16).padStart(64, '0'), padA = a => a.toLowerCase().slice(2).padStart(64, '0');
const keccak = hex => execFileSync('cast', ['keccak', hex], {encoding: 'utf8'}).trim();

async function splitters() {
  const out = [];
  for (const [ver, f] of FACTORIES) {
    const n = Number(words(await call(f, '0x699cbd85'))[0] ?? 0n); // splitterCount()
    for (let i = 0; i < n; i++) out.push({ver, splitter: addr(words(await call(f, '0x48807bbb' + pad(i)))[0])}); // splitters(i)
  }
  return out;
}

// Anything waiting: fees already at the splitter, at Pons's escrow or a Ripples hook (pending()), or a FOBO pool's balance.
async function waiting(s) {
  const p = words(await call(s.splitter, '0xe20ccec3')); // pending()
  let total = p.reduce((a, b) => a + b, 0n);
  if (s.ver !== 'v1' && Number(words(await call(s.splitter, '0x03eadcfc'))[0]) === 3) { // adapter() == FOBO
    const k = words(await call(s.splitter, '0xc003a567')); // foboKey()
    const key = '0x' + padA(addr(k[0])) + padA(addr(k[1])) + pad(k[2]) + pad(k[3]) + padA(addr(k[4]));
    total += words(await call(FOBO_HOOK, '0xb5217bb4' + keccak(key).slice(2)))[13] ?? 0n; // pools(id).creatorOwed
  }
  return total;
}

// An explicit gas limit: the router's settle catches a failed claimBuilder, and a gas estimate can stop just short of the
// inner call, so a bare estimate may run settle without collecting anything. Gas on Robinhood Chain is a fraction of a cent.
function send(key, to, sig, ...args) {
  if (DRY) return 'dry-run';
  const out = execFileSync('cast', ['send', '--rpc-url', RPC, '--keystore', key.keystore, '--password-file', key.passwordFile, '--gas-limit', '900000', to, sig, ...args], {encoding: 'utf8', timeout: 180_000});
  if (!/status\s+1/.test(out)) throw Error(`${sig} on ${to} did not succeed: ${(out.match(/status\s+\S+.*|transactionHash\s+\S+/g) || [out.slice(0, 200)]).join(' ')}`);
  return out.split('\n').find(l => l.startsWith('transactionHash'))?.split(/\s+/)[1];
}

const FLYWHEEL = (process.env.FLYWHEEL || '').split(',').filter(Boolean).map(p => {
  const [splitter, router] = p.split(':').map(x => x.trim().toLowerCase());
  if (!/^0x[0-9a-f]{40}$/.test(splitter || '') || !/^0x[0-9a-f]{40}$/.test(router || '')) throw Error(`FLYWHEEL entry "${p}": want <splitter>:<router>`);
  return {splitter, router};
});
const ETH = '0x0000000000000000000000000000000000000000';
const balanceOf = async (token, who) => token === ETH ? BigInt(await eth('eth_getBalance', [who, 'latest'])) : words(await call(token, '0x70a08231' + padA(who)))[0] ?? 0n;

// Why the router should run now, or null. It mirrors the router's own rules so a pass never pays for a no-op:
// new funds above what it holds for the auction; at the floor, a top-up (FeeFlow holds less USDG than floorTarget(held));
// in a live epoch, a tranche the router would release (no tranche yet this epoch, the first half of the epoch, and a buy
// has taken the router's last deposit).
async function routerDue(router) {
  const usdg = addr(words(await call(router, '0xf5b91b7b'))[0]), jazz = addr(words(await call(router, '0x1fc97f07'))[0]);
  for (const t of [usdg, jazz, ETH]) {
    const held = words(await call(router, '0x3fff2375' + padA(t)))[0] ?? 0n; // heldForBasket(t)
    if ((await balanceOf(t, router)) > held) return `new ${t === ETH ? 'ETH' : t === usdg ? 'USDG' : '$JAZZ'}`;
  }
  const held = words(await call(router, '0x3fff2375' + padA(usdg)))[0] ?? 0n;
  if (held === 0n) return null;
  const ff = addr(words(await call(router, '0xac89b56b'))[0]);
  const ffUsdg = await balanceOf(usdg, ff);
  if ((words(await call(router, '0xda307ae0'))[0] ?? 1n) !== 0n) { // atFloor()
    const target = words(await call(router, '0xbdaa0254' + pad(held)))[0] ?? 0n; // floorTarget(held)
    return ffUsdg < target ? 'restart basket top-up at the floor' : null;
  }
  const [epoch, , start] = words(await call(ff, '0xc9ae5e0c')); // getSlot0(): epochId, initPrice, startTime
  const released = words(await call(router, '0xbbeca674' + padA(usdg)))[0] ?? 0n; // releasedEpoch(USDG) = epochId + 1
  if (released === epoch + 1n) return null;
  const period = words(await call(ff, '0x9c511ad4'))[0] ?? 0n; // EPOCH_PERIOD()
  const nowS = BigInt((await eth('eth_getBlockByNumber', ['latest', false])).timestamp); // chain time, as the router sees it
  if (nowS - start > period / 2n) return null; // second half: the router won't release
  const after = words(await call(router, '0xc03b0ced' + padA(usdg)))[0] ?? 0n; // afterDeposit(USDG)
  if (after !== 0n && ffUsdg >= after) return null; // its last deposit is still there (a partial purchase)
  return 'held USDG: a tranche for this live epoch';
}

// The signer: a keystore and its password file, both passed to cast as paths (never a raw key in argv, Codex 11-28).
if (process.env.STAKEKIT_KEY_FILE) { console.error('STAKEKIT_KEY_FILE (a raw key) is no longer read: it would sit on cast\'s command line. Use STAKEKIT_KEYSTORE + STAKEKIT_PASSWORD_FILE.'); process.exit(1); }
const home = f => f.replace(/^~/, homedir());
if (!DRY && !(process.env.STAKEKIT_KEYSTORE && process.env.STAKEKIT_PASSWORD_FILE)) { console.error('Set STAKEKIT_KEYSTORE and STAKEKIT_PASSWORD_FILE (or DRY=1).'); process.exit(1); }
const key = DRY ? null : {keystore: home(process.env.STAKEKIT_KEYSTORE), passwordFile: home(process.env.STAKEKIT_PASSWORD_FILE)};
if (key && (!existsSync(key.keystore) || !existsSync(key.passwordFile))) { console.error('STAKEKIT_KEYSTORE or STAKEKIT_PASSWORD_FILE not found.'); process.exit(1); }
const state = existsSync(STATE) ? JSON.parse(readFileSync(STATE, 'utf8')) : {};
const now = Date.now();
let acted = 0;
let listLen = 0;
try {
  const list = await splitters();
  listLen = list.length;
  for (const s of list) {
    const vault = addr(words(await call(s.splitter, '0xfbfa77cf'))[0]); // vault()
    const h = state[s.splitter] || {};
    if (now - (h.harvest || 0) >= HARVEST_MS && (await waiting(s)) > 0n) {
      log(`harvest ${s.ver} ${s.splitter} ${send(key, s.splitter, 'harvest()')}`);
      h.harvest = now; acted++;
    }
    const b = words(await call(vault, '0x82a981ee')); // builderPending()
    const viaRouter = addr(words(await call(vault, '0xd7e84fbf'))[0]).toLowerCase() === ROUTER; // builder()
    if (now - (h.builder || 0) >= BUILDER_MS && (b[0] > 0n || b[1] > 0n)) {
      try {
        log(viaRouter ? `settle ${vault} ${send(key, ROUTER, 'settle(address)', vault)}` : `claimBuilder ${vault} ${send(key, vault, 'claimBuilder()')}`);
        const left = words(await call(vault, '0x82a981ee'));
        if (left[0] > 0n || left[1] > 0n) log(`warning: ${vault} still owes its builder share after the call`);
        else h.builder = now;
        acted++;
      }
      catch (e) { log(`claimBuilder ${vault} skipped: ${e.message.split('\n')[0]}`); }
    }
    state[s.splitter] = h;
  }
} catch (e) { log(`error (factory pass): ${e.message.split('\n')[0]}`); process.exitCode = 1; }
// The flywheel runs in its own error boundary: a factory read or harvest failure never blocks it (Codex 11-28).
try {
  for (const f of FLYWHEEL) {
    // three separate boundaries: the splitter, the router and the burn never block one another (Codex 11-28)
    try {
      const h = state[f.splitter] || {};
      if (now - (h.harvest || 0) >= HARVEST_MS && (await waiting({ver: 'v2', splitter: f.splitter})) > 0n) {
        log(`flywheel harvest splitter ${f.splitter} ${send(key, f.splitter, 'harvest()')}`);
        h.harvest = now; acted++;
      }
      state[f.splitter] = h;
    } catch (e) { log(`flywheel splitter ${f.splitter} failed: ${e.message.split('\n')[0]}`); process.exitCode = 1; }
    try {
      const why = await routerDue(f.router);
      if (why) { log(`flywheel harvest router ${f.router} (${why}) ${send(key, f.router, 'harvest()')}`); acted++; }
    } catch (e) { log(`flywheel router ${f.router} failed: ${e.message.split('\n')[0]}`); process.exitCode = 1; }
    try {
      // the router's flush tries FeeFlow.burnHeld() and carries on if it fails (so USDG still moves); $JAZZ left in
      // FeeFlow is never auctioned (JazzNotForSale), so retry the burn here whenever FeeFlow holds any
      const ff = addr(words(await call(f.router, '0xac89b56b'))[0]), jazz = addr(words(await call(f.router, '0x1fc97f07'))[0]);
      if ((await balanceOf(jazz, ff)) > 0n) { log(`flywheel burnHeld ${ff} ${send(key, ff, 'burnHeld()')}`); acted++; }
    } catch (e) { log(`flywheel burn retry failed: ${e.message.split('\n')[0]}`); process.exitCode = 1; }
  }
  if (!acted) log(`idle: ${listLen} splitters${FLYWHEEL.length ? ` + ${FLYWHEEL.length} flywheel` : ''}`);
} catch (e) { log(`error (flywheel): ${e.message.split('\n')[0]}`); process.exitCode = 1; }
finally { if (!DRY) writeFileSync(STATE, JSON.stringify(state)); } // a dry run never marks anything done; a failure keeps what succeeded
