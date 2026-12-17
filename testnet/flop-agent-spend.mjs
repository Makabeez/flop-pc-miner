#!/usr/bin/env node
// flop-agent-spend.mjs: spend your FLOP Testnet agent's balance on inference from independent miners, so it earns
// Agent vouchers (one voucher unit per FLOP paid, counted from block 448,897) and the faucet's next grant unlocks.
//
//   node flop-agent-spend.mjs [--dry-run] [--max-flop 0.8] [--max-escrow 5] [--runs 12] [--keep 0.3] [--only <miner name>]
//   [--max-fee-multiplier 2.0]
//   (--runs 0: only reclaim escrow; --only: pay just that miner from agent-miners.json; no channel is opened while
//   the chain's fee multiplier is above --max-fee-multiplier, because miners refuse sessions then)
//
// Each run opens a channel to a miner from agent-miners.json, sends one short prompt and settles. The escrow
// (--max-flop) goes to the miner in full on a cooperative close; that is the cost of the run and what the voucher
// counts. Success is judged on chain (the Agent voucher must rise by the escrow), never by the CLI's message, which
// often says SESSION_FAILED for a payment that settled.
//
// It uses its own copy of @flop-labs/cli 0.12.2 in ~/.flop-testnet/cli-0.12.2 and patches that copy's SDK
// (direct-session.js, SDK 0.17.2) so a confirmation lost over the slow RPC no longer aborts the session after the
// open has landed (method from gist.github.com/vibeman247/5366c384b79ff8a8f907ec137516b2d4). Nothing else is touched.
// The SDK only signs on runtimes it lists: 0.16.0 (CLI 0.11.1) stops at 1014049, 0.17.2 (CLI 0.12.2) admits 1014057,
// live since block 1,497,059 (16 Dec 2026). Both patches below apply unchanged to SDK 0.17.2 (checked 18 Dec).
//
// Keystore: FLOP_KEYSTORE or ~/.flop-testnet/agent.json. Password: FLOP_KEY_PASSWORD, the file in
// FLOP_KEY_PASSWORD_FILE, or ~/.flop-testnet/.pw. FLOP_EXCLUDE_MINERS=addr,addr refuses those miners (put your
// own miner there, or one per line in ~/.flop-testnet/exclude-miners: paying yourself is what Flop asks agents
// not to do). FLOP_AGENT_MINERS=file overrides the list.
// Discovery: besides agent-miners.json it adds the best FLOP_SPEND_CATALOG_MAX (15) miners from a public miner
// catalog (FLOP_SPEND_CATALOG, default flop-catalog.firstset.xyz/v1/snapshot.json): live HTTPS endpoint, ready
// >=80% of the last 24 h, >=50 settlements, <=15% of force-opens expired, minimum escrow <= --max-flop. The
// on-chain health check below vets them like the listed ones. --no-catalog (or FLOP_SPEND_CATALOG=) turns it off.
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
const CLI_VERSION = '0.12.2';
const SDK_VERSION = '0.17.2';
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
// Miners set their own minimum escrow in their standing offer (2 Dec 2026: 3.5 to 4.5 FLOP for the listed ones)
// and never acknowledge a channel below it. Each run pays max(--max-flop, the miner's minimum), up to --max-escrow.
const MAX_ESCROW = Number(opt('--max-escrow', '5'));
const OFFERS = (process.env.FLOP_OFFER_INDEXER_URL || 'https://mailbox.testnet.flop.network').replace(/\/+$/, '');
const RUNS = Number(opt('--runs', '12'));
const KEEP = Number(opt('--keep', '0.3'));
// Miners pause direct sessions while the chain's fee multiplier is high (no202 on 2 Dec: 503 fee_multiplier_spike,
// 3.67x against a 2.05x circuit breaker), so a channel opened then is acknowledged but never served.
const MAX_FEE_MULT = Number(opt('--max-fee-multiplier', '2.0'));

