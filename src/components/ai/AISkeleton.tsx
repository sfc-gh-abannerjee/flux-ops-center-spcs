import React from 'react';
import { Box, Skeleton } from '@mui/material';
import { AI_ACCENT_RGBA } from './aiTokens';

type AISkeletonVariant = 'row' | 'panel' | 'chip';

interface AISkeletonProps {
  variant?: AISkeletonVariant;
  width?: number | string;
}

const shimmerSx = {
  bgcolor: AI_ACCENT_RGBA(0.08),
  '&::after': {
    background: `linear-gradient(
      90deg,
      transparent,
      ${AI_ACCENT_RGBA(0.13)},
      transparent
    )`,
  },
} as const;

export const AISkeleton: React.FC<AISkeletonProps> = ({
  variant = 'row',
  width,
}) => {
  if (variant === 'chip') {
    return (
      <Skeleton
        variant="rounded"
        width={width ?? 72}
        height={22}
        sx={shimmerSx}
      />
    );
  }

  if (variant === 'panel') {
    return (
      <Box sx={{ display: 'flex', flexDirection: 'column', gap: 1, p: 1.5 }}>
        <Skeleton variant="text" width="60%" height={18} sx={shimmerSx} />
        <Skeleton variant="rounded" width="100%" height={48} sx={shimmerSx} />
        <Skeleton variant="text" width="40%" height={14} sx={shimmerSx} />
      </Box>
    );
  }

  // row
  return (
    <Box sx={{ display: 'flex', alignItems: 'center', gap: 1 }}>
      <Skeleton variant="circular" width={20} height={20} sx={shimmerSx} />
      <Skeleton
        variant="text"
        width={width ?? '80%'}
        height={16}
        sx={shimmerSx}
      />
    </Box>
  );
};
