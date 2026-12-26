import {
  App,
  applyDocumentTheme,
  applyHostStyleVariables,
} from '@modelcontextprotocol/ext-apps';
import type { PulseSnapshot, QuotaBucket } from '../types.js';

const CONTEXT_POLL_MS = 3_000;
const COUNTDOWN_TICK_MS = 30_000;

const app = new App({ name: 'Antigravity Pulse', version: '1.0.0' }, {});

let latestSnapshot: PulseSnapshot | null = null;
let pinnedConversationId: string | undefined = undefined;
let isPolling = false;
let isMenuOpen = false;

// DOM refs
const elLiveDot = document.getElementById('live-dot')!;
const elModelPill = document.getElementById('model-pill')!;
const elBtnRefresh = document.getElementById('btn-refresh') as HTMLButtonElement;

const elCtxPct = document.getElementById('ctx-pct')!;
const elCtxBarTrack = document.getElementById('ctx-bar-track')!;
const elCtxBarFill = document.getElementById('ctx-bar-fill')!;
const elCtxTokens = document.getElementById('ctx-tokens')!;
const elCtxCache = document.getElementById('ctx-cache')!;
const elCtxTurns = document.getElementById('ctx-turns')!;
const elCtxTitle = document.getElementById('ctx-title')!;
const elSessionToggle = document.getElementById('btn-session-toggle') as HTMLButtonElement;
const elSessionMenu = document.getElementById('session-menu')!;

const elPlanPill = document.getElementById('plan-pill')!;
const elQuotaUpdated = document.getElementById('quota-updated')!;
const elQuotaBody = document.getElementById('quota-body')!;

