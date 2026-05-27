/**
 * C1 — ML Transformer Failure Prediction Panel
 *
 * Calls /api/ml/transformer-failure-predict?min_load_pct=70 (NOT 0.5, NO county filter).
 * Accuracy badge: 99.82% XGBoost — NOT the 78-85% GCN cascade model.
 * Per-row AIBadge: 'gcn' for XFMR_TRF_* nodes (GNN_PREDICTIONS format), 'formula' for production XFMR-HOU-* nodes.
 * Risk thresholds match backend (server_fastapi.py:5512): critical >= 0.7, warning >= 0.5.
 */

import React, { useState, useEffect } from 'react';
import {
  Box,
  Typography,
  Chip,
  Stack,
  CircularProgress,
  Alert,
  Table,
  TableBody,
  TableCell,
  TableContainer,
  TableHead,
  TableRow,
  Button,
  Collapse,
  alpha,
} from '@mui/material';
import AutoAwesomeIcon from '@mui/icons-material/AutoAwesome';
import InsightsIcon from '@mui/icons-material/Insights';
import ExpandMoreIcon from '@mui/icons-material/ExpandMore';
import ExpandLessIcon from '@mui/icons-material/ExpandLess';
import { AISurface, AIBadge, AIValue, AI_ACCENT, AI_ACCENT_RGBA, AI_MONO, logAICall } from './ai';
import type { TransformerRiskPrediction } from '../types';

// Infer GCN vs Formula from transformer_id format.
// GNN_PREDICTIONS table uses XFMR_TRF_* (underscores); production uses XFMR-HOU-* (hyphens).
// COALESCE in the backend means most production rows get formula scores.
function getScoreSource(transformerId: string): 'gcn' | 'formula' {
  return transformerId.includes('_TRF_') || transformerId.startsWith('XFMR_TRF') ? 'gcn' : 'formula';
}

function getRiskColor(predictedRisk: number): string {
  if (predictedRisk >= 0.7) return '#EF4444'; // critical
  if (predictedRisk >= 0.5) return '#F59E0B'; // warning
  return '#22C55E';
}

function getRiskLabel(riskLevel: string): string {
  if (riskLevel === 'critical') return 'CRITICAL';
  if (riskLevel === 'warning') return 'WARNING';
  return 'ELEVATED';
}

const FeatureDetails: React.FC<{ row: TransformerRiskPrediction }> = ({ row }) => (
  <Box sx={{ p: 1, bgcolor: 'rgba(0,0,0,0.2)', borderRadius: 1, mt: 0.5 }}>
    <Stack direction="row" spacing={0.75} flexWrap="wrap" sx={{ gap: 0.75 }}>
      <Chip
        size="small"
        label={`Load: ${row.morning_load_pct?.toFixed(1) ?? '—'}%`}
        sx={{ fontSize: 10, height: 20, bgcolor: 'rgba(59,130,246,0.15)', color: '#93C5FD', '& .MuiChip-label': { px: 0.75 } }}
      />
      <Chip
        size="small"
        label={`Age: ${row.age_years?.toFixed(0) ?? '—'} yrs`}
        sx={{ fontSize: 10, height: 20, bgcolor: 'rgba(245,158,11,0.15)', color: '#FCD34D', '& .MuiChip-label': { px: 0.75 } }}
      />
      <Chip
        size="small"
        label={`${row.rated_kva?.toFixed(0) ?? '—'} kVA`}
        sx={{ fontSize: 10, height: 20, bgcolor: 'rgba(139,92,246,0.15)', color: '#C4B5FD', '& .MuiChip-label': { px: 0.75 } }}
      />
      <Chip
        size="small"
        label={`Stress vs hist.: +${((row.stress_vs_historical ?? 0) * 100).toFixed(0)}%`}
        sx={{ fontSize: 10, height: 20, bgcolor: 'rgba(239,68,68,0.15)', color: '#FCA5A5', '& .MuiChip-label': { px: 0.75 } }}
      />
      {row.morning_category && (
        <Chip
          size="small"
          label={row.morning_category}
          sx={{ fontSize: 10, height: 20, bgcolor: 'rgba(100,116,139,0.15)', color: 'rgba(148,163,184,0.8)', '& .MuiChip-label': { px: 0.75 } }}
        />
      )}
    </Stack>
  </Box>
);

