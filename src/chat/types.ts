/**
 * Chat Drawer Type Definitions
 * Centralized types for the chat/agent interface
 */

/** Trace of a single Cortex Agent tool invocation (B3 — tool-call trace) */
export interface ToolCallTrace {
  id: string;
  toolName: string;
  args: unknown;
  startedAt: number;     // Date.now()
  completedAt: number | null;
  latencyMs: number | null;
  resultPreview: string | null;
}

export interface Message {
  id: string;
  role: 'user' | 'assistant';
  content: string;
  thinking?: string;
  table?: TableData;
  chart?: {
    tool_use_id?: string;
    spec: unknown; // Vega-Lite specification object
  };
  sqlQuery?: string;
  manualCitations?: Citation[];
  timestamp: Date;
  status?: 'streaming' | 'complete' | 'error';
  requestId?: string;
  feedback?: 'positive' | 'negative' | null;
  feedbackMessage?: string;
  /** Tool-call traces collected from response.tool_use.start/end SSE events */
  toolCalls?: ToolCallTrace[];
}

export interface TableData {
  columns: string[];
  rows: (string | number | boolean | null)[][];
}

export interface Citation {
  title: string;
  source: string;
}

// Size state for docked panels (Gmail/Slack style)
export type DockedPanelSize = 'minimized' | 'compact' | 'expanded' | 'fullscreen';

export interface ChatDrawerProps {
  open: boolean;
  onClose: () => void;
  fabPosition: { x: number; y: number };
  agentEndpoint?: string;
  // Gmail-style dock coordination
  isDocked?: boolean;
  dockedSize?: DockedPanelSize;
  onDockedSizeChange?: (size: DockedPanelSize) => void;
  onDockChange?: (docked: boolean) => void;
  // Other panel states for coordination
  otherPanelDocked?: boolean;
  otherPanelSize?: DockedPanelSize;
}

export interface SavedSession {
  id: string;
  name: string;
  timestamp: string;
  messageCount: number;
}

export interface SessionData {
  messages: SerializedMessage[];
  threadId: number | null;
  lastMessageId: number | null;
}

export interface SerializedMessage {
  id: string;
  role: 'user' | 'assistant';
  content: string;
  thinking?: string;
  table?: TableData;
  chart?: {
    tool_use_id?: string;
    spec: unknown;
  };
  sqlQuery?: string;
  manualCitations?: Citation[];
  timestamp: string;
  status?: 'streaming' | 'complete' | 'error';
  requestId?: string;
  feedback?: 'positive' | 'negative' | null;
  feedbackMessage?: string;
}

// Layout modes simplified for Gmail-style bottom dock
export type LayoutMode = 'floating' | 'docked-bottom';

// Panel dimension constants for Gmail-style dock
export const DOCK_PANEL_DIMENSIONS = {
  gap: 12,
  margin: 16,
  compact: { width: 360, height: 350 },
  expanded: { width: 480, height: 450 },
  fullscreen: { width: '50vw', height: '100vh' },
} as const;

export const SUGGESTED_PROMPTS = [
  "Show top 5 transformers near thermal limit in the Houston area",
  "What are the highest-risk substations from the latest cascade analysis?",
  "Summarize active outages and their estimated restoration times",
  "Which assets have GCN-flagged failure probability above 0.8?",
];