mkdirSync(HOME, { recursive: true });
const log = (m) => { const l = `${new Date().toISOString()} ${m}`; console.log(l); try { appendFileSync(LOG, l + '\n'); } catch {} };
const die = (m) => { log(`error: ${m}`); process.exit(1); };
if (!(MAX_FLOP >= 0.35 && MAX_FLOP <= 5)) die('--max-flop must be between 0.35 and 5 (below ~0.29 FLOP miners never acknowledge the channel)');
if (!(MAX_ESCROW >= MAX_FLOP && MAX_ESCROW <= 50)) die('--max-escrow must be at least --max-flop and at most 50');
if (!OFFERS.startsWith('https://')) die('FLOP_OFFER_INDEXER_URL must be https://');
if (!(RUNS >= 0 && RUNS <= 50)) die('--runs must be 0..50 (0 only reclaims escrow from earlier failed runs)');
if (!(KEEP >= 0.1)) die('--keep must be at least 0.1 FLOP (fees)');
if (!(MAX_FEE_MULT >= 1 && MAX_FEE_MULT <= 100)) die('--max-fee-multiplier must be between 1 and 100');
if (!RPC.startsWith('https://')) die('FLOP_RPC_URL must be https://');

// ---- chain reads over plain HTTPS JSON-RPC (the WebSocket endpoint times out from many networks) ----
async function rpc(method, params = []) {
  for (let attempt = 1; ; attempt++) {
    try {
      const r = await fetch(RPC, { method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ id: 1, jsonrpc: '2.0', method, params }), signal: AbortSignal.timeout(120_000) });
      if (r.status === 429 || r.status >= 500) {
        const e = new Error(`HTTP ${r.status}`);
        e.retryAfter = Number(r.headers.get('retry-after')) || 0;
        e.limited = r.status === 429;
        throw e;
      }
      const j = await r.json();
      if (j.error) throw new Error(JSON.stringify(j.error));
      return j.result;
    } catch (e) {
      // The public RPC rate-limits bursts (HTTP 429): back off longer than for other errors (~6 min in total).
      if (attempt >= 7) throw new Error(`RPC ${method} failed: ${e.message}`);
      const wait = e.limited ? Math.min(Math.max(e.retryAfter, attempt * 15), 90) : attempt * 5;
      await new Promise((res) => setTimeout(res, wait * 1000));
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
// The miner's newest standing offer for this model, as agents see it in the mailbox: its minimum escrow in FLOP,
// or null when it lists none (then --max-flop is used).
async function minEscrowOf(m) {
  try {
    const r = await fetch(`${OFFERS}/api/session-offers?miner=${m.address}&limit=10`, { signal: AbortSignal.timeout(20_000) });
    const rows = ((await r.json())?.data || []).map((x) => x.offer).filter((o) => o && o.miner === m.address);
    if (!rows.length) return null;
    const o = rows.sort((a, b) => Number(b.expiry) - Number(a.expiry))[0];
    return Number(BigInt(o.minEscrow)) / 1e18;
  } catch { return null; }
}
// On-chain health of a listed miner, from its newest standing offer in the mailbox (onChainFacts): skip miners that
// are blacklisted or inactive, publish no offer, have not been paid by anyone for HEALTH_PAID_H hours, or fail more
// than HEALTH_MAX_FAIL of their acks. On 8-9 Dec 2026 the four miners then listed answered 401 but acked nothing.
const HEALTH_PAID_H = Number(process.env.FLOP_SPEND_PAID_HOURS || 24);
const HEALTH_MAX_FAIL = Number(process.env.FLOP_SPEND_MAX_FAIL || 0.25);
async function healthOf(m) {
  try {
    const r = await fetch(`${OFFERS}/api/session-offers?miner=${m.address}&limit=10`, { signal: AbortSignal.timeout(20_000) });
    const rows = ((await r.json())?.data || []).filter((x) => x?.offer?.miner === m.address);
    if (!rows.length) return { ok: false, why: 'no standing offer in the mailbox', fail: 1 };
    const f = rows.sort((a, b) => Number(b.offer.expiry) - Number(a.offer.expiry))[0].onChainFacts || {};
    const rel = f.reliability || {};
    const settledN = Number(rel.settledCount || 0), failed = Number(rel.lastFailedAcks || 0);
    const fail = settledN + failed ? failed / (settledN + failed) : 1;
    const paidH = f.recentPaidSettlementAt ? (Date.now() - Number(f.recentPaidSettlementAt)) / 3600_000 : Infinity;
    const facts = `settled ${settledN}, failed acks ${failed} (${(fail * 100).toFixed(0)}%), last paid ${Number.isFinite(paidH) ? paidH.toFixed(1) + ' h ago' : 'never'}`;
    if (f.blacklisted) return { ok: false, why: `blacklisted on chain; ${facts}`, fail };
    if (f.active === false) return { ok: false, why: `inactive on chain; ${facts}`, fail };
    if (paidH > HEALTH_PAID_H) return { ok: false, why: `no paid settlement in ${HEALTH_PAID_H} h; ${facts}`, fail };
    if (fail > HEALTH_MAX_FAIL) return { ok: false, why: `too many failed acks; ${facts}`, fail };
    return { ok: true, why: facts, fail };
  } catch (e) { return { ok: null, why: `mailbox unreachable (${e.message})`, fail: 0.5 }; }
}
const headBlock = async () => parseInt((await rpc('chain_getHeader')).number, 16);
async function feeMultiplier() {
  const v = await rpc('state_getStorage', [u8aToHex(u8aConcat(t128('TransactionPayment'), t128('NextFeeMultiplier')))]);
  return v ? Number(le(hexToU8a(v))) / 1e18 : 1;
}

// ---- the pinned, patched CLI ----
const OPTIMISTIC = [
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
// Second patch: the CLI reports a failed session as "UNCLASSIFIED" and drops the cause. Print the cause (an error
// message, never key material) to stderr, which the spender keeps in ~/.flop-testnet/runs/.
const DIAGNOSTICS = [
  [`    catch (cause) {
        originalFailure ??= cause;
        if (persistenceFailed) {`, `    catch (cause) {
        originalFailure ??= cause;
        // Patched (session diagnostics)
        try {
            const why = (e) => String((e && e.message) || e).slice(0, 400);
            console.error("[flop-agent-spend] session failed at stage " + stage + ": " + why(cause) + (cause && cause.cause ? " | cause: " + why(cause.cause) : ""));
        }
        catch { }
        if (persistenceFailed) {`],
];
const PATCH_GROUPS = [['Patched (optimistic open)', OPTIMISTIC], ['Patched (session diagnostics)', DIAGNOSTICS]];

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
    const orig = readFileSync(f, 'utf8');
    let src = orig;
    const applied = [];
    for (const [marker, edits] of PATCH_GROUPS) {
      if (src.includes(marker)) continue;
      for (const [before, after] of edits) {
        if (src.split(before).length !== 2) die(`${f}: the code to patch (${marker}) was not found exactly once; not patching`);
        src = src.replace(before, after);
      }
      applied.push(marker);
    }
    if (!applied.length) continue;
    // Check the result as the package loads it (same folder, .js, so its package.json module type applies).
    const check = f.replace(/\.js$/, '.patch-check.js');
    writeFileSync(check, src);
    const parses = spawnSync(process.execPath, ['--check', check]).status === 0;
    rmSync(check, { force: true });
    if (!parses) die(`${f}: patched file does not parse; left unpatched`);
    if (!existsSync(f + '.orig')) writeFileSync(f + '.orig', orig);
    writeFileSync(f, src);
    log(`patched ${f}: ${applied.join(', ')} (original kept as .orig)`);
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
  if (!/^5[1-9A-HJ-NP-Za-km-z]{47}$/.test(m.address || '') || !/^https:\/\/[a-z0-9.-]+(:\d{2,5})?$/i.test(m.endpoint || '') || !/^[a-z0-9./_-]+$/i.test(m.model || ''))
    die(`bad entry in ${minersFile}: ${JSON.stringify(m)}`);
}
const validMiner = (m) => /^5[1-9A-HJ-NP-Za-km-z]{47}$/.test(m.address || '') && /^https:\/\/[a-z0-9.-]+(:\d{2,5})?$/i.test(m.endpoint || '') && /^[a-z0-9./_-]+$/i.test(m.model || '');
const CATALOG = flag('--no-catalog') ? '' : (process.env.FLOP_SPEND_CATALOG ?? 'https://flop-catalog.firstset.xyz/v1/snapshot.json');
const CATALOG_MAX = Number(process.env.FLOP_SPEND_CATALOG_MAX || 15);
async function catalogMiners() {
  // Third-party data: every field is re-validated, and nothing from it is trusted beyond picking candidates.
  const snap = await (await fetch(CATALOG, { signal: AbortSignal.timeout(30_000) })).json();
  const out = [];
  for (const c of snap?.miners || []) {
    const ep = (c.endpoints || []).find((e) => e?.status === 'ok' && /^https:\/\/[a-z0-9.-]+(:\d{2,5})?$/i.test(e.origin || ''));
    const r = c.reliability || {}, settledN = Number(r.settled || 0), expired = Number(r.forceOpenExpired || 0);
    let min; try { min = Number(BigInt(c.minEscrow || '0')) / 1e18; } catch { continue; }
    const m = { name: ep ? new URL(ep.origin).host : '', model: c.model, address: c.account, endpoint: ep?.origin, fail: settledN + expired ? expired / (settledN + expired) : 1, settledN, min };
    if (c.status !== 'ok' || c.active !== true || !ep || !validMiner(m)) continue;
    if (Number(c.uptime?.ready24h || 0) < 0.8 || settledN < 50 || m.fail > 0.15 || min > MAX_FLOP) continue;
    out.push(m);
  }
  return out.sort((a, b) => a.fail - b.fail || b.settledN - a.settledN).slice(0, CATALOG_MAX)
    .map(({ name, model, address, endpoint }) => ({ name, model, address, endpoint, catalog: true }));
}
if (CATALOG && !opt('--only', '')) {
  try {
    const known = new Set(miners.map((m) => m.address));
    const extra = (await catalogMiners()).filter((m) => !known.has(m.address) && !exclude.has(m.address));
    miners = [...miners, ...extra];
    log(`catalog: +${extra.length} miners from ${new URL(CATALOG).hostname} (best ${CATALOG_MAX} that pass its uptime, settlement and price bars)`);
  } catch (e) { log(`catalog unreachable (${e.message}); using ${minersFile} only`); }
}
miners = miners.filter((m) => !exclude.has(m.address));
const ONLY = opt('--only', '');
if (ONLY) { miners = miners.filter((m) => m.name === ONLY); if (!miners.length) die(`--only ${ONLY}: no such miner in ${minersFile} (or it is excluded)`); }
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
log(`agent ${address}: ${flop(bal0).toFixed(4)} FLOP spendable, ${flop(v0).toFixed(4)} Agent vouchers; ${miners.length} miners, ${MAX_FLOP} to ${MAX_ESCROW} FLOP per run (each miner's minimum); chain fee multiplier ${(await feeMultiplier()).toFixed(2)}x (runs only at or below ${MAX_FEE_MULT}x)`);

// Recover escrow left in channels of earlier failed runs. Both calls are permissionless and refund the full
// escrow (minus the fee of the call): expireForceOpen once a miner has missed its ack deadline, timeout once an
// acknowledged channel passed its max duration without a settlement. Run with the CLI copy's own @polkadot/api.
const RECOVER_JS = `import { readFileSync } from 'node:fs';
import { ApiPromise, HttpProvider } from '@polkadot/api';
import { Keyring } from '@polkadot/keyring';
import { cryptoWaitReady } from '@polkadot/util-crypto';
const [rpc, keystore, dry, ...ids] = process.argv.slice(2);
const say = (o) => console.log(JSON.stringify(o));
await cryptoWaitReady();
const api = await ApiPromise.create({ provider: new HttpProvider(rpc, {}, 120000), noInitWarn: true });
const ks = JSON.parse(readFileSync(keystore, 'utf8'));
let pair = null, nonce = 0;
if (dry !== 'dry') {
  try {
    pair = new Keyring({ type: 'sr25519', ss58Format: 42 }).addFromJson(ks);
    pair.decodePkcs8(process.env.FLOP_KEYSTORE_PASS);
  } catch (e) { say({ id: null, status: 'cannot unlock the keystore: ' + String(e.message || e).slice(0, 120) }); process.exit(0); }
  nonce = (await api.rpc.system.accountNextIndex(pair.address)).toNumber();
}
const head = (await api.rpc.chain.getHeader()).number.toNumber();
for (const id of ids) {
  try {
    const o = await api.query.computeChannel.channels(id);
    if (o.isNone) { say({ id, status: 'closed' }); continue; }
    const c = o.unwrap();
    if (c.agent.toString() !== ks.address) { say({ id, status: 'not ours' }); continue; }
    const st = c.state;
    let call = null, due = 0;
    if (st.type === 'PendingAck') { due = st.asPendingAck.ackDeadline.toNumber(); call = 'expireForceOpen'; }
    else if (st.type === 'Open') { due = c.openedAt.toNumber() + c.sla.maxDuration.toNumber(); call = 'timeout'; }
    else { say({ id, status: 'state ' + st.type }); continue; }
    if (head <= due) { say({ id, status: 'wait', call, due, head }); continue; }
    if (!pair) { say({ id, status: 'due', call }); continue; }
    const hash = await api.tx.computeChannel[call](id).signAndSend(pair, { nonce: nonce++ });
    say({ id, status: 'submitted', call, tx: hash.toHex() });
  } catch (e) { say({ id, status: 'error', error: String(e.message || e).slice(0, 200) }); }
}
process.exit(0);
`;
async function recoverPending() {
  // A refund sent less than 30 min ago is left alone; the channel is dropped only once the chain shows it closed.
  const due = state.pending.filter((p) => !(p.sentAt && Date.now() - p.sentAt < 30 * 60_000));
  if (!due.length) return;
  const helper = join(CLI_DIR, 'recover-channels.mjs');
  writeFileSync(helper, RECOVER_JS);
  const r = await new Promise((resolve) => {
    const child = spawn(process.execPath, [helper, RPC, KEYSTORE, DRY ? 'dry' : 'live', ...due.map((p) => p.channel)],
      { cwd: CLI_DIR, env: { ...process.env, FLOP_KEYSTORE_PASS: pw || '' }, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { if (err.length < 4000) err += d; });
    const t = setTimeout(() => child.kill('SIGTERM'), 10 * 60_000);
    child.on('close', () => { clearTimeout(t); resolve(out || `{"id":null,"status":"helper failed"}`); if (!out) log(`recovery helper failed: ${(err.split('\n').find((l) => /Error/.test(l)) || err).trim().slice(0, 200)}`); });
  });
  for (const line of r.split('\n')) {
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.id === null) { log(`recover: ${o.status}`); continue; }
    const p = state.pending.find((x) => x.channel === o.id);
    if (!p) continue;
    if (o.status === 'submitted') { p.sentAt = Date.now(); log(`recover ${o.id}: ${o.call} sent (${p.escrow} FLOP back from ${p.miner}), tx ${o.tx}`); }
    else if (o.status === 'wait') log(`recover ${o.id}: ${o.call} possible after block ${o.due} (now ${o.head})`);
    else if (o.status === 'due') log(`recover ${o.id}: ${o.call} is due (dry run, not sent)`);
    else log(`recover ${o.id}: ${o.status}${o.error ? ` ${o.error}` : ''}`);
    if (['closed', 'not ours'].includes(o.status) || o.status.startsWith('state ')) state.pending = state.pending.filter((x) => x.channel !== o.id);
  }
  saveState(state);
}
await recoverPending();

// Health first: only miners the chain shows as actually serving and getting paid (all of them if none passes,
// or if the mailbox can't be read, so the filter never stops the agent on its own).
const health = new Map();
for (const m of miners) {
  const h = await healthOf(m); health.set(m.address, h);
  log(`health ${m.name}: ${h.ok === true ? 'ok' : h.ok === false ? 'SKIP' : 'unknown'}, ${h.why}`);
}
const healthy = ONLY ? miners : miners.filter((m) => health.get(m.address).ok !== false);
if (!healthy.length) log('health: no listed miner passes; trying the whole list');
const pool = healthy.length ? healthy : miners;

if (DRY) {
  for (const m of miners) log(`miner ${m.name} (${m.model}) ${m.endpoint}: ${(await alive(m.endpoint)) ? 'up (401)' : 'DOWN'}; asks at least ${(await minEscrowOf(m)) ?? '?'} FLOP; record ${JSON.stringify(state.miners[m.address] || {})}`);
  log(`dry run: CLI ${CLI_VERSION} patched and ready at ${bin}; nothing spent`);
  process.exit(0);
}

// How sessions open. 'auto' (the CLI default) takes the miner's signed standing offer when one fits, so the channel
// opens without waiting for the miner's ack, and falls back to a force-open otherwise. 'force' always force-opens:
// on 8 Dec 2026 every force-open timed out because miners' ack daemons were rate-limited by the public RPC.
const VIA = ['auto', 'offer', 'force'].includes(process.env.FLOP_SPEND_VIA) ? process.env.FLOP_SPEND_VIA : 'auto';
const rank = (m) => { const r = state.miners[m.address] || {}; return [-(r.ok || 0) * 2 + (r.streak || 0) * 3, health.get(m.address)?.fail ?? 0.5, miners.indexOf(m)]; };
let settled = 0, failsInRow = 0;
for (let run = 1; run <= RUNS; run++) {
  const bal = await freeBalance(pub);
  if (flop(bal) < MAX_FLOP + KEEP) { log(`stop: ${flop(bal).toFixed(4)} FLOP left, below ${MAX_FLOP} + ${KEEP} kept for fees`); break; }
  const budget = Math.min(MAX_ESCROW, flop(bal) - KEEP);
  const fm = await feeMultiplier();
  if (fm > MAX_FEE_MULT) { log(`stop: chain fee multiplier ${fm.toFixed(2)}x is above ${MAX_FEE_MULT}x; miners pause direct sessions while fees spike, so nothing was opened. Try again later`); break; }
  const now = Date.now();
  const order = [...pool].filter((m) => { const r = state.miners[m.address] || {}; return ONLY || !((r.streak || 0) >= 2 && now - (r.lastFail || 0) < 6 * 3600_000); })
    .sort((a, b) => { const x = rank(a), y = rank(b); return x[0] - y[0] || x[1] - y[1] || x[2] - y[2]; });
  let miner = null, escrow = MAX_FLOP;
  for (const m of order) {
    const min = await minEscrowOf(m);
    const need = Math.max(MAX_FLOP, min ?? 0);
    if (need > budget) { log(`miner ${m.name}: asks at least ${min} FLOP, above this run's budget ${budget.toFixed(4)} (--max-escrow ${MAX_ESCROW}); skipped`); continue; }
    if (!(await alive(m.endpoint))) { log(`miner ${m.name}: endpoint down, skipped`); continue; }
    miner = m; escrow = Math.ceil(need * 1e4) / 1e4; break;
  }
  if (!miner) { log('stop: no listed miner is up and affordable (or all failed twice in the last 6 h)'); break; }

  const vBefore = await agentVouchers(pub);
  const nonceBefore = (await accountInfo(pub)).nonce;
  const startBlock = await headBlock();
  log(`run ${run}/${RUNS}: ${escrow} FLOP to ${miner.name} (${miner.model}) at block ${startBlock}, via ${VIA}`);
  const r = await runCli(bin, KEYSTORE, pw, ['session', 'run', '--via', VIA, '--miner', miner.address, '--model', miner.model,
    '--endpoint', miner.endpoint, '--prompt', 'Say hello in exactly one word.', '--max-flop', String(escrow),
    '--max-tokens', '16', '--max-duration', String(MAX_DURATION), '--json'], RUN_TIMEOUT_MS);
  // Full CLI output per run, for diagnosis (the console line is cut). The password is never on the command line.
  const runLog = join(HOME, 'runs', `${new Date().toISOString().replace(/[:.]/g, '-')}-${miner.name}.log`);
  try { mkdirSync(dirname(runLog), { recursive: true }); writeFileSync(runLog, `exit ${r.code}\n--- stdout ---\n${r.out}\n--- stderr ---\n${r.err}\n`); } catch {}
  const j = lastJson(r.out) || {};
  const channel = (typeof j.channel === 'string' && /^0x[0-9a-f]{64}$/i.test(j.channel)) ? j.channel : channelOf(r.out + r.err);
  log(`  CLI exit ${r.code} (full output: ${runLog}): ${j.reply !== undefined ? `reply ${JSON.stringify(String(j.reply).slice(0, 40))}, ` : ''}${j.settle_tx ? `settle ${j.settle_tx}, ` : ''}${j.verified_turns !== undefined ? `verified turns ${j.verified_turns}, ` : ''}channel ${channel || '?'}${r.code ? `; ${(j.error?.message || j.message || r.err).toString().replace(/\s+/g, ' ').slice(0, 160)}` : ''}`);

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
    if (flop(v - vBefore) >= escrow * 0.99) { ok = true; break; }
    if (Date.now() > until) break;
    await new Promise((res) => setTimeout(res, 30_000));
  }
  const rec = state.miners[miner.address] || (state.miners[miner.address] = { name: miner.name, ok: 0, fail: 0, streak: 0 });
  if (ok) {
    settled++; failsInRow = 0; rec.ok++; rec.streak = 0;
    log(`  settled on chain: +${escrow} Agent vouchers`);
  } else {
    failsInRow++; rec.fail++; rec.streak = (rec.streak || 0) + 1; rec.lastFail = Date.now();
    if (channel && !state.pending.some((x) => x.channel === channel)) state.pending.push({ channel, startBlock, maxDuration: MAX_DURATION, miner: miner.name, escrow });
    log(`  not settled (no voucher within ${VERIFY_MS / 60000} min)${channel ? '; channel kept, its escrow is reclaimed once the chain allows' : ''}`);
  }
  saveState(state);
  if (failsInRow >= 3) { log('stop: 3 failed runs in a row; try again later'); break; }
}
await recoverPending();
const v1 = await agentVouchers(pub), bal1 = await freeBalance(pub);
log(`done: ${settled} settled; Agent vouchers ${flop(v0).toFixed(4)} -> ${flop(v1).toFixed(4)}; ${flop(bal1).toFixed(4)} FLOP spendable`);
log(`check it: https://testnet.flopscan.io/account/${address}`);
process.exit(settled ? 0 : 2);
