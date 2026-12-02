// A scripted stand-in for opencode's plugin context (the promise API server.ts uses), for failure-path tests of the
// orchestration tools. Sessions live in memory; each operation can be overridden per test.

import plugin from "../server.ts"
import { SHARED_STATE_KEY } from "../src/logic.ts"

export type FakeSession = {
  id: string
  permissions?: Array<{ action: string; resource: string; effect: string }>
  parentID?: string
  projectID?: string
  title?: string
  location?: { directory?: string }
  metadata?: Record<string, unknown>
  time: { created: number; busy?: number; idle?: number }
}

export type Overrides = {
  worktreeCreate?: (input: any) => Promise<any>
  sessionMove?: (input: any, sessions: Map<string, FakeSession>) => Promise<any>
  sessionCreate?: (input: any, made: FakeSession) => FakeSession
  sessionInterrupt?: (input: any, sessions: Map<string, FakeSession>) => Promise<any>
  sessionList?: (input: any, sessions: Map<string, FakeSession>) => Promise<any>
  /** The location directory the plugin is set up for (default "/repo"). */
  location?: string
  sessionGet?: (input: any, sessions: Map<string, FakeSession>) => Promise<any>
  /** `ctx.model.list` entries (default: none). */
  models?: any[]
  /** Transform reloads that reject ("skill", "agent", "command"). */
  failingReloads?: string[]
  /** `ctx.agent.list` entries (default: opencode's general, build and plan). */
  agents?: Array<{ id: string; mode: string }>
  /** `ctx.permission.assert`: rejects to deny (default: allowed, recorded in `calls.asserts`). */
  permissionAssert?: (input: any) => Promise<any>
  /** `ctx.tool.list()` of this location (the app's client-MCP tools appear here while BelloCode serves them). */
  toolList?: () => Promise<any[]> | any[]
  /** A fresh copy of server.ts per distinct value: a restarted server, with none of the module's or the process's memory. */
  restart?: string
  /** Another location of the server made just before: a separate copy of server.ts in the same process, sharing its
   *  process-wide state, as opencode loads the plugin once per location (R01, R02). Without it each plugin is its own
   *  server process. */
  copy?: string
}

