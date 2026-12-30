// Pure decision logic for larpcode-kilo-fallback (now a multi-step fallback chain).
// Chain: opencode shared free pool -> Kilo Free (larpcode/free) -> NVIDIA NIM (minimaxai/minimax-m3.1-flash).
// Classification mirrors LarpCode's own: packages/core/src/session/to-session-error.ts

export const KILO_PROVIDER = "larpcode"
export const KILO_MODEL = "free"

export const NIM_PROVIDER = "nvidia"
export const NIM_MODEL = "minimaxai/minimax-m3.1-flash"

export const POOL_REFUSAL_TYPES = ["provider.shared-pool-limit", "provider.free-limit"] as const
export const FALLBACK_RETRY_DELAY_MS = 500
// After a fallback, the session goes back to its original (opencode free) model once this much time has passed.
export const RETURN_AFTER_MS = 5 * 60_000
// A refusal on the last step (NVIDIA) bounces back to the original model once the last fallback is this old.
export const BOUNCE_AFTER_MS = 60_000

export type ReturnState = {
  original: Map<string, { providerID: string; id: string }>
  fellAt: Map<string, number>
}
export const initialReturnState = (): ReturnState => ({ original: new Map(), fellAt: new Map() })

export interface RetryLike {
  readonly sessionID: unknown
  readonly model: { readonly providerID: string; readonly id: string }
  readonly error: { readonly type?: string; readonly message?: string }
  decision: { retry: boolean; delay?: number }
}

export type Verdict = "fallback" | "not-pool-refusal" | "already-last" | "already-fell-back"

export type FallbackState = Map<string, number>

export const CHAIN: ReadonlyArray<{ providerID: string; id: string }> = [
  { providerID: KILO_PROVIDER, id: KILO_MODEL },
  { providerID: NIM_PROVIDER, id: NIM_MODEL },
]

export function isKiloFree(event: Pick<RetryLike, "model" | "error">): boolean {
  return (
    event.model.providerID === KILO_PROVIDER ||
    /\(Kilo Free\)/.test(event.error.message ?? "")
  )
}

export function isNvidia(event: Pick<RetryLike, "model">): boolean {
  return event.model.providerID === NIM_PROVIDER
}

/** Returns the index into CHAIN of the next target, or -1 if already at last. */
export function nextIndex(event: RetryLike): number {
  if (isNvidia(event)) return -1
  if (isKiloFree(event)) return 1
  return 0
}

export function classify(event: RetryLike, state: FallbackState): Verdict {
  const pooled = POOL_REFUSAL_TYPES.includes(event.error.type as (typeof POOL_REFUSAL_TYPES)[number])
  // Kilo Free answers a busy pool as provider.rate-limit ("Sign up for free to continue ... come back later").
  // That is never a local cap, so it counts as a pool refusal when the model is Kilo Free.
  const kiloBusy = event.error.type === "provider.rate-limit" && isKiloFree(event)
  // WARP down (watchdog tore the tunnel) surfaces as provider.transport; roll over rather than retry into the same outage.
  const warpDown =
    event.error.type === "provider.transport" &&
    /WARP is not ready|ECONNRESET|socket connection was closed/.test(event.error.message ?? "")
  if (!pooled && !kiloBusy && !warpDown) return "not-pool-refusal"
  const idx = nextIndex(event)
  if (idx === -1) return "already-last"
  const current = state.get(String(event.sessionID)) ?? -1
  if (current >= idx) return "already-fell-back"
  return "fallback"
}

export async function handleRetry(
  event: RetryLike,
  state: FallbackState,
  switchModel: (model: { providerID: string; id: string }) => Promise<void>,
  log: (line: string) => void = () => {},
  now: () => number = Date.now,
  returns?: ReturnState,
): Promise<Verdict> {
  const id = String(event.sessionID)
  const verdict = classify(event, state)
  if (verdict === "already-last") {
    const original = returns?.original.get(id)
    const fellAt = returns?.fellAt.get(id) ?? 0
    if (returns && original && original.providerID !== NIM_PROVIDER && now() - fellAt >= BOUNCE_AFTER_MS) {
      // Last step failed: go back to the original model (opencode free) instead of retrying NVIDIA.
      await switchModel(original)
      state.delete(id)
      returns.fellAt.set(id, now())
      event.decision = { retry: true, delay: FALLBACK_RETRY_DELAY_MS }
      log(`[larpcode-kilo-fallback] session=${id} last step refused; bouncing back to ${original.providerID}/${original.id}`)
      return "fallback"
    }
    // reset chain state
    state.delete(id)
    return verdict
  }
  if (verdict !== "fallback") return verdict
  const idx = nextIndex(event)
  const target = CHAIN[idx]
  await switchModel({ providerID: target.providerID, id: target.id })
  state.set(id, idx)
  if (returns) {
    if (!returns.original.has(id)) returns.original.set(id, { providerID: event.model.providerID, id: event.model.id })
    returns.fellAt.set(id, now())
  }
  event.decision = { retry: true, delay: FALLBACK_RETRY_DELAY_MS }
  log(
    `[larpcode-kilo-fallback] session=${id} ${event.model.providerID}/${event.model.id} free pool refused; ` +
      `switched to ${target.providerID}/${target.id} and retrying`,
  )
  return verdict
}

/** Called on each generation step: returns a session to its original model after RETURN_AFTER_MS on a fallback. */
export async function maybeReturn(
  event: { sessionID: unknown; model: { providerID: string; id: string } },
  state: FallbackState,
  returns: ReturnState,
  switchModel: (model: { providerID: string; id: string }) => Promise<void>,
  log: (line: string) => void = () => {},
  now: () => number = Date.now,
): Promise<boolean> {
  const id = String(event.sessionID)
  if (!state.has(id)) return false
  // Only act while the session is still on a fallback model; a manual model change ends the fallback.
  const onFallback = event.model.providerID === KILO_PROVIDER || event.model.providerID === NIM_PROVIDER
  if (!onFallback) {
    state.delete(id)
    returns.fellAt.delete(id)
    return false
  }
  const original = returns.original.get(id)
  const fellAt = returns.fellAt.get(id)
  if (!original || fellAt === undefined || now() - fellAt < RETURN_AFTER_MS) return false
  await switchModel(original)
  state.delete(id)
  returns.fellAt.delete(id)
  log(`[larpcode-kilo-fallback] session=${id} returning to ${original.providerID}/${original.id} after ${RETURN_AFTER_MS / 60_000} min on a fallback`)
  return true
}
