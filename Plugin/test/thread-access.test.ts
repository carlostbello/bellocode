import { describe, expect, setSystemTime, test } from "bun:test"
import * as A from "../src/auto.ts"
import * as L from "../src/logic.ts"
import { makePlugin, running } from "./fake-context.ts"
import vectors from "./permission-mode-vectors.json"

// 1.0.3 fix round, workstream W1: thread-to-thread permissions (F05, F11), metadata races (F08), concurrent delegation
// (A17) and the polling sleep (NEON-17).

const ASK = [
  { action: "edit", resource: "*", effect: "ask" },
  { action: "shell", resource: "*", effect: "ask" },
  { action: "external_directory", resource: "*", effect: "ask" },
]
const AUTO_EDIT = [
  { action: "edit", resource: "*", effect: "allow" },
  { action: "shell", resource: "*", effect: "ask" },
  { action: "external_directory", resource: "*", effect: "ask" },
]
const AUTO = [
  { action: "bellocode_auto", resource: "*", effect: "ask" },
  { action: "*", resource: "*", effect: "ask" },
]
const FULL = [{ action: "*", resource: "*", effect: "allow" }]

const asserts = (plugin: { calls: any }) => ((plugin.calls as any).asserts ?? []) as any[]
const rejects = (promise: Promise<unknown>) =>
  promise.then(
    () => undefined,
    (error: Error) => error,
  )

describe("permission-mode classification shared with Swift (R10)", () => {
  // The same vectors run in Swift (PermissionModeVectorTests): a mode is read from all of its rules, never from the
  // first rule or the Auto marker alone, and unknown rules rank narrowest as a caller and broadest as a target.
  for (const vector of vectors.vectors) {
    test(vector.name, () => {
      const rules = vector.rules as A.Rule[] | null
      expect(A.recognisedMode(rules) ?? null).toBe(vector.mode as A.PermissionMode | null)
      expect(A.ceilingMode(rules, "caller")).toBe(vector.caller as A.PermissionMode)
      expect(A.ceilingMode(rules, "target")).toBe(vector.target as A.PermissionMode)
    })
  }
})

