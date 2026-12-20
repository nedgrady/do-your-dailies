import { apiBaseUrl } from '#/lib/axios'
import { http, HttpResponse } from 'msw'

// In-memory stand-in for the Go API. Used by the dev server when
// VITE_ENABLE_MSW=true and by the test server. Shapes follow
// server/openapi/openapi.yaml. Scheduling maths here is a rough mock, not the
// real server logic.

const DAY_MS = 24 * 60 * 60 * 1000
const DISPLAY_UNITS = ['DAY', 'WEEK', 'MONTH', 'YEAR'] as const
type DisplayUnit = (typeof DISPLAY_UNITS)[number]

// Chores per day the mock user says they are willing to do.
const DESIRED_CAPACITY = 2

interface Chore {
  id: number
  name: string
  cadenceInDays: number
  displayUnit: DisplayUnit
  emoji: string
  createdAt: string
  updatedAt: string
}

interface ChoreCompletor {
  id: number
  name: string
  createdAt: string
  updatedAt: string
}

interface ChoreCompletion {
  id: number
  choreId: number
  choreCompletorIds: number[]
  createdAt: string
  updatedAt: string
}

interface Outcome {
  status: number
  body?: unknown
}

interface StoredOutcome extends Outcome {
  fingerprint: string
}

interface MockState {
  nextId: number
  chores: Chore[]
  completors: ChoreCompletor[]
  completions: ChoreCompletion[]
  idempotency: Map<string, StoredOutcome>
}

type Parsed<T> = { ok: true; value: T } | { ok: false; message: string }

interface ChorePatch {
  name?: string
  cadenceInDays?: number
  displayUnit?: DisplayUnit
  emoji?: string
  lastCompletedAt?: string
}

interface NewChore extends ChorePatch {
  name: string
  cadenceInDays: number
}

const nowIso = () => new Date().toISOString()

function daysAgo(days: number): string {
  return new Date(Date.now() - days * DAY_MS).toISOString()
}

function createSeedState(): MockState {
  const chore = (
    id: number,
    name: string,
    cadenceInDays: number,
    displayUnit: DisplayUnit,
    emoji: string,
  ): Chore => ({
    id,
    name,
    cadenceInDays,
    displayUnit,
    emoji,
    createdAt: daysAgo(90),
    updatedAt: daysAgo(90),
  })

  const completor = (id: number, name: string): ChoreCompletor => ({
    id,
    name,
    createdAt: daysAgo(90),
    updatedAt: daysAgo(90),
  })

  const completion = (
    id: number,
    choreId: number,
    choreCompletorIds: number[],
    daysBefore: number,
  ): ChoreCompletion => ({
    id,
    choreId,
    choreCompletorIds,
    createdAt: daysAgo(daysBefore),
    updatedAt: daysAgo(daysBefore),
  })

  return {
    nextId: 100,
    chores: [
      chore(1, 'Vacuum living room', 7, 'WEEK', '🧹'),
      chore(2, 'Clean bathroom', 14, 'WEEK', '🚿'),
      chore(3, 'Take out trash', 2, 'DAY', '🗑️'),
      chore(4, 'Water plants', 3, 'DAY', '🪴'),
      chore(5, 'Change bedsheets', 14, 'WEEK', ''),
      chore(6, 'Descale kettle', 60, 'MONTH', ''),
    ],
    completors: [completor(1, 'Alex'), completor(2, 'Sam')],
    completions: [
      completion(1, 1, [1], 3),
      completion(2, 2, [2], 20),
      completion(3, 3, [1], 0.5),
      // Backdated completion: no completor recorded.
      completion(4, 4, [], 1),
    ],
    idempotency: new Map(),
  }
}

let state = createSeedState()

// Call between tests to start again from the seed data.
export function resetMockState() {
  state = createSeedState()
}

function nextId(): number {
  const id = state.nextId
  state.nextId += 1
  return id
}

function latestCompletionFor(choreId: number): ChoreCompletion | undefined {
  return state.completions
    .filter((completion) => completion.choreId === choreId)
    .sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt))[0]
}

