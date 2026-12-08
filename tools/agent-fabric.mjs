#!/usr/bin/env node
import fs from 'node:fs/promises';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_MANIFEST = path.join(ROOT, 'config', 'agent-fabric.json');

export async function loadFabric(file = DEFAULT_MANIFEST) {
  const raw = JSON.parse(await fs.readFile(path.resolve(file), 'utf8'));
  if (!raw || raw.version !== 1 || !Array.isArray(raw.agents)) throw new Error('invalid_agent_fabric_manifest');
  const ids = new Set();
  for (const agent of raw.agents) {
    if (!/^[a-z0-9][a-z0-9-]{1,63}$/.test(String(agent.id || ''))) throw new Error('invalid_agent_id');
    if (ids.has(agent.id)) throw new Error(`duplicate_agent_id:${agent.id}`);
    ids.add(agent.id);
    if (!Array.isArray(agent.command) || agent.command.length < 2) throw new Error(`invalid_agent_command:${agent.id}`);
    if (!['read_only', 'draft', 'write', 'financial'].includes(agent.access)) throw new Error(`invalid_agent_access:${agent.id}`);
    if (!['none', 'one_public_url', 'passthrough'].includes(agent.args)) throw new Error(`invalid_agent_args:${agent.id}`);
    if (agent.timeout_ms != null && (!Number.isFinite(Number(agent.timeout_ms)) || Number(agent.timeout_ms) < 1000 || Number(agent.timeout_ms) > 600000)) throw new Error(`invalid_agent_timeout:${agent.id}`);
  }
  return raw;
}

export function publicUrlArg(value) {
  let u;
  try { u = new URL(String(value || '')); } catch { throw new Error('public_url_required'); }
  if (!['http:', 'https:'].includes(u.protocol)) throw new Error('public_http_url_required');
  if (u.username || u.password || u.hash) throw new Error('credentials_or_fragment_not_allowed');
  const host = u.hostname.replace(/^\[|\]$/g, '').toLowerCase();
  if (!host || host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local')) throw new Error('local_target_not_allowed');
  if (/^(127\.|10\.|0\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(host)) throw new Error('private_target_not_allowed');
  return u.href;
}

export function normalizeAgentArgs(agent, args = []) {
  const values = args.map((x) => String(x));
  if (agent.args === 'none') {
    if (values.length) throw new Error('agent_accepts_no_arguments');
    return [];
  }
  if (agent.args === 'one_public_url') {
    if (values.length !== 1) throw new Error('agent_requires_one_public_url');
    return [publicUrlArg(values[0])];
  }
  if (values.some((x) => x.includes('\u0000'))) throw new Error('nul_argument_rejected');
  return values.slice(0, 20).map((x) => x.slice(0, 2048));
}

export function executionDecision(agent, env = process.env) {
  if (agent.access === 'financial') return { allowed: false, reason: 'financial_execution_blocked' };
  if (agent.access === 'write' && String(env.OSA_AGENT_ALLOW_WRITE || '') !== '1') return { allowed: false, reason: 'write_gate_closed' };
  return { allowed: true, reason: agent.access === 'write' ? 'write_gate_open' : 'safe_class' };
}

function boundedNumber(value, fallback, min, max) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.trunc(n)));
}