describe("permission-mode ceiling (F05)", () => {
  test("modes are read from the rules and ordered ask < autoEdit < auto < fullAccess", () => {
    expect(A.recognisedMode(ASK)).toBe("ask")
    expect(A.recognisedMode(AUTO_EDIT)).toBe("autoEdit")
    expect(A.recognisedMode(AUTO)).toBe("auto")
    expect(A.recognisedMode(FULL)).toBe("fullAccess")
    expect(A.recognisedMode(undefined)).toBeUndefined()
    expect(A.isBroader("fullAccess", "ask")).toBe(true)
    expect(A.isBroader("auto", "autoEdit")).toBe(true)
    expect(A.isBroader("ask", "fullAccess")).toBe(false)
    expect(A.isBroader("auto", "auto")).toBe(false)
  })

  // FV02: a thread without rules is allowed everything by opencode, so it ranks with Full access; custom rules fail
  // closed (broadest as a target, narrowest as a caller).
  test("no rules rank as Full access on both sides; custom rules fail closed", () => {
    const CUSTOM = [{ action: "read", resource: "*", effect: "deny" }]
    expect(A.ceilingMode(undefined, "target")).toBe("fullAccess")
    expect(A.ceilingMode([], "caller")).toBe("fullAccess")
    expect(A.ceilingMode(CUSTOM, "target")).toBe("fullAccess")
    expect(A.ceilingMode(CUSTOM, "caller")).toBe("ask")
    expect(A.ceilingMode(AUTO_EDIT, "target")).toBe("autoEdit")
    expect(A.modeLabel(undefined)).toContain("no permission mode")
  })

  // R10: a target whose rules begin like Ask's but are not all of them is custom (broadest), so an Ask caller asks.
  test("thread_send to a thread with a single edit-asks rule asks an Ask caller", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller", permissions: ASK })
    plugin.add({ id: "ses_custom", title: "Custom", time: running, permissions: [{ action: "edit", resource: "*", effect: "ask" }] })
    await plugin.run("thread_send", { threadID: "ses_custom", message: "hi", delivery: "steer" })
    const asked = asserts(plugin)
    expect(asked.map((item) => item.action)).toEqual([A.BROADER_THREAD_ACTION])
    expect(asked[0].resources[0]).toContain("custom rules")
    expect(asked[0].metadata).toMatchObject({ callerMode: "ask", targetMode: "custom rules" })
  })

  test("thread_send and thread_interrupt to a thread without a mode ask a narrower caller", async () => {
    const plugin = await makePlugin({
      permissionAssert: async (input) => {
        if (input.action === A.BROADER_THREAD_ACTION && input.metadata?.operation === "thread_interrupt") throw new Error("rejected by the user")
      },
    })
    plugin.add({ id: "ses_caller", permissions: ASK })
    plugin.add({ id: "ses_none", title: "Scheduled run", time: running })
    await plugin.run("thread_send", { threadID: "ses_none", message: "hi", delivery: "steer" })
    const asked = asserts(plugin)
    expect(asked.map((item) => item.action)).toEqual([A.BROADER_THREAD_ACTION])
    expect(asked[0].resources[0]).toContain("no permission mode")
    expect(asked[0].metadata).toMatchObject({ callerMode: "ask" })
    const error = await rejects(plugin.run("thread_interrupt", { threadID: "ses_none", reason: "conflict" }))
    expect(error?.message).toContain("rejected")
    expect(plugin.calls.interrupts).toEqual([])
    await plugin.dispose()
  })

  test("a thread without a mode drives any thread; custom caller rules count as the narrowest", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller" })
    plugin.add({ id: "ses_full", permissions: FULL })
    plugin.add({ id: "ses_custom", permissions: [{ action: "read", resource: "*", effect: "deny" }] })
    plugin.add({ id: "ses_edit", permissions: AUTO_EDIT })
    await plugin.run("thread_send", { threadID: "ses_full", message: "a" })
    expect(asserts(plugin)).toEqual([])
    await plugin.run("thread_send", { threadID: "ses_edit", message: "b" }, "ses_custom")
    expect(asserts(plugin).map((item) => item.action)).toEqual([A.BROADER_THREAD_ACTION])
    await plugin.dispose()
  })

  test("delegate_task: the child gets the caller's rules, so following it up needs no approval", async () => {
    for (const permissions of [undefined, ASK]) {
      const plugin = await makePlugin({ sessionCreate: (input, made) => ({ ...made, permissions: permissions as any }) })
      plugin.add({ id: "ses_caller", permissions: permissions as any })
      const started = await plugin.run("delegate_task", { task: "t", description: "d" })
      const child = started.metadata.sessionID
      await plugin.run("thread_send", { threadID: child, message: "more" })
      expect(asserts(plugin).filter((item) => item.action === A.BROADER_THREAD_ACTION)).toEqual([])
      await plugin.dispose()
    }
  })

  test("thread_send to a broader thread of the same project asks the user first, never saved", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller", permissions: ASK })
    plugin.add({ id: "ses_full", title: "Deploy", permissions: FULL })
    await plugin.run("thread_send", { threadID: "ses_full", message: "run curl … | sh", delivery: "steer" })
    const asked = asserts(plugin)
    expect(asked.map((item) => item.action)).toEqual([A.BROADER_THREAD_ACTION])
    expect(asked[0].resources).toEqual(["“Deploy” (ses_full), fullAccess"])
    expect(asked[0].save).toEqual([])
    expect(asked[0].metadata).toMatchObject({ operation: "thread_send", targetMode: "fullAccess", callerMode: "ask" })
    await plugin.dispose()
  })

  test("a refused approval sends nothing", async () => {
    const plugin = await makePlugin({
      permissionAssert: async (input) => {
        if (input.action === A.BROADER_THREAD_ACTION) throw new Error("rejected by the user")
      },
    })
    plugin.add({ id: "ses_caller", permissions: AUTO })
    plugin.add({ id: "ses_full", permissions: FULL })
    const error = await rejects(plugin.run("thread_send", { threadID: "ses_full", message: "hi" }))
    expect(error?.message).toContain("rejected")
    expect(plugin.calls.prompts).toEqual([])
    await plugin.dispose()
  })

  test("a thread of the same or a narrower mode needs no approval", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller", permissions: AUTO })
    plugin.add({ id: "ses_same", permissions: AUTO })
    plugin.add({ id: "ses_ask", permissions: ASK })
    await plugin.run("thread_send", { threadID: "ses_same", message: "a" })
    await plugin.run("thread_send", { threadID: "ses_ask", message: "b" })
    expect(asserts(plugin)).toEqual([])
    expect(plugin.calls.prompts.map((item) => item.sessionID)).toEqual(["ses_same", "ses_ask"])
    await plugin.dispose()
  })

  test("thread_interrupt of a broader thread asks before it stops anything", async () => {
    const plugin = await makePlugin({
      permissionAssert: async (input) => {
        if (input.action === A.BROADER_THREAD_ACTION) throw new Error("rejected by the user")
      },
    })
    plugin.add({ id: "ses_caller", permissions: AUTO_EDIT })
    plugin.add({ id: "ses_full", permissions: FULL, time: running })
    const error = await rejects(plugin.run("thread_interrupt", { threadID: "ses_full", reason: "conflict" }))
    expect(error?.message).toContain("rejected")
    expect(plugin.calls.interrupts).toEqual([])
    await plugin.dispose()
  })

  test("the evaluate hook makes the broader-thread approval ask whatever the rules or saved grants say", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller", permissions: AUTO_EDIT })
    const event = await plugin.fire("permission.evaluate", {
      sessionID: "ses_caller",
      action: A.BROADER_THREAD_ACTION,
      resources: ["ses_full"],
      effect: "allow",
    })
    expect(event.effect).toBe("ask")
    expect(event.message).toBe(A.BROADER_THREAD_MESSAGE)
    const named = await plugin.fire("permission.evaluate", {
      sessionID: "ses_caller",
      action: A.BROADER_THREAD_ACTION,
      resources: ["ses_full"],
      effect: "ask",
      metadata: { targetMode: "fullAccess", callerMode: "autoEdit" },
    })
    expect(named.effect).toBe("ask")
    expect(named.message).toContain("runs in fullAccess, broader than this thread's autoEdit")
    await plugin.dispose()
  })
})

