export const AI_ACCENT = '#8B5CF6';

export const AI_ACCENT_RGBA = (alpha: number) => `rgba(139, 92, 246, ${alpha})`;

export const AI_GLASS = {
  background: 'rgba(15, 23, 42, 0.72)',
  backdropFilter: 'blur(12px)',
  border: '1px solid rgba(139, 92, 246, 0.18)',
  boxShadow: '0 8px 32px rgba(0, 0, 0, 0.32)',
  borderRadius: 12,
};

export const AI_MONO = `'JetBrains Mono', 'SF Mono', Menlo, Consolas, monospace`;

export const AI_LABEL_SX = {
  textTransform: 'uppercase' as const,
  letterSpacing: '0.08em',
  fontSize: 11,
  fontWeight: 500,
  color: 'rgba(139, 92, 246, 0.85)',
};
