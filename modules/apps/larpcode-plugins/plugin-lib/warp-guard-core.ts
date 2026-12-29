// Core logic for plugins/larpcode-warp-guard.ts (kept outside plugins/ so it is
// not loaded as a plugin itself). Pure and injectable so it can be unit tested.
//
// Policy: when the egress service is in WARP mode and the watchdog has torn the
// tunnel down (phase=failed, retryable), ask the service to re-run WARP setup
// with exponential backoff. It NEVER changes the mode: no switch to Direct/Tor,
// so privacy posture and exit identity stay an explicit user choice.

export type Endpoint = { url: string; password?: string }
export type EgressState = { mode?: string; phase?: string; step?: string; retryable?: boolean }

export type GuardDeps = {
  fetch: (url: string, init: { method: string; headers: Record<string, string>; signal: AbortSignal }) => Promise<{
    ok: boolean
    status: number
    json: () => Promise<unknown>
  }>
  now: () => number
  log: (line: string) => void
}

export const RECOVERABLE_STEPS = new Set(["watchdog", "route", "trace", "startup"])
export const BASE_BACKOFF_MS = 5_000
export const MAX_BACKOFF_MS = 60_000
export const MAX_ATTEMPTS = 8 // consecutive failed recoveries before the guard stands down until WARP is ready again

export type GuardState = { attempts: number; nextAt: number; gaveUp: boolean }
export const initialState = (): GuardState => ({ attempts: 0, nextAt: 0, gaveUp: false })

function headers(endpoint: Endpoint): Record<string, string> {
  return endpoint.password
    ? { authorization: `Basic ${Buffer.from(`opencode:${endpoint.password}`).toString("base64")}` }
    : {}
}

async function readState(endpoint: Endpoint, deps: GuardDeps): Promise<EgressState | undefined> {
  try {
    const response = await deps.fetch(new URL("/_larpcode/egress", endpoint.url).toString(), {
      method: "GET",
      headers: headers(endpoint),
      signal: AbortSignal.timeout(5_000),
    })
    if (!response.ok) return undefined
    const body = (await response.json()) as { state?: EgressState } | undefined
    return body?.state
  } catch {
    return undefined
  }
}

export function shouldRecover(state: EgressState | undefined): boolean {
  if (state?.mode !== "warp") return false
  // Treat a stalled startup as recoverable too, so WARP not-ready windows are short.
  if (state.phase === "starting") return true
  return (
    state.phase === "failed" &&
    state.retryable === true &&
    state.step !== undefined &&
    RECOVERABLE_STEPS.has(state.step)
  )
}

/** One guard pass for one endpoint. Returns the updated backoff state. */
export async function guardTick(endpoint: Endpoint, state: GuardState, deps: GuardDeps): Promise<GuardState> {
  const current = await readState(endpoint, deps)
  if (!current) return state
  if (!shouldRecover(current)) {
    // Healthy, starting, or not WARP: reset so a future failure gets a fresh budget.
    return current.phase === "failed" ? state : initialState()
  }
  if (state.gaveUp || deps.now() < state.nextAt) return state
  const attempts = state.attempts + 1
  const backoff = Math.min(MAX_BACKOFF_MS, BASE_BACKOFF_MS * 2 ** (attempts - 1))
  deps.log(`[warp-guard] WARP failed at step=${current.step}; re-running WARP setup (attempt ${attempts}/${MAX_ATTEMPTS})`)
  try {
    await deps.fetch(new URL("/_larpcode/egress/setup", endpoint.url).toString(), {
      method: "POST",
      headers: headers(endpoint),
      signal: AbortSignal.timeout(90_000),
    })
  } catch (error) {
    deps.log(`[warp-guard] setup request failed: ${error instanceof Error ? error.message : String(error)}`)
  }
  const after = await readState(endpoint, deps)
  if (after && !shouldRecover(after)) {
    deps.log(`[warp-guard] recovered: mode=${after.mode} phase=${after.phase}`)
    return after.phase === "failed" ? { attempts, nextAt: deps.now() + backoff, gaveUp: false } : initialState()
  }
  const gaveUp = attempts >= MAX_ATTEMPTS
  if (gaveUp) deps.log("[warp-guard] giving up automatic recovery; open Network settings (still WARP, not switching to Direct)")
  return { attempts, nextAt: deps.now() + backoff, gaveUp }
}
