#!/usr/bin/env node
// [custom:remote-agents]
// Idempotent host patch for ds-harness-remote v0.6.x adding two strictly read-only quota RPCs:
//   1. codex.app.call("account/rateLimits/read", {}) -> live 5h & 7d Codex rate limits
//   2. agent.acp.call("dsh/quotaStatus", { backend?, refresh? }) -> live 5h & weekly Antigravity usage
// Safe to re-run; creates a one-time .bak-pre-quota backup and validates syntax with `node --check`.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";

const MARKER = "/* [custom:remote-quota-v1] */";
const defaultTarget = path.join(
  process.env.USERPROFILE || process.env.HOME || "",
  ".dsh",
  "profiles",
  "desktop",
  "node_modules",
  "ds-harness-remote",
  "dist",
  "index.js"
);
const target = process.argv[2] || defaultTarget;

if (!fs.existsSync(target)) {
  console.error(`Target not found: ${target}`);
  process.exit(1);
}

let src = fs.readFileSync(target, "utf8");
if (src.includes(MARKER)) {
  console.log(`Already patched: ${target}`);
  process.exit(0);
}

const backup = `${target}.bak-pre-quota`;
if (!fs.existsSync(backup)) {
  fs.copyFileSync(target, backup);
  console.log(`Backup written: ${backup}`);
}

function replaceOnce(input, search, replacement, label) {
  const idx = input.indexOf(search);
  if (idx === -1) {
    throw new Error(`Anchor not found for ${label}: ${search.slice(0, 80)}`);
  }
  if (input.indexOf(search, idx + search.length) !== -1) {
    throw new Error(`Anchor matched multiple times for ${label}`);
  }
  return input.slice(0, idx) + replacement + input.slice(idx + search.length);
}

// 1. Codex schema allowlist: allow account/rateLimits/read
src = replaceOnce(
  src,
  `  "account/read": external_exports.object({ refreshToken: external_exports.literal(false).optional() }).strict(),`,
  `  ${MARKER}
  "account/read": external_exports.object({ refreshToken: external_exports.literal(false).optional() }).strict(),
  "account/rateLimits/read": external_exports.object({}).strict(),`,
  "codex schemas2"
);

// 2. Codex callInternal handler + sanitizer
src = replaceOnce(
  src,
  `    if (call.method === "account/read") {
      return sanitizeAccount(await this.callUpstream(call.method, call.params));
    }`,
  `    if (call.method === "account/read") {
      return sanitizeAccount(await this.callUpstream(call.method, call.params));
    }
    if (call.method === "account/rateLimits/read") {
      const raw = await this.callUpstream(call.method, call.params);
      return sanitizeCodexRateLimits(raw);
    }`,
  "codex callInternal"
);

src = replaceOnce(
  src,
  `function sanitizeAccount(result) {`,
  `function sanitizeCodexRateLimitWindow(win) {
  if (!isRecord14(win)) return null;
  return {
    usedPercent: typeof win.usedPercent === "number" && Number.isFinite(win.usedPercent) ? win.usedPercent : 0,
    windowDurationMins: typeof win.windowDurationMins === "number" && Number.isFinite(win.windowDurationMins) ? win.windowDurationMins : null,
    resetsAt: typeof win.resetsAt === "number" && Number.isFinite(win.resetsAt) ? win.resetsAt : null
  };
}
function sanitizeCodexRateLimitEntry(entry) {
  if (!isRecord14(entry)) return null;
  return {
    limitId: typeof entry.limitId === "string" ? entry.limitId : null,
    limitName: typeof entry.limitName === "string" ? entry.limitName : null,
    planType: typeof entry.planType === "string" ? entry.planType : null,
    primary: sanitizeCodexRateLimitWindow(entry.primary),
    secondary: sanitizeCodexRateLimitWindow(entry.secondary),
    credits: isRecord14(entry.credits) ? {
      hasCredits: entry.credits.hasCredits === true,
      unlimited: entry.credits.unlimited === true,
      balance: typeof entry.credits.balance === "string" || typeof entry.credits.balance === "number" ? String(entry.credits.balance) : "0"
    } : null
  };
}
function sanitizeCodexRateLimits(result) {
  if (!isRecord14(result)) return { fetchedAt: Date.now(), rateLimits: null };
  const byId = {};
  if (isRecord14(result.rateLimitsByLimitId)) {
    for (const [k, v] of Object.entries(result.rateLimitsByLimitId)) {
      const cleaned = sanitizeCodexRateLimitEntry(v);
      if (cleaned) byId[k] = cleaned;
    }
  }
  return {
    fetchedAt: Date.now(),
    ordinaryUsageAllowed: result.ordinaryUsageAllowed !== false,
    rateLimits: sanitizeCodexRateLimitEntry(result.rateLimits),
    rateLimitsByLimitId: byId
  };
}
function sanitizeAccount(result) {`,
  "codex sanitizeCodexRateLimits"
);

