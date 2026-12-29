// When opencode.ai's shared free pool refuses a request (error types
// "provider.shared-pool-limit" / "provider.free-limit"), roll the session over:
// opencode free pool -> Kilo Free (larpcode/free) -> NVIDIA NIM (minimaxai/minimax-m3.1-flash).
// Logic lives in ../plugin-lib/kilo-fallback-core.ts.
//
// Safety rule: a plugin bug must never fail a session step. The hook body is
// wrapped so errors come back as data and are only logged.
import { define } from "@opencode/plugin/effect/plugin"
import { Effect } from "effect"
import { handleRetry, type FallbackState } from "../plugin-lib/kilo-fallback-core"

type Outcome = { readonly verdict: string } | { readonly error: string }

export default define({
  id: "larpcode.kilo-fallback",
  effect: (ctx) =>
    Effect.gen(function* () {
      yield* Effect.logWarning("[larpcode-kilo-fallback] registered; awaiting retry events")
      const state: FallbackState = new Map()
      yield* ctx.session.hook("retry", (event) =>
        Effect.gen(function* () {
          yield* Effect.logWarning(
            `[larpcode-kilo-fallback] hook fired session=${String(event.sessionID)} model=${event.model?.providerID}/${event.model?.id} error.type=${(event.error as { type?: string } | undefined)?.type}`,
          )
          const outcome: Outcome = yield* Effect.promise(async () => {
            try {
              const verdict = await handleRetry(
                event,
                state,
                (model) =>
                  Effect.runPromise(
                    ctx.session.switchModel({ sessionID: event.sessionID, model: model as never }) as never,
                  ) as Promise<void>,
                (line) => console.error(line),
              )
              return { verdict }
            } catch (error) {
              return { error: error instanceof Error ? (error.stack ?? error.message) : String(error) }
            }
          })
          yield* Effect.logWarning(
            "error" in outcome
              ? `[larpcode-kilo-fallback] hook error (swallowed): ${outcome.error}`
              : `[larpcode-kilo-fallback] verdict=${outcome.verdict}`,
          )
        }),
      )
    }),
})
