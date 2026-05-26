/**
 * Live Outage Map Layer
 *
 * useLiveOutages: SSE primary + polling fallback hook. Manages connection state
 *   and upserts outage events by outage_id.
 * useOutageLiveLayer: Returns deck.gl ScatterplotLayer[] for map rendering.
 *   Pulse animation for ACTIVE outages, fade for RESOLVED.
 */
import { useState, useEffect, useRef, useCallback } from 'react';
import { ScatterplotLayer } from '@deck.gl/layers';
import { OutageEvent } from '../types';

// ── SSE + polling hook ──────────────────────────────────────────────────────

interface LiveOutagesResult {
  liveOutages: OutageEvent[];
  activeCount: number;
  connectionMode: 'sse' | 'polling' | 'disconnected';
}

export function useLiveOutages(enabled: boolean): LiveOutagesResult {
  const [liveOutages, setLiveOutages] = useState<OutageEvent[]>([]);
  const [connectionMode, setConnectionMode] = useState<'sse' | 'polling' | 'disconnected'>('disconnected');
  const readerRef = useRef<ReadableStreamDefaultReader<Uint8Array> | null>(null);
  const pollIntervalRef = useRef<ReturnType<typeof setInterval> | null>(null);
  const sseRetryRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const abortRef = useRef<AbortController | null>(null);

  // Parse incoming SSE payload and upsert into state
  const handleOutagePayload = useCallback((payload: string) => {
    try {
      const event: OutageEvent = JSON.parse(payload);
      setLiveOutages(prev => {
        const idx = prev.findIndex(o => o.outage_id === event.outage_id);
        if (event.status === 'RESOLVED') {
          // Keep for 10s for fade-out, then remove
          setTimeout(() => {
            setLiveOutages(cur => cur.filter(o => o.outage_id !== event.outage_id));
          }, 10_000);
          if (idx >= 0) return prev.map((o, i) => i === idx ? event : o);
          return prev;
        }
        if (idx >= 0) return prev.map((o, i) => i === idx ? event : o);
        return [...prev, event];
      });
    } catch { /* ignore malformed payloads */ }
  }, []);

  // ── Polling fallback ────────────────────────────────────────────────────
  const startPolling = useCallback(() => {
    if (pollIntervalRef.current) return;
    setConnectionMode('polling');
    const fetchOpen = async () => {
      try {
        const r = await fetch('/api/outages/open?minutes=120&limit=200');
        if (r.ok) {
          const data: OutageEvent[] = await r.json();
          setLiveOutages(data.filter(o => o.status !== 'RESOLVED'));
        }
      } catch { /* network error — keep last state */ }
    };
    fetchOpen();
    // C2 BOOTSTRAP: also seed on first poll start
    pollIntervalRef.current = setInterval(fetchOpen, 5_000);
  }, []);

  const stopPolling = useCallback(() => {
    if (pollIntervalRef.current) {
      clearInterval(pollIntervalRef.current);
      pollIntervalRef.current = null;
    }
  }, []);

  // ── SSE primary (fetch + ReadableStream — same pattern as ChatDrawer.tsx:395-420) ──
  const startSSE = useCallback(() => {
    const abort = new AbortController();
    abortRef.current = abort;

    (async () => {
      try {
        const response = await fetch('/api/outages/stream', {
          headers: { Accept: 'text/event-stream' },
          signal: abort.signal,
        });
        if (!response.ok || !response.body) throw new Error('SSE connect failed');

        // C2 BOOTSTRAP: seed existing open outages when SSE connects
        try {
          const seedResp = await fetch('/api/outages/open?minutes=120&limit=200');
          if (seedResp.ok) {
            const seedData: OutageEvent[] = await seedResp.json();
            setLiveOutages(seedData.filter(o => o.status !== 'RESOLVED'));
          }
        } catch { /* seed failure is non-fatal — SSE updates will fill in */ }

        stopPolling();
        setConnectionMode('sse');

        const reader = response.body.getReader();
        readerRef.current = reader;
        const decoder = new TextDecoder();
        let buffer = '';

        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          buffer += decoder.decode(value, { stream: true });
          const lines = buffer.split('\n');
          buffer = lines.pop() ?? '';
          for (const line of lines) {
            if (line.startsWith('data: ')) {
              handleOutagePayload(line.slice(6).trim());
            }
            // ': keepalive' lines are ignored (SSE comments)
          }
        }
      } catch (err: unknown) {
        if ((err as Error).name === 'AbortError') return;
        // SSE dropped — fall back to polling, retry SSE in 30s
        startPolling();
        sseRetryRef.current = setTimeout(() => {
          startSSE();
        }, 30_000);
      }
    })();
  }, [handleOutagePayload, startPolling, stopPolling]);

  useEffect(() => {
    if (!enabled) {
      abortRef.current?.abort();
      stopPolling();
      if (sseRetryRef.current) clearTimeout(sseRetryRef.current);
      setLiveOutages([]);
      setConnectionMode('disconnected');
      return;
    }
    startSSE();
    return () => {
      abortRef.current?.abort();
      stopPolling();
      if (sseRetryRef.current) clearTimeout(sseRetryRef.current);
    };
  }, [enabled, startSSE, stopPolling]);

  const activeCount = liveOutages.filter(o => o.status !== 'RESOLVED').length;
  return { liveOutages, activeCount, connectionMode };
}

