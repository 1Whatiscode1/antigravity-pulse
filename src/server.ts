import { spawn, type ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { readContextSnapshot } from './context-reader.js';
import { readQuotaSnapshot } from './quota-reader.js';
import type { PulseSnapshot } from './types.js';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const APP_URI = 'ui://pulse/hud.html';
const APP_MIME = 'text/html;profile=mcp-app';

function loadAppHtml(): string {
  const envPath = process.env.PULSE_APP_HTML;
  const candidates = [
    envPath,
    path.join(__dirname, 'index.html'),
    path.join(__dirname, '..', 'dist', 'index.html'),
  ].filter((p): p is string => Boolean(p));

  for (const filePath of candidates) {
    if (fs.existsSync(filePath)) {
      return fs.readFileSync(filePath, 'utf8');
    }
  }

  return `<!doctype html><html><body><p>Antigravity Pulse UI bundle not found. Run <code>npm run build</code>.</p></body></html>`;
}

function formatTokens(n: number): string {
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(2)}M`;
  if (n >= 1_000) return `${(n / 1_000).toFixed(1)}K`;
  return String(n);
}

async function buildSnapshot(
  conversationId?: string,
  forceQuotaRefresh = false,
): Promise<PulseSnapshot> {
  const [context, quota] = await Promise.all([
    Promise.resolve(readContextSnapshot(conversationId)),
    readQuotaSnapshot(forceQuotaRefresh),
  ]);

  return {
    context,
    quota,
    platform: process.platform,
    timestamp: new Date().toISOString(),
  };
}

function formatTextSummary(snapshot: PulseSnapshot): string {
  const parts: string[] = [];
  const { context, quota } = snapshot;

  if (context.available) {
    const cacheStr =
      context.cacheHitRate !== null ? `, cache hit ${context.cacheHitRate}%` : '';
    parts.push(
      `Context (${context.modelLabel}): ${formatTokens(context.activeContextTokens)} / ${formatTokens(context.contextWindow)} (${context.usagePercent}%${cacheStr}, ${context.turns} turns)`,
    );
  } else {
    parts.push('Context: no active local transcript found.');
  }

  if (quota.status === 'ok' && quota.buckets.length > 0) {
    const bucketSummary = quota.buckets
      .map((b) => `${b.label} ${b.remainingPercent}%`)
      .join(' | ');
    parts.push(`Quota: ${bucketSummary}`);
  } else if (quota.status === 'cli_missing') {
    parts.push(`Quota: agy CLI not installed (install via: ${quota.installCommand})`);
  } else if (quota.errorMessage) {
    parts.push(`Quota: ${quota.errorMessage}`);
  }

  return parts.join('\n');
}

const server = new McpServer({
  name: 'antigravity-pulse',
  version: '1.0.0',
});

server.registerResource(
  'pulse-hud',
  APP_URI,
  {
    title: 'Antigravity Pulse HUD',
    description: 'Minimalist live context window and quota HUD for Google Antigravity App.',
    mimeType: APP_MIME,
    _meta: {
      ui: {
        prefersBorder: false,
      },
    },
  },
  async () => ({
    contents: [
      {
        uri: APP_URI,
        mimeType: APP_MIME,
        text: loadAppHtml(),
      },
    ],
  }),
);

server.registerTool(
  'open_pulse',
  {
    title: 'Pulse',
    description:
      'Open the minimalist Antigravity Pulse HUD in the side pane to display live conversation context window usage, prompt cache hit rate, and model quota.',
    inputSchema: {
      conversationId: z
        .string()
        .optional()
        .describe('Optional conversation ID to inspect; defaults to the most recently active conversation.'),
      forceQuotaRefresh: z
        .boolean()
        .optional()
        .describe('Force a fresh quota check via `agy usage --json` instead of using the 5-minute cache.'),
    },
    _meta: {
      ui: {
        resourceUri: APP_URI,
      },
      'com.google.antigravity/ui': {
        entrypoints: [
          { type: 'aux_pane', title: 'Pulse' },
          { type: 'global', title: 'Pulse' },
        ],
        tabKey: 'resourceUri',
      },
    },
  },
  async ({ conversationId, forceQuotaRefresh }) => {
    const snapshot = await buildSnapshot(conversationId, Boolean(forceQuotaRefresh));
    return {
      content: [{ type: 'text', text: formatTextSummary(snapshot) }],
      structuredContent: snapshot as unknown as Record<string, unknown>,
    };
  },
);

server.registerTool(
  'get_pulse_snapshot',
  {
    title: 'Get Pulse Snapshot',
    description: 'App-only tool for live HUD polling of local context transcripts and cached quota.',
    inputSchema: {
      conversationId: z.string().optional(),
      forceQuotaRefresh: z.boolean().optional(),
    },
    _meta: {
      ui: {
        visibility: ['app'],
      },
    },
  },
  async ({ conversationId, forceQuotaRefresh }) => {
    const snapshot = await buildSnapshot(conversationId, Boolean(forceQuotaRefresh));
    return {
      content: [{ type: 'text', text: 'ok' }],
      structuredContent: snapshot as unknown as Record<string, unknown>,
    };
  },
);

let hudProcess: ChildProcess | null = null;

function launchWindowsHudIfAvailable(): void {
  if (process.platform !== 'win32') return;
  if (process.env.PULSE_DISABLE_HUD === '1') return;

  const hudScript = path.join(__dirname, '..', 'hud', 'AntigravityPulseHUD.ps1');
  if (!fs.existsSync(hudScript)) return;

  try {
    hudProcess = spawn(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        hudScript,
        '-FollowParentPid',
        String(process.pid),
      ],
      {
        stdio: 'ignore',
        windowsHide: true,
        env: process.env,
      },
    );
    hudProcess.unref();
  } catch {
    hudProcess = null;
  }
}

function stopWindowsHud(): void {
  if (hudProcess && !hudProcess.killed) {
    try {
      hudProcess.kill();
    } catch {
      // ignore
    }
    hudProcess = null;
  }
}

async function main() {
  launchWindowsHudIfAvailable();

  process.stdin.on('end', stopWindowsHud);
  process.on('exit', stopWindowsHud);
  process.on('SIGINT', () => {
    stopWindowsHud();
    process.exit(0);
  });
  process.on('SIGTERM', () => {
    stopWindowsHud();
    process.exit(0);
  });

  const transport = new StdioServerTransport();
  await server.connect(transport);
}

main().catch((err) => {
  console.error('antigravity-pulse server failed:', err);
  process.exit(1);
});
