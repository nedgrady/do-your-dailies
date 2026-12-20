import { Box, Stack, Typography } from '@mui/material'
import { Link } from '@tanstack/react-router'

export default function Wordmark() {
  return (
    <Stack
      component={Link}
      to="/today"
      direction="row"
      spacing={1}
      sx={{ alignItems: 'center', color: 'inherit', textDecoration: 'none' }}
    >
      <Box
        sx={{
          width: 22,
          height: 22,
          borderRadius: 0.75,
          bgcolor: 'primary.main',
          color: 'primary.contrastText',
          fontSize: 9,
          fontWeight: 700,
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
        }}
      >
        DD
      </Box>
      <Typography variant="h6" component="span">
        Do Your Dailies
      </Typography>
    </Stack>
  )
}
