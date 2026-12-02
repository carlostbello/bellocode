import { describe, expect, test } from "bun:test"
import * as L from "../src/logic.ts"

const session = (id: string, extra: Partial<L.SessionLike> = {}): L.SessionLike => ({ id, projectID: "p1", ...extra })
const running = { time: { created: 1, busy: 10, idle: 5 } }
const idle = { time: { created: 1, busy: 10, idle: 20 } }

describe("limits", () => {
  test("defaults and clamping", () => {
    expect(L.limitsFrom(undefined)).toEqual(L.DEFAULT_LIMITS)
    const limits = L.limitsFrom({ limits: { maxDepth: 99, maxCreate: 0, maxWaitSeconds: "x" } })
    expect(limits.maxDepth).toBe(5)
    expect(limits.maxCreate).toBe(1)
    expect(limits.maxWaitSeconds).toBe(L.DEFAULT_LIMITS.maxWaitSeconds)
  })
  test("depth and fan-out refusals name the limit", () => {
    const limits = L.DEFAULT_LIMITS
    expect(L.checkDelegate({ callerDepth: 0, activeChildren: 0, limits })).toBeUndefined()
    expect(L.checkDelegate({ callerDepth: 1, activeChildren: 0, limits })).toBeUndefined()
    expect(L.checkDelegate({ callerDepth: 2, activeChildren: 0, limits })).toContain("depth limit")
    expect(L.checkDelegate({ callerDepth: 0, activeChildren: 6, limits })).toContain("Too many running child tasks")
    expect(L.checkCreate(0, limits)).toBeDefined()
    expect(L.checkCreate(9, limits)).toContain("At most 8")
    expect(L.checkCreate(3, limits)).toBeUndefined()
  })
  test("wait is capped", () => {
    expect(L.clampWait(500, L.DEFAULT_LIMITS)).toBe(45)
    expect(L.clampWait(-3, L.DEFAULT_LIMITS)).toBe(0)
    expect(L.clampWait(undefined, L.DEFAULT_LIMITS)).toBe(45)
  })
})

describe("sessions", () => {
  test("running from busy and idle times", () => {
    expect(L.isRunning(session("a", running))).toBe(true)
    expect(L.isRunning(session("a", idle))).toBe(false)
    expect(L.isRunning(session("a", { time: { busy: 3 } }))).toBe(true)
    expect(L.isRunning(session("a"))).toBe(false)
  })
  test("depth counts ancestors", () => {
    expect(L.depthOf([session("a")])).toBe(0)
    expect(L.depthOf([session("c"), session("b"), session("a")])).toBe(2)
  })
  test("task state", () => {
    expect(L.taskState(session("t", running), [])).toBe("working")
    expect(L.taskState(session("t", idle), [session("c", running)])).toBe("waiting_for_children")
    expect(L.taskState(session("t", { ...idle, outcome: "succeeded" }), [])).toBe("result_available")
    expect(L.taskState(session("t", { ...idle, outcome: "failed" }), [])).toBe("failed")
    expect(L.taskState(session("t", { ...idle, outcome: "interrupted" }), [])).toBe("cancelled")
    expect(L.taskState(session("t", idle), [])).toBe("idle")
  })
  test("bellocode metadata", () => {
    expect(L.belloMeta(session("a"))).toEqual({})
    expect(L.belloMeta(session("a", { metadata: { bellocode: { kind: "delegated", by: "p" } } })).kind).toBe("delegated")
  })
})

describe("scoping", () => {
  const caller = session("caller")
  test("self, descendant, same project, other project", () => {
    expect(L.scopeOf(caller, caller, [])).toBe("self")
    expect(L.scopeOf(caller, session("child", { parentID: "caller" }), [caller])).toBe("descendant")
    expect(L.scopeOf(caller, session("g", { parentID: "child" }), [session("child"), caller])).toBe("descendant")
    expect(L.scopeOf(caller, session("sibling"), [])).toBe("same_project")
    expect(L.scopeOf(caller, session("far", { projectID: "p2" }), [])).toBe("other_project")
  })
})

