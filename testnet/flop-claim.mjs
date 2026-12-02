#!/usr/bin/env node
// flop-claim.mjs: claim the daily FLOP Testnet agent grant (10 test FLOP per address per 24 h).
//
//   node flop-claim.mjs [--keystore FILE] [--dry-run] [--technocore]
//
// --technocore (or FLOP_TECHNOCORE=1) also asks the TechnoCore faucet (faucet.technocore.chat), signed with the
// same key. It only counts if that faucet answers with a Testnet grant; a devnet answer is reported and ignored.
//
// It checks that faucet.flop.network serves FLOP Testnet with the pinned genesis, unlocks your encrypted
// keystore, signs "flop-faucet-agent/v1|<genesis>|<address>|<nonce>" with it and POSTs the claim to the
// faucet's agent-claim path. The key never leaves your machine; only the address, nonce and signature are sent.
//
// Keystore: --keystore FILE, or FLOP_KEYSTORE, or ~/.flop-testnet/agent.json.
// Password: FLOP_KEY_PASSWORD, or the file in FLOP_KEY_PASSWORD_FILE, or ~/.flop-testnet/.pw next to the
//           default keystore, or a hidden prompt.
// Exit codes: 0 granted by any lane (or dry run ok), 1 setup error, 2 not funded (cooldown, faucet empty, rejected).
//
// The claim format is not documented by Flop yet; it follows the community reports on
// flop-labs/network#1252, and the first grant with it was confirmed on chain on 25 Nov 2026.
// Never prints or writes the password, the secret key or a seed phrase.
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { get as httpsGet } from 'node:https';
import { Keyring } from '@polkadot/keyring';
import { cryptoWaitReady, signatureVerify } from '@polkadot/util-crypto';
import { u8aToHex, stringToU8a } from '@polkadot/util';

const FAUCET = (process.env.FLOP_FAUCET_URL || 'https://faucet.flop.network').replace(/\/+$/, '');
// FLOP Testnet genesis, from docs.flop.network/networks/testnet and the faucet's own /chain.
const GENESIS = '0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800';
const args = process.argv.slice(2);
const DRY = args.includes('--dry-run');
const TECHNOCORE = args.includes('--technocore') || process.env.FLOP_TECHNOCORE === '1';
const TECHNOCORE_URL = (process.env.FLOP_TECHNOCORE_URL || 'https://faucet.technocore.chat').replace(/\/+$/, '');
if (!TECHNOCORE_URL.startsWith('https://')) { console.error('error: FLOP_TECHNOCORE_URL must be https://'); process.exit(1); }
const ki = args.indexOf('--keystore');
if (ki >= 0 && !args[ki + 1]) { console.error('error: --keystore needs a file'); process.exit(1); }
const DEFAULT_HOME = join(homedir(), '.flop-testnet');
const KEYSTORE = (ki >= 0 && args[ki + 1]) || process.env.FLOP_KEYSTORE || join(DEFAULT_HOME, 'agent.json');

const die = (msg) => { console.error(`error: ${msg}`); process.exit(1); };

async function getJson(path) {
  let r;
  try { r = await fetch(FAUCET + path, { signal: AbortSignal.timeout(20000) }); }
  catch (e) { die(`${FAUCET}${path} unreachable (${e.cause?.code || e.name})`); }
  if (!r.ok) die(`${path} answered HTTP ${r.status}`);
  return r.json();
}

function promptHidden(question) {
  return new Promise((resolve) => {
    if (!process.stdin.isTTY) die('no password: set FLOP_KEY_PASSWORD or FLOP_KEY_PASSWORD_FILE');
    const rl = createInterface({ input: process.stdin, output: process.stdout, terminal: true });
    rl._writeToOutput = (s) => { if (s.includes(question)) process.stdout.write(s); };
    rl.question(question, (answer) => { rl.close(); process.stdout.write('\n'); resolve(answer); });
  });
}

