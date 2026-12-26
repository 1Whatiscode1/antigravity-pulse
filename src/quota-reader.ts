import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import type { QuotaBucket, QuotaSnapshot } from './types.js';

const execFileAsync = promisify(execFile);

const QUOTA_CACHE_TTL_MS = 5 * 60 * 1000; // 5 minutes — avoids aggressive polling
const EXEC_TIMEOUT_MS = 12_000;

let cachedSnapshot: QuotaSnapshot | null = null;
let cachedAtMs = 0;

export function getInstallCommand(): string {
  if (process.platform === 'win32') {
    return 'irm https://antigravity.google/cli/install.ps1 | iex';
  }
  return 'curl -fsSL https://antigravity.google/cli/install.sh | sh';
}

function findAgyBinary(): string | null {
  if (process.env.AGY_BIN && fs.existsSync(process.env.AGY_BIN)) {
    return process.env.AGY_BIN;
  }

  const home = os.homedir();
  const candidates: string[] =
    process.platform === 'win32'
      ? [
          path.join(process.env.LOCALAPPDATA || '', 'agy', 'bin', 'agy.exe'),
          path.join(home, '.local', 'bin', 'agy.exe'),
          path.join(home, '.antigravity', 'bin', 'agy.exe'),
          path.join(process.env.LOCALAPPDATA || '', 'Programs', 'antigravity', 'agy.exe'),
          path.join(process.env.LOCALAPPDATA || '', 'agy', 'agy.exe'),
          path.join(process.env.APPDATA || '', 'npm', 'agy.cmd'),
        ]
      : [
          path.join(home, '.local', 'bin', 'agy'),
          path.join(home, '.antigravity', 'bin', 'agy'),
          '/usr/local/bin/agy',
          '/opt/homebrew/bin/agy',
        ];

  for (const candidate of candidates) {
    if (candidate && fs.existsSync(candidate)) {
      return candidate;
    }
  }

  // Fallback to PATH lookup via execFile
  return process.platform === 'win32' ? 'agy.exe' : 'agy';
}

function isPlaceholderResetTime(iso: string | null | undefined): boolean {
  if (!iso) return true;
  if (iso.startsWith('1970-01-01') || iso.startsWith('0001-01-01')) return true;
  const parsed = Date.parse(iso);
  return Number.isNaN(parsed) || parsed <= 0;
}

