//
//  PreviewJobQueueTests.swift
//  modlr3dTests
//
//  The live previews' background scheduling: one job running, one waiting,
//  the newest waiter wins, and a result issued before a cancel, commit or
//  on-the-spot recompute is never shown. Pure values — no editor.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

/// `Thread.isMainThread`, from a synchronous frame.
private func isOnMainThread() -> Bool { Thread.isMainThread }

final class PreviewJobQueueTests: XCTestCase {
    func testTheFirstRequestStartsAtOnce() {
        var queue = PreviewJobQueue<Double>()
        XCTAssertTrue(queue.isIdle)
        let job = queue.submit(1.0)
        XCTAssertEqual(job?.request, 1.0)
        XCTAssertFalse(queue.isIdle)
        XCTAssertTrue(queue.isBehind)
    }

    func testOnlyTheNewestWaiterRunsNext() {
        var queue = PreviewJobQueue<Double>()
        let first = queue.submit(1.0)!
        // A fast drag: three sizes while the first is still building.
        XCTAssertNil(queue.submit(1.1))
        XCTAssertNil(queue.submit(1.2))
        XCTAssertNil(queue.submit(1.3))
        let (show, next) = queue.finish(first.id)
        XCTAssertTrue(show, "nothing newer has been shown: the drag sees progress")
        XCTAssertEqual(next?.request, 1.3, "1.1 and 1.2 were overtaken and never built")
        let (showLast, after) = queue.finish(next!.id)
        XCTAssertTrue(showLast)
        XCTAssertNil(after)
        XCTAssertTrue(queue.isIdle)
        XCTAssertFalse(queue.isBehind)
    }

    func testAtMostOneJobRuns() {
        var queue = PreviewJobQueue<Int>()
        let first = queue.submit(1)!
        XCTAssertNil(queue.submit(2))
        XCTAssertEqual(queue.running, first.id)
        let (_, next) = queue.finish(first.id)
        XCTAssertEqual(queue.running, next?.id)
        // A request while the second runs waits again.
        XCTAssertNil(queue.submit(3))
        XCTAssertEqual(queue.waiting?.request, 3)
    }

    func testDiscardDropsTheRunningResultAndTheWaiter() {
        var queue = PreviewJobQueue<Double>()
        let running = queue.submit(2.0)!
        XCTAssertNil(queue.submit(2.5))
        // Commit, cancel, or a typed value computed on the spot.
        queue.discardAll()
        XCTAssertNil(queue.waiting)
        let (show, next) = queue.finish(running.id)
        XCTAssertFalse(show, "a late result must not land after a cancel or commit")
        XCTAssertNil(next, "the waiter was dropped with it")
        XCTAssertTrue(queue.isIdle)
        XCTAssertFalse(queue.isBehind, "what was discarded is not owed to the screen")
    }

    func testARequestAfterADiscardStillShows() {
        var queue = PreviewJobQueue<Double>()
        let stale = queue.submit(1.0)!
        queue.discardAll()
        // The next drag starts while the stale job is still running.
        XCTAssertNil(queue.submit(3.0), "the stale job still occupies the kernel")
        let (showStale, next) = queue.finish(stale.id)
        XCTAssertFalse(showStale)
        XCTAssertEqual(next?.request, 3.0)
        XCTAssertTrue(queue.finish(next!.id).show)
    }

    func testAnOlderResultNeverReplacesANewerOne() {
        var queue = PreviewJobQueue<Int>()
        let first = queue.submit(1)!
        _ = queue.submit(2)
        let second = queue.finish(first.id).next!
        XCTAssertTrue(queue.finish(second.id).show)
        // A duplicate or out-of-order completion of the first job.
        XCTAssertFalse(queue.finish(first.id).show)
    }

    // MARK: The kernel gate

    /// A job started before a settle but not yet at the lock must not run
    /// its kernel call beside the commit that follows the settle.
    func testARevokedTicketNeverReachesTheKernel() {
        let stale = PreviewKernelGate.ticket()
        PreviewKernelGate.revokeAndDrain()
        var ran = false
        XCTAssertNil(PreviewKernelGate.run(stale) { ran = true })
        XCTAssertFalse(ran)
        let fresh = PreviewKernelGate.ticket()
        XCTAssertEqual(PreviewKernelGate.run(fresh) { 7 }, 7, "a job started after the settle runs")
        XCTAssertEqual(PreviewKernelGate.run(nil) { 8 }, 8, "the main actor's own calls always run")
    }

