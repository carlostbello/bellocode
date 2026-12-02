import BelloCore
import ContainerKit
import Foundation
import OpenCodeKit

/// Project MCP servers (docs/features/containers.md, "MCP servers"). Each enabled server in a project's Environment
/// setting is registered with opencode for each location of the project (its folder, and the worktree or subfolder
/// locations its threads run in: opencode attaches a runtime server to one location only), with its command routed
/// through `bellocode-exec --stdio` (`MCPRouting`): the program runs in the project's container. Registration happens
/// when the project's container is ready (not at launch for every project: a connected server keeps an exec open),
/// again after the server reconnects, whenever the setting changes, and when the project's thread locations change;
/// servers removed from the setting, and locations no longer served, are removed.
///
/// Threading: `@MainActor` (part of `EnvironmentService`); server calls run in the service's tasks.
extension EnvironmentService {
    /// One location's part of a project's sync.
    struct MCPLocationPlan: Sendable {
        var location: String
        /// Project servers to have there (empty for a location no longer served).
        var projectConfigs: [String: JSONValue]
        /// Whether the location is still served (global servers are registered there too).
        var served: Bool
    }

    /// The config BelloCode sends for each enabled server of a project at `location` (name → local-server config): run
    /// in the project's container, in the location's folder when the container mounts it (a worktree), else at the root.
    func desiredMCPConfigs(_ model: ProjectEnvironment, location: String? = nil) -> [String: JSONValue] {
        guard let helper = isolationContext?.helperPath ?? configuration?.helperURL.path else { return [:] }
        var configs: [String: JSONValue] = [:]
        for server in model.settings.mcpServers where server.enabled && server.validationErrors().isEmpty {
            configs[server.name] = MCPRouting.projectServerConfig(
                helper: helper, project: model.directory, argv: server.command, environment: server.environment,
                cwd: location ?? model.directory)
        }
        return configs
    }

    /// The thread locations the app serves changed (the engine's hosting pass: the same ranking and limit as the app
    /// tools, `OrchestrationService.toolLocations`, folders that exist). Projects whose locations changed sync again.
    /// A location under a worktree folder is given to the project whose repository the checkout there belongs to, never
    /// by path alone: projects can share a custom worktree parent (`LocationOwnership`, V09).
    public func setThreadLocations(_ locations: [String]) async {
        guard isEnabled, locations != threadLocations else { return }
        threadLocationsRequest &+= 1
        let request = threadLocationsRequest
        let claims = locations.compactMap { location -> LocationOwnership.Claim? in
            let standardized = (location as NSString).standardizingPath
            guard models[standardized] == nil else { return nil }  // a project folder serves its own project
            let candidates = models.values.compactMap { model -> LocationOwnership.Claim.Candidate? in
                let root = workspaceRoots(model, create: false)
                    .filter { standardized == $0 || standardized.hasPrefix($0 + "/") }
                    .max { $0.count < $1.count }
                return root.map { LocationOwnership.Claim.Candidate(project: model.directory, root: $0) }
            }
            return candidates.isEmpty ? nil : LocationOwnership.Claim(location: location, candidates: candidates)
        }
        let owners = await LocationOwnership.owners(claims)
        // A later call (newer locations) owns the result.
        guard request == threadLocationsRequest, isEnabled else { return }
        let before = Dictionary(models.values.map { ($0.directory, mcpLocations($0)) }, uniquingKeysWith: { first, _ in first })
        threadLocations = locations
        threadLocationOwners = owners.filter { models[$0.value] != nil }
        for model in models.values where mcpLocations(model) != before[model.directory] { syncMCPServers(model) }
    }

    /// The locations a project's servers are registered at: its folder first, then its served thread locations in rank
    /// order.
    func mcpLocations(_ model: ProjectEnvironment) -> [String] {
        [model.directory] + threadLocations.filter { threadLocationOwners[$0] == model.directory }
    }