// ── deck.gl layer hook ──────────────────────────────────────────────────────

const SEVERITY_COLORS: Record<string, [number, number, number, number]> = {
  CRITICAL: [239, 68,  68,  230],   // red
  HIGH:     [249, 115, 22,  220],   // orange
  MEDIUM:   [245, 158, 11,  200],   // amber
  LOW:      [250, 204, 21,  180],   // yellow
};

interface OutageLayerProps {
  outages: OutageEvent[];
  animationTime: number;
  visible: boolean;
}

export function useOutageLiveLayer({ outages, animationTime, visible }: OutageLayerProps) {
  if (!visible || outages.length === 0) return [];

  // Two-pass: glow ring (larger, pulsing) + solid fill
  const active = outages.filter(o => o.status !== 'RESOLVED');
  const resolving = outages.filter(o => o.status === 'RESOLVED');

  const pulseScale = 1 + 0.4 * ((Math.sin(animationTime * 2.5) + 1) / 2);

  return [
    // Pulse ring for active outages
    new ScatterplotLayer({
      id: 'outage-pulse-ring',
      data: active,
      getPosition: (d: OutageEvent) => [d.longitude, d.latitude],
      getRadius: (d: OutageEvent) => (d.severity === 'CRITICAL' ? 2200 : 1600) * pulseScale,
      getFillColor: (d: OutageEvent) => {
        const c = SEVERITY_COLORS[d.severity] ?? SEVERITY_COLORS.MEDIUM;
        return [c[0], c[1], c[2], Math.round(c[3] * 0.3)];
      },
      pickable: false,
      radiusUnits: 'meters',
      updateTriggers: { getRadius: animationTime, getFillColor: animationTime },
    }),
    // Solid fill for active outages (pickable — opens detail drawer)
    new ScatterplotLayer({
      id: 'outage-markers',
      data: active,
      getPosition: (d: OutageEvent) => [d.longitude, d.latitude],
      getRadius: (d: OutageEvent) => d.severity === 'CRITICAL' ? 1800 : 1200,
      getFillColor: (d: OutageEvent) => SEVERITY_COLORS[d.severity] ?? SEVERITY_COLORS.MEDIUM,
      getLineColor: [255, 255, 255, 200] as [number, number, number, number],
      lineWidthMinPixels: 1,
      stroked: true,
      pickable: true,
      radiusUnits: 'meters',
    }),
    // Fading resolved outages
    ...(resolving.length > 0 ? [new ScatterplotLayer({
      id: 'outage-resolving',
      data: resolving,
      getPosition: (d: OutageEvent) => [d.longitude, d.latitude],
      getRadius: 1000,
      getFillColor: [100, 100, 100, 80] as [number, number, number, number],
      pickable: false,
      radiusUnits: 'meters',
    })] : []),
  ];
}