async function password() {
  if (process.env.FLOP_KEY_PASSWORD) return process.env.FLOP_KEY_PASSWORD;
  const file = process.env.FLOP_KEY_PASSWORD_FILE || (KEYSTORE === join(DEFAULT_HOME, 'agent.json') ? join(DEFAULT_HOME, '.pw') : null);
  if (file) {
    try { return readFileSync(file, 'utf8').replace(/\r?\n$/, ''); }
    catch { if (process.env.FLOP_KEY_PASSWORD_FILE) die(`cannot read ${file}`); }
  }
  return promptHidden('Keystore password: ');
}

const chain = await getJson('/chain');
if (chain.network !== 'testnet' || (chain.genesisHash || '').toLowerCase() !== GENESIS) {
  die(`faucet is not on FLOP Testnet (network=${chain.network}, genesis=${chain.genesisHash}); not claiming`);
}
const limits = await getJson('/limits');
const f = limits.faucet || {};
console.log(`faucet: ${f.status}, balance ${f.balanceFlop} FLOP, agent grant ${f.agent?.grantFlop} FLOP every ${(f.agent?.cooldownSeconds || 0) / 3600} h, pending ${f.pendingGrants}`);
if (f.status !== 'open' && !DRY) { console.log(`not funded: faucet status is "${f.status}"; try later`); process.exit(2); }
const claimPath = f.agent?.claimPath || '/v1/testnet/agent-claims';
if (!/^\/[A-Za-z0-9/_-]+$/.test(claimPath)) die(`unexpected claim path from /limits: ${claimPath}`);

let keystore;
try { keystore = JSON.parse(readFileSync(KEYSTORE, 'utf8')); }
catch { die(`no readable keystore at ${KEYSTORE} (create one with: npx @flop-labs/cli flop keys generate --type sr25519 --out ${KEYSTORE} --password-env FLOP_KEY_PASSWORD)`); }

await cryptoWaitReady();
const pair = new Keyring({ type: 'sr25519', ss58Format: 42 }).addFromJson(keystore);
let pw = await password();
try { pair.decodePkcs8(pw); } catch { die('could not unlock the keystore with that password'); }
pw = null;
const address = pair.address;
if (keystore.address && keystore.address !== address) die(`keystore address ${keystore.address} does not match its key (${address})`);

const nonce = String(Date.now());
const message = `flop-faucet-agent/v1|${GENESIS}|${address}|${nonce}`;
const signature = u8aToHex(pair.sign(stringToU8a(message)));
// The TechnoCore lane signs "fund|<address>|<nonce>" with the same key (a canonical 1-19 digit nonce).
const tcMessage = `fund|${address}|${nonce}`;
const tcSignature = TECHNOCORE ? u8aToHex(pair.sign(stringToU8a(tcMessage))) : null;
pair.lock();
if (!signatureVerify(message, signature, address).isValid) die('local signature check failed');
if (TECHNOCORE && !signatureVerify(tcMessage, tcSignature, address).isValid) die('local TechnoCore signature check failed');
console.log(`agent ${address}: claim signed (${pair.type}, nonce ${nonce}), verified locally`);
if (DRY) {
  if (TECHNOCORE) console.log(`TechnoCore lane: ${chain.technocoreBot ? `listed by the faucet (room ${chain.technocoreBot.room})` : 'not listed by the faucet, would be skipped'}`);
  console.log('dry run: nothing sent');
  process.exit(0);
}

const sleep = (ms) => new Promise((res) => setTimeout(res, ms));
const ATTEMPTS = 6;