describe("models", () => {
  test("parse refs and variants", () => {
    expect(L.parseModel("opencode/big-pickle")).toEqual({ providerID: "opencode", id: "big-pickle" })
    expect(L.parseModel("openai/gpt-x#high")).toEqual({ providerID: "openai", id: "gpt-x", variant: "high" })
    expect(L.parseModel("openai/gpt-x", "low")).toEqual({ providerID: "openai", id: "gpt-x", variant: "low" })
    expect(L.parseModel("nope")).toHaveProperty("error")
    expect(L.parseModel(undefined, "low")).toHaveProperty("error")
    expect(L.parseModel(undefined)).toBeUndefined()
  })

  test("delegated child model follows the owner's default", () => {
    const parent = { providerID: "anthropic", id: "claude-sonnet-5", variant: "high" }
    expect(L.childModel(undefined, parent)).toEqual({ providerID: "anthropic", id: "claude-sonnet-5", variant: "high" })
    expect(L.childModel("thread", parent)).toEqual({ providerID: "anthropic", id: "claude-sonnet-5", variant: "high" })
    expect(L.childModel("server", parent)).toBeUndefined()
    expect(L.childModel("openai/gpt-x#low", parent)).toEqual({ providerID: "openai", id: "gpt-x", variant: "low" })
    expect(L.childModel("nonsense", parent)).toEqual({ providerID: "anthropic", id: "claude-sonnet-5", variant: "high" })
    expect(L.childModel("thread", null)).toBeUndefined()
    expect(L.readModelDefaults(() => '{"version":1,"delegated":"server"}')).toBe("server")
    expect(L.readModelDefaults(() => "{not json")).toBeUndefined()
    expect(L.readModelDefaults(() => { throw new Error("ENOENT") })).toBeUndefined()
  })
})

describe("text", () => {
  const messages: L.MessageLike[] = [
    { type: "user", text: "do it" },
    { type: "assistant", content: [{ type: "reasoning", text: "hmm" }, { type: "text", text: "first" }] },
    { type: "synthetic", text: "<subagent>…</subagent>" },
    { type: "assistant", content: [{ type: "tool", name: "read" }, { type: "text", text: "final answer" }] },
    { type: "assistant", content: [{ type: "tool", name: "glob" }] },
  ]
  test("last reply skips tool-only messages", () => {
    expect(L.lastReply(messages)).toBe("final answer")
    expect(L.lastReply([])).toBe("")
  })
  test("transcript is bounded, newest kept", () => {
    const all = L.renderTranscript(messages, { maxMessages: 50, maxChars: 10_000 })
    expect(all.truncated).toBe(false)
    expect(all.text).toContain("[tools] read")
    expect(all.text).not.toContain("hmm")
    const few = L.renderTranscript(messages, { maxMessages: 3, maxChars: 10_000 })
    expect(few.truncated).toBe(true)
    expect(few.text.startsWith("[assistant] final answer")).toBe(true)
    const short = L.renderTranscript(messages, { maxMessages: 50, maxChars: 20 })
    expect(short.text.length).toBe(20)
    expect(short.truncated).toBe(true)
  })
  test("clip and one line", () => {
    expect(L.clip("abcdef", 4)).toBe("abc…")
    expect(L.oneLine("a\n\n b   c", 10)).toBe("a b c")
  })
  test("guidance depends on depth", () => {
    expect(L.guidance({ depth: 0, limits: L.DEFAULT_LIMITS, delegated: false })).toContain("delegate_task starts")
    const leaf = L.guidance({ depth: 2, limits: L.DEFAULT_LIMITS, delegated: true })
    expect(leaf).toContain("cannot delegate further")
    expect(leaf).toContain("delegated child task")
    expect(leaf.length).toBeLessThan(2400)
  })

  // FV05: Full access (the default for new threads) reaches other projects without a card, as T3 Code does; the
  // guidance and the cross-project tools say exactly that.
  test("guidance says when other projects ask", () => {
    const text = L.guidance({ depth: 0, limits: L.DEFAULT_LIMITS, delegated: false })
    expect(text).toContain("other projects need the user's approval unless this thread runs in Full access")
    expect(text).toContain("broader than yours always does")
  })

  test("app tools are recognised by namespace or id", () => {
    expect(L.isAppTool({ id: "bellocode_app_html_render" })).toBe(true)
    expect(L.isAppTool({ name: "html_render", options: { namespace: "bellocode_app" } })).toBe(true)
    expect(L.isAppTool({ id: "delegate_task" })).toBe(false)
  })

  test("guidance names the app tools briefly", () => {
    const text = L.guidance({ depth: 0, limits: L.DEFAULT_LIMITS, delegated: false })
    for (const tool of ["schedule_task", "watch_merge_request", "request_secret", "secret_exec", "html_render", "html_preview", "gitlab_read_"])
      expect(text).toContain(tool)
    expect(text).toContain("Never poll")
    expect(text).not.toContain("GitHub")
    expect(L.extrasGuidance.join("\n").length).toBeLessThan(1000)
  })
})