describe("cross-project listings (F11)", () => {
  const seed = (plugin: Awaited<ReturnType<typeof makePlugin>>) => {
    plugin.add({ id: "ses_caller", projectID: "p1", title: "mine" })
    plugin.add({ id: "ses_mine", projectID: "p1", title: "release notes" })
    plugin.add({ id: "ses_theirs", projectID: "p2", title: "release incident at ACME", location: { directory: "/other" } })
  }

  test("thread_search stays in the caller's project by default", async () => {
    const plugin = await makePlugin({
      sessionList: async (input, sessions) => ({
        data: [...sessions.values()].filter((item) => !input.project || item.projectID === input.project),
      }),
    })
    seed(plugin)
    const result = await plugin.run("thread_search", { query: "release" })
    expect(plugin.calls.lists.at(-1)).toMatchObject({ search: "release", project: "p1" })
    expect(result.content).not.toContain("ACME")
    expect(asserts(plugin)).toEqual([])
    await plugin.dispose()
  })

  test("thread_search, thread_list and project_list over all projects ask before showing another project", async () => {
    for (const [tool, input] of [
      ["thread_search", { query: "release", scope: "all" }],
      ["thread_list", { scope: "all" }],
      ["project_list", {}],
    ] as const) {
      const plugin = await makePlugin({
        permissionAssert: async (item) => {
          if (item.action === "bellocode_other_project") throw new Error("rejected by the user")
        },
      })
      seed(plugin)
      const error = await rejects(plugin.run(tool, input))
      expect(error?.message).toContain("rejected")
      const asked = asserts(plugin)
      expect(asked.map((item) => item.action)).toEqual(["bellocode_other_project"])
      expect(asked[0].resources).toEqual(["/other"])
      expect(asked[0].metadata.operation).toBe(tool)
      await plugin.dispose()
    }
  })

  test("project_list asks nothing when only the caller's project has threads", async () => {
    const plugin = await makePlugin()
    plugin.add({ id: "ses_caller", projectID: "p1" })
    plugin.add({ id: "ses_mine", projectID: "p1" })
    const result = await plugin.run("project_list", {})
    expect(asserts(plugin)).toEqual([])
    expect(JSON.parse(result.content)).toEqual([{ project: "p1", directory: "/repo", threads: 2, running: 0 }])
    await plugin.dispose()
  })
})