function buildQueue() {
  const nowMs = Date.now()

  return state.chores
    .map((chore) => {
      const latest = latestCompletionFor(chore.id)
      const lastMs = latest ? Date.parse(latest.createdAt) : undefined
      const cadenceMs = chore.cadenceInDays * DAY_MS

      return {
        choreId: chore.id,
        choreName: chore.name,
        cadenceInDays: chore.cadenceInDays,
        priority: lastMs === undefined ? 1 : (nowMs - lastMs) / cadenceMs,
        ...(latest && {
          latestCompletionId: latest.id,
          lastCompletedAt: latest.createdAt,
        }),
        dueAt: new Date((lastMs ?? nowMs) + cadenceMs).toISOString(),
        emoji: chore.emoji,
      }
    })
    .sort((a, b) => b.priority - a.priority)
}

function buildPreview(days: number) {
  const nowMs = Date.now()
  // Chore id -> day offset on which it is next due.
  const nextDueDay = new Map<number, number>()

  for (const chore of state.chores) {
    const latest = latestCompletionFor(chore.id)
    const dueMs = latest
      ? Date.parse(latest.createdAt) + chore.cadenceInDays * DAY_MS
      : nowMs
    nextDueDay.set(chore.id, Math.max(1, Math.ceil((dueMs - nowMs) / DAY_MS)))
  }

  const dayList = []
  for (let dayOffset = 1; dayOffset <= days; dayOffset += 1) {
    const due = state.chores.filter(
      (chore) => nextDueDay.get(chore.id) === dayOffset,
    )
    // Assume every due chore gets done that day, so it comes back a cadence later.
    for (const chore of due) {
      nextDueDay.set(chore.id, dayOffset + chore.cadenceInDays)
    }
    dayList.push({
      dayOffset,
      chores: due.map((chore) => ({
        choreId: chore.id,
        choreName: chore.name,
      })),
    })
  }

  return { days: dayList }
}

