import React from 'react';
import { Box, Typography } from '@mui/material';
import { AI_GLASS, AI_LABEL_SX } from './aiTokens';

interface AISurfaceProps {
  title?: string;
  icon?: React.ReactNode;
  /** Slot for a row of chips rendered at the right side of the header */
  headerChips?: React.ReactNode;
  /** Footer node — typically an AIBadge row or provenance line */
  provenance?: React.ReactNode;
  children?: React.ReactNode;
  sx?: object;
}

export const AISurface: React.FC<AISurfaceProps> = ({
  title,
  icon,
  headerChips,
  provenance,
  children,
  sx,
}) => {
  const hasHeader = title || icon || headerChips;

  return (
    <Box sx={{ ...AI_GLASS, p: 2, position: 'relative', ...sx }}>
      {hasHeader && (
        <Box
          sx={{
            display: 'flex',
            alignItems: 'center',
            gap: 1,
            mb: 1.5,
            flexWrap: 'wrap',
          }}
        >
          {icon}
          {title && (
            <Typography component="span" sx={AI_LABEL_SX}>
              {title}
            </Typography>
          )}
          {headerChips && (
            <Box
              sx={{ ml: 'auto', display: 'flex', gap: 0.5, flexWrap: 'wrap' }}
            >
              {headerChips}
            </Box>
          )}
        </Box>
      )}

      {children}

      {provenance && (
        <Box
          sx={{
            mt: 1.5,
            pt: 1,
            borderTop: '1px solid rgba(139, 92, 246, 0.12)',
          }}
        >
          {provenance}
        </Box>
      )}
    </Box>
  );
};