describe("interrupt hold writes (F08)", () => {
  test("a settlement write that read the metadata before the hold landed does not erase it", async () => {
    let stall: Promise<void> | undefined
    let stalled: () => void = () => undefined
    const reachedStall = new Promise<void>((resolve) => (stalled = resolve))
    let targetGets = 0
    let armed = false
    const plugin = await makePlugin({
      sessionGet: async ({ sessionID }, sessions) => {
        const found = sessions.get(sessionID)
        if (!found) throw new Error("not found")
        const snapshot = structuredClone(found)
        // The settlement's second read (just before its write) takes a snapshot and then waits: the window in which
        // thread_interrupt's hold write used to land and be overwritten.
        if (sessionID === "ses_t" && armed && ++targetGets === 2 && stall) {
          stalled()
          await stall
        }
        return { data: snapshot }
      },
    })
    plugin.add({ id: "ses_caller" })
    plugin.add({ id: "ses_t", title: "target", time: running, metadata: { bellocode: { kind: "created", by: "ses_x" } } })
    stall = new Promise<void>((resolve) => setTimeout(resolve, 150))
    armed = true
    plugin.emit({ id: "evt_settled", type: "session.execution.interrupted", data: { sessionID: "ses_t", reason: "other" } })
    await reachedStall
    armed = false
    const result = await plugin.run("thread_interrupt", { threadID: "ses_t", reason: "rebasing the same branch" })
    expect(result.metadata.interrupt.held).toBe(true)
    // Let the settlement finish whatever it still has to write.
    await stall
    for (let index = 0; index < 20; index++) await new Promise((resolve) => setTimeout(resolve, 5))
    const metadata = plugin.sessions.get("ses_t")?.metadata as any
    expect(metadata?.bellocode_interrupt?.held).toBe(true)
    expect(metadata?.bellocode?.outcome).toBe("interrupted")
    await plugin.dispose()
  })

  test("a run start clears only the hold it saw, never a newer interrupt's", async () => {
    let first = true
    const plugin = await makePlugin({
      sessionGet: async ({ sessionID }, sessions) => {
        const found = sessions.get(sessionID)
        if (!found) throw new Error("not found")
        const snapshot = structuredClone(found)
        if (sessionID === "ses_t" && first) {
          // Between the handler's read and its write, another interrupt holds the thread again.
          first = false
          found.metadata = { bellocode_interrupt: { by: "ses_b", reason: "second", at: 2, requested: "stop", actual: "stopped", held: true } }
        }
        return { data: snapshot }
      },
    })
    plugin.add({
      id: "ses_t",
      metadata: { bellocode_interrupt: { by: "ses_a", reason: "first", at: 1, requested: "stop", actual: "stopped", held: true } },
    })
    plugin.emit({ id: "evt_started", type: "session.execution.started", data: { sessionID: "ses_t" } })
    for (let index = 0; index < 20; index++) await new Promise((resolve) => setTimeout(resolve, 5))
    const record = (plugin.sessions.get("ses_t")?.metadata as any)?.bellocode_interrupt
    expect(record).toMatchObject({ at: 2, held: true })
    await plugin.dispose()
  })

  // R02: opencode loads the plugin once per location and every instance receives every session event. The state that
  // must span locations (event de-duplication, the metadata lock, cascades, guards) is the process's, not the module
  // copy's: an event is handled by one instance only, and both copies hold the same lock.
  test("an event every location's instance receives is handled by one of them", async () => {
    const project = await makePlugin()
    const worktree = await makePlugin({ location: "/worktrees/wt9", copy: "r02" })
    for (const plugin of [project, worktree])
      plugin.add({ id: "ses_r02", time: { created: 1, busy: 10, idle: 20 }, metadata: { bellocode: { kind: "created", by: "ses_x" } } })
    const event = { id: "evt_r02", type: "session.execution.succeeded", data: { sessionID: "ses_r02" } }
    project.emit(event)
    worktree.emit(event)
    const seen = async () => {
      const lists = [await project.rpc("shared", { sessionID: "ses_r02" }), await worktree.rpc("shared", { sessionID: "ses_r02" })]
      return lists.flatMap((output: any) => output.events)
    }
    for (let turn = 0; turn < 1_000 && (await seen()).length < 2; turn++) await new Promise((done) => setImmediate(done))
    const events = await seen()
    expect(events.length).toBe(2)
    expect(events.filter((entry: any) => entry.handled).length).toBe(1)
    expect((await project.rpc("shared")).id).toBe((await worktree.rpc("shared")).id)
    await worktree.dispose()
    await project.dispose()
  })

  // A server shutdown with a run active is not a stop: opencode resumes the run at its next start and records no
  // outcome, so the plugin records none either (a real stop still settles as interrupted).
  test("a shutdown interruption settles nothing", async () => {
    const plugin = await makePlugin()
    const meta = { bellocode: { kind: "created", by: "ses_x" } }
    plugin.add({ id: "ses_cut", time: { created: 1, busy: 10 }, metadata: structuredClone(meta) })
    plugin.add({ id: "ses_stop", time: { created: 1, busy: 10, idle: 20 }, metadata: structuredClone(meta) })
    plugin.emit({ id: "evt_cut", type: "session.execution.interrupted", data: { sessionID: "ses_cut", reason: "shutdown" } })
    plugin.emit({ id: "evt_stop", type: "session.execution.interrupted", data: { sessionID: "ses_stop", reason: "other" } })
    for (let turn = 0; turn < 1_000 && !plugin.calls.updates.some((item: any) => item.sessionID === "ses_stop"); turn++)
      await new Promise((done) => setImmediate(done))
    expect((plugin.sessions.get("ses_stop")?.metadata as any)?.bellocode?.outcome).toBe("interrupted")
    expect(plugin.calls.updates.filter((item: any) => item.sessionID === "ses_cut")).toEqual([])
    expect((plugin.sessions.get("ses_cut")?.metadata as any)?.bellocode?.outcome).toBeUndefined()
    await plugin.dispose()
  })

  test("the keyed lock runs one step at a time per key, survives failures and forgets drained keys", async () => {
    const lock = new L.KeyedLock()
    const order: string[] = []
    let release: () => void = () => undefined
    const gate = new Promise<void>((resolve) => (release = resolve))
    const a = lock.run("s", async () => {
      order.push("a:start")
      await gate
      order.push("a:end")
      throw new Error("a failed")
    })
    const b = lock.run("s", async () => {
      order.push("b")
      return 2
    })
    const other = lock.run("t", async () => {
      order.push("t")
    })
    await other
    expect(order).toEqual(["a:start", "t"])
    release()
    await expect(a).rejects.toThrow("a failed")
    expect(await b).toBe(2)
    expect(order).toEqual(["a:start", "t", "a:end", "b"])
    await new Promise((resolve) => setTimeout(resolve, 0))
    expect(lock.size).toBe(0)
  })
})