import * as C from "../src/container.ts"

describe("container guidance", () => {
  const config: C.ExecConfig = {
    workspaces: [
      { roots: ["/Users/me/app", "/Users/me/.bellocode/worktrees/app"], container: "bellocode-ws-1", image: "registry.corp/dev:1",
        inventory: { os: "Debian GNU/Linux 12", arch: "aarch64", tools: ["bash", "node"] } },
      { roots: ["/Users/me/app/vendor/lib"], container: "bellocode-ws-2" },
    ],
  }

  test("options are validated", () => {
    expect(C.containerOptions({ container: { helper: "/x/bellocode-exec", config: "/c.json" } })).toEqual({ helper: "/x/bellocode-exec", config: "/c.json" })
    expect(C.containerOptions({ container: { helper: "relative", config: "/c" } })).toBeUndefined()
    expect(C.containerOptions({})).toBeUndefined()
  })

  test("longest root wins", () => {
    expect(C.workspaceFor(config, "/Users/me/app/src")?.container).toBe("bellocode-ws-1")
    expect(C.workspaceFor(config, "/Users/me/app/vendor/lib/x")?.container).toBe("bellocode-ws-2")
    expect(C.workspaceFor(config, "/Users/me/application")).toBeUndefined()
  })

  test("the contract describes the shared workspace, code roots and the filtered Docker endpoint", () => {
    const shared: C.ExecConfig = {
      trustedRoots: ["/Users/me/Documents/Repos"],
      workspaces: [
        {
          roots: ["/Users/me/Documents/Repos", "/Users/me/.bellocode/worktrees"],
          container: "bellocode-ws-shared",
          user: "501:20",
          image: "registry.corp/base:1",
          inventory: { os: "Debian 12", arch: "aarch64", tools: ["bash", "git"] },
          mode: "shared",
          docker: { host: "tcp://host.docker.internal:1234/bcTOKEN" },
        },
      ],
    }
    const text = C.containerGuidance(shared, "/Users/me/Documents/Repos/api")
    expect(text).toContain("shared Linux workspace")
    expect(text).toContain("/Users/me/Documents/Repos")
    expect(text).toContain("multi-repo")
    expect(text).toContain("working directory is the thread's project (/Users/me/Documents/Repos/api)")
    expect(text).toContain("aarch64 Linux")
    expect(text).toContain("user 501:20")
    expect(text).toContain("filtered Docker endpoint")
    expect(text).toContain("bind mounts only inside the code roots")
    expect(text).toContain("company's certificate authority")
    expect(text).toContain("Never fall back")
    expect(text).not.toContain("bcTOKEN")
  })

  test("the contract for host docker-only mode says one plain docker command", () => {
    const host: C.ExecConfig = { workspaces: [{ roots: ["/Users/me/app"], container: "", mode: "host-docker", docker: { host: "tcp://127.0.0.1:1/t", binary: "/Users/me/.rd/bin/docker" } }] }
    const text = C.containerGuidance(host, "/Users/me/app")
    expect(text).toContain("ONE plain `docker`")
    expect(text).toContain("docker compose run --rm")
    expect(text).toContain("no terminal")
  })

  test("guidance names the image, tools and the rules", () => {
    const text = C.containerGuidance(config, "/Users/me/app")
    expect(text).toContain("never on the user's Mac")
    expect(text).toContain("registry.corp/dev:1")
    expect(text).toContain("bash, node")
    expect(text).toContain("localhost differs on each side")
    expect(text).toContain("hooks disabled")
    expect(text).toContain("Docker is not available")
    expect(text).not.toContain("BelloCode's proxy")
    const egress = { ...config, workspaces: config.workspaces.map((w) => ({ ...w, spec: { egress: { network: "bellocode-egress-x" } } })) }
    expect(C.containerGuidance(egress, "/Users/me/app")).toContain("go only through BelloCode's proxy")
    expect(C.containerGuidance(config, "/tmp")).toContain("not inside a project")
    expect(C.containerGuidance({ ...config, runtimeBlocked: { message: "Rancher Desktop is not running." } }, "/Users/me/app")).toContain(
      "Right now commands cannot run: Rancher Desktop is not running.",
    )
  })
})

