import Darwin
import Foundation
import Testing
import TestSupport
@testable import AppleKit

private final class AutomationWorkerMarker: NSObject {}

@Suite("bounded same-executable automation worker", .serialized)
struct AutomationWorkerTests {
    private let scratch = ScratchDirs("worker-prototype")

    private func probeURL() throws -> URL {
        let bundle = Bundle(for: AutomationWorkerMarker.self).bundleURL
        let candidate = bundle.deletingLastPathComponent().appendingPathComponent("AutomationWorkerProbe")
        #expect(FileManager.default.isExecutableFile(atPath: candidate.path))
        return candidate
    }

    private func digest(_ value: String) throws -> AppleAutomationJournal.TargetDigest {
        try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: value)
    }

    private func operationRequest(_ seed: String = "one") throws -> AppleAutomationJournal.OperationRequest {
        try AppleAutomationJournal.OperationRequest(
            operationType: .reactionSet,
            conversationDigest: digest("conversation-\(seed)"),
            messageDigest: digest("message-\(seed)"),
            partDigest: digest("part-\(seed)"),
            minimumEvidence: .init(targetHash: digest("evidence-\(seed)"), targetLength: 12)
        )
    }

    private func command(_ name: String) throws -> WorkerCommand { try WorkerCommand(name: name) }

    private func launch(root: URL, command name: String = "probe.empty", seed: String = "one", deadline: UInt64 = 2_000,
                        launcher: WorkerLauncher = WorkerLauncher()) throws -> WorkerLaunchOutcome {
        try launcher.launch(WorkerLaunchRequest.makeForTesting(
            command: command(name),
            journalRequest: operationRequest(seed),
            deadline: .millisecondsFromNow(deadline),
            stateRoot: root.path
        ))
    }

    private struct ProbeRun {
        let status: Int32?
        let timedOut: Bool
        let stdout: String
        let stderr: String

        var exitCode: Int32? {
            guard let status, status & 0x7f == 0 else { return nil }
            return (status >> 8) & 0xff
        }
    }

    private final class DescriptorSet {
        private var owned = Set<Int32>()

        func insert(_ fd: Int32) -> Int32 {
            if fd >= 0 { owned.insert(fd) }
            return fd
        }

        func close(_ fd: Int32) {
            if owned.remove(fd) != nil { Darwin.close(fd) }
        }

        func closeAll() {
            for fd in Array(owned) { close(fd) }
        }
    }

    private final class NullInputFailingIO: ScriptProcessIO, @unchecked Sendable {
        private let base = DarwinScriptProcessIO()
        private let lock = NSLock()
        private var liveDescriptors = Set<Int32>()
        private var created = 0

        var allocationCount: Int { lock.withLock { created } }
        var outstanding: Set<Int32> { lock.withLock { liveDescriptors } }

        func pipe() throws -> (read: Int32, write: Int32) {
            let pair = try base.pipe()
            return (record(pair.read), record(pair.write))
        }
        func nullInput() throws -> Int32 { throw DarwinScriptProcessIO.posixError(EIO) }
        func capture(in directory: URL) throws -> Int32 { try base.capture(in: directory) }
        func read(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { try base.read(fd, into: buffer) }
        func write(_ fd: Int32, from buffer: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, from: buffer) }
        func captureSize(_ fd: Int32) throws -> off_t { try base.captureSize(fd) }
        func captureSnapshot(_ fd: Int32, maximumBytes: Int?, configuredLimit: Int?) throws -> Data {
            try base.captureSnapshot(fd, maximumBytes: maximumBytes, configuredLimit: configuredLimit)
        }
        func close(_ fd: Int32) throws {
            try base.close(fd)
            #expect(lock.withLock { liveDescriptors.remove(fd) } != nil)
        }

        func closeOutstandingForTestCleanup() {
            for fd in outstanding { try? close(fd) }
        }

        private func record(_ fd: Int32) -> Int32 {
            lock.withLock {
                #expect(liveDescriptors.insert(fd).inserted)
                created += 1
            }
            return fd
        }
    }

    private func setNonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DarwinScriptProcessIO.posixError(errno)
        }
    }

    private func drain(_ fd: Int32, into data: inout Data, cap: Int = 64 * 1024) throws {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var reads = 0
        while reads < 32 {
            reads += 1
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, 0)
            guard ready > 0, p.revents & Int16(POLLIN) != 0 else { return }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= cap else {
                    throw NSError(domain: "AutomationWorkerProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "probe output exceeded cap"])
                }
                data.append(contentsOf: buffer.prefix(count))
            }
            else { return }
        }
    }

    private func runProbe(_ arguments: [String], timeout: Double = 5.0, executableURL: URL? = nil,
                          didSpawn: (pid_t) -> Void = { _ in }) throws -> ProbeRun {
        let executable = try executableURL ?? probeURL()
        let children = DarwinScriptProcessChildren()
        let io = DarwinScriptProcessIO()
        let descriptors = DescriptorSet()
        defer { descriptors.closeAll() }
        func capturePipe() throws -> (read: Int32, write: Int32) {
            let pair = try io.pipe()
            let read = descriptors.insert(pair.read)
            let write = descriptors.insert(pair.write)
            try setNonblocking(read)
            return (read, write)
        }
        let output = try capturePipe()
        let errorOutput = try capturePipe()
        let input = descriptors.insert(try io.nullInput())
        let invocation = ScriptInvocation(executablePath: executable.path, arguments: arguments)
        let pid = try children.spawn(invocation, input: input, output: output.write, error: errorOutput.write)
        descriptors.close(input)
        descriptors.close(output.write)
        descriptors.close(errorOutput.write)

        var ownsChild = true
        var status: Int32?
        func collectStatus() {
            // The only consuming wait. No signal may follow it, even if reaping is deferred.
            ownsChild = false
            let deadline = DispatchTime.now() + 1.0
            repeat {
                var raw: Int32 = 0
                let waited = waitpid(pid, &raw, WNOHANG)
                if waited == pid { status = raw; return }
                if waited == -1 && errno == ECHILD { return }
                usleep(10_000)
            } while DispatchTime.now() < deadline
            ScriptEventualReaper.shared.accept(ScriptPendingReap(pid: pid, reaper: children.reaper))
        }
        func terminateAndCollect() {
            do {
                // WNOWAIT keeps the leader's identity reserved during group cleanup.
                _ = try children.observe(pid)
                try? children.signal(group: pid, signal: SIGTERM)
                let deadline = DispatchTime.now() + 1.0
                while try children.observe(pid) == nil, DispatchTime.now() < deadline {
                    usleep(10_000)
                }
                try? children.signal(group: pid, signal: SIGKILL)
            } catch {
                // An unavailable child no longer authorizes group signals.
            }
            collectStatus()
        }
        defer { if ownsChild { terminateAndCollect() } }
        didSpawn(pid)
        let deadline = DispatchTime.now() + timeout
        var stdout = Data()
        var stderr = Data()
        var timedOut = false
        while true {
            try drain(output.read, into: &stdout)
            try drain(errorOutput.read, into: &stderr)
            if try children.observe(pid) != nil {
                collectStatus()
                break
            }
            if DispatchTime.now() >= deadline {
                timedOut = true
                terminateAndCollect()
                break
            }
            usleep(10_000)
        }
        try drain(output.read, into: &stdout)
        try drain(errorOutput.read, into: &stderr)
        return ProbeRun(status: status, timedOut: timedOut,
                        stdout: String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                        stderr: String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func launchThroughProbeParent(root: URL, command name: String = "probe.empty", seed: String = "one",
                                          deadline: UInt64 = 2_000, mode: String = "normal") throws -> String {
        let result = try runProbe(["--parent-run", mode, root.path, name, seed, String(deadline)])
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        return result.stdout
    }

    private func launchObservedThroughProbe(root: URL, command name: String, seed: String = "observed") throws -> String {
        let result = try runProbe(["--observed-run", root.path, name, seed])
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        return result.stdout
    }

    private func directProtocolOutcome(_ mode: String, scratchRoot: URL? = nil) throws -> String {
        var arguments = ["--direct-protocol", mode]
        if let scratchRoot { arguments.append(scratchRoot.path) }
        let result = try runProbe(arguments)
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        return result.stdout
    }

    @Test(arguments: [false, true])
    func adoptedCallerCompletesObservedExchange(forceExpiry: Bool) throws {
        let root = try scratch.directory().appendingPathComponent("journal", isDirectory: true)
        let probe = try probeURL()
        // Arm the adopted process's own expiry before it can run or wait for the supervisor.
        let adopt = """
        import os, signal, sys, time
        pid_out, gate = map(int, sys.argv[1:3])
        child = os.fork()
        if child:
            os.write(pid_out, str(child).encode())
            os._exit(0)
        os.close(pid_out)
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
        signal.setitimer(signal.ITIMER_REAL, float(sys.argv[3]))
        if os.read(gate, 1) != b"G":
            os._exit(74)
        os.close(gate)
        if os.getppid() != 1:
            os._exit(75)
        os.execv(sys.argv[4], sys.argv[4:])
        """
        // Keep stdout on the probe runner's bounded pipe. Observe the exact held PID before
        // releasing its gate. The kernel exit event covers the adopted process, even on expiry.
        let supervise = """
        import os, select, signal, subprocess, sys
        from contextlib import closing
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
        signal.alarm(8)
        pid_in, pid_out = os.pipe()
        gate_in, gate_out = os.pipe()
        with subprocess.Popen([sys.executable, "-c", sys.argv[1], str(pid_out),
                               str(gate_in), *sys.argv[2:]], pass_fds=(pid_out, gate_in)) as middle:
            os.close(pid_out)
            os.close(gate_in)
            if middle.wait(timeout=2) != 0:
                sys.exit(76)
            child = int(os.read(pid_in, 24))
            os.close(pid_in)
            with closing(select.kqueue()) as queue:
                watch = select.kevent(child, filter=select.KQ_FILTER_PROC,
                                      flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                      fflags=select.KQ_NOTE_EXIT)
                queue.control([watch], 0, 0)
                os.write(gate_out, b"G")
                os.close(gate_out)
                events = queue.control([], 1, 6)
                if len(events) != 1 or events[0].ident != child or not events[0].fflags & select.KQ_NOTE_EXIT:
                    sys.exit(77)
        """
        let command = forceExpiry ? "probe.verify-sleep" : "probe.empty"
        let result = try runProbe(["-c", supervise, adopt, forceExpiry ? "1" : "4", probe.path,
                                   "--observed-run", root.path, command, "adopted"],
                                  timeout: 10, executableURL: URL(fileURLWithPath: "/usr/bin/python3"))
        #expect(!result.timedOut)
        // The supervisor exits successfully only after observing the adopted process's exit.
        #expect(result.exitCode == 0)
        if forceExpiry {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("verify-entered").path))
            #expect(result.stdout.isEmpty)
            try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
                let state = try lease.loadSnapshot()
                #expect(state.pending?.phase == .uncertainAfterHandoff)
                #expect(state.receipts.isEmpty)
            }
        } else {
            #expect(result.stdout.hasPrefix("observedState("))
            #expect(result.stdout.hasSuffix("|pending=none|receipts=observedState"))
        }
    }

    @Test func onlyWorkerFrameIORequiresItsLaunchingParent() throws {
        let deadline = WorkerDeadline.millisecondsFromNow(5_000)
        try WorkerFrameIO.checkExchange(deadline: deadline, endpoint: .caller, parentPID: 1)
        try WorkerFrameIO.checkExchange(deadline: deadline, endpoint: .worker, parentPID: getpid())
        #expect(throws: WorkerProtocolError.parentIdentityMismatch) {
            try WorkerFrameIO.checkExchange(deadline: deadline, endpoint: .worker, parentPID: 1)
        }
        for endpoint in [WorkerFrameIO.Endpoint.caller, .worker] {
            #expect(throws: WorkerProtocolError.cancelled) {
                try WorkerFrameIO.checkExchange(deadline: deadline, endpoint: endpoint,
                                                parentPID: 1, isCancelled: { true })
            }
            #expect(throws: WorkerProtocolError.deadlineExpired) {
                try WorkerFrameIO.checkExchange(deadline: .millisecondsFromNow(0), endpoint: endpoint, parentPID: 1)
            }
        }
    }

    @Test("worker frame reader rejects malformed partial oversize and trailing frames")
    func frameReaderRejectsBadFrames() throws {
        let io = DarwinScriptProcessIO()
        let partial = try io.pipe()
        try Data([0, 0, 0, 8, 1, 2]).withUnsafeBytes { _ = try io.write(partial.write, from: $0) }
        try io.close(partial.write)
        do {
            _ = try WorkerFrameIO.readOneFrameThenEOF(from: partial.read, cap: 16, io: io, deadline: .millisecondsFromNow(500))
            Issue.record("partial frame should fail")
        } catch WorkerProtocolError.truncatedFrame {}
        try? io.close(partial.read)

        let oversize = try io.pipe()
        try Data([0, 0, 0, 17]).withUnsafeBytes { _ = try io.write(oversize.write, from: $0) }
        try io.close(oversize.write)
        do {
            _ = try WorkerFrameIO.readOneFrameThenEOF(from: oversize.read, cap: 16, io: io, deadline: .millisecondsFromNow(500))
            Issue.record("oversize frame should fail")
        } catch WorkerProtocolError.frameTooLarge {}
        try? io.close(oversize.read)

        let trailing = try io.pipe()
        try Data([0, 0, 0, 1, 7, 9]).withUnsafeBytes { _ = try io.write(trailing.write, from: $0) }
        try io.close(trailing.write)
        do {
            _ = try WorkerFrameIO.readOneFrameThenEOF(from: trailing.read, cap: 16, io: io, deadline: .millisecondsFromNow(500))
            Issue.record("trailing bytes after one frame should fail")
        } catch WorkerProtocolError.malformedFrame {}
        try? io.close(trailing.read)
    }

    @Test("worker response decoding sanitizes optional detail and accepts legacy frames")
    func workerResponseDecodingSanitizesOptionalDetail() throws {
        let operationID = UUID()
        let nonce = UUID()
        func json(_ detail: String?) -> Data {
            var object: [String: Any] = [
                "schemaVersion": 1,
                "operationID": operationID.uuidString,
                "nonce": nonce.uuidString,
                "category": "refused"
            ]
            if let detail { object["detail"] = detail }
            return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        let legacy = try JSONDecoder().decode(WorkerResponse.self, from: json(nil))
        #expect(legacy.detail == nil)
        #expect(legacy.failureReason == "refused")

        let valid = try JSONDecoder().decode(WorkerResponse.self, from: json("target-drift"))
        #expect(valid.detail == "target-drift")
        #expect(valid.failureReason == "target-drift")

        for diagnosticDetail in [
            "target-drift-initial-route",
            "reply-attachment-ownership-after-paste-main-target-missing",
            "reply-attachment-ownership-after-paste-child-transcript-drift",
            "reply-attachment-ownership-after-paste-body-main-link-missing",
            "reply-attachment-ownership-before-return-body-main-link-missing",
            "reply-attachment-ownership-before-return-main-target-action-missing",
            "reply-attachment-ownership-after-return-other",
            "target-drift-picker-readiness",
            "target-drift-pre-press",
            "target-drift-picker-readiness-window-mismatch",
            "target-drift-pre-press-picker-mismatch",
            "target-drift-pre-press-button-mismatch",
            "target-drift-pre-press-selected-state-changed",
            "target-drift-picker-readiness-relationship-count-changed",
            "exact-existing-verify-discovery-drift",
            "exact-existing-verify-discovery-drift-window-mismatch",
            "exact-existing-verify-validation-drift-button-mismatch",
            "exact-existing-verify-desired-state-mismatch",
            "custom-chooser-verify-discovery-drift",
            "custom-chooser-verify-validation-drift-button-mismatch",
            "custom-chooser-verify-desired-state-mismatch",
            "custom-chooser-post-selection-unselected",
            "ax-failure-preflight",
            "ax-failure-open",
            "ax-failure-initial-route",
            "ax-failure-menu-open",
            "ax-failure-picker-readiness",
            "ax-failure-pre-press",
            "ax-failure-press",
            "ax-failure-post-press",
            "ax-failure-cleanup",
            "ax-failure-verification",
            "ax-failure-custom-chooser-picker-read",
            "ax-failure-custom-chooser-existing-button",
            "ax-failure-custom-chooser-route-validation",
            "ax-failure-custom-chooser-launch-discovery",
            "ax-failure-custom-chooser-query",
            "ax-failure-custom-chooser-preexisting-check",
            "ax-failure-custom-chooser-launch-revalidation",
            "ax-failure-custom-chooser-launch-press",
            "ax-failure-custom-chooser-detached-discovery",
            "ax-failure-custom-chooser-popover",
            "ax-failure-custom-chooser-search-discovery",
            "ax-failure-custom-chooser-search-precondition",
            "ax-failure-custom-chooser-search-write",
            "ax-failure-custom-chooser-search-readback",
            "ax-failure-custom-chooser-candidate-wait",
            "ax-failure-custom-chooser-candidate-read",
            "ax-failure-custom-chooser-candidate-revalidation",
            "ax-failure-custom-chooser-candidate-press",
            "ax-failure-custom-chooser-post-selection",
            "target-drift-post-open-safety",
            "target-drift-route-revalidation",
            "target-drift-reply-open",
            "target-drift-composer-readiness",
            "ax-failure-post-open-safety",
            "ax-failure-route-revalidation",
            "ax-failure-reply-open",
            "ax-failure-composer-readiness",
            "reaction-unavailable-custom-chooser-picker-read",
            "reaction-unavailable-custom-chooser-existing-button",
            "reaction-unavailable-custom-chooser-route-validation",
            "reaction-unavailable-custom-chooser-launch-discovery",
            "reaction-unavailable-custom-chooser-query",
            "reaction-unavailable-custom-chooser-preexisting-check",
            "reaction-unavailable-custom-chooser-launch-revalidation",
            "reaction-unavailable-custom-chooser-launch-press",
            "reaction-unavailable-custom-chooser-detached-discovery",
            "reaction-unavailable-custom-chooser-popover",
            "reaction-unavailable-custom-chooser-search-discovery",
            "reaction-unavailable-custom-chooser-search-precondition",
            "reaction-unavailable-custom-chooser-search-write",
            "reaction-unavailable-custom-chooser-search-readback",
            "reaction-unavailable-custom-chooser-candidate-wait",
            "reaction-unavailable-custom-chooser-candidate-read",
            "reaction-unavailable-custom-chooser-candidate-revalidation",
            "reaction-unavailable-custom-chooser-candidate-press",
            "reaction-unavailable-custom-chooser-post-selection",
            "post-press-window-drift",
            "post-press-picker-identity-drift",
            "post-press-button-identity-drift",
            "post-press-selected-unknown",
            "post-press-selection-timeout",
            "picker-cancel-picker-unavailable",
            "picker-cancel-identity-drift",
            "picker-cancel-unavailable",
            "picker-dismissal-window-drift",
            "picker-dismissal-picker-identity-drift",
            "picker-dismissal-timeout",
            "post-press-verify-open-drift",
            "post-press-verify-route-drift",
            "post-press-verify-action-missing",
            "post-press-verify-picker-state-drift",
            "exact-existing-verify-discovery-drift-picker-still-present",
            "exact-existing-verify-discovery-drift-missing-transcript",
            "exact-existing-verify-discovery-drift-missing-retained-message",
            "exact-existing-verify-discovery-drift-replaced-transcript",
            "exact-existing-verify-discovery-drift-retained-message-action-missing",
            "custom-chooser-verify-discovery-drift-picker-still-present",
            "custom-chooser-verify-discovery-drift-missing-transcript",
            "custom-chooser-verify-discovery-drift-missing-retained-message",
            "custom-chooser-verify-discovery-drift-replaced-transcript",
            "custom-chooser-verify-discovery-drift-retained-message-action-missing"
        ] {
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: nonce,
                                          category: .refused, detail: diagnosticDetail)
            #expect(response.detail == diagnosticDetail)
            #expect(response.failureReason == diagnosticDetail)
        }

        for ackDetail in ["reaction-set-changed-verified", "reaction-set-unchanged-verified",
                          "reaction-remove-changed-verified", "reaction-remove-unchanged-verified",
                          "no-send-empty-owned-composer-closed-verified"] {
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: nonce,
                                          category: .ack, detail: ackDetail)
            #expect(response.detail == ackDetail)
            #expect(response.failureReason == ackDetail)
        }

        for privateLookingDetail in ["unsafe detail", "555-0100", "Alice", "token_ABC123",
                                     "reply-attachment-ownership-after-paste-main-target-missing-extra",
                                     "reply-attachment-ownership-after-paste-child-transcript-drift-extra",
                                     "reply-attachment-ownership-after-paste-body-main-link-missing-Alice",
                                     "reply-attachment-ownership-private-main-target-missing",
                                     "reply-attachment-ownership-after-paste-Alice",
                                     "reaction-set-unknown-verified", "reaction-remove-changed",
                                     "target-drift-verify_route", "target-drift-private-stage",
                                     "target-drift-post-open-safety-private",
                                     "target-drift-pre-press-private", "target-drift-pre-press-window_mismatch",
                                     "target-drift-pre-press-window-mismatch-extra",
                                     "target-drift-pre-press-missing-transcript",
                                     "exact-existing-verify-discovery-drift-private",
                                     "custom-chooser-verify-discovery-drift-missing-transcript-extra",
                                     "custom-chooser-verify-validation-drift-window-mismatch-extra",
                                     "custom-chooser-verify-private-stage",
                                     "other-path-verify-discovery-drift",
                                     "custom-chooser-post-selection-unselected-private",
                                     "deadline-expired-private_stage",
                                     "ax-failure-verify_route-extra", "post-press",
                                     "post-press-window-drift-extra", "post-press-verify-action", "picker-cancel",
                                     "picker-cancel-identity-drift-extra", "pre-press-window-drift",
                                     "ax-failure-private", "ax-failure-press-private",
                                     "ax-failure-post-open-safety-private",
                                     "ax-failure-custom-chooser-private",
                                     "ax-failure-custom-chooser-query-private",
                                     "ax-failure-custom-chooser-query-555-0100",
                                     "reaction-unavailable-custom-chooser-private",
                                     "reaction-unavailable-custom-chooser-query-private",
                                     "reaction-unavailable-custom-chooser-query-555-0100",
                                     "ax-failure-press:", "ax-failure-press-555-0100"] {
            let unsafe = try JSONDecoder().decode(WorkerResponse.self, from: json(privateLookingDetail))
            #expect(unsafe.detail == nil)
            #expect(unsafe.failureReason == "refused")
        }

        let encodedUnsafe = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: nonce,
                                           category: .refused, detail: "unsafe detail")
        #expect(encodedUnsafe.detail == nil)
        #expect(!String(decoding: try JSONEncoder().encode(encodedUnsafe), as: UTF8.self).contains("unsafe detail"))
    }

    @Test("response reader waits for EOF so ACK then hang times out")
    func ackThenHangTimesOutBeforeAcceptingFrame() throws {
        let io = DarwinScriptProcessIO()
        let pair = try io.pipe()
        defer { try? io.close(pair.read); try? io.close(pair.write) }
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack)
        try WorkerFrameIO.writeFrame(try JSONEncoder().encode(response), to: pair.write, cap: WorkerFrameIO.responseCap, io: io, deadline: .millisecondsFromNow(500))
        do {
            _ = try WorkerFrameIO.readOneFrameThenEOF(from: pair.read, cap: WorkerFrameIO.responseCap, io: io, deadline: .millisecondsFromNow(100))
            Issue.record("ACK without EOF should not be accepted")
        } catch WorkerProtocolError.deadlineExpired {}
    }

    @Test func overriddenFoundationHomePreservesAccountJournal() throws {
        let temporaryHome = try scratch.directory()
        let probe = try probeURL().deletingLastPathComponent().appendingPathComponent("MessagesReplyComposerProbe")
        let command = ["CFFIXED_USER_HOME=" + temporaryHome.path, probe.path, "--check-account-journal"]
        let env = URL(fileURLWithPath: "/usr/bin/env")
        let result = try runProbe(command + [temporaryHome.path], executableURL: env)
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        let mismatch = try runProbe(command + [temporaryHome.appendingPathComponent("other").path], executableURL: env)
        #expect(!mismatch.timedOut)
        #expect(mismatch.exitCode == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporaryHome.path).isEmpty)
    }

    @Test func outputLimitReapsProbeBeforeReturning() throws {
        var child: pid_t = 0
        do {
            _ = try runProbe([], executableURL: URL(fileURLWithPath: "/usr/bin/yes")) { child = $0 }
            Issue.record("expected output limit error")
        } catch {
            #expect((error as NSError).domain == "AutomationWorkerProbe")
            #expect((error as NSError).code == 1)
        }
        try #require(child > 1)
        var status: Int32 = 0
        let waited = waitpid(child, &status, WNOHANG)
        let waitError = errno
        // Clean up even when running against an older, failing harness.
        if waited == 0 {
            _ = kill(child, SIGKILL)
            while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        }
        #expect(waited == -1 && waitError == ECHILD)
    }

    @Test func envProbeReapsItsDirectChildOnTimeout() throws {
        let result = try runProbe(["/bin/sleep", "10"], timeout: 0.2,
                                  executableURL: URL(fileURLWithPath: "/usr/bin/env"))
        #expect(result.timedOut)
        let status = try #require(result.status)
        #expect([SIGTERM, SIGKILL].contains(status & 0x7f))
    }

    @Test("same executable parent mode can launch one hidden-fd worker and receive an ACK")
    func sameExecutableParentLaunchesWorker() throws {
        let result = try runProbe(["--parent", "empty", try scratch.directory().path])
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
    }

    @Test("worker sentinel refuses standalone malformed invocation")
    func workerSentinelRejectsMalformedStandaloneInvocation() throws {
        let result = try runProbe(["__apple_cli_internal_worker_v1", "--request-fd", "3", "--response-fd", "3"])
        #expect(!result.timedOut)
        #expect(result.exitCode != 0)
    }

    @Test("action launch generates operation ID and nonce internally and keeps pending uncertain after ACK")
    func actionLaunchGeneratesOperationAndPersistsUncertainty() throws {
        let root = try scratch.directory().appendingPathComponent("journal-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root)
        #expect(outcome == "childReturned(ack)")
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
            #expect(snapshot.receipts.isEmpty)
        }
    }

    @Test("action capable child crash after possible handoff preserves uncertain pending state")
    func actionCapableCrashAfterPossibleHandoffPreservesUncertainty() throws {
        let root = try scratch.directory().appendingPathComponent("crash-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root, command: "probe.crash", seed: "crash")
        #expect(outcome.hasPrefix("childRefusedOrFailed"))
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
            #expect(snapshot.receipts.isEmpty)
        }
    }

    @Test("timeout after possible handoff is bounded and leaves pending uncertain")
    func actionTimeoutPreservesUncertainty() throws {
        let root = try scratch.directory().appendingPathComponent("timeout-\(UUID().uuidString)", isDirectory: true)
        let start = Date()
        let outcome = try launchThroughProbeParent(root: root, command: "probe.sleep", seed: "timeout", deadline: 100)
        #expect(outcome == "timedOut")
        #expect(Date().timeIntervalSince(start) < 2.0)
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
            #expect(snapshot.receipts.isEmpty)
        }
    }

    @Test("existing pending blocks repeated action attempt before request delivery")
    func existingPendingBlocksBeforeDelivery() throws {
        let root = try scratch.directory().appendingPathComponent("pending-\(UUID().uuidString)", isDirectory: true)
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            _ = try lease.begin(operationRequest("existing"))
        }
        let outcome = try launch(root: root, seed: "new")
        guard case .requestNotSent = outcome else {
            Issue.record("expected no request delivery, got \(outcome)")
            return
        }
    }

    @Test("ACK validation rereads all pending digests and rejects mismatch")
    func ackValidationRejectsDigestMismatch() throws {
        let root = try scratch.directory().appendingPathComponent("digest-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root, mode: "mutate")
        #expect(outcome == "protocolViolation(journal-binding)")
    }

    @Test(arguments: ["nonce", "journal"])
    func completedTraceCannotBypassBinding(_ binding: String) throws {
        let root = try scratch.directory().appendingPathComponent("trace-binding", isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root,
            command: binding == "journal" ? "probe.edit-trace-ack" : "probe.edit-trace-wrong-nonce",
            mode: binding == "journal" ? "mutate" : "normal")
        #expect(outcome == "protocolViolation(\(binding == "journal" ? "journal" : "response")-binding)")
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
            #expect(snapshot.receipts.isEmpty)
        }
    }

    @Test(arguments: ["operationID", "nonce"])
    func workerRejectsSuffixAfterUUID(_ field: String) throws {
        #expect(try directProtocolOutcome("suffix-" + field) == "exit(70)|response=none")
        let root = try scratch.directory().appendingPathComponent("uuid-" + field, isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root, command: "probe.suffix-" + field)
        #expect(outcome == "protocolViolation(malformed-frame)")
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
            #expect(snapshot.receipts.isEmpty)
        }
    }

    @Test("worker main rejects request trailing bytes and stale parent identity")
    func workerMainRejectsMalformedOrStaleParentRequest() throws {
        #expect(try directProtocolOutcome("trailing") == "exit(70)|response=none")
        #expect(try directProtocolOutcome("stale-parent") == "exit(70)|response=none")
    }

    @Test("worker main refuses a forged executable identity in the request frame")
    func workerMainRejectsForgedExecutableIdentity() throws {
        #expect(try directProtocolOutcome("different-executable") == "exit(70)|response=none")
    }

    @Test("worker main refuses an actual child launched from a different helper executable")
    func workerMainRejectsTrueForeignExecutableIdentityBeforeOperation() throws {
        #expect(try directProtocolOutcome("foreign-executable", scratchRoot: try scratch.directory()) == "exit(70)|response=none")
    }

    @Test("worker main rejects invalid decoded command before operation lookup")
    func workerMainRejectsInvalidDecodedCommandBeforeOperation() throws {
        #expect(try directProtocolOutcome("invalid-command") == "exit(70)|response=none")
    }

    @Test("named FIFO is refused as worker channel")
    func namedFIFOIsNotAcceptedAsAnonymousChannel() throws {
        let path = try scratch.directory().appendingPathComponent("named-fifo-\(UUID().uuidString)").path
        #expect(mkfifo(path, 0o600) == 0)
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        defer { if fd >= 0 { close(fd) } }
        #expect(fd >= 0)
        do {
            try WorkerFrameIO.validateAnonymousPipe(fd)
            Issue.record("named FIFO should not be accepted as anonymous worker pipe")
        } catch WorkerProtocolError.invalidDescriptor {}
    }

    @Test("worker watchdog exits a hung operation when its parent dies")
    func watchdogTerminatesWorkerAfterParentDeath() throws {
        let result = try runProbe(["--orphan-parent", try scratch.directory().path], timeout: 8)
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
    }

    @Test("unreaped child cleanup transfers a deferred reap obligation")
    func cleanupTransfersUnreapedChildToDeferredReaper() throws {
        let root = try scratch.directory().appendingPathComponent("deferred-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchThroughProbeParent(root: root, command: "probe.term-deaf", seed: "deferred", deadline: 100, mode: "deferred")
        #expect(outcome == "timedOut|deferred=1")
    }

    @Test("setup failure before child spawn closes descriptors and records no-delivery")
    func setupFailureBeforeSpawnClosesDescriptorsAndClearsPreparedOperation() throws {
        let io = NullInputFailingIO()
        defer { io.closeOutstandingForTestCleanup() }
        let root = try scratch.directory().appendingPathComponent("setup-fd-\(UUID().uuidString)", isDirectory: true)
        let outcome = try WorkerLauncher(testIO: io).launch(WorkerLaunchRequest.makeForTesting(
            command: command("probe.empty"),
            journalRequest: operationRequest("setup-fd"),
            deadline: .millisecondsFromNow(500),
            stateRoot: root.path
        ))
        guard case .spawnOrSetupFailedBeforeRequest = outcome else {
            Issue.record("expected spawnOrSetupFailedBeforeRequest, got \(outcome)")
            return
        }
        #expect(io.allocationCount == 4)
        #expect(io.outstanding.isEmpty)
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(1_000)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending == nil)
            #expect(snapshot.receipts.count == 1)
            #expect(snapshot.receipts.first?.disposition == .noDelivery)
        }
    }

    @Test("a separate attachment observation is bound to the original operation")
    func attachmentObservationConfirmsAfterHandoff() throws {
        let root = try scratch.directory().appendingPathComponent("attachment-confirm", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.attachment-observation")
        #expect(outcome.contains(",confirmed-download)|pending=none|receipts=observedState"))
    }

    @Test("cancelling the second worker preserves the first handoff and releases the lock")
    func cancelAttachmentObservationRetainsPending() throws {
        let root = try scratch.directory().appendingPathComponent("attachment-cancel", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.cancel-attachment-observation")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("cancel-now").path))
        #expect(outcome.contains("|pending=uncertainAfterHandoff|receipts=none"))
        try AppleAutomationJournal.withLockedJournal(root: root.path, deadline: .millisecondsFromNow(500)) { lease in
            let snapshot = try lease.loadSnapshot()
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff)
        }
    }

    @Test("observed action clears pending only after ACK and verifier success")
    func observedActionClearsPendingAfterAckAndVerifierSuccess() throws {
        let root = try scratch.directory().appendingPathComponent("observed-ok-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.empty", seed: "ok")
        #expect(outcome.hasPrefix("observedState("))
        #expect(outcome.contains(",verified-ok)|pending=none|receipts=observedState"))
    }

    @Test("creation result digest survives the worker pipe before the observed receipt")
    func creationResultDigestReachesParent() throws {
        let root = try scratch.directory().appendingPathComponent("creation-result", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.creation-result", seed: "creation")
        #expect(outcome.hasPrefix("observedState("))
        #expect(outcome.contains(",verified-creation-identity)|pending=none|receipts=observedState"))
    }

    @Test("observed no-op is blocked by pending and writes no receipt")
    func observedNoOpIsBlockedByPendingAndWritesNoReceipt() throws {
        let pendingRoot = try scratch.directory().appendingPathComponent("observed-noop-pending-\(UUID().uuidString)", isDirectory: true)
        try AppleAutomationJournal.withLockedJournal(root: pendingRoot.path, deadline: .millisecondsFromNow(1_000)) { lease in
            _ = try lease.begin(operationRequest("existing"))
        }
        let blocked = try launchObservedThroughProbe(root: pendingRoot, command: "probe.noop", seed: "blocked")
        #expect(blocked.contains("requestNotSent(pending-operation-exists:"))
        #expect(blocked.contains("|pending=preparedBeforeHandoff|receipts=none"))

        let root = try scratch.directory().appendingPathComponent("observed-noop-\(UUID().uuidString)", isDirectory: true)
        let noop = try launchObservedThroughProbe(root: root, command: "probe.noop", seed: "noop")
        #expect(noop == "alreadyInDesiredState(already-desired)|pending=none|receipts=none")
    }

    @Test(arguments: ["probe.resolve-lock-drift", "probe.noop-lock-drift"])
    func observedActionRefusesStaleLockBeforeReportingNoOp(command: String) throws {
        let root = try scratch.directory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let result = try launchObservedThroughProbe(root: root, command: command, seed: "stale-lock")
        #expect(result == "requestNotSent(unsafe-state-file)|pending=none|receipts=none")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("preflight-entered").path))
    }

    @Test("observed action retains uncertainty when worker or verifier cannot prove success")
    func observedActionRetainsUncertaintyWithoutVerifiedSuccess() throws {
        for (command, prefix) in [
            ("probe.refuse", "childRefusedOrFailed(probe-refused)"),
            ("probe.refuse-unsafe-detail", "childRefusedOrFailed(refused)"),
            ("probe.edit-trace-fail", "childRefusedOrFailed(edit-unverified; edit-completion=1|n|0|i70r40)"),
            ("probe.verify-false", "verificationFailed"),
            ("probe.verify-throw", "childRefusedOrFailed(unsupported-command)"),
            ("probe.verify-sleep", "timedOut"),
            ("probe.verify-parent-mismatch", "childRefusedOrFailed(parent-identity-mismatch)")
        ] {
            let root = try scratch.directory().appendingPathComponent("observed-\(command)-\(UUID().uuidString)", isDirectory: true)
            let outcome = try launchObservedThroughProbe(root: root, command: command, seed: command)
            #expect(outcome.hasPrefix(prefix))
            #expect(outcome.contains("|pending=uncertainAfterHandoff|receipts=none"))
            if command == "probe.verify-sleep" {
                #expect(outcome.contains("|verify=entered"))
            }
        }
    }

    @Test("observed action holds the journal lock through preflight and verification")
    func observedActionHoldsLockThroughPreflightAndVerification() throws {
        for command in ["probe.preflight-lock", "probe.verify-lock"] {
            let root = try scratch.directory().appendingPathComponent("observed-lock-\(command)-\(UUID().uuidString)", isDirectory: true)
            let outcome = try launchObservedThroughProbe(root: root, command: command, seed: command)
            #expect(outcome.contains("observedState("))
            #expect(outcome.contains("|pending=none|receipts=observedState"))
        }
    }

    @Test("observed action honors cancellation before clearing state")
    func observedActionHonorsCancellationBeforeClearingState() throws {
        for (command, expectedPending) in [
            ("probe.cancel-immediate", "none"),
            ("probe.resolve-cancel", "none"),
            ("probe.preflight-cancel", "none"),
            ("probe.cancel-after-preflight", "none"),
            ("probe.cancel-after-worker", "uncertainAfterHandoff"),
            ("probe.verify-cancel", "uncertainAfterHandoff"),
            ("probe.cancel-after-verify", "uncertainAfterHandoff")
        ] {
            let root = try scratch.directory().appendingPathComponent("observed-cancel-\(command)-\(UUID().uuidString)", isDirectory: true)
            let outcome = try launchObservedThroughProbe(root: root, command: command, seed: command)
            #expect(outcome.hasPrefix("cancelled"))
            #expect(outcome.contains("|pending=\(expectedPending)|receipts=none"))
        }
    }

    @Test("observed action cancels a hanging worker before deadline and releases lock")
    func observedActionCancelsHangingWorkerBeforeDeadlineAndReleasesLock() throws {
        let root = try scratch.directory().appendingPathComponent("observed-cancel-hanging-\(UUID().uuidString)", isDirectory: true)
        let start = Date()
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.cancel-hanging-worker", seed: "hang")
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2.0)
        #expect(outcome == "cancelled|pending=uncertainAfterHandoff|receipts=none|deferred=0")
    }

    @Test("observed action revalidates pending binding after verifier")
    func observedActionRevalidatesPendingBindingAfterVerifier() throws {
        let root = try scratch.directory().appendingPathComponent("observed-postverify-mismatch-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.verify-mutate-journal", seed: "mismatch")
        #expect(outcome.hasPrefix("protocolViolation(journal-binding)"))
        #expect(outcome.contains("|pending=uncertainAfterHandoff|receipts=none"))
    }

    @Test("reply inspect shares replySend journal binding but hashes its phase evidence")
    func replyInspectBindingKeepsPendingWhenPhaseEvidenceChanges() throws {
        let root = try scratch.directory().appendingPathComponent("observed-replyinspect-evidence-\(UUID().uuidString)", isDirectory: true)
        let outcome = try launchObservedThroughProbe(root: root, command: "probe.reply-inspect-mutate-evidence", seed: "replyinspect")
        #expect(outcome.hasPrefix("protocolViolation(journal-binding)"))
        #expect(outcome.contains("|pending=uncertainAfterHandoff|receipts=none"))
    }

}