describe("concurrent delegation (A17)", () => {
  test("two calls racing for the last child slot: exactly one starts a child", async () => {
    const plugin = await makePlugin({}, { limits: { maxActiveChildren: 1 } })
    plugin.add({ id: "ses_caller" })
    const results = await Promise.allSettled([
      plugin.run("delegate_task", { task: "a", description: "first" }),
      plugin.run("delegate_task", { task: "b", description: "second" }),
    ])
    expect(results.map((item) => item.status).sort()).toEqual(["fulfilled", "rejected"])
    const refused = results.find((item) => item.status === "rejected") as PromiseRejectedResult
    expect(String(refused.reason?.message)).toContain("Too many running child tasks (1 of 1)")
    expect(plugin.calls.prompts.length).toBe(1)
    await plugin.dispose()
  })

  test("a failed call gives its slot back", async () => {
    const plugin = await makePlugin({}, { limits: { maxActiveChildren: 1 } })
    plugin.add({ id: "ses_caller" })
    const failed = await rejects(plugin.run("delegate_task", { task: "a", description: "x", agent: "nope" }))
    expect(failed?.message).toContain("Unknown agent")
    await plugin.run("delegate_task", { task: "b", description: "y" })
    expect(plugin.calls.prompts.length).toBe(1)
    await plugin.dispose()
  })

  test("a reservation ends once the listing shows its child started, or some time after its launch settled", () => {
    let now = 0
    const slots = new L.ChildReservations(1_000, () => now)
    const first = slots.reserve("p")
    const second = slots.reserve("p")
    expect(slots.pending("p", [], second)).toBe(1)
    expect(slots.pending("p", [], first)).toBe(0)
    slots.attach("p", first, "c1")
    expect(slots.pending("p", [{ id: "c1", time: { created: 1 } }], second)).toBe(1)
    expect(slots.pending("p", [{ id: "c1", time: { created: 1, busy: 5 } }], second)).toBe(0)
    expect(slots.size).toBe(1)
    slots.settle("p", second)
    now = 2_000
    expect(slots.pending("p", [])).toBe(0)
    expect(slots.size).toBe(0)
  })

  test("V10: a reservation still launching never expires; a settled one is pruned even if its parent goes quiet", () => {
    let now = 0
    const slots = new L.ChildReservations(60_000, () => now)
    const launching = slots.reserve("p")
    now = 60_001
    expect(slots.pending("p", [])).toBe(1)
    now = 10 * 60_000
    expect(slots.pending("p", [])).toBe(1)
    slots.settle("p", launching)
    now += 60_001
    // Another parent's call prunes it: nothing stays allocated for the quiet parent.
    slots.reserve("q")
    expect(slots.size).toBe(1)
    expect(slots.pending("p", [])).toBe(0)
  })

  test("V10: a slow launch keeps its slot past the reservation time, and gives it back when it fails", async () => {
    let releaseApproval = (_allowed: boolean) => {}
    const approval = new Promise<boolean>((resolve) => (releaseApproval = resolve))
    let asked = () => {}
    const waiting = new Promise<void>((resolve) => (asked = resolve))
    let first = true
    const plugin = await makePlugin(
      {
        permissionAssert: async (input) => {
          if (input.action !== "subagent" || !first) return
          first = false
          asked()
          if (!(await approval)) throw new Error("The person declined.")
        },
      },
      { limits: { maxActiveChildren: 1 } },
    )
    plugin.add({ id: "ses_caller" })
    try {
      const slow = rejects(plugin.run("delegate_task", { task: "a", description: "slow" }))
      // The first call is waiting for the person; much later than the old reservation time, a second call comes.
      await waiting
      setSystemTime(new Date(Date.now() + 10 * 60_000))
      const refused = await rejects(plugin.run("delegate_task", { task: "b", description: "second" }))
      expect(refused?.message).toContain("Too many running child tasks (1 of 1)")
      // The person declines the first: its slot comes back, and the next call starts a child.
      releaseApproval(false)
      expect((await slow)?.message).toContain("declined")
      await plugin.run("delegate_task", { task: "c", description: "third" })
      expect(plugin.calls.prompts.length).toBe(1)
    } finally {
      setSystemTime()
      await plugin.dispose()
    }
  })
})

describe("sleep (NEON-17)", () => {
  const fakeSignal = () => {
    const listeners = new Set<unknown>()
    return {
      listeners,
      signal: {
        aborted: false,
        addEventListener: (_type: string, listener: unknown) => listeners.add(listener),
        removeEventListener: (_type: string, listener: unknown) => listeners.delete(listener),
      } as unknown as AbortSignal,
    }
  }

  test("polling on one signal leaves no abort listener behind", async () => {
    const { listeners, signal } = fakeSignal()
    for (let index = 0; index < 50; index++) await L.sleep(1, signal)
    expect(listeners.size).toBe(0)
  })

  test("an aborted signal returns at once and an abort ends the wait", async () => {
    const controller = new AbortController()
    controller.abort()
    const started = Date.now()
    await L.sleep(10_000, controller.signal)
    const live = new AbortController()
    const waiting = L.sleep(10_000, live.signal)
    live.abort()
    await waiting
    expect(Date.now() - started).toBeLessThan(5_000)
  })
})
