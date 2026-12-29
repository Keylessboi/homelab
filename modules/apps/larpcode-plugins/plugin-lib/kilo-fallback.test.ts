import { expect, mock, test } from "bun:test"
import { handleRetry, type FallbackState, type RetryLike } from "./kilo-fallback-core"

const ev = (type: string, over: Partial<RetryLike> = {}, message = "x"): RetryLike => ({
  sessionID: "ses_1",
  model: { providerID: "opencode", id: "deepseek-v4.1-flash-free" },
  error: { type, message },
  decision: { retry: false },
  ...over,
})
async function run(e: RetryLike, state: FallbackState = new Map()) {
  const calls: unknown[] = []
  const verdict = await handleRetry(e, state, async (m) => void calls.push(m))
  return { verdict, calls, state }
}

test("pool refusal switches to Kilo Free and retries, overriding a prior decision", async () => {
  const e = ev("provider.shared-pool-limit", { decision: { retry: true, delay: 250 } })
  const r = await run(e)
  expect(r.verdict).toBe("fallback")
  expect(r.calls).toEqual([{ providerID: "larpcode", id: "free" }])
  expect(e.decision).toEqual({ retry: true, delay: 500 })
})
test("local limit / rate limit / quota / budget do not trigger", async () => {
  for (const t of ["provider.rate-limit", "provider.quota", "provider.budget-limit", "provider.go-limit", "provider.chatgpt-limit"]) {
    const e = ev(t)
    const r = await run(e)
    expect(r.calls).toEqual([])
    expect(e.decision).toEqual({ retry: false })
  }
})
test("WARP / egress / network errors do not trigger", async () => {
  for (const [t, m] of [
    ["provider.transport", "WARP is not ready"],
    ["provider.transport", "Can't reach opencode.ai. Check the network connection."],
    ["unknown", "EgressNotReadyError: egress not ready"],
    ["provider.timeout", "timed out"],
  ]) {
    const r = await run(ev(t, {}, m))
    expect(r.calls).toEqual([])
  }
})
test("Kilo Free refusal does not loop", async () => {
  const byModel = ev("provider.shared-pool-limit", { model: { providerID: "larpcode", id: "free" } })
  expect((await run(byModel)).calls).toEqual([{providerID:"nvidia",id:"minimaxai/minimax-m3.1-flash"}])
  expect(byModel.decision).toEqual({ retry: true, delay: 500 })
  const byMsg = ev("provider.shared-pool-limit", {}, "Free pool for x refused this request (Kilo Free). Not a local LarpCode cap.")
  expect((await run(byMsg)).calls).toEqual([{providerID:"nvidia",id:"minimaxai/minimax-m3.1-flash"}])
})
test("one fallback per session per refusal; new refusal after a Kilo turn is allowed", async () => {
  const state: FallbackState = new Map()
  expect((await run(ev("provider.shared-pool-limit"), state)).verdict).toBe("fallback")
  expect((await run(ev("provider.shared-pool-limit"), state)).verdict).toBe("already-fell-back")
  await run(ev("provider.shared-pool-limit", { model: { providerID: "larpcode", id: "free" } }), state)
  expect((await run(ev("provider.shared-pool-limit"), state)).verdict).toBe("already-fell-back")
  expect((await run(ev("provider.shared-pool-limit", { sessionID: "ses_2" }), state)).verdict).toBe("fallback")
})

// Wiring: load the real plugin file with a fake `effect` and fake ctx.
test("plugin registers a retry hook and switches the model", async () => {
  mock.module("effect", () => {
    const fx = (run: () => Promise<unknown>): any => ({ __fx: run, pipe: (f: (x: unknown) => unknown) => f(fx(run)), *[Symbol.iterator]() { return yield this } })
    return {
      Effect: {
        gen: (g: () => Generator) => fx(async () => {
          const it = g(); let v: unknown
          for (;;) { const n = it.next(v); if (n.done) return n.value; v = await (n.value as any).__fx() }
        }),
        promise: (f: () => Promise<unknown>) => fx(f),
        catch: () => (x: any) => x,
        void: fx(async () => undefined),
        runPromise: (x: any) => x.__fx(),
      },
    }
  })
  mock.module("@opencode/plugin/effect/plugin", () => ({ define: (p: unknown) => p }))
  const plugin = (await import("../plugins/larpcode-kilo-fallback")).default as any
  let hook: ((e: any) => any) | undefined
  const switched: unknown[] = []
  const ctx = {
    session: {
      hook: (name: string, cb: any) => (name === "retry" ? ((hook = cb), fxOf()) : fxOf()),
      switchModel: (i: unknown) => fx2(async () => void switched.push(i)),
    },
  }
  function fxOf() { return fx2(async () => ({})) }
  function fx2(run: () => Promise<unknown>): any { return { __fx: run, *[Symbol.iterator]() { return yield this } } }
  await plugin.effect(ctx).__fx()
  expect(plugin.id).toBe("larpcode.kilo-fallback")
  const e = ev("provider.shared-pool-limit")
  await hook!(e).__fx()
  expect(switched).toEqual([{ sessionID: "ses_1", model: { providerID: "larpcode", id: "free" } }])
  expect(e.decision.retry).toBe(true)
})

test("legacy provider.free-limit from the shared pool triggers the switch", async () => {
  const state = new Map()
  const calls = []
  const event = { sessionID: "s-legacy", model: { providerID: "opencode", id: "nemotron-3.5-lightning-free" }, error: { type: "provider.free-limit", message: "opencode.ai's shared free pool is refusing requests. This is not your local usage." }, decision: { retry: false } }
  const verdict = await handleRetry(event, state, async (m) => { calls.push(m) })
  expect(verdict).toBe("fallback")
  expect(calls).toEqual([{ providerID: "larpcode", id: "free" }])
  expect(event.decision.retry).toBe(true)
})