// Under load the faucet times out, answers grant_pending ("retry the original request later") or faucet_busy (queue
// full, "did not reach the faucet"). Resending the
// same signed request (same nonce) is what it asks for, so the script does that for about five minutes.
async function officialClaim() {
  let r, body;
  for (let attempt = 1; ; attempt++) {
    let wait = 0;
    try {
      r = await fetch(FAUCET + claimPath, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ address, nonce, signature }),
        signal: AbortSignal.timeout(60000),
      });
      const text = await r.text();
      try { body = JSON.parse(text); } catch { body = { raw: text.slice(0, 300) }; }
      // grant_pending: resend the same claim, as the faucet asks. faucet_busy: the claim queue was full and the
      // attempt "did not reach the faucet", so resending it is equally safe.
      if (body.reason === 'grant_pending' || body.reason === 'faucet_busy') wait = Math.min(Math.max(+body.retryAfterSeconds || 60, 10), 180);
    } catch (e) {
      if (attempt >= ATTEMPTS) { console.log(`not funded: faucet unreachable (${e.cause?.code || e.name}); the grant may still land, check the explorer`); return false; }
      wait = 30;
      console.log(`faucet slow (${e.cause?.code || e.name}), resending the same claim in ${wait} s (attempt ${attempt}/${ATTEMPTS})`);
    }
    if (!wait) break;
    if (attempt >= ATTEMPTS) break;
    if (body && r?.status) console.log(`faucet busy (${body.reason || body.error}), resending the same claim in ${wait} s (attempt ${attempt}/${ATTEMPTS})`);
    body = null;
    await sleep(wait * 1000);
  }
  if (!body) { console.log('not funded: no answer from the faucet; the grant may still land, check the explorer'); return false; }
  if (r.ok && body.success) {
    console.log(`OK: ${body.amount} FLOP (${body.tier}), status ${body.status}, tx ${body.txHash}`);
    return true;
  }
  const hints = {
    address_cooldown: 'this address already claimed in the last 24 h',
    ip_cooldown: 'this IP already claimed in the last 24 h',
    low_balance: 'the faucet is out of funds; retry later',
    claim_signature_invalid: 'signature rejected; the claim format may have changed, check flop-labs/network',
    grant_pending: 'the faucet is still processing this claim; it may land, check the explorer or run again later',
    faucet_busy: 'the claim queue was full and this attempt did not reach the faucet; run again later',
    agent_spend_missing: 'the next grant needs the previous one spent through the Testnet gateway first (rolloverRequiresSpend); no public way to spend yet',
  };
  const code = body.code || body.reason || body.error || '';
  console.log(`not funded: HTTP ${r.status} ${JSON.stringify(body)}${hints[code] ? `  -> ${hints[code]}` : ''}`);
  return false;
}

// Plain HTTPS GET. Node's fetch() adds Sec-Fetch-* headers, which the TechnoCore faucet refuses as a browser.
function agentGet(url) {
  return new Promise((resolve) => {
    const req = httpsGet(url, { headers: { 'user-agent': 'flop-claim/1.1' }, timeout: 60000 }, (res) => {
      let data = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { if (data.length < 4000) data += c; });
      res.on('end', () => resolve({ status: res.statusCode, text: data.trim() }));
    });
    req.on('timeout', () => req.destroy(new Error('timeout')));
    req.on('error', (e) => resolve({ status: 0, text: `unreachable (${e.code || e.message})` }));
  });
}

// Opt-in second lane. It only counts as a grant when the reply says it funded Testnet FLOP to this address; on
// 25 Nov 2026 this endpoint still paid devnet FLOP, which has no use on Testnet, so the script says so and moves on.
async function technocoreClaim() {
  if (!chain.technocoreBot) { console.log('TechnoCore lane: not listed by the Testnet faucet (/chain); skipped'); return false; }
  const { status, text } = await agentGet(`${TECHNOCORE_URL}/faucet/fund/${address}/${nonce}/${tcSignature}`);
  const line = text.replace(/\s+/g, ' ').slice(0, 300);
  // A grant reads "funded <amount> <network> FLOP (...) -> <address> tx 0x... next <time>".
  const m = /^funded\s+([\d.]+)\s+(\w+)\s+FLOP\b/i.exec(text);
  if (status === 200 && m && m[2].toLowerCase() === 'testnet' && text.includes(address)) { console.log(`OK (TechnoCore): ${line}`); return true; }
  if (m) { console.log(`TechnoCore lane: paid ${m[1]} ${m[2]} FLOP, not Testnet FLOP; ignored`); return false; }
  console.log(`TechnoCore lane: not funded: HTTP ${status} ${line}`);
  return false;
}

let granted = await officialClaim();
if (TECHNOCORE) granted = (await technocoreClaim()) || granted;
if (granted) console.log(`check it: https://testnet.flopscan.io/account/${address}`);
process.exit(granted ? 0 : 2);
