// Pure decision logic for larpcode-kilo-fallback. No host imports, so it is unit-testable.
// Classification mirrors LarpCode's own: packages/core/src/session/to-session-error.ts
// (type "provider.shared-pool-limit" for a QuotaExceeded body with FreeUsageLimitError;
// sharedPoolKind() reports "kilo-free" for api.kilo.ai, whose message names "(Kilo Free)").

export const KILO_PROVIDER = "larpcode"
// Model.Ref id is the catalog id "free"; "kilo-auto/free" is its wire modelID (provider/larpcode.ts).
export const KILO_MODEL = "free"
// The shared free pool refusal arrives as "provider.free-limit" on the wire (observed 2026-12-29: status 429,
// body FreeUsageLimitError) and as "provider.shared-pool-limit" in newer builds. Both name the pool.
export const POOL_REFUSAL_TYPES = ["provider.shared-pool-limit", "provider.free-limit"] as const
export const FALLBACK_RETRY_DELAY_MS = 500

export interface RetryLike {
  readonly sessionID: unknown
  readonly model: { readonly providerID: string; readonly id: string }
  readonly error: { readonly type?: string; readonly message?: string }
  decision: { retry: boolean; delay?: number }
}

export type Verdict = "fallback" | "not-pool-refusal" | "already-kilo" | "already-fell-back"

/** Sessions that already fell back for the current refusal chain. Cleared when a Kilo turn is seen. */
export type FallbackState = Map<string, number>

export function isKiloFree(event: Pick<RetryLike, "model" | "error">): boolean {
  return (
    event.model.providerID === KILO_PROVIDER ||
    /\(Kilo Free\)/.test(event.error.message ?? "")
  )
}

export function classify(event: RetryLike, state: FallbackState): Verdict {
  if (!POOL_REFUSAL_TYPES.includes(event.error.type as (typeof POOL_REFUSAL_TYPES)[number])) return "not-pool-refusal"
  if (isKiloFree(event)) return "already-kilo"
  if (state.has(String(event.sessionID))) return "already-fell-back"
  return "fallback"
}

/** Applies the decision. `switchModel` runs only for a true free-pool refusal. */
export async function handleRetry(
  event: RetryLike,
  state: FallbackState,
  switchModel: (model: { providerID: string; id: string }) => Promise<void>,
  log: (line: string) => void = () => {},
  now: () => number = Date.now,
): Promise<Verdict> {
  const id = String(event.sessionID)
  const verdict = classify(event, state)
  if (verdict === "already-kilo") state.delete(id)
  if (verdict !== "fallback") return verdict
  await switchModel({ providerID: KILO_PROVIDER, id: KILO_MODEL })
  state.set(id, now())
  // Overrides any decision the built-in auto-rotate retry hook set earlier: fallback wins.
  event.decision = { retry: true, delay: FALLBACK_RETRY_DELAY_MS }
  log(
    `[larpcode-kilo-fallback] session=${id} ${event.model.providerID}/${event.model.id} free pool refused; ` +
      `switched to ${KILO_PROVIDER}/${KILO_MODEL} (kilo-auto/free) and retrying`,
  )
  return verdict
}