export const MLPredictionsPanel: React.FC = () => {
  const [predictions, setPredictions] = useState<TransformerRiskPrediction[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [expandedRows, setExpandedRows] = useState<Set<string>>(new Set());
  const [fetchedAt, setFetchedAt] = useState<string | null>(null);

  useEffect(() => {
    const fetchPredictions = async () => {
      setLoading(true);
      setError(null);
      const t0 = Date.now();
      try {
        // min_load_pct=70 matches backend default and "near thermal limit" narrative.
        // Do NOT pass county=Harris — TRANSFORMER_METADATA has no COUNTY column (dead code).
        const res = await fetch('/api/ml/transformer-failure-predict?min_load_pct=70');
        const latencyMs = Date.now() - t0;
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const data: unknown = await res.json();
        const rows: TransformerRiskPrediction[] = Array.isArray(data)
          ? (data as TransformerRiskPrediction[])
          : ((data as Record<string, unknown>).predictions as TransformerRiskPrediction[] ??
             (data as Record<string, unknown>).results as TransformerRiskPrediction[] ??
             []);
        setPredictions(rows);
        setFetchedAt(new Date().toISOString());
        logAICall({
          model: 'XGBoost-TransformerFailure',
          endpoint: '/api/ml/transformer-failure-predict',
          latencyMs,
          status: 'success',
          args: { min_load_pct: 70 },
          result: { count: rows.length },
        });
      } catch (err) {
        const latencyMs = Date.now() - t0;
        const msg = err instanceof Error ? err.message : String(err);
        setError(msg);
        logAICall({
          model: 'XGBoost-TransformerFailure',
          endpoint: '/api/ml/transformer-failure-predict',
          latencyMs,
          status: 'error',
          args: { min_load_pct: 70 },
          result: { error: msg },
        });
      } finally {
        setLoading(false);
      }
    };
    fetchPredictions();
  }, []);

  const toggleRow = (id: string) => {
    setExpandedRows(prev => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const handleAskAgent = (row: TransformerRiskPrediction) => {
    const riskPct = (row.predicted_risk * 100).toFixed(0);
    const query =
      `ML model flagged transformer ${row.transformer_id} with ${riskPct}% failure probability ` +
      `(risk score ${row.predicted_risk.toFixed(2)} out of 1.0 — high-risk threshold is 0.7). ` +
      `Load: ${row.morning_load_pct?.toFixed(1) ?? '?'}%, age: ${row.age_years?.toFixed(0) ?? '?'} years. ` +
      `What is the recommended operational response?`;
    window.dispatchEvent(new CustomEvent('fluxAgentQuery', { detail: { query } }));
  };

  const headerChips = (
    <>
      <Chip
        size="small"
        label="XGBoost v2.1"
        sx={{
          fontSize: 10, height: 20, fontWeight: 600,
          bgcolor: AI_ACCENT_RGBA(0.15), color: AI_ACCENT,
          border: `1px solid ${AI_ACCENT_RGBA(0.3)}`,
          '& .MuiChip-label': { px: 0.75 },
        }}
      />
      <Chip
        size="small"
        label="99.82% accuracy"
        sx={{
          fontSize: 10, height: 20, fontWeight: 600,
          bgcolor: 'rgba(34,197,94,0.15)', color: '#4ADE80',
          border: '1px solid rgba(34,197,94,0.3)',
          '& .MuiChip-label': { px: 0.75 },
        }}
      />
      <Chip
        size="small"
        label="V_TRANSFORMER_ML_INFERENCE"
        sx={{
          fontSize: 9, height: 20,
          bgcolor: 'rgba(100,116,139,0.12)', color: 'rgba(148,163,184,0.8)',
          fontFamily: AI_MONO, border: '1px solid rgba(100,116,139,0.2)',
          '& .MuiChip-label': { px: 0.75 },
        }}
      />
    </>
  );

  const provenance = (
    <Typography variant="caption" sx={{ color: 'rgba(148,163,184,0.65)', fontSize: 10 }}>
      Sourced from FLUX_DB.ML_DEMO.V_TRANSFORMER_ML_INFERENCE · XGBoost v2.1 · 99.82% test accuracy
      {fetchedAt && ` · fetched ${new Date(fetchedAt).toLocaleTimeString()}`}
    </Typography>
  );

  return (
    <AISurface
      title="ML Failure Predictions"
      icon={<InsightsIcon sx={{ color: AI_ACCENT, fontSize: 18 }} />}
      headerChips={headerChips}
      provenance={provenance}
    >
      <Typography variant="caption" sx={{ color: 'rgba(148,163,184,0.7)', mb: 1.5, display: 'block', lineHeight: 1.5 }}>
        Transformers operating near thermal limit (≥70% morning load), ranked by XGBoost failure probability.
        GCN scores available for synthetic-grid nodes (XFMR_TRF_*); formula scores for production assets (XFMR-HOU-*).
      </Typography>

      {loading && (
        <Box sx={{ py: 3, textAlign: 'center' }}>
          <CircularProgress size={24} sx={{ color: AI_ACCENT }} />
          <Typography variant="caption" sx={{ display: 'block', mt: 1, color: 'rgba(148,163,184,0.5)' }}>
            Fetching ML predictions…
          </Typography>
        </Box>
      )}

      {error && (
        <Alert
          severity="error"
          sx={{ bgcolor: 'rgba(239,68,68,0.08)', color: '#FCA5A5', mb: 1, fontSize: 12,
                '& .MuiAlert-icon': { color: '#EF4444' } }}
        >
          {error}
        </Alert>
      )}

      {!loading && !error && predictions.length === 0 && (
        <Alert
          severity="info"
          sx={{ bgcolor: 'rgba(59,130,246,0.08)', fontSize: 12,
                '& .MuiAlert-icon': { color: '#3B82F6' } }}
        >
          No transformers above threshold. Backend returned 0 results for min_load_pct=70.
        </Alert>
      )}

      {!loading && predictions.length > 0 && (
        <TableContainer sx={{ maxHeight: 440 }}>
          <Table size="small" stickyHeader>
            <TableHead>
              <TableRow>
                <TableCell sx={{ bgcolor: '#1E293B', fontWeight: 600, fontSize: 11, py: 0.75, color: 'rgba(148,163,184,0.9)' }}>
                  Transformer
                </TableCell>
                <TableCell sx={{ bgcolor: '#1E293B', fontWeight: 600, fontSize: 11, py: 0.75, color: 'rgba(148,163,184,0.9)' }}>
                  Failure Prob.
                </TableCell>
                <TableCell sx={{ bgcolor: '#1E293B', fontWeight: 600, fontSize: 11, py: 0.75, color: 'rgba(148,163,184,0.9)' }}>
                  Model
                </TableCell>
                <TableCell sx={{ bgcolor: '#1E293B', fontWeight: 600, fontSize: 11, py: 0.75, color: 'rgba(148,163,184,0.9)' }}>
                  Risk
                </TableCell>
                <TableCell sx={{ bgcolor: '#1E293B', py: 0.75, width: 80 }} />
              </TableRow>
            </TableHead>
            <TableBody>
              {predictions.map((row) => {
                const scoreSource = getScoreSource(row.transformer_id);
                const riskColor = getRiskColor(row.predicted_risk);
                const isExpanded = expandedRows.has(row.transformer_id);
                return (
                  <React.Fragment key={row.transformer_id}>
                    <TableRow
                      sx={{
                        '&:hover': { bgcolor: AI_ACCENT_RGBA(0.04) },
                        bgcolor: row.predicted_risk >= 0.7 ? alpha('#EF4444', 0.04) : 'transparent',
                      }}
                    >
                      {/* Transformer ID */}
                      <TableCell sx={{ py: 0.75 }}>
                        <Typography
                          variant="caption"
                          sx={{ fontFamily: AI_MONO, fontSize: 11, color: 'rgba(255,255,255,0.85)' }}
                        >
                          {row.transformer_id}
                        </Typography>
                      </TableCell>

                      {/* Failure probability with AIValue provenance */}
                      <TableCell sx={{ py: 0.75 }}>
                        <AIValue
                          tooltip={{
                            model: scoreSource === 'gcn'
                              ? 'GCN (Graph Convolutional Network) — FLUX_DB.ML_DEMO.GNN_PREDICTIONS'
                              : 'XGBoost formula score — FLUX_DB.ML_DEMO.V_TRANSFORMER_ML_INFERENCE',
                            source: 'FLUX_DB.ML_DEMO.V_TRANSFORMER_ML_INFERENCE',
                            lastUpdated: fetchedAt ?? new Date().toISOString(),
                            accuracy: '99.82% (XGBoost transformer-failure model)',
                            latencyMs: undefined,
                          }}
                        >
                          <Box sx={{ display: 'inline-flex', alignItems: 'center', gap: 0.75 }}>
                            <Box
                              sx={{
                                width: 48, height: 6,
                                bgcolor: 'rgba(255,255,255,0.08)',
                                borderRadius: 0.5, overflow: 'hidden',
                              }}
                            >
                              <Box
                                sx={{
                                  width: `${row.predicted_risk * 100}%`,
                                  height: '100%',
                                  bgcolor: riskColor,
                                  transition: 'width 0.3s ease',
                                }}
                              />
                            </Box>
                            <Typography
                              variant="caption"
                              sx={{ fontFamily: AI_MONO, color: riskColor, fontSize: 11, minWidth: 32 }}
                            >
                              {(row.predicted_risk * 100).toFixed(0)}%
                            </Typography>
                          </Box>
                        </AIValue>
                      </TableCell>

                      {/* GCN / Formula badge */}
                      <TableCell sx={{ py: 0.75 }}>
                        <AIBadge variant={scoreSource} />
                      </TableCell>

                      {/* Risk level chip */}
                      <TableCell sx={{ py: 0.75 }}>
                        <Chip
                          size="small"
                          label={getRiskLabel(row.risk_level)}
                          sx={{
                            height: 18, fontSize: 9, fontWeight: 700,
                            bgcolor: alpha(riskColor, 0.15),
                            color: riskColor,
                            border: `1px solid ${alpha(riskColor, 0.4)}`,
                            '& .MuiChip-label': { px: 0.75 },
                          }}
                        />
                      </TableCell>

                      {/* Actions: expand features + ask agent */}
                      <TableCell sx={{ py: 0.75 }}>
                        <Stack direction="row" spacing={0.5} alignItems="center">
                          <Box
                            component="span"
                            onClick={() => toggleRow(row.transformer_id)}
                            sx={{ cursor: 'pointer', color: 'rgba(148,163,184,0.5)', display: 'flex', '&:hover': { color: 'rgba(148,163,184,0.9)' } }}
                          >
                            {isExpanded
                              ? <ExpandLessIcon sx={{ fontSize: 15 }} />
                              : <ExpandMoreIcon sx={{ fontSize: 15 }} />}
                          </Box>
                          <Button
                            size="small"
                            startIcon={<AutoAwesomeIcon sx={{ fontSize: 10 }} />}
                            onClick={() => handleAskAgent(row)}
                            sx={{
                              fontSize: 9, py: 0.25, px: 0.75, minWidth: 0,
                              color: AI_ACCENT,
                              border: `1px solid ${AI_ACCENT_RGBA(0.35)}`,
                              '&:hover': { bgcolor: AI_ACCENT_RGBA(0.08), borderColor: AI_ACCENT },
                            }}
                          >
                            Ask
                          </Button>
                        </Stack>
                      </TableCell>
                    </TableRow>

                    {/* T.6 collapsible feature inputs */}
                    <TableRow>
                      <TableCell colSpan={5} sx={{ py: 0, px: 1, border: 'none' }}>
                        <Collapse in={isExpanded} unmountOnExit>
                          <FeatureDetails row={row} />
                        </Collapse>
                      </TableCell>
                    </TableRow>
                  </React.Fragment>
                );
              })}
            </TableBody>
          </Table>
        </TableContainer>
      )}
    </AISurface>
  );
};