function buildInsights() {
  const requiredPerDay = state.chores.reduce(
    (total, chore) => total + 1 / chore.cadenceInDays,
    0,
  )
  const utilizationRatio = requiredPerDay / DESIRED_CAPACITY

  return {
    userDesiredCapacity: DESIRED_CAPACITY,
    utilizationRatio,
    minCapacityToKeepUtilizationRatioGreaterThanOne: requiredPerDay,
    choreProjections: state.chores.map((chore) => ({
      chore,
      // Over capacity, each chore slips proportionally.
      projectedCadence: chore.cadenceInDays * Math.max(1, utilizationRatio),
    })),
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function isPositiveInteger(value: unknown): value is number {
  return typeof value === 'number' && Number.isInteger(value) && value >= 1
}

function isDisplayUnit(value: unknown): value is DisplayUnit {
  return DISPLAY_UNITS.some((unit) => unit === value)
}

function fail(message: string): { ok: false; message: string } {
  return { ok: false, message }
}

function parseChorePatch(input: unknown): Parsed<ChorePatch> {
  if (!isRecord(input)) return fail('Body must be a JSON object.')

  const patch: ChorePatch = {}

  if (input.name !== undefined) {
    if (typeof input.name !== 'string' || input.name.trim() === '') {
      return fail('name must be a non-blank string.')
    }
    patch.name = input.name.trim()
  }
  if (input.cadenceInDays !== undefined) {
    if (!isPositiveInteger(input.cadenceInDays)) {
      return fail('cadenceInDays must be an integer of at least 1.')
    }
    patch.cadenceInDays = input.cadenceInDays
  }
  if (input.displayUnit !== undefined) {
    if (!isDisplayUnit(input.displayUnit)) {
      return fail('displayUnit must be DAY, WEEK, MONTH or YEAR.')
    }
    patch.displayUnit = input.displayUnit
  }
  if (input.emoji !== undefined) {
    if (typeof input.emoji !== 'string' || input.emoji.length > 32) {
      return fail('emoji must be a string of at most 32 characters.')
    }
    patch.emoji = input.emoji
  }
  if (input.lastCompletedAt !== undefined) {
    if (
      typeof input.lastCompletedAt !== 'string' ||
      Number.isNaN(Date.parse(input.lastCompletedAt))
    ) {
      return fail('lastCompletedAt must be an RFC 3339 timestamp.')
    }
    patch.lastCompletedAt = input.lastCompletedAt
  }

  return { ok: true, value: patch }
}

function parseCreateChore(input: unknown): Parsed<NewChore> {
  const patch = parseChorePatch(input)
  if (!patch.ok) return patch

  const { name, cadenceInDays } = patch.value
  if (name === undefined || cadenceInDays === undefined) {
    return fail('name and cadenceInDays are required.')
  }

  return { ok: true, value: { ...patch.value, name, cadenceInDays } }
}

function addChore(input: NewChore): Chore {
  const timestamp = nowIso()
  const chore: Chore = {
    id: nextId(),
    name: input.name,
    cadenceInDays: input.cadenceInDays,
    displayUnit: input.displayUnit ?? 'DAY',
    emoji: input.emoji ?? '',
    createdAt: timestamp,
    updatedAt: timestamp,
  }
  state.chores.push(chore)

  if (input.lastCompletedAt) {
    state.completions.push({
      id: nextId(),
      choreId: chore.id,
      choreCompletorIds: [],
      createdAt: input.lastCompletedAt,
      updatedAt: timestamp,
    })
  }

  return chore
}

function invalid(message: string): Outcome {
  return { status: 422, body: { error: message } }
}

function notFound(what: string): Outcome {
  return { status: 404, body: { error: `${what} not found.` } }
}

function respond({ status, body }: Outcome): Response {
  if (status === 204) return new HttpResponse(null, { status })
  return new HttpResponse(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  })
}

// Handles Idempotency-Key: a repeat with the same key replays the first
// successful response; the same key with a different body is a 422.
async function mutate(
  request: Request,
  run: (body: unknown) => Outcome,
): Promise<Response> {
  const bodyText = await request.text()
  const key = request.headers.get('Idempotency-Key')

  if (key) {
    const previous = state.idempotency.get(key)
    if (previous) {
      return respond(
        previous.fingerprint === bodyText
          ? previous
          : invalid('Idempotency-Key reused with a different request body.'),
      )
    }
  }

  let body: unknown
  try {
    body = bodyText ? JSON.parse(bodyText) : undefined
  } catch {
    return respond(invalid('Invalid JSON payload.'))
  }

  const outcome = run(body)
  if (key && outcome.status < 300) {
    state.idempotency.set(key, { ...outcome, fingerprint: bodyText })
  }
  return respond(outcome)
}

const apiUrl = (path: string) => `${apiBaseUrl}/api${path}`

export const handlers = [
  http.get(`${apiBaseUrl}/health`, () => HttpResponse.text('ok')),

  // Chore completors
  http.get(apiUrl('/chore-completors'), () =>
    HttpResponse.json(state.completors),
  ),
  http.post(apiUrl('/chore-completors'), ({ request }) =>
    mutate(request, (body) => {
      const name = isRecord(body) ? body.name : undefined
      if (typeof name !== 'string' || name.trim() === '') {
        return invalid('name must be a non-blank string.')
      }
      const timestamp = nowIso()
      const completor: ChoreCompletor = {
        id: nextId(),
        name: name.trim(),
        createdAt: timestamp,
        updatedAt: timestamp,
      }
      state.completors.push(completor)
      return { status: 201, body: completor }
    }),
  ),

  // Chores
  http.get(apiUrl('/chores'), () => HttpResponse.json(state.chores)),
  http.post(apiUrl('/chores'), ({ request }) =>
    mutate(request, (body) => {
      const parsed = parseCreateChore(body)
      if (!parsed.ok) return invalid(parsed.message)
      return { status: 201, body: addChore(parsed.value) }
    }),
  ),
  http.post(apiUrl('/chores/bulk'), ({ request }) =>
    mutate(request, (body) => {
      if (!isRecord(body) || !Array.isArray(body.chores)) {
        return invalid('chores must be an array.')
      }
      const rows = body.chores.map(parseCreateChore)
      const errors = rows.flatMap((row, index) =>
        row.ok ? [] : [{ index, message: row.message }],
      )
      if (errors.length > 0) return { status: 422, body: { errors } }

      const values = rows.flatMap((row) => (row.ok ? [row.value] : []))
      return { status: 201, body: values.map(addChore) }
    }),
  ),
  http.get(apiUrl('/chores/:id'), ({ params }) => {
    const chore = state.chores.find((c) => c.id === Number(params.id))
    if (!chore) return respond(notFound('Chore'))
    return HttpResponse.json(chore)
  }),
  http.put(apiUrl('/chores/:id'), ({ request, params }) => {
    const chore = state.chores.find((c) => c.id === Number(params.id))
    if (!chore) return respond(notFound('Chore'))

    return mutate(request, (body) => {
      const parsed = parseChorePatch(body)
      if (!parsed.ok) return invalid(parsed.message)

      // Omitted fields are left unchanged; an empty emoji clears it.
      const { name, cadenceInDays, displayUnit, emoji } = parsed.value
      if (name !== undefined) chore.name = name
      if (cadenceInDays !== undefined) chore.cadenceInDays = cadenceInDays
      if (displayUnit !== undefined) chore.displayUnit = displayUnit
      if (emoji !== undefined) chore.emoji = emoji
      chore.updatedAt = nowIso()

      return { status: 200, body: chore }
    })
  }),
  http.delete(apiUrl('/chores/:id'), ({ params }) => {
    const index = state.chores.findIndex((c) => c.id === Number(params.id))
    if (index === -1) return respond(notFound('Chore'))
    state.chores.splice(index, 1)
    return respond({ status: 204 })
  }),

  // Insights, queue and preview
  http.get(apiUrl('/chore-insights'), () => HttpResponse.json(buildInsights())),
  http.get(apiUrl('/chore-queue'), () => HttpResponse.json(buildQueue())),
  http.get(apiUrl('/chore-preview'), ({ request }) => {
    const days = Number(new URL(request.url).searchParams.get('days'))
    if (!Number.isInteger(days) || days < 1 || days > 90) {
      return respond({
        status: 400,
        body: { error: 'days must be an integer from 1 to 90.' },
      })
    }
    return HttpResponse.json(buildPreview(days))
  }),

  // Chore completions
  http.get(apiUrl('/chore-completions'), ({ request }) => {
    const query = new URL(request.url).searchParams
    const start = Date.parse(query.get('start') ?? '')
    const end = Date.parse(query.get('end') ?? '')
    if (Number.isNaN(start) || Number.isNaN(end)) {
      return respond({
        status: 400,
        body: { error: 'start and end must be RFC 3339 timestamps.' },
      })
    }
    return HttpResponse.json(
      state.completions.filter((completion) => {
        const createdMs = Date.parse(completion.createdAt)
        return createdMs >= start && createdMs <= end
      }),
    )
  }),
  http.post(apiUrl('/chore-completions'), ({ request }) =>
    mutate(request, (body) => {
      const { choreId, choreCompletorIds } = isRecord(body) ? body : {}
      if (
        !isPositiveInteger(choreId) ||
        !Array.isArray(choreCompletorIds) ||
        choreCompletorIds.length === 0 ||
        !choreCompletorIds.every(isPositiveInteger)
      ) {
        return invalid(
          'choreId and a non-empty choreCompletorIds are required.',
        )
      }

      if (!state.chores.some((chore) => chore.id === choreId)) {
        return notFound('Chore')
      }

      const knownCompletorIds = new Set(state.completors.map((c) => c.id))
      if (!choreCompletorIds.every((id) => knownCompletorIds.has(id))) {
        return invalid('choreCompletorIds must belong to this account.')
      }

      const timestamp = nowIso()
      const completion: ChoreCompletion = {
        id: nextId(),
        choreId,
        choreCompletorIds,
        createdAt: timestamp,
        updatedAt: timestamp,
      }
      state.completions.push(completion)
      return { status: 201, body: completion }
    }),
  ),
  http.delete(apiUrl('/chore-completions/:id'), ({ params }) => {
    const index = state.completions.findIndex(
      (completion) => completion.id === Number(params.id),
    )
    if (index === -1) return respond(notFound('Chore completion'))
    // The real API soft deletes; the mock just removes the record.
    state.completions.splice(index, 1)
    return respond({ status: 204 })
  }),

  // Anything not listed above fails loudly so gaps show up in the console.
  http.all(`${apiBaseUrl}/api/{*path}`, ({ request, params }) => {
    console.warn(
      `[MSW] Unmocked API request: ${request.method} /api/${String(params.path ?? '')}`,
    )

    return HttpResponse.json(
      {
        error: 'No MSW handler configured for this endpoint.',
      },
      { status: 501 },
    )
  }),
]