export async function makePlugin(overrides: Overrides = {}, options: Record<string, unknown> = {}) {
  const sessions = new Map<string, FakeSession>()
  const calls = {
    prompts: [] as any[],
    moves: [] as any[],
    interrupts: [] as any[],
    worktrees: [] as any[],
    creates: [] as any[],
    lists: [] as any[],
    synthetic: [] as any[],
    updates: [] as any[],
    instructions: [] as Array<{ op: "put" | "remove"; sessionID: string; value?: string }>,
    transforms: { skill: [] as any[], agent: [] as any[], command: [] as any[] },
  }
  const rpcHandlers: Record<string, (input: any) => Promise<any>> = {}
  const transform = (kind: "skill" | "agent" | "command") => ({
    transform: async (callback: any) => {
      const editor = {
        add: (item: any) => calls.transforms[kind].push(item),
        update: (id: string, edit: any) => {
          const agent: any = { id }
          edit(agent)
          calls.transforms[kind].push(agent)
        },
      }
      callback(editor)
    },
    reload: async () => {
      if (overrides.failingReloads?.includes(kind)) throw new Error(`${kind} reload failed`)
    },
  })
  const hooks: Record<string, Array<(event: any) => any>> = {}
  const addHook = (name: string) => async (hook: string, fn: (event: any) => any) => {
    ;(hooks[`${name}.${hook}`] ??= []).push(fn)
  }
  const tools: any[] = []
  let counter = 0
  let worktreeCounter = 0
  let release: (() => void) | undefined
  /** Events `emit` queued before the plugin asked for the next one, and the plugin's pending request. */
  const queued: any[] = []
  let deliver: ((event: any) => void) | undefined
  const ctx = {
    options,
    location: { directory: overrides.location ?? "/repo" },
    skill: transform("skill"),
    agent: {
      ...transform("agent"),
      list: async () => ({
        data: overrides.agents ?? [
          { id: "general", mode: "subagent" },
          { id: "build", mode: "primary" },
          { id: "plan", mode: "primary" },
        ],
      }),
    },
    command: transform("command"),
    session: {
      hook: addHook("session"),
      get: async ({ sessionID }: any) => {
        if (overrides.sessionGet) return overrides.sessionGet({ sessionID }, sessions)
        const found = sessions.get(sessionID)
        if (!found) throw new Error("not found")
        return { data: structuredClone(found) }
      },
      list: async (input: any) => {
        calls.lists.push(input)
        if (overrides.sessionList) return overrides.sessionList(input, sessions)
        const all = [...sessions.values()].filter((item) => input.parentID === undefined || item.parentID === input.parentID)
        return { data: all.slice(0, input.limit ?? all.length).map((item) => structuredClone(item)) }
      },
      create: async (input: any) => {
        calls.creates.push(input)
        counter += 1
        const parent = input.parentID ? sessions.get(input.parentID) : undefined
        let made: FakeSession = {
          id: `ses_${String(counter).padStart(3, "0")}`,
          parentID: input.parentID,
          projectID: "p1",
          title: input.title,
          location: input.location ?? { directory: parent?.location?.directory ?? "/repo" },
          metadata: input.metadata,
          time: { created: counter },
        }
        if (overrides.sessionCreate) made = overrides.sessionCreate(input, made)
        sessions.set(made.id, made)
        return { data: structuredClone(made) }
      },
      move: async (input: any) => {
        calls.moves.push(input)
        if (overrides.sessionMove) return overrides.sessionMove(input, sessions)
        const found = sessions.get(input.sessionID)
        if (found) found.location = { directory: input.directory }
      },
      prompt: async (input: any) => {
        calls.prompts.push(input)
      },
      interrupt: async (input: any) => {
        calls.interrupts.push(input)
        if (overrides.sessionInterrupt) return overrides.sessionInterrupt(input, sessions)
        const found = sessions.get(input.sessionID)
        if (found) found.time = { ...found.time, idle: (found.time.busy ?? 0) + 1 }
      },
      update: async (input: any) => {
        calls.updates.push(input)
        const found = sessions.get(input.sessionID)
        if (found && input.metadata) found.metadata = structuredClone(input.metadata)
      },
      synthetic: async (input: any) => {
        calls.synthetic.push(input)
      },
      context: async () => ({ data: [] }),
      instructions: {
        entry: {
          put: async (input: any) => {
            calls.instructions.push({ op: "put", sessionID: input.sessionID, value: input.value })
          },
          remove: async (input: any) => {
            calls.instructions.push({ op: "remove", sessionID: input.sessionID })
          },
        },
      },
    },
    worktree: {
      create: async (input: any) => {
        calls.worktrees.push(input)
        if (overrides.worktreeCreate) return overrides.worktreeCreate(input)
        worktreeCounter += 1
        return { data: { directory: `/worktrees/wt${worktreeCounter}` } }
      },
    },
    model: { list: async () => ({ data: overrides.models ?? [] }) },
    permission: {
      assert: async (input: any) => {
        ;(calls as any).asserts = [...((calls as any).asserts ?? []), input]
        if (overrides.permissionAssert) await overrides.permissionAssert(input)
      },
      list: async () => ({ data: [] }),
      reply: async () => undefined,
      hook: addHook("permission"),
    },
    shell: { hook: addHook("shell") },
    tool: {
      hook: addHook("tool"),
      transform: async (callback: any) => callback({ add: (tool: any) => tools.push(tool), list: () => [] }),
      list: async () => (overrides.toolList ? await overrides.toolList() : []),
    },
    rpc: {
      register: async (_spec: any, handlers: Record<string, (input: any) => Promise<any>>) => {
        Object.assign(rpcHandlers, handlers)
        return { dispose: async () => undefined }
      },
    },
    event: {
      subscribe: () => ({
        [Symbol.asyncIterator]: () => ({
          next: () =>
            new Promise<IteratorResult<any>>((resolve) => {
              if (queued.length > 0) return resolve({ done: false, value: queued.shift() })
              release = () => resolve({ done: true, value: undefined })
              deliver = (event) => resolve({ done: false, value: event })
            }),
          return: async () => {
            release?.()
            return { done: true, value: undefined }
          },
        }),
      }),
    },
  }
  if (overrides.copy === undefined) delete (globalThis as any)[SHARED_STATE_KEY]
  const copy = overrides.restart !== undefined ? `restart=${encodeURIComponent(overrides.restart)}` : overrides.copy !== undefined ? `copy=${encodeURIComponent(overrides.copy)}` : undefined
  const loaded = copy === undefined ? plugin : (await import(`../server.ts?${copy}`)).default
  const dispose = await loaded.setup(ctx)

  const add = (session: Partial<FakeSession> & { id: string }) => {
    const value: FakeSession = { projectID: "p1", location: { directory: "/repo" }, time: { created: 1 }, ...session }
    sessions.set(value.id, value)
    return value
  }
  const run = async (name: string, input: any, caller = "ses_caller", signal = new AbortController().signal) => {
    const tool = tools.find((item) => item.name === name)
    if (!tool) throw new Error(`no tool ${name}`)
    return tool.execute(input, {
      sessionID: caller,
      agent: "build",
      messageID: "msg_1",
      id: "call_1",
      signal,
      progress: async () => undefined,
    })
  }
  /** Runs every hook registered under `name` (e.g. "permission.evaluate") on `event`, as opencode does. */
  const fire = async (name: string, event: any) => {
    for (const fn of hooks[name] ?? []) await fn(event)
    return event
  }
  const rpc = (method: string, input: any = {}) => rpcHandlers[method](input)
  /** Delivers a server event to the plugin's subscription (handled asynchronously, as opencode's stream is). */
  const emit = (event: any) => {
    const take = deliver
    deliver = undefined
    if (take) take(event)
    else queued.push(event)
  }
  return { sessions, calls, add, run, dispose, fire, hooks, rpc, emit }
}

export const running = { created: 1, busy: 10, idle: 5 }
export const idle = { created: 1, busy: 10, idle: 20 }