function formatTokens(n: number): string {
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(2)}M`;
  if (n >= 1_000) return `${(n / 1_000).toFixed(1)}K`;
  return String(n);
}

function contextTone(pct: number): 'tone-good' | 'tone-warn' | 'tone-danger' {
  if (pct >= 85) return 'tone-danger';
  if (pct >= 60) return 'tone-warn';
  return 'tone-good';
}

function quotaTone(remainingPct: number): 'tone-good' | 'tone-warn' | 'tone-danger' {
  if (remainingPct <= 15) return 'tone-danger';
  if (remainingPct <= 40) return 'tone-warn';
  return 'tone-good';
}

function formatResetCountdown(iso: string | null): string {
  if (!iso) return '';
  const diffMs = Date.parse(iso) - Date.now();
  if (Number.isNaN(diffMs)) return '';
  if (diffMs <= 0) return '即将重置';

  const totalMins = Math.ceil(diffMs / 60_000);
  const days = Math.floor(totalMins / (60 * 24));
  const hours = Math.floor((totalMins % (60 * 24)) / 60);
  const mins = totalMins % 60;

  if (days > 0) return `${days}d ${hours}h`;
  if (hours > 0) return `${hours}h ${mins}m`;
  return `${mins}m`;
}

function formatRelativeTime(iso: string | null): string {
  if (!iso) return '—';
  const diffSec = Math.max(0, Math.floor((Date.now() - Date.parse(iso)) / 1000));
  if (Number.isNaN(diffSec)) return '—';
  if (diffSec < 15) return '刚刚';
  if (diffSec < 60) return `${diffSec}s 前`;
  const mins = Math.floor(diffSec / 60);
  if (mins < 60) return `${mins}m 前`;
  const hours = Math.floor(mins / 60);
  return `${hours}h 前`;
}

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderSnapshot(snapshot: PulseSnapshot): void {
  latestSnapshot = snapshot;
  const { context, quota } = snapshot;

  // Header
  elLiveDot.classList.toggle('idle', !context.available);
  elModelPill.textContent = context.available ? context.modelLabel : 'Idle';

  // Context card
  if (context.available) {
    const pct = context.usagePercent;
    const tone = contextTone(pct);
    elCtxPct.textContent = `${pct.toFixed(1)}%`;
    elCtxPct.className = `metric-pct ${tone}`;

    elCtxBarTrack.setAttribute('aria-valuenow', String(Math.round(pct)));
    elCtxBarFill.className = `bar-fill ${tone}`;
    elCtxBarFill.style.width = `${Math.max(pct > 0 ? 2 : 0, Math.min(100, pct))}%`;

    elCtxTokens.textContent = `${formatTokens(context.activeContextTokens)} / ${formatTokens(context.contextWindow)}`;
    elCtxCache.textContent =
      context.cacheHitRate !== null ? `缓存 ${Math.round(context.cacheHitRate)}%` : '缓存 —';
    elCtxTurns.textContent = `${context.turns} 轮`;

    const prefix = pinnedConversationId ? '已固定 · ' : '自动 · ';
    elCtxTitle.textContent = `${prefix}${context.title}`;
  } else {
    elCtxPct.textContent = '0%';
    elCtxPct.className = 'metric-pct tone-good';
    elCtxBarFill.style.width = '0%';
    elCtxTokens.textContent = '0 / 1.0M';
    elCtxCache.textContent = '缓存 —';
    elCtxTurns.textContent = '0 轮';
    elCtxTitle.textContent = '暂无本地对话记录';
  }

  renderSessionMenu(context);
  renderQuotaCard(quota);
}

function renderSessionMenu(context: PulseSnapshot['context']): void {
  if (!context.recentConversations.length) {
    elSessionMenu.innerHTML = '';
    return;
  }

  const autoActive = !pinnedConversationId ? 'active' : '';
  const items: string[] = [
    `<button type="button" class="session-option ${autoActive}" data-conv="">
      <span class="session-option-title">✦ 自动跟随最新对话</span>
      <span class="session-option-pct">AUTO</span>
    </button>`,
  ];

  for (const conv of context.recentConversations) {
    const isActive = pinnedConversationId === conv.id ? 'active' : '';
    items.push(
      `<button type="button" class="session-option ${isActive}" data-conv="${escapeHtml(conv.id)}">
        <span class="session-option-title">${escapeHtml(conv.title)}</span>
        <span class="session-option-pct">${conv.usagePercent.toFixed(1)}%</span>
      </button>`,
    );
  }

  elSessionMenu.innerHTML = items.join('');
}

function renderQuotaCard(quota: PulseSnapshot['quota']): void {
  if (quota.planName) {
    elPlanPill.textContent = quota.planName;
    elPlanPill.classList.remove('hidden');
  } else {
    elPlanPill.classList.add('hidden');
  }

  elQuotaUpdated.textContent = quota.fetchedAt ? formatRelativeTime(quota.fetchedAt) : '未连接';

  if (quota.status === 'ok' && quota.buckets.length > 0) {
    elQuotaBody.innerHTML = quota.buckets.map(renderBucketRow).join('');
    return;
  }

  if (quota.status === 'ok' && quota.buckets.length === 0) {
    elQuotaBody.innerHTML = `
      <div class="notice-box">
        <p class="notice-text">当前账户暂无按窗口统计的额度数据（例如 Workspace 共享配额或按量付费模式）。</p>
      </div>`;
    return;
  }

  if (quota.status === 'cli_missing') {
    const cmd = escapeHtml(quota.installCommand);
    elQuotaBody.innerHTML = `
      <div class="notice-box">
        <p class="notice-text">安装官方 <code>agy</code> CLI 并登录后即可实时显示剩余额度与倒计时：</p>
        <div class="cmd-row">
          <code class="cmd-code" title="${cmd}">${cmd}</code>
          <button type="button" class="mini-btn" id="btn-copy-cmd">复制</button>
        </div>
      </div>`;
    bindCopyButton(quota.installCommand);
    return;
  }

  elQuotaBody.innerHTML = `
    <div class="notice-box">
      <p class="notice-text">${escapeHtml(quota.errorMessage || '暂时无法读取额度，请点击右上角刷新重试。')}</p>
    </div>`;
}

function renderBucketRow(bucket: QuotaBucket): string {
  const pct = Math.max(0, Math.min(100, bucket.remainingPercent));
  const tone = quotaTone(pct);
  const countdown = formatResetCountdown(bucket.resetTime);
  const resetHtml = countdown ? `<span class="quota-reset">${escapeHtml(countdown)}</span>` : '';

  return `
    <div class="quota-item">
      <div class="quota-item-head">
        <span class="quota-name" title="${escapeHtml(bucket.label)}">${escapeHtml(bucket.label)}</span>
        <div class="quota-right">
          ${resetHtml}
          <span class="quota-pct ${tone}">${Math.round(pct)}%</span>
        </div>
      </div>
      <div class="bar-track thin">
        <div class="bar-fill ${tone}" style="width: ${pct}%"></div>
      </div>
    </div>`;
}

function bindCopyButton(command: string): void {
  const btn = document.getElementById('btn-copy-cmd') as HTMLButtonElement | null;
  if (!btn) return;
  btn.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(command);
      btn.textContent = '✓ 已复制';
      setTimeout(() => {
        btn.textContent = '复制';
      }, 1600);
    } catch {
      btn.textContent = '请手动复制';
    }
  });
}

async function fetchSnapshot(forceQuotaRefresh = false): Promise<void> {
  if (isPolling) return;
  isPolling = true;
  if (forceQuotaRefresh) {
    elBtnRefresh.classList.add('spinning');
  }

  try {
    const res = await app.callServerTool({
      name: 'get_pulse_snapshot',
      arguments: {
        ...(pinnedConversationId ? { conversationId: pinnedConversationId } : {}),
        forceQuotaRefresh,
      },
    });
    const structured = (res as { structuredContent?: unknown })?.structuredContent;
    if (structured && typeof structured === 'object') {
      renderSnapshot(structured as PulseSnapshot);
    }
  } catch {
    // Silent retry on next poll tick
  } finally {
    isPolling = false;
    elBtnRefresh.classList.remove('spinning');
  }
}

// Event listeners
elBtnRefresh.addEventListener('click', () => {
  void fetchSnapshot(true);
});

elSessionToggle.addEventListener('click', () => {
  isMenuOpen = !isMenuOpen;
  elSessionToggle.classList.toggle('open', isMenuOpen);
  elSessionMenu.classList.toggle('hidden', !isMenuOpen);
});

elSessionMenu.addEventListener('click', (e) => {
  const btn = (e.target as HTMLElement).closest<HTMLButtonElement>('.session-option');
  if (!btn) return;
  const convId = btn.dataset.conv || undefined;
  pinnedConversationId = convId;
  isMenuOpen = false;
  elSessionToggle.classList.remove('open');
  elSessionMenu.classList.add('hidden');
  void fetchSnapshot(false);
});

// Register MCP App handlers BEFORE connect()
app.ontoolresult = (result) => {
  const structured = (result as { structuredContent?: unknown })?.structuredContent;
  if (structured && typeof structured === 'object') {
    renderSnapshot(structured as PulseSnapshot);
  }
};

app.onhostcontextchanged = (ctx) => {
  if (ctx.theme) applyDocumentTheme(ctx.theme);
  if (ctx.styles?.variables) applyHostStyleVariables(ctx.styles.variables);
};

async function boot(): Promise<void> {
  await app.connect();
  const ctx = app.getHostContext();
  if (ctx?.theme) applyDocumentTheme(ctx.theme);
  if (ctx?.styles?.variables) applyHostStyleVariables(ctx.styles.variables);

  // If opened without initial tool result yet, fetch immediately
  if (!latestSnapshot) {
    void fetchSnapshot(false);
  }

  // Live poll local context every 3s (zero API/token cost)
  setInterval(() => {
    if (!document.hidden) {
      void fetchSnapshot(false);
    }
  }, CONTEXT_POLL_MS);

  // Refresh relative timestamps & countdowns every 30s
  setInterval(() => {
    if (!document.hidden && latestSnapshot) {
      renderQuotaCard(latestSnapshot.quota);
    }
  }, COUNTDOWN_TICK_MS);
}

void boot();