export async function runAgent(agent, args = [], { env = process.env, cwd = ROOT, timeoutMs, maxOutputBytes } = {}) {
  const decision = executionDecision(agent, env);
  if (!decision.allowed) return { ok: false, blocked: true, agent: agent.id, reason: decision.reason };
  if (agent.enabled !== true && String(env.OSA_AGENT_ALLOW_DISABLED || '') !== '1') {
    return { ok: false, blocked: true, agent: agent.id, reason: 'agent_disabled' };
  }
  const safeArgs = normalizeAgentArgs(agent, args);
  const command = agent.command.map(String);
  const executable = command[0];
  const commandArgs = [...command.slice(1), ...safeArgs];
  const timeout = boundedNumber(timeoutMs, 120000, 1000, 600000);
  const maxBytes = boundedNumber(maxOutputBytes, 1024 * 1024, 4096, 4 * 1024 * 1024);
  const started = Date.now();

  return await new Promise((resolve) => {
    const child = spawn(executable, commandArgs, {
      cwd,
      env: { ...env },
      shell: false,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = Buffer.alloc(0);
    let stderr = Buffer.alloc(0);
    let killedForOutput = false;
    let timedOut = false;
    const append = (current, chunk) => {
      const next = Buffer.concat([current, Buffer.from(chunk)]);
      if (next.length > maxBytes) {
        killedForOutput = true;
        child.kill('SIGTERM');
        return next.subarray(0, maxBytes);
      }
      return next;
    };
    child.stdout.on('data', (chunk) => { stdout = append(stdout, chunk); });
    child.stderr.on('data', (chunk) => { stderr = append(stderr, chunk); });
    const timer = setTimeout(() => { timedOut = true; child.kill('SIGTERM'); }, timeout);
    child.on('error', (err) => {
      clearTimeout(timer);
      resolve({ ok: false, agent: agent.id, error: String(err?.message || err), duration_ms: Date.now() - started });
    });
    child.on('close', (code, signal) => {
      clearTimeout(timer);
      resolve({
        ok: code === 0 && !timedOut && !killedForOutput,
        agent: agent.id,
        exit_code: code,
        signal,
        timed_out: timedOut,
        output_truncated: killedForOutput,
        duration_ms: Date.now() - started,
        stdout: stdout.toString('utf8').trim(),
        stderr: stderr.toString('utf8').trim(),
      });
    });
  });
}

export function planForGoal(goal, agents) {
  const text = String(goal || '').toLowerCase();
  const wanted = [];
  const add = (id, why) => {
    const agent = agents.find((x) => x.id === id);
    if (agent && !wanted.some((x) => x.id === id)) {
      wanted.push({ id, why, requires_args: agent.args !== 'none', enabled: agent.enabled === true, access: agent.access });
    }
  };

  const taskmarketWork = /taskmarket|basedagents|base mainnet|usdc task|x402 task|zero[- ]spend|revenue\.market\.taskmarket/.test(text);
  const makefunWork = /make\.fun|makefun|revenue\.market\.makefun/.test(text);
  const githubBountyWork = /github\s*\/\s*algora|github.*bounty|algora|revenue\.market\.github_algora/.test(text);
  const superteamWork = /superteam|revenue\.market\.superteam/.test(text);
  const specificPaidMarket = taskmarketWork || makefunWork || githubBountyWork || superteamWork;
  const genericPaidMarket = /funded task|paid task|first dollar|microtask|best revenue path|monetizable opportunit|revenue pipeline|advance verified revenue|time-to-cash|worldwide paid/.test(text) && !specificPaidMarket;
  const explicitPaidMarket = specificPaidMarket || genericPaidMarket;
  const settlementCheck = /payment|settlement|payout|wallet|revenue truth|canonical revenue|paid\b/.test(text);
  const prospectWork = /lead|prospect|outreach|buyer|sales|mcp|endpoint|conversion/.test(text);

  if (taskmarketWork) {
    add('taskmarket-scout', 'read official Base/Tempo mainnet funded task state directly, including newest low-competition work');
    add('taskmarket-first-cash', 'settle earned Claim cash first; otherwise acquire and deliver at most one safe zero-stake exclusive Claim');
    add('taskmarket-lifecycle', 'close free Claim settlement actions and surface revision requests before opening more contest work');
    add('taskmarket-worker', 'fallback to at most one verified TaskMarket bounty after capability and payment gates pass');
  }

  if (makefunWork) {
    add('makefun-scout', 'read official make.fun competitions and rank zero-fee executable bounties');
    add('makefun-auto-worker', 'select, build and submit at most one truthful zero-fee make.fun entry using a real multi-turn transcript and the existing account');
  }

  if (githubBountyWork) {
    add('github-bounty-worker', 'run the tested GitHub/Algora bounty hunter and create one external attempt only when authenticated write access and a verified preparation both exist');
  }

  if (superteamWork) {
    add('superteam-revenue-worker', 'discover official agent-eligible Superteam work and submit only when a protected existing agent credential and a verified self-contained deliverable are available');
  }

  if (genericPaidMarket) {
    add('taskmarket-scout', 'read official Base/Tempo mainnet funded task state directly, including newest low-competition work');
    add('taskmarket-first-cash', 'prefer exclusive zero-stake Claim work and settle earned Claim cash before opening new work');
    add('taskmarket-lifecycle', 'close free Claim settlement actions and surface revisions');
    add('makefun-scout', 'read official make.fun competitions and rank zero-fee work by paid-place economics before committing build time');
    add('makefun-auto-worker', 'attempt one current zero-fee make.fun opportunity end-to-end without manual slug handoff');
    add('taskmarket-worker', 'fallback to one verified open-contest bounty only after the first-cash lane finds no exclusive Claim');
    add('superteam-revenue-worker', 'discover official agent-eligible Superteam work and submit only when a protected existing agent credential and a verified self-contained deliverable are available');
    add('github-bounty-worker', 'run the tested GitHub/Algora bounty hunter and create an external attempt only when authenticated write access and a verified preparation both exist');
  }

  if (/\bnear\b|agent market|mcp\/api preflight|cross-owner|وكيل.*سوق|سوق.*وكيل/.test(text)) {
    add('near-market-scout', 'verify current NEAR Agent Market demand before listing or building');
    add('near-listing-spec', 'reuse the existing MCP preflight capability as a narrow sellable listing');
  }

  if (/revenue|sales|lead|money|cash|عميل|دخل|فلوس|ايراد|إيراد/.test(text) && !explicitPaidMarket) {
    add('revenue-scout', 'collect broad market evidence only when the goal is not already tied to a specific paid marketplace');
  }

  if (prospectWork) {
    add('lead-auditor', 'prove a prospect problem before outreach');
    add('mcp-verifier', 'verify a technical offer or endpoint before selling');
  }

  if (settlementCheck) {
    add('payment-watch', 'legacy supplemental signal only; canonical settlement must come from payment ledgers');
  }

  if (/health|runtime|browser|server|خادم|سيرفر|متصفح|عطل/.test(text)) {
    add('browser-health', 'check browser/runtime health');
    add('watchdog', 'surface the smallest operational blocker');
  }

  if (/self[- ]?heal|repair|fix|bug|incident|failure|failed|crash|exception|rollback|root cause|اصلح|إصلاح|عطل/.test(text)) {
    add('self-healing-engineer', 'diagnose the root cause, patch in an isolated worktree, run deterministic verification, and push only verified repairs');
  }

  if (!specificPaidMarket && /bounty|superteam|algora|laborx|layer3|marketplace|worldwide paid|مهمة|باونتي|مكاف|سوق/.test(text)) {
    add('makefun-scout', 'rank live make.fun coding competitions, preferring zero-fee entry');
    add('github-bounty-worker', 'attempt a tested GitHub/Algora bounty only when the authenticated write gate is valid');
    add('browser-market-scout', 'read public marketplace pages through the hardened Chromium runtime without account actions');
    if (/submit|apply|application|proposal|bid|send|تقديم|ارسال|إرسال/.test(text)) {
      add('browser-market-writer', 'execute only an explicit registry-defined submission recipe after authenticated-session and gate verification');
    }
  }

  if (superteamWork || (!specificPaidMarket && /bounty|superteam|مهمة|باونتي|مكاف/.test(text))) {
    add('superteam-builder', 'prepare a focused bounty artifact');
    add('superteam-submitter', 'submit only after write gate and platform prerequisites are satisfied');
  }

  if (/media|marketing|content|محتوى|تسويق/.test(text)) add('media-worker', 'prepare factual marketing support without auto-publishing');
  return wanted.length ? wanted : agents.filter((x) => x.enabled).map((x) => ({ id: x.id, why: 'available default agent', requires_args: x.args !== 'none', enabled: true, access: x.access }));
}

async function main() {
  const fabric = await loadFabric();
  const [cmd = 'list', ...rest] = process.argv.slice(2);
  if (cmd === 'list' || cmd === 'status') {
    const rows = fabric.agents.map((a) => ({ id: a.id, name: a.name, domain: a.domain, access: a.access, enabled: a.enabled, revenue_impact: a.revenue_impact, args: a.args, decision: executionDecision(a).reason }));
    console.log(JSON.stringify({ ok: true, policy: fabric.policy, agents: rows }, null, 2));
    return;
  }
  if (cmd === 'plan') {
    console.log(JSON.stringify({ ok: true, goal: rest.join(' '), plan: planForGoal(rest.join(' '), fabric.agents) }, null, 2));
    return;
  }
  if (cmd === 'run') {
    const [id, ...args] = rest;
    const agent = fabric.agents.find((x) => x.id === id);
    if (!agent) throw new Error(`unknown_agent:${id || ''}`);
    const result = await runAgent(agent, args, {
      timeoutMs: agent.timeout_ms ?? fabric.policy?.default_timeout_ms,
      maxOutputBytes: fabric.policy?.max_output_bytes,
    });
    console.log(JSON.stringify(result, null, 2));
    if (!result.ok) process.exitCode = result.blocked ? 3 : 1;
    return;
  }
  throw new Error('usage: agent-fabric.mjs [list|status|plan <goal>|run <agent-id> [args...]]');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((err) => {
    console.error(JSON.stringify({ ok: false, error: String(err?.message || err) }));
    process.exitCode = 1;
  });
}
