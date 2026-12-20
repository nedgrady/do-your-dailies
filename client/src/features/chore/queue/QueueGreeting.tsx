import { Box, Typography } from '@mui/material'

function greetingFor(now: Date): string {
  const hour = now.getHours()
  if (hour < 12) return 'Good morning'
  if (hour < 18) return 'Good afternoon'
  return 'Good evening'
}

interface QueueGreetingProps {
  toDo: number
  done: number
  now: Date
}

// The first thing on the queue page: who it's for and where things stand.
export default function QueueGreeting({ toDo, done, now }: QueueGreetingProps) {
  return (
    <Box sx={{ pt: 1, pb: 3 }}>
      <Typography variant="overline" color="text.secondary" component="p">
        {greetingFor(now)}
      </Typography>
      <Typography variant="h4" component="h1">
        {`${toDo} left · ${done} done`}
      </Typography>
    </Box>
  )
}
