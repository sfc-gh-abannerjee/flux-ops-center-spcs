import React, { useState } from 'react';
import { Box, IconButton, Tooltip, Typography } from '@mui/material';
import ContentCopyIcon from '@mui/icons-material/ContentCopy';
import CheckIcon from '@mui/icons-material/Check';
import { AI_ACCENT, AI_ACCENT_RGBA, AI_GLASS, AI_LABEL_SX, AI_MONO } from './aiTokens';

export interface AIProvenanceFields {
  /** Human-readable model name, e.g. "XGBoost (v2.3)" or "GCN model" or "Cortex Agent" */
  model: string;
  /** Fully-qualified Snowflake object, e.g. "FLUX_DB.PRODUCTION.V_TRANSFORMER_ML_INFERENCE" */
  source: string;
  /** ISO-8601 string of last data refresh */
  lastUpdated: string;
  /** Round-trip fetch time in ms (optional) */
  latencyMs?: number;
  /** Accuracy string with explicit model label, e.g. "99.82% (XGBoost model)" */
  accuracy?: string;
  /** Optional raw payload for advanced inspection */
  rawJson?: unknown;
}

interface AIProvenanceTooltipProps extends AIProvenanceFields {
  children: React.ReactElement;
}

const formatRelative = (iso: string): string => {
  try {
    const ms = Date.now() - new Date(iso).getTime();
    if (ms < 60_000) return 'just now';
    if (ms < 3_600_000) return `${Math.floor(ms / 60_000)}m ago`;
    if (ms < 86_400_000) return `${Math.floor(ms / 3_600_000)}h ago`;
    return `${Math.floor(ms / 86_400_000)}d ago`;
  } catch {
    return iso;
  }
};

const TooltipContent: React.FC<AIProvenanceFields> = ({
  model,
  source,
  lastUpdated,
  latencyMs,
  accuracy,
  rawJson,
}) => {
  const [copied, setCopied] = useState(false);

  const handleCopy = (e: React.MouseEvent) => {
    e.stopPropagation();
    navigator.clipboard?.writeText(source).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    });
  };

  return (
    <Box sx={{ minWidth: 240, maxWidth: 320, p: 0.5 }}>
      <Box sx={{ display: 'flex', flexDirection: 'column', gap: 1 }}>

        {/* Model */}
        <Box>
          <Typography sx={{ ...AI_LABEL_SX, mb: 0.25 }}>Model</Typography>
          <Typography
            sx={{ fontSize: 12, color: 'rgba(255,255,255,0.9)', fontFamily: AI_MONO }}
          >
            {model}
          </Typography>
        </Box>

        {/* Source with copy button */}
        <Box>
          <Typography sx={{ ...AI_LABEL_SX, mb: 0.25 }}>Source</Typography>
          <Box sx={{ display: 'flex', alignItems: 'flex-start', gap: 0.5 }}>
            <Typography
              sx={{
                fontSize: 11,
                color: 'rgba(255,255,255,0.75)',
                fontFamily: AI_MONO,
                flex: 1,
                wordBreak: 'break-all',
                lineHeight: 1.5,
              }}
            >
              {source}
            </Typography>
            <IconButton
              size="small"
              onClick={handleCopy}
              sx={{ color: AI_ACCENT, p: 0.25, flexShrink: 0, mt: -0.25 }}
            >
              {copied ? (
                <CheckIcon sx={{ fontSize: 13 }} />
              ) : (
                <ContentCopyIcon sx={{ fontSize: 13 }} />
              )}
            </IconButton>
          </Box>
        </Box>

        {/* Last updated */}
        <Box>
          <Typography sx={{ ...AI_LABEL_SX, mb: 0.25 }}>Last Updated</Typography>
          <Typography sx={{ fontSize: 12, color: 'rgba(255,255,255,0.75)' }}>
            {formatRelative(lastUpdated)}
            <Box
              component="span"
              sx={{ color: 'rgba(255,255,255,0.4)', ml: 0.75, fontSize: 11 }}
            >
              · {lastUpdated}
            </Box>
          </Typography>
        </Box>

        {/* Latency */}
        {latencyMs !== undefined && (
          <Box>
            <Typography sx={{ ...AI_LABEL_SX, mb: 0.25 }}>Latency</Typography>
            <Typography sx={{ fontSize: 12, color: 'rgba(255,255,255,0.75)' }}>
              {latencyMs} ms
            </Typography>
          </Box>
        )}

        {/* Accuracy — always includes model name to avoid conflation */}
        {accuracy && (
          <Box>
            <Typography sx={{ ...AI_LABEL_SX, mb: 0.25 }}>Accuracy</Typography>
            <Typography sx={{ fontSize: 12, color: 'rgba(255,255,255,0.9)' }}>
              {accuracy}
            </Typography>
          </Box>
        )}

        {/* Collapsible raw JSON */}
        {rawJson !== undefined && (
          <Box component="details" sx={{ mt: 0.5 }}>
            <Box
              component="summary"
              sx={{
                fontSize: 11,
                color: AI_ACCENT_RGBA(0.85),
                cursor: 'pointer',
                userSelect: 'none',
              }}
            >
              Raw JSON
            </Box>
            <Box
              component="pre"
              sx={{
                mt: 0.5,
                fontSize: 10,
                fontFamily: AI_MONO,
                color: 'rgba(255,255,255,0.55)',
                maxHeight: 120,
                overflow: 'auto',
                whiteSpace: 'pre-wrap',
                wordBreak: 'break-all',
                m: 0,
              }}
            >
              {JSON.stringify(rawJson, null, 2)}
            </Box>
          </Box>
        )}

      </Box>
    </Box>
  );
};

export const AIProvenanceTooltip: React.FC<AIProvenanceTooltipProps> = ({
  children,
  ...fields
}) => (
  <Tooltip
    title={<TooltipContent {...fields} />}
    placement="top"
    arrow
    componentsProps={{
      tooltip: {
        sx: {
          ...AI_GLASS,
          color: 'rgba(255,255,255,0.9)',
          p: 1.5,
          maxWidth: 360,
        },
      },
      arrow: {
        sx: { color: 'rgba(15, 23, 42, 0.9)' },
      },
    }}
  >
    {children}
  </Tooltip>
);
