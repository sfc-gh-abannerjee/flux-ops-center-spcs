/**
 * T.3 — AI Operations Log Drawer
 *
 * Floating violet pill (bottom-right) showing count of AI calls this session.
 * Click → right-side MUI Drawer with reverse-chronological list of all AI calls
 * logged via logAICall() (persisted in sessionStorage via aiOpsLog.ts).
 * Polls at 1s to pick up new entries. Includes "Clear log" button.
 */

import React, { useState, useEffect } from 'react';
import {
  Box,
  Typography,
  Chip,
  Drawer,
  Stack,
  IconButton,
  Button,
  Collapse,
} from '@mui/material';
import AutoAwesomeIcon from '@mui/icons-material/AutoAwesome';
import CloseIcon from '@mui/icons-material/Close';
import DeleteOutlineIcon from '@mui/icons-material/DeleteOutline';
import ExpandMoreIcon from '@mui/icons-material/ExpandMore';
import ExpandLessIcon from '@mui/icons-material/ExpandLess';
import CheckCircleIcon from '@mui/icons-material/CheckCircle';
import ErrorIcon from '@mui/icons-material/Error';
import AccessTimeIcon from '@mui/icons-material/AccessTime';
import {
  getAIOpsLog,
  clearAIOpsLog,
  AI_ACCENT,
  AI_ACCENT_RGBA,
  AI_MONO,
  AI_GLASS,
} from './ai';
import type { AICallEvent } from './ai';

const STATUS_COLOR: Record<AICallEvent['status'], string> = {
  success: '#22C55E',
  error: '#EF4444',
  timeout: '#F59E0B',
};

const EntryRow: React.FC<{ entry: AICallEvent }> = ({ entry }) => {
  const [open, setOpen] = useState(false);
  const color = STATUS_COLOR[entry.status];

  const argsStr = entry.args != null ? JSON.stringify(entry.args, null, 2) : null;
  const resultStr = entry.result != null ? JSON.stringify(entry.result) : null;
  const resultPreview = resultStr != null
    ? resultStr.slice(0, 200) + (resultStr.length > 200 ? '…' : '')
    : null;

  return (
    <Box
      sx={{
        borderBottom: '1px solid rgba(255,255,255,0.04)',
        py: 1,
        px: 0.5,
      }}
    >
      {/* Summary row — click to expand */}
      <Box
        sx={{ display: 'flex', alignItems: 'flex-start', gap: 1, cursor: 'pointer' }}
        onClick={() => setOpen(o => !o)}
      >
        {/* Status icon */}
        <Box sx={{ mt: 0.2, flexShrink: 0 }}>
          {entry.status === 'success'
            ? <CheckCircleIcon sx={{ fontSize: 13, color: '#22C55E' }} />
            : entry.status === 'timeout'
              ? <AccessTimeIcon sx={{ fontSize: 13, color: '#F59E0B' }} />
              : <ErrorIcon sx={{ fontSize: 13, color: '#EF4444' }} />}
        </Box>

        {/* Content */}
        <Box sx={{ flex: 1, minWidth: 0 }}>
          <Stack direction="row" spacing={0.75} alignItems="center" flexWrap="wrap" sx={{ gap: 0.5 }}>
            <Chip
              size="small"
              label={entry.model}
              sx={{
                height: 16, fontSize: 9, fontWeight: 600,
                bgcolor: AI_ACCENT_RGBA(0.15), color: AI_ACCENT,
                '& .MuiChip-label': { px: 0.75 },
              }}
            />
            <Typography
              variant="caption"
              sx={{ fontSize: 10, color: 'rgba(148,163,184,0.65)', fontFamily: AI_MONO, wordBreak: 'break-all' }}
            >
              {entry.endpoint}
            </Typography>
            <Typography variant="caption" sx={{ fontSize: 10, color, fontWeight: 600 }}>
              {entry.latencyMs}ms
            </Typography>
          </Stack>
          <Typography
            variant="caption"
            sx={{ fontSize: 9, color: 'rgba(148,163,184,0.4)', display: 'block', mt: 0.25 }}
          >
            {new Date(entry.timestamp).toLocaleTimeString()}
          </Typography>
        </Box>

        {/* Chevron */}
        <Box sx={{ flexShrink: 0, color: 'rgba(148,163,184,0.35)', mt: 0.1 }}>
          {open
            ? <ExpandLessIcon sx={{ fontSize: 14 }} />
            : <ExpandMoreIcon sx={{ fontSize: 14 }} />}
        </Box>
      </Box>

      {/* Expanded detail */}
      <Collapse in={open} unmountOnExit>
        <Box sx={{ mt: 0.75, ml: 2.5, display: 'flex', flexDirection: 'column', gap: 0.75 }}>
          {argsStr && (
            <Box>
              <Typography
                variant="caption"
                sx={{ fontSize: 9, color: AI_ACCENT_RGBA(0.75), textTransform: 'uppercase', letterSpacing: '0.06em' }}
              >
                Args
              </Typography>
              <Box
                component="pre"
                sx={{
                  m: 0, mt: 0.25, fontSize: 9, fontFamily: AI_MONO,
                  color: 'rgba(255,255,255,0.5)',
                  whiteSpace: 'pre-wrap', wordBreak: 'break-all',
                  bgcolor: 'rgba(0,0,0,0.2)', p: 0.75, borderRadius: 0.5,
                }}
              >
                {argsStr}
              </Box>
            </Box>
          )}
          {resultPreview && (
            <Box>
              <Typography
                variant="caption"
                sx={{ fontSize: 9, color: AI_ACCENT_RGBA(0.75), textTransform: 'uppercase', letterSpacing: '0.06em' }}
              >
                Result
              </Typography>
              <Box
                component="pre"
                sx={{
                  m: 0, mt: 0.25, fontSize: 9, fontFamily: AI_MONO,
                  color: 'rgba(255,255,255,0.5)',
                  whiteSpace: 'pre-wrap', wordBreak: 'break-all',
                  bgcolor: 'rgba(0,0,0,0.2)', p: 0.75, borderRadius: 0.5,
                }}
              >
                {resultPreview}
              </Box>
            </Box>
          )}
        </Box>
      </Collapse>
    </Box>
  );
};