    /// `revoke()` never waits for the job holding the lock, yet an old ticket
    /// skips its body and a ticket taken after it runs.
    func testRevokeDoesNotBlockAndMakesAnOldTicketSkip() {
        let old = PreviewKernelGate.ticket()
        let held = expectation(description: "a job holds the gate")
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "the job finished")
        DispatchQueue.global().async {
            PreviewKernelGate.run {
                held.fulfill()
                release.wait()
            }
            finished.fulfill()
        }
        wait(for: [held], timeout: 5)
        let started = Date()
        PreviewKernelGate.revoke() // would hang here if it drained
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        release.signal()
        wait(for: [finished], timeout: 5)
        var ran = false
        XCTAssertNil(PreviewKernelGate.run(old) { ran = true })
        XCTAssertFalse(ran)
        XCTAssertEqual(PreviewKernelGate.run(PreviewKernelGate.ticket()) { 1 }, 1)
    }

    /// The face build honours the ticket: revoked, it builds nothing.
    func testARevokedFacePreviewBuildsNothing() throws {
        let source = try fixtureBody()
        let inputs = EditorViewModel.FacePreviewInputs(
            source: source, distance: -1.0, isOffsetFace: true,
            op: .offset(points: [SIMD3(2.15, 0.4, 4.1)], local: -1.0, flat: nil))
        let ticket = PreviewKernelGate.ticket()
        PreviewKernelGate.revokeAndDrain()
        let outcome = EditorViewModel.buildFacePreview(
            inputs, id: BodyID(), revision: 0, forCommit: false, ticket: ticket)
        XCTAssertThrowsError(try outcome.get())
    }

    // MARK: The background build itself

    private func fixtureBody() throws -> Body {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let handle = BRepHandle(try XCTUnwrap(
            OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        var body = Body(id: BodyID(), name: "Block", transform: .identity, primitive: nil,
                        euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(handle, buildingEuclid: false))
        return body
    }

    /// The Offset Face preview of the fixture's front wall, built off the
    /// main actor exactly as a drag frame does, matches the commit's call.
    func testOffsetFacePreviewBuildsOffTheMainActor() async throws {
        let source = try fixtureBody()
        let inputs = EditorViewModel.FacePreviewInputs(
            source: source, distance: -1.0, isOffsetFace: true,
            op: .offset(points: [SIMD3(2.15, 0.4, 4.1)], local: -1.0, flat: nil))
        let id = BodyID()
        let background = await Task.detached(priority: .userInitiated) {
            (isOnMainThread(),
             EditorViewModel.buildFacePreview(inputs, id: id, revision: 7, forCommit: false))
        }.value
        XCTAssertFalse(background.0)
        let preview = try background.1.get()
        XCTAssertEqual(preview.id, id)
        XCTAssertNil(preview.euclid, "a preview frame skips the Euclid copy")
        XCTAssertGreaterThan(preview.render.triangleCount, 0)
        let committed = try EditorViewModel.buildFacePreview(
            inputs, id: id, revision: 0, forCommit: true).get()
        XCTAssertNil(committed.euclid, "an OCCT commit leaves the Euclid mirror lazy")
        XCTAssertFalse(committed.euclidMesh().polygons.isEmpty, "euclidMesh() rebuilds on demand")
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(preview.brep)),
                       OCCTKernel.volume(try XCTUnwrap(committed.brep)), accuracy: 1e-6)
        // 4.3 × 2.2 × 1 mm off the 33.67 mm³ block, less the hole parts it opened.
        XCTAssertLessThan(OCCTKernel.volume(try XCTUnwrap(preview.brep)), 33.67 - 4)
    }

    /// A refused size comes back as the bar's reason, not a nil.
    func testARefusedBlendSaysWhy() async throws {
        let source = try fixtureBody()
        let inputs = EditorViewModel.BlendPreviewInputs(
            kind: .fillet, isFillet: true, value: 50, source: source,
            midpoints: [SIMD3(2.15, 2.2, 4.1)], specs: [], meshRefusal: "mesh")
        let built = await Task.detached(priority: .userInitiated) {
            EditorViewModel.buildBlend(inputs, revision: 0)
        }.value
        XCTAssertNil(built.body)
        XCTAssertNotNil(built.failure)
        XCTAssertNotEqual(built.failure, "mesh", "an analytic body blends in OCCT")
    }

    // MARK: ToolPreviewSession

    func testSessionTracksSubmittedRequestsAndDragSettle() {
        var session = ToolPreviewSession<Double>()
        XCTAssertFalse(session.isSettlingDrag)
        XCTAssertFalse(session.isComputingCommit)
        XCTAssertNil(session.latestRequestInput)

        session.noteSubmitted(2.5)
        XCTAssertEqual(session.latestRequestInput, 2.5)
        session.clearLatestRequest()
        XCTAssertNil(session.latestRequestInput)

        session.beginSettlingDrag()
        XCTAssertTrue(session.isSettlingDrag)
        session.endSettlingDrag()
        XCTAssertFalse(session.isSettlingDrag)
    }

    func testSessionDefersCommitUntilIdleAndConsumesState() {
        var session = ToolPreviewSession<Double>()
        session.beginSettlingDrag()
        session.deferCommitUntilIdle(3.0)
        XCTAssertTrue(session.isComputingCommit)
        XCTAssertEqual(session.pendingCommitInput, 3.0)
        XCTAssertNotNil(session.commitToken)

        let idle = session.consumeIdleState()
        XCTAssertEqual(idle.commitInput, 3.0)
        XCTAssertTrue(idle.shouldSettleDrag)
        XCTAssertNil(session.pendingCommitInput)
        XCTAssertFalse(session.isComputingCommit)
        XCTAssertNil(session.commitToken)
        XCTAssertTrue(session.isSettlingDrag)
    }

    func testSessionDetachedCommitIgnoresCancelledOrSupersededToken() {
        var session = ToolPreviewSession<Double>()
        session.noteSubmitted(4.0)
        session.beginSettlingDrag()

        let first = session.beginDetachedCommit()
        XCTAssertNil(session.latestRequestInput)
        XCTAssertFalse(session.isSettlingDrag)
        XCTAssertTrue(session.isComputingCommit)

        // Consuming idle state without a deferred commit leaves the detached commit intact.
        let idle = session.consumeIdleState()
        XCTAssertNil(idle.commitInput)
        XCTAssertTrue(session.isComputingCommit)

        // Abandoning cancels the active token so finishDetachedCommit returns false.
        session.abandonCommit()
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(session.isComputingCommit)
        XCTAssertFalse(session.finishDetachedCommit(first))

        // A newer commit supersedes any older token; finishing the active one succeeds.
        let second = session.beginDetachedCommit()
        XCTAssertFalse(session.finishDetachedCommit(first))
        XCTAssertTrue(session.finishDetachedCommit(second))
        XCTAssertFalse(session.isComputingCommit)
        XCTAssertNil(session.commitToken)
    }
}
