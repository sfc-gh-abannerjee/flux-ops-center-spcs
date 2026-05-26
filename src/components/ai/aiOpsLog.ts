const SESSION_KEY = 'ai_ops_log';
const MAX_ENTRIES = 200;

export interface AICallEvent {
  id: string;
  model: string;
  endpoint: string;
  latencyMs: number;
  status: 'success' | 'error' | 'timeout';
  args?: unknown;
  result?: unknown;
  timestamp: string;
}

let _memLog: AICallEvent[] = [];

const loadFromSession = (): AICallEvent[] => {
  try {
    const raw = sessionStorage.getItem(SESSION_KEY);
    return raw ? (JSON.parse(raw) as AICallEvent[]) : [];
  } catch {
    return [];
  }
};

const persistToSession = (log: AICallEvent[]) => {
  try {
    sessionStorage.setItem(SESSION_KEY, JSON.stringify(log.slice(-MAX_ENTRIES)));
  } catch {
    // sessionStorage quota exceeded — silently ignore
  }
};

// Initialize from sessionStorage on first import
_memLog = loadFromSession();

export const logAICall = (
  event: Omit<AICallEvent, 'id' | 'timestamp'>
): AICallEvent => {
  const entry: AICallEvent = {
    ...event,
    id: `${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
    timestamp: new Date().toISOString(),
  };
  _memLog = [..._memLog.slice(-(MAX_ENTRIES - 1)), entry];
  persistToSession(_memLog);
  return entry;
};

export const getAIOpsLog = (): readonly AICallEvent[] => _memLog;

export const clearAIOpsLog = (): void => {
  _memLog = [];
  try {
    sessionStorage.removeItem(SESSION_KEY);
  } catch {
    // ignore
  }
};