export const AIOpsLogDrawer: React.FC = () => {
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [log, setLog] = useState<AICallEvent[]>(() => [...getAIOpsLog()]);

  // Poll at 1s to pick up new logAICall() entries
  useEffect(() => {
    const id = setInterval(() => {
      setLog([...getAIOpsLog()]);
    }, 1000);
    return () => clearInterval(id);
  }, []);

  const handleClear = () => {
    clearAIOpsLog();
    setLog([]);
  };

  // Reverse-chronological display
  const sorted = [...log].reverse();

  return (
    <>
      {/* Floating pill — fixed bottom-left, away from docked drawers at bottom-right */}
      <Box
        onClick={() => setDrawerOpen(true)}
        sx={{
          position: 'fixed',
          bottom: 24,
          left: 24,
          zIndex: 1300,
          display: 'flex',
          alignItems: 'center',
          gap: 0.75,
          px: 1.5,
          py: 0.75,
          borderRadius: 20,
          cursor: 'pointer',
          userSelect: 'none',
          ...AI_GLASS,
          bgcolor: 'rgba(139, 92, 246, 0.18)',
          transition: 'all 0.2s ease',
          '&:hover': {
            bgcolor: 'rgba(139, 92, 246, 0.28)',
            transform: 'translateY(-2px)',
            boxShadow: `0 4px 20px ${AI_ACCENT_RGBA(0.35)}`,
          },
        }}
      >
        <AutoAwesomeIcon sx={{ fontSize: 13, color: AI_ACCENT }} />
        <Typography
          sx={{ fontSize: 11, fontWeight: 600, color: AI_ACCENT, letterSpacing: '0.04em', lineHeight: 1 }}
        >
          AI Operations: {log.length} this session
        </Typography>
      </Box>

      {/* Right-side Drawer */}
      <Drawer
        anchor="right"
        open={drawerOpen}
        onClose={() => setDrawerOpen(false)}
        PaperProps={{
          sx: {
            width: 380,
            maxWidth: '90vw',
            bgcolor: '#0F172A',
            borderLeft: `1px solid ${AI_ACCENT_RGBA(0.2)}`,
            boxShadow: `-8px 0 32px rgba(0,0,0,0.5)`,
            display: 'flex',
            flexDirection: 'column',
          },
        }}
      >
        {/* Header */}
        <Box
          sx={{
            p: 1.5,
            borderBottom: `1px solid ${AI_ACCENT_RGBA(0.15)}`,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            flexShrink: 0,
          }}
        >
          <Stack direction="row" spacing={1} alignItems="center">
            <AutoAwesomeIcon sx={{ fontSize: 15, color: AI_ACCENT }} />
            <Typography
              sx={{
                fontSize: 12, fontWeight: 600, color: AI_ACCENT,
                letterSpacing: '0.06em', textTransform: 'uppercase',
              }}
            >
              AI Operations Log
            </Typography>
            <Chip
              size="small"
              label={log.length}
              sx={{
                height: 18, fontSize: 10, fontWeight: 700,
                bgcolor: AI_ACCENT_RGBA(0.2), color: AI_ACCENT,
                '& .MuiChip-label': { px: 0.75 },
              }}
            />
          </Stack>
          <Stack direction="row" spacing={0.5} alignItems="center">
            <Button
              size="small"
              startIcon={<DeleteOutlineIcon sx={{ fontSize: 12 }} />}
              onClick={handleClear}
              sx={{
                fontSize: 10, py: 0.25, px: 0.75, minWidth: 0,
                color: 'rgba(148,163,184,0.55)',
                '&:hover': { color: '#EF4444' },
              }}
            >
              Clear
            </Button>
            <IconButton
              size="small"
              onClick={() => setDrawerOpen(false)}
              sx={{ color: 'rgba(148,163,184,0.5)', p: 0.5 }}
            >
              <CloseIcon sx={{ fontSize: 15 }} />
            </IconButton>
          </Stack>
        </Box>

        {/* Entry list */}
        <Box sx={{ flex: 1, overflow: 'auto', px: 1, py: 0.5 }}>
          {sorted.length === 0 ? (
            <Box sx={{ textAlign: 'center', py: 5 }}>
              <AutoAwesomeIcon sx={{ fontSize: 28, color: AI_ACCENT_RGBA(0.2), mb: 1 }} />
              <Typography
                variant="caption"
                sx={{ color: 'rgba(148,163,184,0.35)', display: 'block', fontSize: 12 }}
              >
                No AI calls this session yet.
              </Typography>
              <Typography
                variant="caption"
                sx={{ color: 'rgba(148,163,184,0.2)', display: 'block', fontSize: 10, mt: 0.5 }}
              >
                Calls are logged automatically when ML endpoints are fetched.
              </Typography>
            </Box>
          ) : (
            sorted.map(entry => <EntryRow key={entry.id} entry={entry} />)
          )}
        </Box>
      </Drawer>
    </>
  );
};
