// When opencode.ai's shared free pool refuses a request (LarpCode error type
// "provider.shared-pool-limit": not a local limit, WARP or network error), switch the
// session to Kilo Free (larpcode/free) then NVIDIA NIM (nvidia/minimaxai/minimax-m3.1-flash), retrying. Ignores Kilo Free's own refusals.
// Built-in auto-rotate still rotates egress; its retry hook runs first and this one overrides its decision.
// Logic lives in ../plugin-lib/kilo-fallback-core.ts.
import { define } from "@opencode/plugin/effect/plugin"
import { Effect } from "effect"
import { handleRetry, type FallbackState } from "../plugin-lib/kilo-fallback-core"

export default define({
  id: "larpcode.kilo-fallback",
  effect: (ctx) =>
    Effect.gen(function* () {
      const state: FallbackState = new Map()
      yield* ctx.session.hook("retry", (event) =>
        Effect.promise(() =>
          handleRetry(
            event,
            state,
            (model) => Effect.runPromise(ctx.session.switchModel({ sessionID: event.sessionID, model: model as never })),
            (line) => console.error(line),
          ).then(() => undefined),
        ).pipe(Effect.catch(() => Effect.void)),
      )
    }),
})
