// ExpressGraphicsKernelRequestInterpreter.swift
// Requests the IRIX kernel's GR2 driver sends through the command FIFO once
// it has downloaded and started the system's own microcode (not the boot
// PROM's text console microcode). That microcode is not executed here; the
// requests the kernel waits on are answered directly.
// Request numbers, word counts and the finish flag each one raises:
// techomancer/gr2 HQ2.h ("Finish-flag handshake", "Kernel tokens") and
// techomancer/iris iris-gr2 (both BSD-3-Clause). Facts only, no code copied.
// Observed with IRIX 5.3 on this model: after the unstall write one argument
// at FIFO word 479, then word 496 with a context identifier and two more
// arguments. Not validated on Indigo hardware. The model keeps no rendering
// context state, so a context switch has nothing to save or restore.

struct ExpressGraphicsKernelRequestInterpreter {
    enum Request: UInt32, Codable {
        /// A code for the board and monitor, sent when a context is new.
        /// Nothing is waited for afterwards.
        case newContextBoardCode = 0x001
        /// Context identifier, then the context's state and its mode.
        case switchRenderingContext = 0x1f0
        /// One argument, 0 or 1 by board and mode; meaning not documented.
        case contextSetupAfterSwitch = 0x1e0
        case alternateContextSetupAfterSwitch = 0x1e6

        var totalWordCount: Int { self == .switchRenderingContext ? 3 : 1 }
    }

    enum Outcome {
        case notAKernelRequest
        case waitingForArguments
        /// The kernel now waits for finish flag 2, except after the board code.
        case completed(Request)
    }

    private(set) var completedRequestCounts = [Request: Int]()
    /// The context the kernel last switched to, with its state and mode.
    private(set) var currentContext: (identifier: UInt32, state: UInt32, mode: UInt32)?
    private var requestBeingReceived: Request?
    private var receivedArguments = [UInt32]()

    var isWaitingForArguments: Bool { requestBeingReceived != nil }

    mutating func receive(fifoWordIndex: UInt32, isDataWord: Bool, value: UInt32) -> Outcome {
        if isDataWord {
            guard requestBeingReceived != nil else { return .notAKernelRequest }
        } else {
            guard requestBeingReceived == nil, let request = Request(rawValue: fifoWordIndex) else {
                return .notAKernelRequest
            }
            requestBeingReceived = request
        }
        receivedArguments.append(value)
        guard let request = requestBeingReceived, receivedArguments.count == request.totalWordCount else {
            return .waitingForArguments
        }
        if request == .switchRenderingContext {
            currentContext = (receivedArguments[0], receivedArguments[1], receivedArguments[2])
        }
        requestBeingReceived = nil
        receivedArguments.removeAll(keepingCapacity: true)
        completedRequestCounts[request, default: 0] += 1
        return .completed(request)
    }
}

// MARK: Saved states

extension ExpressGraphicsKernelRequestInterpreter {
    mutating func transferState(_ state: MachineState) {
        state("completedRequestCounts", &completedRequestCounts)
        state("requestBeingReceived", &requestBeingReceived)
        state("receivedArguments", &receivedArguments)
        var context = currentContext.map { [$0.identifier, $0.state, $0.mode] } ?? []
        state("currentContext", &context)
        if state.isLoading { currentContext = context.count == 3 ? (context[0], context[1], context[2]) : nil }
    }
}
