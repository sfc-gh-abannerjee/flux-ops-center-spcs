import React from 'react';
import { Box } from '@mui/material';
import { AIProvenanceTooltip, AIProvenanceFields } from './AIProvenanceTooltip';
import { AI_ACCENT_RGBA, AI_MONO } from './aiTokens';

interface AIValueProps {
  /** Provenance metadata shown on hover */
  tooltip: AIProvenanceFields;
  /** Whether to render in monospace font (default: true) */
  mono?: boolean;
  children: React.ReactNode;
}

/**
 * Wraps any value in an AIProvenanceTooltip and applies a subtle
 * violet dashed underline on hover to signal "this came from AI/ML".
 */
export const AIValue: React.FC<AIValueProps> = ({
  tooltip,
  mono = true,
  children,
}) => (
  <AIProvenanceTooltip {...tooltip}>
    <Box
      component="span"
      sx={{
        fontFamily: mono ? AI_MONO : undefined,
        cursor: 'help',
        borderBottom: `1px dashed ${AI_ACCENT_RGBA(0)}`,
        transition: 'border-color 0.15s ease',
        '&:hover': {
          borderBottom: `1px dashed ${AI_ACCENT_RGBA(0.7)}`,
        },
      }}
    >
      {children}
    </Box>
  </AIProvenanceTooltip>
);
