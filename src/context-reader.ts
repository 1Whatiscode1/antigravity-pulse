import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ContextSnapshot, ConversationSummary } from './types.js';

interface TranscriptStep {
  step_index?: number;
  source?: string;
  type?: string;
  status?: string;
  created_at?: string;
  content?: string;
  model?: string;
  input_tokens?: number;
  cache_read_tokens?: number;
  output_tokens?: number;
}

interface ModelMeta {
  label: string;
  contextWindow: number;
}

const MAX_RECENT_CONVERSATIONS = 8;

export function getBrainDir(): string {
  if (process.env.ANTIGRAVITY_BRAIN_DIR) {
    return process.env.ANTIGRAVITY_BRAIN_DIR;
  }
  return path.join(os.homedir(), '.gemini', 'antigravity', 'brain');
}

export function resolveModelMeta(rawModel: string): ModelMeta {
  const m = (rawModel || '').trim().toLowerCase();
  if (!m) {
    return { label: 'Unknown', contextWindow: 1_000_000 };
  }

  const effortMatch = m.match(/-(low|medium|high|xhigh|extra)$/);
  const effort = effortMatch
    ? effortMatch[1] === 'xhigh'
      ? 'Extra'
      : effortMatch[1].charAt(0).toUpperCase() + effortMatch[1].slice(1)
    : '';
  const suffix = effort ? ` · ${effort}` : '';

  if (m.includes('neon')) {
    return { label: `Neon${suffix}`, contextWindow: 1_000_000 };
  }
  if (m.includes('carbon')) {
    return { label: `Carbon${suffix}`, contextWindow: 1_000_000 };
  }
  if (m.includes('hydrogen')) {
    return { label: `Hydrogen${suffix}`, contextWindow: 1_000_000 };
  }
  if (m.includes('orchestrator')) {
    return { label: `Orchestrator${suffix}`, contextWindow: 1_000_000 };
  }
  if (m.includes('gemini')) {
    return { label: formatFallbackModel(rawModel), contextWindow: 1_000_000 };
  }
  if (m.includes('claude')) {
    return { label: formatFallbackModel(rawModel), contextWindow: 200_000 };
  }
  if (m.includes('gpt') || /^o[1-9]/.test(m)) {
    return { label: formatFallbackModel(rawModel), contextWindow: 200_000 };
  }

  return { label: formatFallbackModel(rawModel), contextWindow: 1_000_000 };
}

function formatFallbackModel(raw: string): string {
  return raw
    .replace(/^models\//i, '')
    .split(/[-_]/)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(' ');
}

function extractTitle(content: string): string {
  const userReqMatch = content.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/i);
  const raw = userReqMatch ? userReqMatch[1] : content;
  const cleaned = raw
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!cleaned) return 'Untitled Conversation';
  return cleaned.length > 44 ? `${cleaned.slice(0, 44)}…` : cleaned;
}

interface ParsedTranscript {
  id: string;
  title: string;
  model: string;
  modelLabel: string;
  contextWindow: number;
  activeContextTokens: number;
  inputTokens: number;
  cacheReadTokens: number;
  outputTokens: number;
  totalSessionTokens: number;
  cacheHitRate: number | null;
  usagePercent: number;
  turns: number;
  updatedAt: string;
}

function parseTranscriptFile(id: string, filePath: string, mtimeMs: number): ParsedTranscript | null {
  let rawText: string;
  try {
    rawText = fs.readFileSync(filePath, 'utf8');
  } catch {
    return null;
  }

  let title = 'Untitled Conversation';
  let foundTitle = false;
  let latestModel = '';
  let latestInput = 0;
  let latestCacheRead = 0;
  let latestOutput = 0;
  let totalSessionTokens = 0;
  let turns = 0;
  let lastTimestamp = new Date(mtimeMs).toISOString();

  const lines = rawText.split(/\r?\n/);
  for (const line of lines) {
    if (!line.trim()) continue;
    let step: TranscriptStep;
    try {
      step = JSON.parse(line) as TranscriptStep;
    } catch {
      continue;
    }

    if (step.created_at) {
      lastTimestamp = step.created_at;
    }

    if (!foundTitle && step.type === 'USER_INPUT' && typeof step.content === 'string') {
      title = extractTitle(step.content);
      foundTitle = true;
    }

    if (
      step.type === 'PLANNER_RESPONSE' &&
      (typeof step.input_tokens === 'number' || typeof step.cache_read_tokens === 'number')
    ) {
      const inp = step.input_tokens ?? 0;
      const cache = step.cache_read_tokens ?? 0;
      const out = step.output_tokens ?? 0;

      if (step.model) {
        latestModel = step.model;
      }
      latestInput = inp;
      latestCacheRead = cache;
      latestOutput = out;
      totalSessionTokens += inp + cache + out;
      turns += 1;
    }
  }

  const meta = resolveModelMeta(latestModel);
  const activeContextTokens = latestInput + latestCacheRead;
  const cacheHitRate =
    activeContextTokens > 0
      ? Math.round((latestCacheRead / activeContextTokens) * 1000) / 10
      : null;
  const usagePercent =
    meta.contextWindow > 0
      ? Math.min(100, Math.round((activeContextTokens / meta.contextWindow) * 1000) / 10)
      : 0;

  return {
    id,
    title,
    model: latestModel,
    modelLabel: meta.label,
    contextWindow: meta.contextWindow,
    activeContextTokens,
    inputTokens: latestInput,
    cacheReadTokens: latestCacheRead,
    outputTokens: latestOutput,
    totalSessionTokens,
    cacheHitRate,
    usagePercent,
    turns,
    updatedAt: lastTimestamp,
  };
}

