// Re-establishes the WARP tunnel after the egress watchdog tears it down
// (e.g. "WARP health check failed: trace probe timed out"). Stays on WARP;
// never switches to Direct or Tor. Logic lives in ../plugin-lib/warp-guard-core.ts.
import fs from "node:fs"
import path from "node:path"
import os from "node:os"
import { guardTick, initialState, type Endpoint, type GuardDeps, type GuardState } from "../plugin-lib/warp-guard-core"

const TICK_MS = 15_000
const KEY = Symbol.for("larpcode.warp-guard.timer")

function configDir(): string {
  return process.env.XDG_CONFIG_HOME ? path.join(process.env.XDG_CONFIG_HOME, "opencode") : path.join(os.homedir(), ".config", "opencode")
}

// This process's own server first (argv --port + env password), then the
// discoverable service files. Only endpoints that report mode=warp+failed are acted on.
function endpoints(): Endpoint[] {
  const found: Endpoint[] = []
  const arg = process.argv.find((a) => a.startsWith("--port="))
  const password = process.env.OPENCODE_SERVER_PASSWORD ?? process.env.OPENCODE_PASSWORD
  if (arg) found.push({ url: `http://127.0.0.1:${arg.slice("--port=".length)}`, password })
  for (const name of ["service-prod.json", "service.json"]) {
    try {
      const j = JSON.parse(fs.readFileSync(path.join(configDir(), name), "utf8")) as { hostname?: string; port?: number; password?: string }
      if (j.port) found.push({ url: `http://${j.hostname ?? "127.0.0.1"}:${j.port}`, password: j.password })
    } catch {}
  }
  return found
}

export default {
  id: "larpcode.warp-guard",
  async setup() {
    const g = globalThis as Record<symbol, unknown>
    const previous = g[KEY] as ReturnType<typeof setInterval> | undefined
    if (previous) clearInterval(previous)
    const states = new Map<string, GuardState>()
    const deps: GuardDeps = { fetch: fetch as unknown as GuardDeps["fetch"], now: Date.now, log: (l) => console.error(l) }
    let running = false
    const timer = setInterval(async () => {
      if (running) return
      running = true
      try {
        for (const endpoint of endpoints()) {
          states.set(endpoint.url, await guardTick(endpoint, states.get(endpoint.url) ?? initialState(), deps))
        }
      } catch {} finally {
        running = false
      }
    }, TICK_MS)
    ;(timer as unknown as { unref?: () => void }).unref?.()
    g[KEY] = timer
    // Returned cleanup is released with the plugin scope (plugin/src/promise/adapter.ts:673-677).
    return () => {
      clearInterval(timer)
      if (g[KEY] === timer) delete g[KEY]
    }
  },
}