describe("permission rules of created threads", () => {
  const ask = [
    { action: "edit", resource: "*", effect: "ask" },
    { action: "shell", resource: "*", effect: "ask" },
  ]
  test("confirmed only when the created session carries the caller's rules in order", () => {
    expect(L.rulesConfirmed(undefined, undefined)).toBe(true)
    expect(L.rulesConfirmed([], null)).toBe(true)
    expect(L.rulesConfirmed(ask, ask.map((rule) => ({ ...rule })))).toBe(true)
    expect(L.rulesConfirmed(ask, undefined)).toBe(false)
    expect(L.rulesConfirmed(ask, [ask[1], ask[0]])).toBe(false)
    expect(L.rulesConfirmed(ask, [{ action: "*", resource: "*", effect: "allow" }])).toBe(false)
  })
})

// R11 (1.0.3 Astra re-verification): a location instance whose probe never answers cannot hold a wait past its deadline
// or past an abort, and never turns into "ready" afterwards.
describe("app tool probes are bounded", () => {
  const held = () => {
    let release: (count: number) => void = () => undefined
    const pending = new Promise<number>((resolve) => (release = resolve))
    return { probe: () => pending, release: (count: number) => release(count) }
  }

  test("a zero-budget wait aborted while its probe is held returns aborted, not ready once released", async () => {
    const probes = new L.AppToolProbes()
    const stalled = held()
    probes.register("/wt", stalled.probe)
    const stop = new AbortController()
    const waiting = probes.wait("/wt", 0, 50, stop.signal)
    stop.abort()
    const result = await Promise.race([waiting, Bun.sleep(1_000).then(() => "still pending")])
    stalled.release(3)
    expect(result).toBe("aborted")
  })

  test("an abort during a held probe ends the wait", async () => {
    const probes = new L.AppToolProbes()
    const stalled = held()
    probes.register("/wt", stalled.probe)
    const stop = new AbortController()
    const waiting = probes.wait("/wt", 60_000, 50, stop.signal)
    await Bun.sleep(20)
    stop.abort()
    expect(await waiting).toBe("aborted")
    stalled.release(3)
  })

  test("a held probe ends at the deadline as unknown, not ready when released later", async () => {
    const probes = new L.AppToolProbes()
    const stalled = held()
    probes.register("/wt", stalled.probe)
    const started = Date.now()
    const result = await probes.wait("/wt", 100)
    expect(result).toBe("unknown")
    expect(Date.now() - started).toBeLessThan(1_000)
    stalled.release(3)
    expect(await probes.count("/wt", Date.now() + 100)).toBe(3)
  })
})