export function readContextSnapshot(preferredConversationId?: string): ContextSnapshot {
  const brainDir = getBrainDir();
  if (!fs.existsSync(brainDir)) {
    return emptyContextSnapshot();
  }

  let entries: fs.Dirent[];
  try {
    entries = fs.readdirSync(brainDir, { withFileTypes: true });
  } catch {
    return emptyContextSnapshot();
  }

  const candidates: Array<{ id: string; filePath: string; mtimeMs: number }> = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const transcriptPath = path.join(
      brainDir,
      entry.name,
      '.system_generated',
      'logs',
      'transcript.jsonl',
    );
    try {
      const stat = fs.statSync(transcriptPath);
      if (stat.isFile() && stat.size > 0) {
        candidates.push({
          id: entry.name,
          filePath: transcriptPath,
          mtimeMs: stat.mtimeMs,
        });
      }
    } catch {
      // Skip folders without a transcript file
    }
  }

  if (candidates.length === 0) {
    return emptyContextSnapshot();
  }

  candidates.sort((a, b) => b.mtimeMs - a.mtimeMs);

  const topCandidates = candidates.slice(0, MAX_RECENT_CONVERSATIONS);
  if (
    preferredConversationId &&
    !topCandidates.some((c) => c.id === preferredConversationId)
  ) {
    const match = candidates.find((c) => c.id === preferredConversationId);
    if (match) {
      topCandidates.push(match);
    }
  }

  const parsedMap = new Map<string, ParsedTranscript>();
  for (const c of topCandidates) {
    const parsed = parseTranscriptFile(c.id, c.filePath, c.mtimeMs);
    if (parsed) {
      parsedMap.set(c.id, parsed);
    }
  }

  if (parsedMap.size === 0) {
    return emptyContextSnapshot();
  }

  const selected =
    (preferredConversationId ? parsedMap.get(preferredConversationId) : undefined) ??
    parsedMap.values().next().value!;

  const recentConversations: ConversationSummary[] = Array.from(parsedMap.values())
    .slice(0, MAX_RECENT_CONVERSATIONS)
    .map((p) => ({
      id: p.id,
      title: p.title,
      model: p.model,
      modelLabel: p.modelLabel,
      updatedAt: p.updatedAt,
      activeContextTokens: p.activeContextTokens,
      contextWindow: p.contextWindow,
      usagePercent: p.usagePercent,
      turns: p.turns,
    }));

  return {
    available: true,
    conversationId: selected.id,
    title: selected.title,
    model: selected.model,
    modelLabel: selected.modelLabel,
    contextWindow: selected.contextWindow,
    activeContextTokens: selected.activeContextTokens,
    inputTokens: selected.inputTokens,
    cacheReadTokens: selected.cacheReadTokens,
    outputTokens: selected.outputTokens,
    totalSessionTokens: selected.totalSessionTokens,
    cacheHitRate: selected.cacheHitRate,
    usagePercent: selected.usagePercent,
    turns: selected.turns,
    updatedAt: selected.updatedAt,
    recentConversations,
  };
}

function emptyContextSnapshot(): ContextSnapshot {
  return {
    available: false,
    conversationId: null,
    title: 'No active conversation',
    model: '',
    modelLabel: '—',
    contextWindow: 1_000_000,
    activeContextTokens: 0,
    inputTokens: 0,
    cacheReadTokens: 0,
    outputTokens: 0,
    totalSessionTokens: 0,
    cacheHitRate: null,
    usagePercent: 0,
    turns: 0,
    updatedAt: null,
    recentConversations: [],
  };
}