    /// Registers the project's servers now (the container is ready, the setting changed, the server reconnected, or the
    /// project's locations changed) and the global servers when the project is in use (`GlobalMCPService`), at every
    /// location of the project. Idempotent: a server already registered with the same config and connected is left
    /// alone. Project servers are added only while the project's container is ready (those already registered stay
    /// meanwhile). One sync per project at a time: a request while one runs is coalesced into one more pass after it
    /// (never cancelled half-way, which would forget what it registered).
    func syncMCPServers(_ model: ProjectEnvironment) {
        guard isEnabled, let context = isolationContext else { return }
        let directory = model.directory
        if mcpSyncRunning.contains(directory) {
            mcpSyncPending.insert(directory)
            return
        }
        let served = mcpLocations(model)
        // Locations served before but not now: what BelloCode registered there is removed.
        let dropped = (mcpExtraLocations[directory] ?? []).subtracting(served).sorted()
        let plans = (served + dropped).map { location in
            let registered = registeredMCP[location] ?? [:]
            let isServed = served.contains(location)
            var projectConfigs = isServed ? desiredMCPConfigs(model, location: location) : [:]
            if model.phase != .ready {
                projectConfigs = projectConfigs.filter { registered[$0.key] == $0.value }
            }
            return MCPLocationPlan(location: location, projectConfigs: projectConfigs, served: isServed)
        }
        let globals = globalRegistrations(model)
        let anything = !globals.isEmpty || plans.contains { plan in
            !plan.projectConfigs.isEmpty || !(registeredMCP[plan.location] ?? [:]).isEmpty
                || !(mcpEverRegistered[plan.location] ?? []).isEmpty || !(mcpRemovalPending[plan.location] ?? []).isEmpty
        }
        guard anything else { return }
        let vault = configuration?.mcpVault
        mcpSyncRunning.insert(directory)
        tasks.set("mcp-\(model.projectKey)", Task { [weak self] in
            await self?.performMCPSync(model, context: context, plans: plans, globals: globals, vault: vault)
            guard let self else { return }
            self.mcpSyncRunning.remove(directory)
            if self.mcpSyncPending.remove(directory) != nil, !Task.isCancelled { self.syncMCPServers(model) }
        })
    }

    private func performMCPSync(_ model: ProjectEnvironment, context: IsolationCheck.Context, plans: [MCPLocationPlan],
                                globals: [GlobalRegistration], vault: (any SecretVault)?) async {
        let directory = model.directory
        let (globalConfigs, missing) = await Self.resolveOffMain(globals, vault: vault)
        for (id, problem) in missing where globalMCPStates[id]?.problem != problem { globalMCPStates[id]?.problem = problem }
        // An image server's helper reads its definition from the helper configuration: it must be on disk first.
        if globals.contains(where: { $0.kind == .image }) { await writeConfigNow() }
        guard let client = try? await context.client() else {
            if plans.contains(where: { !(mcpRemovalPending[$0.location] ?? []).isEmpty }) { scheduleMCPRemovalRetry(model) }
            return
        }
        var endedConnection = false
        for plan in plans {
            var desired = plan.served ? globalConfigs : [:]
            desired.merge(plan.projectConfigs) { _, project in project }
            let (statuses, ended) = await syncLocation(plan.location, desired: desired, client: client)
            if ended { endedConnection = true }
            if plan.location == directory { model.mcpStatus = statuses }
        }
        let locations = plans.map(\.location)
        model.mcpPendingRemoval = locations.reduce(into: Set<String>()) { $0.formUnion(mcpRemovalPending[$1] ?? []) }
        // Thread locations that still hold something of ours stay recorded until it is gone.
        mcpExtraLocations[directory] = Set(plans.dropFirst().filter { plan in
            plan.served || !(registeredMCP[plan.location] ?? [:]).isEmpty || !(mcpRemovalPending[plan.location] ?? []).isEmpty
        }.map(\.location))
        if model.mcpPendingRemoval.isEmpty {
            mcpRemovalAttempts[directory] = nil
        } else {
            Self.log.error("an MCP server removal is not confirmed yet; retrying")
            scheduleMCPRemovalRetry(model)
        }
        refreshGlobalStates()
        if endedConnection { scheduleMCPLeftoverCleanup() }
    }