// 3. ACP schema allowlist: allow dsh/quotaStatus
src = replaceOnce(
  src,
  `  "dsh/workspaceList": external_exports.object({
    backend: backendId.optional()
  }).strict().optional(),`,
  `  "dsh/workspaceList": external_exports.object({
    backend: backendId.optional()
  }).strict().optional(),
  "dsh/quotaStatus": external_exports.object({
    backend: backendId.optional(),
    refresh: external_exports.boolean().optional()
  }).strict().optional(),`,
  "acp schemas"
);

// 4. ACP sessionIdFromParams: mark dsh/quotaStatus as session-less
src = replaceOnce(
  src,
  `method === "dsh/workspaceList" ||`,
  `method === "dsh/workspaceList" || method === "dsh/quotaStatus" ||`,
  "acp sessionIdFromParams"
);

// 5. Antigravity quota reader helper (cached 15s on host unless refresh=true)
src = replaceOnce(
  src,
  `async function readAgyModels(binary) {`,
  `var _agyQuotaCache = /* @__PURE__ */ new Map();
async function readAgyQuota(binary, forceRefresh = false) {
  const key = String(binary || "agy");
  const cached = _agyQuotaCache.get(key);
  if (!forceRefresh && cached && Date.now() - cached.fetchedAt < 15e3) {
    return cached;
  }
  const result = await exec2(binary, ["usage", "--json"], {
    timeout: 2e4,
    maxBuffer: 1024 * 1024,
    encoding: "utf8",
    windowsHide: true
  });
  const text = String(result.stdout || "").trim();
  const parsed = JSON.parse(text);
  const data = parsed?.command?.data ?? parsed?.data ?? parsed ?? {};
  const groups = Array.isArray(data.groups) ? data.groups.map((g) => ({
    name: typeof g?.name === "string" ? g.name : "",
    description: typeof g?.description === "string" ? g.description : "",
    buckets: Array.isArray(g?.buckets) ? g.buckets.map((b) => ({
      id: typeof b?.id === "string" ? b.id : "",
      name: typeof b?.name === "string" ? b.name : "",
      window: typeof b?.window === "string" ? b.window : "",
      remainingFraction: typeof b?.remaining_fraction === "number" && Number.isFinite(b.remaining_fraction) ? b.remaining_fraction : null,
      resetTime: typeof b?.reset_time === "string" ? b.reset_time : null,
      disabled: b?.disabled === true,
      description: typeof b?.description === "string" ? b.description : ""
    })) : []
  })) : [];
  const payload = {
    fetchedAt: Date.now(),
    description: typeof data.description === "string" ? data.description : "",
    groups
  };
  _agyQuotaCache.set(key, payload);
  return payload;
}
async function readAgyModels(binary) {`,
  "readAgyQuota helper"
);

// 6. ACP callInternal handler for dsh/quotaStatus
src = replaceOnce(
  src,
  `    if (call.method === "dsh/directoryList") {
      return this.listDirectory(String(call.params.path));
    }`,
  `    if (call.method === "dsh/quotaStatus") {
      const requestedBackend = typeof call.params?.backend === "string" ? call.params.backend : this.defaultBackend();
      const refresh = call.params?.refresh === true;
      let binary = "agy";
      try {
        const client = this.requireAcp(requestedBackend);
        if (typeof client?.binary === "string" && client.binary.length > 0) binary = client.binary;
      } catch {}
      return readAgyQuota(resolveAntigravityBinary(binary), refresh);
    }
    if (call.method === "dsh/directoryList") {
      return this.listDirectory(String(call.params.path));
    }`,
  "acp callInternal dsh/quotaStatus"
);

// Validate syntax in temp file before overwriting target
const tmp = `${target}.tmp-quota-check.mjs`;
fs.writeFileSync(tmp, src, "utf8");
try {
  execFileSync(process.execPath, ["--check", tmp], { stdio: "pipe" });
} catch (err) {
  fs.unlinkSync(tmp);
  console.error("Syntax check failed! Original file untouched.");
  console.error(err.stderr?.toString() || err.message);
  process.exit(1);
}
fs.renameSync(tmp, target);
console.log(`Patched and syntax-verified: ${target}`);
