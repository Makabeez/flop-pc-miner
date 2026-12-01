#!/usr/bin/env node
// flop-agent-spend.mjs: spend your FLOP Testnet agent's balance on inference from independent miners, so it earns
// Agent vouchers (one voucher unit per FLOP paid, counted from block 448,897) and the faucet's next grant unlocks.
//
//   node flop-agent-spend.mjs [--dry-run] [--max-flop 0.8] [--runs 12] [--keep 0.3]
//
// Each run opens a channel to a miner from agent-miners.json, sends one short prompt and settles. The escrow
// (--max-flop) goes to the miner in full on a cooperative close; that is the cost of the run and what the voucher
// counts. Success is judged on chain (the Agent voucher must rise by the escrow), never by the CLI's message, which
// often says SESSION_FAILED for a payment that settled.
//
// It uses its own copy of @flop-labs/cli 0.10.5 in ~/.flop-testnet/cli-0.10.5 and patches that copy's SDK
// (direct-session.js, SDK 0.14.0) so a confirmation lost over the slow RPC no longer aborts the session after the
// open has landed (method from gist.github.com/vibeman247/5366c384b79ff8a8f907ec137516b2d4). Nothing else is touched.
//
// Keystore: FLOP_KEYSTORE or ~/.flop-testnet/agent.json. Password: FLOP_KEY_PASSWORD, the file in
// FLOP_KEY_PASSWORD_FILE, or ~/.flop-testnet/.pw. FLOP_EXCLUDE_MINERS=addr,addr refuses those miners (put your
// own miner there, or one per line in ~/.flop-testnet/exclude-miners: paying yourself is what Flop asks agents
// not to do). FLOP_AGENT_MINERS=file overrides the list.
// Exit codes: 0 at least one payment settled (or dry run ok), 1 setup error, 2 nothing settled.
// Never prints or writes the password, the secret key or a seed phrase.
import { readFileSync, writeFileSync, existsSync, mkdirSync, appendFileSync, readdirSync, statSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { xxhashAsU8a, blake2AsU8a, decodeAddress, cryptoWaitReady } from '@polkadot/util-crypto';
import { u8aConcat, u8aToHex, hexToU8a, u8aToBigInt } from '@polkadot/util';

const HERE = dirname(fileURLToPath(import.meta.url));
const HOME = join(homedir(), '.flop-testnet');
const RPC = (process.env.FLOP_RPC_URL || 'https://testnet.flop.network/').replace(/\/*$/, '/');
const GENESIS = '0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800';
const AGENT_VOUCHER = '0x9eeb574d95c5fec6786b691f65a4b78ca519c5241883113a15418f44f7f076ee';
const CLI_VERSION = '0.10.5';
const SDK_VERSION = '0.14.0';
const CLI_DIR = join(HOME, `cli-${CLI_VERSION}`);
const STATE = join(HOME, 'spend-state.json');
const LOG = join(HOME, 'spend.log');
const MAX_DURATION = 1200;          // blocks, as the guide's proven runs
const RUN_TIMEOUT_MS = 25 * 60_000; // open, ack, inference + proof, settlement: up to ~20 min over the slow RPC
const VERIFY_MS = 6 * 60_000;       // how long to watch the voucher after a run

const args = process.argv.slice(2);
const flag = (n) => args.includes(n);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 && args[i + 1] ? args[i + 1] : d; };
const DRY = flag('--dry-run');
const MAX_FLOP = Number(opt('--max-flop', '0.8'));
const RUNS = Number(opt('--runs', '12'));
const KEEP = Number(opt('--keep', '0.3'));

mkdirSync(HOME, { recursive: true });
const log = (m) => { const l = `${new Date().toISOString()} ${m}`; console.log(l); try { appendFileSync(LOG, l + '\n'); } catch {} };
const die = (m) => { log(`error: ${m}`); process.exit(1); };
if (!(MAX_FLOP >= 0.35 && MAX_FLOP <= 5)) die('--max-flop must be between 0.35 and 5 (below ~0.29 FLOP miners never acknowledge the channel)');
if (!(RUNS >= 1 && RUNS <= 50)) die('--runs must be 1..50');
if (!(KEEP >= 0.1)) die('--keep must be at least 0.1 FLOP (fees)');
if (!RPC.startsWith('https://')) die('FLOP_RPC_URL must be https://');

// ---- chain reads over plain HTTPS JSON-RPC (the WebSocket endpoint times out from many networks) ----
async function rpc(method, params = []) {
  for (let attempt = 1; ; attempt++) {
    try {
      const r = await fetch(RPC, { method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ id: 1, jsonrpc: '2.0', method, params }), signal: AbortSignal.timeout(120_000) });
      if (r.status === 429 || r.status >= 500) throw new Error(`HTTP ${r.status}`);
      const j = await r.json();
      if (j.error) throw new Error(JSON.stringify(j.error));
      return j.result;
    } catch (e) {
      if (attempt >= 4) throw new Error(`RPC ${method} failed: ${e.message}`);
      await new Promise((res) => setTimeout(res, attempt * 5000));
    }
  }
}
const t128 = (s) => xxhashAsU8a(s, 128);
const b128c = (u) => u8aConcat(blake2AsU8a(u, 128), u);
const le = (b) => u8aToBigInt(b, { isLe: true });
const flop = (x) => Number(x) / 1e18;
async function accountInfo(pub) {
  const v = await rpc('state_getStorage', [u8aToHex(u8aConcat(t128('System'), t128('Account'), b128c(pub)))]);
  if (!v) return { nonce: 0n, spendable: 0n };
  const b = hexToU8a(v);
  const free = le(b.slice(16, 32)), frozen = le(b.slice(48, 64));
  return { nonce: le(b.slice(0, 4)), spendable: free > frozen ? free - frozen : 0n };
}
const freeBalance = async (pub) => (await accountInfo(pub)).spendable;
async function agentVouchers(pub) {
  const v = await rpc('state_getStorage', [u8aToHex(u8aConcat(t128('Assets'), t128('Account'), b128c(hexToU8a(AGENT_VOUCHER)), b128c(pub)))]);
  return v ? le(hexToU8a(v).slice(0, 16)) : 0n;
}
const headBlock = async () => parseInt((await rpc('chain_getHeader')).number, 16);

// ---- the pinned, patched CLI ----
const PATCHES = [
  ['    let channelId;\n    let expectedEnclave;\n    let ackDeadline;\n',
   '    let channelId;\n    let expectedEnclave;\n    let ackDeadline;\n    // Patched (optimistic open)\n    let optimisticOpen = false;\n'],
  [`        catch (cause) {
            throw new DirectSessionError("open submission outcome unknown; retain the original intent and reconcile before retrying", preparedId, { cause });
        }
        if (options.onPrepared && !u8aEq(opened.channelId, preparedId)) {
            throw new DirectSessionError("opened channel differs from the persisted intent", preparedId);
        }
        channelId = opened.channelId;
        ackDeadline = opened.ackDeadline;
`, `        catch (cause) {
            // Patched (optimistic open): the open may have landed although its confirmation was lost over a slow
            // RPC. Continue with the pre-computed channel id; the ack loop below fails cleanly if it never appears.
            opened = null;
            optimisticOpen = true;
        }
        if (opened) {
            if (options.onPrepared && !u8aEq(opened.channelId, preparedId)) {
                throw new DirectSessionError("opened channel differs from the persisted intent", preparedId);
            }
            channelId = opened.channelId;
            ackDeadline = opened.ackDeadline;
        }
        else {
            channelId = preparedId;
            ackDeadline = undefined;
        }
`],
  [`        for (;;) {
            const { block, channel } = await rt.snapshot(channelId);
            if (!channel)
                throw new Error("opened channel missing from finalized state");
`, `        // Patched (optimistic open): wait up to 5 minutes for the channel to reach finalized state.
        const optimisticWaitUntil = optimisticOpen ? Date.now() + 300_000 : 0;
        for (;;) {
            const { block, channel } = await rt.snapshot(channelId);
            if (!channel) {
                if (optimisticOpen && Date.now() < optimisticWaitUntil) {
                    await rt.pause();
                    continue;
                }
                throw new Error("opened channel missing from finalized state");
            }
            if (optimisticOpen && ackDeadline === undefined)
                ackDeadline = channel.authoredOpenedAt + 600n;
`],
];
const MARKER = 'Patched (optimistic open)';

function findFiles(dir, name, out = []) {
  for (const e of readdirSync(dir)) {
    const p = join(dir, e);
    const s = statSync(p);
    if (s.isDirectory()) findFiles(p, name, out); else if (e === name) out.push(p);
  }
  return out;
}
function ensureCli() {
  const bin = join(CLI_DIR, 'node_modules', '.bin', 'flop');
  if (!existsSync(bin)) {
    log(`installing @flop-labs/cli@${CLI_VERSION} into ${CLI_DIR}`);
    const r = spawnSync('npm', ['install', '--prefix', CLI_DIR, '--no-audit', '--no-fund', '--loglevel=error', `@flop-labs/cli@${CLI_VERSION}`], { stdio: 'inherit' });
    if (r.status !== 0 || !existsSync(bin)) die('npm install of the CLI failed');
  }
  const files = findFiles(join(CLI_DIR, 'node_modules'), 'direct-session.js').filter((f) => f.endsWith(join('compute-channel', 'direct-session.js')));
  if (!files.length) die('the CLI has no compute-channel/direct-session.js to patch');
  for (const f of files) {
    const pkg = JSON.parse(readFileSync(join(dirname(dirname(dirname(f))), 'package.json'), 'utf8'));
    if (pkg.name !== '@flop-labs/sdk' || pkg.version !== SDK_VERSION) die(`${f} belongs to ${pkg.name}@${pkg.version}, the patch is for @flop-labs/sdk@${SDK_VERSION}`);
    let src = readFileSync(f, 'utf8');
    if (src.includes(MARKER)) continue;
    for (const [before, after] of PATCHES) {
      if (src.split(before).length !== 2) die(`${f}: the code to patch was not found exactly once; not patching`);
      src = src.replace(before, after);
    }
    // Check the result as the package loads it (same folder, .js, so its package.json module type applies).
    const check = f.replace(/\.js$/, '.patch-check.js');
    writeFileSync(check, src);
    const parses = spawnSync(process.execPath, ['--check', check]).status === 0;
    rmSync(check, { force: true });
    if (!parses) die(`${f}: patched file does not parse; left unpatched`);
    writeFileSync(f + '.orig', readFileSync(f));
    writeFileSync(f, src);
    log(`patched ${f} (original kept as .orig)`);
  }
  return bin;
}

// ---- state, miners, keystore ----
const loadState = () => { try { return JSON.parse(readFileSync(STATE, 'utf8')); } catch { return { miners: {}, pending: [] }; } };
const saveState = (s) => writeFileSync(STATE, JSON.stringify(s, null, 2));

function password() {
  if (process.env.FLOP_KEY_PASSWORD) return process.env.FLOP_KEY_PASSWORD;
  const f = process.env.FLOP_KEY_PASSWORD_FILE || join(HOME, '.pw');
  try { return readFileSync(f, 'utf8').replace(/\r?\n$/, ''); } catch { return null; }
}
async function alive(endpoint) {
  try { const r = await fetch(`${endpoint}/session/info`, { signal: AbortSignal.timeout(15_000) }); return r.status === 401; }
  catch { return false; }
}

function runCli(bin, keystore, pw, cliArgs, timeoutMs) {
  return new Promise((resolve) => {
    const child = spawn(bin, ['--network', 'testnet', '--rpc', RPC, '--rpc-timeout', '300000', '--keystore', keystore,
      '--password-env', 'FLOP_KEYSTORE_PASS', ...cliArgs], { env: { ...process.env, FLOP_KEYSTORE_PASS: pw }, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    child.stdout.on('data', (d) => { if (out.length < 200_000) out += d; });
    child.stderr.on('data', (d) => { if (err.length < 200_000) err += d; });
    const t = setTimeout(() => { err += '\n[timed out]'; child.kill('SIGTERM'); }, timeoutMs);
    child.on('close', (code) => { clearTimeout(t); resolve({ code, out, err }); });
  });
}
// Only an id the CLI labels as the channel: a stray hash (settle tx, model) must never be finalized by mistake.
const channelOf = (text) => (/"?channel(?:_?id|Id)?"?\s*[:=]\s*"?(0x[0-9a-f]{64})\b/i.exec(text) || [])[1] || null;
const lastJson = (text) => { const m = text.match(/\{[\s\S]*\}\s*$/); try { return m ? JSON.parse(m[0]) : null; } catch { return null; } };

// ---- main ----
await cryptoWaitReady();
const KEYSTORE = process.env.FLOP_KEYSTORE || join(HOME, 'agent.json');
let address;
try { address = JSON.parse(readFileSync(KEYSTORE, 'utf8')).address; } catch { die(`no readable keystore at ${KEYSTORE}`); }
if (!address) die(`${KEYSTORE} has no address field`);
const pub = decodeAddress(address);
let excludeFile = '';
try { excludeFile = readFileSync(join(HOME, 'exclude-miners'), 'utf8'); } catch {}
const exclude = new Set(`${process.env.FLOP_EXCLUDE_MINERS || ''},${excludeFile}`.split(/[\s,]+/).map((s) => s.trim()).filter((s) => s && !s.startsWith('#')));
exclude.add(address);
const minersFile = process.env.FLOP_AGENT_MINERS || join(HERE, 'agent-miners.json');
let miners;
try { miners = JSON.parse(readFileSync(minersFile, 'utf8')).miners; } catch { die(`cannot read the miner list ${minersFile}`); }
for (const m of miners) {
  if (!/^5[1-9A-HJ-NP-Za-km-z]{47}$/.test(m.address || '') || !/^https:\/\/[a-z0-9.-]+$/i.test(m.endpoint || '') || !/^[a-z0-9./_-]+$/i.test(m.model || ''))
    die(`bad entry in ${minersFile}: ${JSON.stringify(m)}`);
}
miners = miners.filter((m) => !exclude.has(m.address));
if (!miners.length) die('no miner left to pay after FLOP_EXCLUDE_MINERS');

const genesis = await rpc('chain_getBlockHash', [0]).catch((e) => die(e.message));
if (genesis !== GENESIS) die(`${RPC} is not FLOP Testnet (genesis ${genesis})`);
const bin = ensureCli();
const pw = password();
if (!pw && !DRY) die('no keystore password: set FLOP_KEY_PASSWORD, FLOP_KEY_PASSWORD_FILE, or ~/.flop-testnet/.pw');

// One spender at a time (a PM2 run and a manual run must never spend the same balance twice).
const LOCK = join(HOME, 'spend.lock');
if (!DRY) {
  try {
    const pid = Number(readFileSync(LOCK, 'utf8'));
    if (pid && pid !== process.pid) { try { process.kill(pid, 0); die(`another spender is running (pid ${pid}); ${LOCK}`); } catch (e) { if (e.code === 'EPERM') die(`another spender is running (pid ${pid})`); } }
  } catch {}
  writeFileSync(LOCK, String(process.pid));
  process.on('exit', () => { try { if (readFileSync(LOCK, 'utf8') === String(process.pid)) rmSync(LOCK); } catch {} });
}
const state = loadState();
const v0 = await agentVouchers(pub);
const bal0 = await freeBalance(pub);
log(`agent ${address}: ${flop(bal0).toFixed(4)} FLOP spendable, ${flop(v0).toFixed(4)} Agent vouchers; ${miners.length} miners, ${MAX_FLOP} FLOP per run`);

// Recover escrow from earlier failed runs whose channel has expired unserved (finalize refunds it, minus a fee).
const head0 = await headBlock();
for (const p of [...state.pending]) {
  if (head0 < p.startBlock + p.maxDuration + 100) continue;
  if (DRY) { log(`would finalize expired channel ${p.channel} (${p.escrow} FLOP to ${p.miner})`); continue; }
  const r = await runCli(bin, KEYSTORE, pw, ['channel', 'finalize', p.channel, '--json'], 10 * 60_000);
  log(`finalize ${p.channel}: exit ${r.code} ${(r.out + r.err).replace(/\s+/g, ' ').slice(0, 200)}`);
  state.pending = state.pending.filter((x) => x.channel !== p.channel);
  saveState(state);
}

if (DRY) {
  for (const m of miners) log(`miner ${m.name} (${m.model}) ${m.endpoint}: ${(await alive(m.endpoint)) ? 'up (401)' : 'DOWN'}; record ${JSON.stringify(state.miners[m.address] || {})}`);
  log(`dry run: CLI ${CLI_VERSION} patched and ready at ${bin}; nothing spent`);
  process.exit(0);
}

const rank = (m) => { const r = state.miners[m.address] || {}; return [-(r.ok || 0) * 2 + (r.streak || 0) * 3, miners.indexOf(m)]; };
let settled = 0, failsInRow = 0;
for (let run = 1; run <= RUNS; run++) {
  const bal = await freeBalance(pub);
  if (flop(bal) < MAX_FLOP + KEEP) { log(`stop: ${flop(bal).toFixed(4)} FLOP left, below ${MAX_FLOP} + ${KEEP} kept for fees`); break; }
  const now = Date.now();
  const order = [...miners].filter((m) => { const r = state.miners[m.address] || {}; return !((r.streak || 0) >= 2 && now - (r.lastFail || 0) < 6 * 3600_000); })
    .sort((a, b) => { const x = rank(a), y = rank(b); return x[0] - y[0] || x[1] - y[1]; });
  let miner = null;
  for (const m of order) { if (await alive(m.endpoint)) { miner = m; break; } log(`miner ${m.name}: endpoint down, skipped`); }
  if (!miner) { log('stop: no listed miner is up (or all failed twice in the last 6 h)'); break; }

  const vBefore = await agentVouchers(pub);
  const nonceBefore = (await accountInfo(pub)).nonce;
  const startBlock = await headBlock();
  log(`run ${run}/${RUNS}: ${MAX_FLOP} FLOP to ${miner.name} (${miner.model}) at block ${startBlock}`);
  const r = await runCli(bin, KEYSTORE, pw, ['session', 'run', '--via', 'force', '--miner', miner.address, '--model', miner.model,
    '--endpoint', miner.endpoint, '--prompt', 'Say hello in exactly one word.', '--max-flop', String(MAX_FLOP),
    '--max-tokens', '16', '--max-duration', String(MAX_DURATION), '--json'], RUN_TIMEOUT_MS);
  const j = lastJson(r.out) || {};
  const channel = (typeof j.channel === 'string' && /^0x[0-9a-f]{64}$/i.test(j.channel)) ? j.channel : channelOf(r.out + r.err);
  log(`  CLI exit ${r.code}: ${j.reply !== undefined ? `reply ${JSON.stringify(String(j.reply).slice(0, 40))}, ` : ''}${j.settle_tx ? `settle ${j.settle_tx}, ` : ''}${j.verified_turns !== undefined ? `verified turns ${j.verified_turns}, ` : ''}channel ${channel || '?'}${r.code ? `; ${(j.error?.message || j.message || r.err).toString().replace(/\s+/g, ' ').slice(0, 160)}` : ''}`);

  // Nothing signed on chain (nonce unchanged): the CLI never got as far as opening a channel, usually because the
  // Testnet RPC was unreachable. Not the miner's fault and nothing to recover; stop and try again later.
  const nonceAfter = await accountInfo(pub).then((a) => a.nonce).catch(() => null);
  if (nonceAfter !== null && nonceAfter === nonceBefore) {
    log('  nothing was sent on chain (nonce unchanged), so nothing was spent; the Testnet RPC is probably overloaded. Stopping; try again later');
    break;
  }
  // The chain decides: the Agent voucher rises by the escrow once the payment settles.
  let ok = false;
  const until = Date.now() + VERIFY_MS;
  for (;;) {
    const v = await agentVouchers(pub).catch(() => vBefore);
    if (flop(v - vBefore) >= MAX_FLOP * 0.99) { ok = true; break; }
    if (Date.now() > until) break;
    await new Promise((res) => setTimeout(res, 30_000));
  }
  const rec = state.miners[miner.address] || (state.miners[miner.address] = { name: miner.name, ok: 0, fail: 0, streak: 0 });
  if (ok) {
    settled++; failsInRow = 0; rec.ok++; rec.streak = 0;
    log(`  settled on chain: +${MAX_FLOP} Agent vouchers`);
  } else {
    failsInRow++; rec.fail++; rec.streak = (rec.streak || 0) + 1; rec.lastFail = Date.now();
    if (channel) state.pending.push({ channel, startBlock, maxDuration: MAX_DURATION, miner: miner.name, escrow: MAX_FLOP });
    log(`  not settled (no voucher within ${VERIFY_MS / 60000} min)${channel ? '; channel kept to finalize after it expires' : ''}`);
  }
  saveState(state);
  if (failsInRow >= 3) { log('stop: 3 failed runs in a row; try again later'); break; }
}
const v1 = await agentVouchers(pub), bal1 = await freeBalance(pub);
log(`done: ${settled} settled; Agent vouchers ${flop(v0).toFixed(4)} -> ${flop(v1).toFixed(4)}; ${flop(bal1).toFixed(4)} FLOP spendable`);
log(`check it: https://testnet.flopscan.io/account/${address}`);
process.exit(settled ? 0 : 2);