    /// Brings one location to `desired`: removes what BelloCode registered there that is no longer wanted (counted
    /// removed only once opencode's list no longer has it, R30) and registers what is missing or changed. Returns the
    /// location's server statuses afterwards and whether any connection may have ended.
    private func syncLocation(_ location: String, desired: [String: JSONValue], client: OpenCodeClient) async
        -> (statuses: [MCPServerStatus], endedConnection: Bool) {
        let listed = try? await client.mcpServers(directory: location)
        let statuses = listed ?? []
        let registered = registeredMCP[location] ?? [:]
        var endedConnection = false
        // What BelloCode registered here that opencode still lists, or that is still awaiting a confirmed removal, and
        // that is no longer wanted (R30: a failed or unconfirmed removal is never forgotten).
        let ours = (mcpEverRegistered[location] ?? []).intersection(statuses.map(\.name))
        var pending = mcpRemovalPending[location] ?? []
        var removing: Set<String> = []
        for name in Set(registered.keys).union(ours).union(pending) where desired[name] == nil {
            removing.insert(name)
            try? await client.removeMCPServer(name, directory: location)
            // Any removal may end an image server's connection: its container is checked for afterwards (cheap).
            endedConnection = true
        }
        // A server wanted again is no longer being removed.
        pending.subtract(desired.keys)
        if !removing.isEmpty {
            // Done only when opencode's own list no longer has it; until then it stays registered here and pending.
            let after = try? await client.mcpServers(directory: location)
            for name in removing {
                if let after, !after.contains(where: { $0.name == name }) {
                    registeredMCP[location]?[name] = nil
                    pending.remove(name)
                } else {
                    pending.insert(name)
                }
            }
        }
        mcpRemovalPending[location] = pending.isEmpty ? nil : pending
        for (name, config) in desired.sorted(by: { $0.key < $1.key }) {
            let status = statuses.first { $0.name == name }?.status
            if registeredMCP[location]?[name] == config, status == "connected" || status == "pending" { continue }
            mcpEverRegistered[location, default: []].insert(name)
            do {
                try await client.addMCPServer(name, config: config, directory: location)
                registeredMCP[location, default: [:]][name] = config
            } catch {
                Self.log.error("could not register an MCP server")
            }
        }
        if registeredMCP[location]?.isEmpty == true { registeredMCP[location] = nil }
        return ((try? await client.mcpServers(directory: location)) ?? statuses, endedConnection)
    }

    /// Syncs the location again after a backoff while a removal is unconfirmed (R30).
    func scheduleMCPRemovalRetry(_ model: ProjectEnvironment) {
        let directory = model.directory
        let attempt = (mcpRemovalAttempts[directory] ?? 0) + 1
        mcpRemovalAttempts[directory] = attempt
        let delay = mcpRemovalRetryDelay(attempt)
        tasks.set("mcp-removal-retry-\(model.projectKey)", Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.syncMCPServers(model)
        })
    }

    /// opencode ends a removed server's helper, which removes its container; a helper killed outright cannot, so the
    /// connection's container (stopped once its input closed) or that of a server no longer configured is removed here.
    func scheduleMCPLeftoverCleanup() {
        guard runtime?.isReady == true else { return }
        let runtimeRef = activeRuntime
        tasks.set("mcp-leftovers-after-remove", Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            let known = Set(self.imageServerSpecs().map(\.id))
            await runtimeRef.removeMCPLeftovers(knownIDs: known)
        })
    }

    @concurrent
    nonisolated static func resolveOffMain(_ registrations: [GlobalRegistration], vault: (any SecretVault)?) async
        -> (configs: [String: JSONValue], missing: [String: String]) {
        resolve(registrations, vault: vault)
    }

    /// The server (re)connected: runtime registrations are gone. Re-register for projects whose container is ready.
    public func serverConnected() {
        registeredMCP.removeAll()
        for model in models.values where model.phase == .ready || projectsInUse.contains(model.directory) { syncMCPServers(model) }
    }

    /// Reads the project's MCP servers and their status (Environment pane).
    public func refreshMCPStatus(_ directory: String) async {
        let model = environment(for: directory)
        guard let context = isolationContext, let client = try? await context.client() else { return }
        if let statuses = try? await client.mcpServers(directory: model.directory) { model.mcpStatus = statuses }
        refreshGlobalStates()
    }

    /// Names BelloCode registered for a location (the isolation self-check accounts for them): a served thread location's
    /// own, else its project's.
    func registeredMCPNames(_ directory: String) -> Set<String> {
        Set((registeredMCP[directory] ?? registeredMCP[environment(for: directory).directory] ?? [:]).keys)
    }
}
