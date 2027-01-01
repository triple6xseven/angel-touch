// SPDX-License-Identifier: MIT
import Foundation

/// A one-ticket buffer between a real end-of-track callback and a busy
/// library. Only nondestructive catalogue work can defer a continuation.
public struct SoundPlaylistCompletionGate: Equatable, Sendable {
    public enum Work: Equatable, Sendable { case idle, catalogue, blocking }
    public enum Decision: Equatable, Sendable {
        case ignore, wait, stop, advance(SoundPlaylistPlayback.Ticket)
    }
    public private(set) var pending: SoundPlaylistPlayback.Ticket?
    public init() {}

    public mutating func receive(_ completed: SoundPlaylistPlayback.Ticket,
                                 current: SoundPlaylistPlayback.Ticket?, permitted: Bool,
                                 work: Work) -> Decision {
        guard completed == current else { return .ignore }
        guard permitted else { pending = nil; return .stop }
        switch work {
        case .blocking:
            pending = nil
            return .stop
        case .catalogue:
            pending = completed
            return .wait
        case .idle:
            pending = nil
            return .advance(completed)
        }
    }

    public mutating func drain(current: SoundPlaylistPlayback.Ticket?, permitted: Bool, work: Work) -> Decision {
        guard let pending else { return .ignore }
        guard pending == current else { self.pending = nil; return .ignore }
        return receive(pending, current: current, permitted: permitted, work: work)
    }

    public mutating func cancel() { pending = nil }
}
