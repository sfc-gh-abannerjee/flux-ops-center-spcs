// AI design-system primitives — barrel export
// Consumers: import { AISurface, AIProvenanceTooltip, ... } from '../components/ai'
// Note: no '@/' path alias is configured in this project — use relative paths.

export * from './aiTokens';
export * from './aiMotion';
export * from './aiOpsLog';
export { AISurface } from './AISurface';
export { AIProvenanceTooltip } from './AIProvenanceTooltip';
export type { AIProvenanceFields } from './AIProvenanceTooltip';
export { AIValue } from './AIValue';
export { AISkeleton } from './AISkeleton';
export { AIBadge } from './AIBadge';
export type { AIBadgeVariant } from './AIBadge';