function formatBucketLabel(id: string, groupName?: string): string {
  const raw = (id || groupName || 'Quota').trim();
  const lower = raw.toLowerCase();

  if (lower.includes('5h') || lower.includes('5_hour') || lower.includes('five_hour')) {
    return groupName ? `${groupName} · 5h` : '5h 窗口';
  }
  if (
    lower.includes('7d') ||
    lower.includes('7_day') ||
    lower.includes('week') ||
    lower.includes('weekly')
  ) {
    return groupName ? `${groupName} · 7d` : '7d 窗口';
  }
  if (lower.includes('daily') || lower.includes('24h')) {
    return groupName ? `${groupName} · 24h` : '24h 窗口';
  }

  const cleaned = raw
    .replace(/^models\//i, '')
    .replace(/[_-]+/g, ' ')
    .replace(/\b\w/g, (c) => c.toUpperCase());

  if (groupName && !cleaned.toLowerCase().includes(groupName.toLowerCase())) {
    return `${groupName} · ${cleaned}`;
  }
  return cleaned;
}

function normalizeFraction(raw: Record<string, unknown>): number | null {
  const candidates = [
    raw.remaining_fraction,
    raw.remainingFraction,
    raw.remaining,
    raw.fraction,
  ];
  for (const val of candidates) {
    if (typeof val === 'number' && Number.isFinite(val)) {
      if (val > 1 && val <= 100) return val / 100;
      return Math.max(0, Math.min(1, val));
    }
  }
  const pctCandidates = [raw.remaining_percent, raw.remainingPercent, raw.percent];
  for (const val of pctCandidates) {
    if (typeof val === 'number' && Number.isFinite(val)) {
      return Math.max(0, Math.min(1, val / 100));
    }
  }
  return null;
}

function parseAgyUsageJson(payload: unknown): { planName?: string; buckets: QuotaBucket[] } {
  const root = (payload ?? {}) as Record<string, unknown>;
  const commandObj = (root.command ?? root) as Record<string, unknown>;
  const data = (commandObj.data ?? root.data ?? root) as Record<string, unknown>;

  const planName =
    typeof data.plan === 'string'
      ? data.plan
      : typeof data.plan_name === 'string'
        ? data.plan_name
        : typeof data.tier === 'string'
          ? data.tier
          : undefined;

  const buckets: QuotaBucket[] = [];
  const seenIds = new Set<string>();

  const pushBucket = (b: Record<string, unknown>, groupLabel?: string) => {
    const frac = normalizeFraction(b);
    if (frac === null) return;

    const rawId = String(b.id ?? b.name ?? b.window ?? b.model_id ?? `bucket-${buckets.length}`);
    const resetRaw =
      typeof b.reset_time === 'string'
        ? b.reset_time
        : typeof b.resetTime === 'string'
          ? b.resetTime
          : null;
    const resetTime = isPlaceholderResetTime(resetRaw) ? null : resetRaw;

    const uniqueKey = `${groupLabel || ''}::${rawId}`;
    if (seenIds.has(uniqueKey)) return;
    seenIds.add(uniqueKey);

    buckets.push({
      id: rawId,
      label: formatBucketLabel(rawId, groupLabel),
      groupLabel,
      remainingFraction: frac,
      remainingPercent: Math.round(frac * 1000) / 10,
      resetTime,
    });
  };

  const groups = Array.isArray(data.groups) ? data.groups : [];
  for (const g of groups) {
    if (!g || typeof g !== 'object') continue;
    const groupObj = g as Record<string, unknown>;
    const groupName =
      typeof groupObj.name === 'string'
        ? groupObj.name
        : typeof groupObj.label === 'string'
          ? groupObj.label
          : typeof groupObj.id === 'string'
            ? groupObj.id
            : undefined;

    if (Array.isArray(groupObj.buckets)) {
      for (const b of groupObj.buckets) {
        if (b && typeof b === 'object') {
          pushBucket(b as Record<string, unknown>, groupName);
        }
      }
    } else {
      pushBucket(groupObj, undefined);
    }
  }

  if (buckets.length === 0 && Array.isArray(data.buckets)) {
    for (const b of data.buckets) {
      if (b && typeof b === 'object') {
        pushBucket(b as Record<string, unknown>, undefined);
      }
    }
  }

  return { planName, buckets };
}

export async function readQuotaSnapshot(forceRefresh = false): Promise<QuotaSnapshot> {
  const now = Date.now();
  if (!forceRefresh && cachedSnapshot && now - cachedAtMs < QUOTA_CACHE_TTL_MS) {
    return { ...cachedSnapshot, cached: true };
  }

  const installCommand = getInstallCommand();
  const bin = findAgyBinary();
  if (!bin) {
    return {
      status: 'cli_missing',
      source: 'none',
      buckets: [],
      fetchedAt: null,
      cached: false,
      installCommand,
    };
  }

  try {
    const { stdout } = await execFileAsync(bin, ['usage', '--json'], {
      timeout: EXEC_TIMEOUT_MS,
      windowsHide: true,
      maxBuffer: 1024 * 1024,
    });

    const trimmed = stdout.trim();
    const jsonStart = trimmed.indexOf('{');
    const jsonText = jsonStart >= 0 ? trimmed.slice(jsonStart) : trimmed;
    const parsed = JSON.parse(jsonText) as unknown;
    const { planName, buckets } = parseAgyUsageJson(parsed);

    const snapshot: QuotaSnapshot = {
      status: 'ok',
      source: 'agy-cli',
      planName,
      buckets,
      fetchedAt: new Date().toISOString(),
      cached: false,
      installCommand,
    };
    cachedSnapshot = snapshot;
    cachedAtMs = now;
    return snapshot;
  } catch (err: unknown) {
    const errorObj = err as NodeJS.ErrnoException & { stderr?: string; stdout?: string };
    const stderr = (errorObj.stderr || errorObj.message || '').trim();

    if (
      errorObj.code === 'ENOENT' ||
      /not recognized|cannot find|no such file/i.test(stderr)
    ) {
      return {
        status: 'cli_missing',
        source: 'none',
        buckets: [],
        fetchedAt: null,
        cached: false,
        installCommand,
      };
    }

    if (/not logged in|sign in|authenticate|unauthenticated|api key/i.test(stderr)) {
      return {
        status: 'not_logged_in',
        source: 'agy-cli',
        buckets: [],
        fetchedAt: new Date().toISOString(),
        cached: false,
        errorMessage: '请先在终端运行 `agy` 完成登录，再刷新额度。',
        installCommand,
      };
    }

    return {
      status: 'error',
      source: 'agy-cli',
      buckets: [],
      fetchedAt: new Date().toISOString(),
      cached: false,
      errorMessage: stderr.slice(0, 160) || '无法获取额度信息',
      installCommand,
    };
  }
}
