import BelloCore
import Foundation
import Testing

@testable import Engine

/// V08 (docs/reviews/v1.0.3-astra-verification.md): the permission ceiling is checked again at each timed run, not
/// only when a task is created, edited or run now. A destination thread widened after the approval receives nothing:
/// the run is recorded as failed and the task asks for the person's approval again.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct ScheduleCeilingTests {
    /// The rules each thread has, as the server would report them.
    final class Breadths {
        var values: [SessionID: PermissionBreadth] = [:]
    }

    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let creator = SessionID("ses_agent")
    let destination = SessionID("ses_dest")

    func make(_ breadths: Breadths, store: ProjectionStore? = nil)
        throws -> (SchedulerService, ManualWallClock, FakeScheduleRunner, ProjectionStore, cautions: () -> [String?])
    {
        let (service, clock, runner, store) = try SchedulerServiceTests().make(start, store: store)
        service.permissionBreadth = { breadths.values[$0] }
        var cautions: [String?] = []
        service.needsApproval = { _, caution in cautions.append(caution) }
        return (service, clock, runner, store, { cautions })
    }

    func failure(_ task: ScheduledTask?) -> String? {
        if case .failed(let reason) = task?.lastRun?.outcome { reason } else { nil }
    }

    @Test func aTimedRunIntoAThreadWidenedAfterApprovalIsRefusedAndAsksAgain() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.auto), destination: .mode(.autoEdit)]
        let (service, clock, runner, _, cautions) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        let created = try await service.create(
            ScheduledTask(
                name: "Digest", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .pending, createdBy: creator, created: start))
        try await service.approve(created.id, digest: created.definition.digest, always: false)
        #expect(service.task(created.id)?.approvedCeiling == .auto, "the broader of the creator's mode and the run's")
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 1, "within the ceiling: delivered")

        // The person (or anything) widens the destination after the approval.
        breadths.values[destination] = .mode(.fullAccess)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 1, "the widened thread receives nothing")
        let refused = service.task(created.id)
        #expect(failure(refused)?.contains("broader") == true, "recorded as failed with the reason: \(failure(refused) ?? "none")")
        #expect(refused?.approval == .pending, "it waits for approval")
        #expect(refused?.pendingDispatch == nil, "the claim is settled")
        #expect(cautions().count == 1 && cautions().first??.contains("fullAccess") == true, "a card with the caution")
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 1, "nothing runs while it waits")

        // Approving again accepts the new breadth.
        let pending = try #require(service.task(created.id))
        try await service.approve(created.id, digest: pending.definition.digest, always: false)
        #expect(service.task(created.id)?.approvedCeiling == .fullAccess)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 2)
        service.shutdown()
    }

    /// A widened thread that stays within what the creator could do itself still runs, and the person's own task has
    /// no ceiling.
    @Test func runsWithinTheCeilingAndThePersonsOwnTasksAreNotHeld() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.auto), destination: .mode(.ask)]
        let (service, clock, runner, _, cautions) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        var agent = ScheduledTask(
            name: "Agent", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
            approval: .pending, createdBy: creator, created: start)
        agent = try await service.create(agent)
        try await service.approve(agent.id, digest: agent.definition.digest, always: false)
        _ = try await service.create(
            ScheduledTask(name: "Mine", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination), created: start))
        breadths.values[destination] = .mode(.auto)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 2)
        breadths.values[destination] = .unrestricted
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.count == 3, "only the person's own task is sent into the unrestricted thread")
        #expect(cautions().count == 1)
        service.shutdown()
    }

    /// A new-thread run whose effective breadth is above its ceiling: a task approved before the ceiling was recorded
    /// (no mode: its threads have no rules, everything allowed) is checked against its creator's mode at its next run.
    @Test func aTimedNewThreadRunBroaderThanItsCeilingIsRefused() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.ask)]
        let store = try ProjectionStore(location: .inMemory)
        var legacy = ScheduledTask(
            name: "Legacy", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", approval: .approved, createdBy: creator, created: start)
        legacy.nextRun = start.addingTimeInterval(1800)
        #expect(legacy.approvedCeiling == nil && legacy.isActive)
        try await store.saveSchedule(legacy)
        let (service, clock, runner, _, cautions) = try make(breadths, store: store)
        await service.start()
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.counter == 0, "no thread is created")
        #expect(failure(service.task(legacy.id))?.contains("new thread would run with no permission mode") == true)
        #expect(service.task(legacy.id)?.approval == .pending)
        #expect(cautions().count == 1)

        // Declining the card pauses it rather than letting the refused run happen anyway.
        let reverted = try await service.revertToApproved(legacy.id)
        #expect(reverted?.enabled == false && reverted?.isActive == false)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.counter == 0)
        service.shutdown()
    }

    /// R04: the ceiling refused a one-off's only occurrence, whose claim had turned the task off. Approving it again runs
    /// that occurrence once; declining instead drops it and the task stays off.
    @Test func approvingARefusedOneOffAgainRunsIt() async throws {
        for approves in [true, false] {
            let breadths = Breadths()
            breadths.values = [creator: .mode(.auto), destination: .mode(.autoEdit)]
            let (service, clock, runner, _, cautions) = try make(breadths)
            runner.existing.insert(destination)
            await service.start()
            let created = try await service.create(
                ScheduledTask(
                    name: "Once", prompt: "p", rule: .once(start.addingTimeInterval(600)), directory: "/repo",
                    destination: .thread(destination), approval: .pending, createdBy: creator, created: start))
            try await service.approve(created.id, digest: created.definition.digest, always: false)
            breadths.values[destination] = .mode(.fullAccess)
            clock.advance(by: 600)
            await service.tick()
            #expect(runner.sent.isEmpty, "refused")
            #expect(cautions().count == 1)
            let refused = try #require(service.task(created.id))
            #expect(refused.approval == .pending && refused.refusedOccurrence == start.addingTimeInterval(600))
            if approves {
                try await service.approve(created.id, digest: refused.definition.digest, always: false)
                #expect(service.task(created.id)?.isActive == true, "approved and on again")
                await service.tick()
                #expect(runner.sent.count == 1, "approving runs the refused occurrence")
                #expect(service.task(created.id)?.isActive == false, "a one-off: spent once it ran")
                #expect(service.task(created.id)?.refusedOccurrence == nil)
            } else {
                _ = try await service.revertToApproved(created.id)
                await service.tick()
                #expect(runner.sent.isEmpty, "declined: nothing runs")
                #expect(service.task(created.id)?.refusedOccurrence == nil)
                #expect(service.task(created.id)?.isActive == false)
            }
            service.shutdown()
        }
    }

    /// R05: a Full-access thread creates a task into an Ask thread, and an Ask thread changes its prompt; the person
    /// approves the change. The ceiling recorded then is the narrower agent's (Ask), so when the destination is widened
    /// later, the Ask thread's prompt is not sent there without asking again.
    @Test func theCeilingFollowsTheNarrowerOfCreatorAndLastEditor() async throws {
        let breadths = Breadths()
        let editor = SessionID("ses_editor")
        breadths.values = [creator: .mode(.fullAccess), editor: .mode(.ask), destination: .mode(.ask)]
        let (service, clock, runner, _, cautions) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        let created = try await service.create(
            ScheduledTask(
                name: "Digest", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .pending, createdBy: creator, created: start))
        try await service.approve(created.id, digest: created.definition.digest, always: false)
        #expect(service.task(created.id)?.approvedCeiling == .fullAccess, "the creator's own mode")
        var edited = try #require(service.task(created.id))
        edited.prompt = "edited by an Ask agent"
        #expect(try await service.update(edited, consent: false, editor: editor), "an agent's change waits for approval")
        #expect(service.task(created.id)?.editedBy == editor)
        let pending = try #require(service.task(created.id))
        try await service.approve(created.id, digest: pending.definition.digest, always: false)
        #expect(service.task(created.id)?.approvedCeiling == .ask, "the narrower of creator and editor")
        breadths.values[destination] = .mode(.fullAccess)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.isEmpty, "the edited prompt is not sent into the widened thread")
        #expect(cautions().count == 1)
        // A later change by the creator keeps the other agent on record: its text may still be in the task.
        var again = try #require(service.task(created.id))
        again.prompt = "creator again"
        _ = try await service.update(again, consent: false, editor: creator)
        #expect(service.task(created.id)?.editedBy == editor, "the creator's own edit keeps the other editor on record")
        service.shutdown()
    }

    // MARK: R09 (1.0.3 Astra re-verification)

    /// A destination whose rules cannot be read now: the timed run sends nothing, is not refused (the task stays
    /// approved) and keeps its occurrence, which runs once the rules can be read. A cached mode never stands in.
    @Test func aTimedRunWaitsWhileItsDestinationCannotBeRead() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.auto), destination: .mode(.ask)]
        let (service, clock, runner, store, cautions) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        let created = try await service.create(
            ScheduledTask(
                name: "Digest", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .pending, createdBy: creator, created: start))
        try await service.approve(created.id, digest: created.definition.digest, always: false)
        breadths.values[destination] = nil
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.isEmpty, "nothing is sent into a destination that cannot be verified")
        let waiting = try #require(service.task(created.id))
        #expect(waiting.approval == .approved && cautions().isEmpty, "not refused: it waits for a reading")
        #expect(waiting.nextRun == start.addingTimeInterval(1800), "the occurrence is kept")
        #expect(service.deferred.contains(created.id))
        #expect(try await store.scheduleRuns(created.id).isEmpty, "no failure is recorded")
        breadths.values[destination] = .mode(.ask)
        clock.advance(by: service.deferralRetry)
        await service.tick()
        #expect(runner.sent.count == 1, "it runs once the destination is verified")
        service.shutdown()
    }

    /// Approving while the destination cannot be read stores no ceiling (never Full access): the creator's mode stands
    /// in, so a broader destination asks again once it can be read.
    @Test func approvingAnUnverifiedDestinationStoresNoCeiling() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.ask)]
        let (service, clock, runner, _, cautions) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        let created = try await service.create(
            ScheduledTask(
                name: "Digest", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .pending, createdBy: creator, created: start))
        for run in [AcceptedBreadth.readNow, .shown(nil)] {
            let current = try #require(service.task(created.id))
            try await service.approve(created.id, digest: current.definition.digest, always: false, run: run)
            #expect(service.task(created.id)?.approvedCeiling == nil, "\(run): no ceiling from an unverified reading")
        }
        breadths.values[destination] = .mode(.fullAccess)
        clock.advance(by: 1800)
        await service.tick()
        #expect(runner.sent.isEmpty, "the Full access destination is not sent to on the creator's Ask")
        #expect(cautions().count == 1)
        service.shutdown()
    }

    /// The ceiling is the breadth the person was shown (a card) or the grant was checked against, not a later reading.
    @Test func theCeilingIsTheBreadthShownOrChecked() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.ask), destination: .mode(.fullAccess)]
        let (service, _, runner, _, _) = try make(breadths)
        runner.existing.insert(destination)
        await service.start()
        let pending = try await service.create(
            ScheduledTask(
                name: "Card", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .pending, createdBy: creator, created: start))
        try await service.approve(pending.id, digest: pending.definition.digest, always: false, run: .shown(.ask))
        #expect(service.task(pending.id)?.approvedCeiling == .ask, "the card showed Ask; the widening since is not approved")
        let granted = try await service.create(
            ScheduledTask(
                name: "Grant", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .approved, createdBy: creator, created: start),
            run: .shown(.ask))
        #expect(granted.approvedCeiling == .ask, "the breadth the grant was checked against")
        service.shutdown()
    }

    /// The ceiling recorded at approval survives a relaunch (it is part of the saved task).
    @Test func theApprovedCeilingIsSaved() async throws {
        let breadths = Breadths()
        breadths.values = [creator: .mode(.autoEdit), destination: .mode(.ask)]
        let store = try ProjectionStore(location: .inMemory)
        let (service, _, _, _, _) = try make(breadths, store: store)
        await service.start()
        let created = try await service.create(
            ScheduledTask(
                name: "Digest", prompt: "p", rule: .interval(minutes: 30), directory: "/repo", destination: .thread(destination),
                approval: .approved, createdBy: creator, created: start))
        service.shutdown()
        #expect(try await store.schedules().first { $0.id == created.id }?.approvedCeiling == .autoEdit)
    }
}
