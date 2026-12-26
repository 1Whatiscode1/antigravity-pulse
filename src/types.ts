export interface ConversationSummary {
  id: string;
  title: string;
  model: string;
  modelLabel: string;
  updatedAt: string;
  activeContextTokens: number;
  contextWindow: number;
  usagePercent: number;
  turns: number;
}

export interface ContextSnapshot {
  available: boolean;
  conversationId: string | null;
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
  updatedAt: string | null;
  recentConversations: ConversationSummary[];
}

export interface QuotaBucket {
  id: string;
  label: string;
  groupLabel?: string;
  remainingFraction: number;
  remainingPercent: number;
  resetTime: string | null;
}

export interface QuotaSnapshot {
  status: 'ok' | 'cli_missing' | 'not_logged_in' | 'error';
  source: 'agy-cli' | 'none';
  planName?: string;
  buckets: QuotaBucket[];
  fetchedAt: string | null;
  cached: boolean;
  errorMessage?: string;
  installCommand: string;
}

export interface PulseSnapshot {
  context: ContextSnapshot;
  quota: QuotaSnapshot;
  platform: string;
  timestamp: string;
}
