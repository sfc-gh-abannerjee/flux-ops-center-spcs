import { keyframes } from '@mui/system';

/** opacity 0→1 + translateY 8→0, 240ms ease-out */
export const aiFadeUp = keyframes`
  from { opacity: 0; transform: translateY(8px); }
  to   { opacity: 1; transform: translateY(0); }
`;

/** radial violet glow ring, 2s infinite — use on B7 map markers */
export const aiPulse = keyframes`
  0%   { box-shadow: 0 0 0 0 rgba(139, 92, 246, 0.45); }
  70%  { box-shadow: 0 0 0 12px rgba(139, 92, 246, 0); }
  100% { box-shadow: 0 0 0 0 rgba(139, 92, 246, 0); }
`;

/** scale pop for ML score updates, 320ms */
export const aiNumberPop = keyframes`
  0%   { transform: scale(1); }
  40%  { transform: scale(1.06); }
  100% { transform: scale(1); }
`;

/** sx-ready animation strings for convenience */
export const sxAiFadeUp    = `${aiFadeUp}    240ms ease-out both`;
export const sxAiPulse     = `${aiPulse}     2s   infinite`;
export const sxAiNumberPop = `${aiNumberPop} 320ms ease-out both`;
