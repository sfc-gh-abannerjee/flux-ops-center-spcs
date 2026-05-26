import React from 'react';
import { Chip } from '@mui/material';
import HubIcon from '@mui/icons-material/Hub';
import FunctionsIcon from '@mui/icons-material/Functions';
import AutoAwesomeIcon from '@mui/icons-material/AutoAwesome';
import SmartToyIcon from '@mui/icons-material/SmartToy';
import { AI_ACCENT, AI_ACCENT_RGBA } from './aiTokens';

export type AIBadgeVariant = 'gcn' | 'formula' | 'cortex' | 'agent';

interface AIBadgeProps {
  variant: AIBadgeVariant;
  size?: 'small' | 'medium';
}

type BadgeConfig = {
  label: string;
  icon: React.ReactElement;
  violet: boolean;
};

const CONFIG: Record<AIBadgeVariant, BadgeConfig> = {
  gcn: {
    label: 'GCN',
    icon: <HubIcon sx={{ fontSize: 12 }} />,
    violet: true,
  },
  formula: {
    label: 'Formula',
    icon: <FunctionsIcon sx={{ fontSize: 12 }} />,
    violet: false,
  },
  cortex: {
    label: 'Cortex',
    icon: <AutoAwesomeIcon sx={{ fontSize: 12 }} />,
    violet: true,
  },
  agent: {
    label: 'Agent',
    icon: <SmartToyIcon sx={{ fontSize: 12 }} />,
    violet: true,
  },
};

export const AIBadge: React.FC<AIBadgeProps> = ({ variant, size = 'small' }) => {
  const { label, icon, violet } = CONFIG[variant];

  return (
    <Chip
      size={size}
      label={label}
      icon={icon}
      sx={{
        height: 20,
        fontSize: 10,
        fontWeight: 600,
        letterSpacing: '0.06em',
        bgcolor: violet
          ? AI_ACCENT_RGBA(0.15)
          : 'rgba(100, 116, 139, 0.15)',
        color: violet ? AI_ACCENT : 'rgba(148, 163, 184, 0.9)',
        border: `1px solid ${
          violet ? AI_ACCENT_RGBA(0.3) : 'rgba(100, 116, 139, 0.25)'
        }`,
        '& .MuiChip-icon': {
          color: violet ? AI_ACCENT : 'rgba(148, 163, 184, 0.7)',
          ml: 0.5,
        },
        '& .MuiChip-label': { px: 1 },
      }}
    />
  );
};
