// SPDX-License-Identifier: MIT
import Foundation

/// A temporary listening run, started explicitly. No URLs, saved player
/// state or background permissions. Each admitted sound has a fresh ticket.
public struct SoundPlaylistPlayback: Equatable, Sendable {
    public struct Ticket: Equatable, Sendable {
        public let soundID: UUID
        public let id: UUID
    }
    public enum Direction: Sendable { case forward, backward }
    public let playlistID: UUID
    public let membership: [UUID]
    public let order: [UUID]
    public private(set) var index: Int
    public private(set) var ticket: Ticket

    public init?(playlistID: UUID, membership: [UUID], order: [UUID]) {
        guard !order.isEmpty,
              membership.count <= SoundShelf.maximumItems,
              Set(membership).count == membership.count,
              Set(order).count == order.count,
              Set(order).isSubset(of: Set(membership)) else { return nil }
        self.playlistID = playlistID; self.membership = membership; self.order = order
        index = 0; ticket = Ticket(soundID: order[0], id: UUID())
    }

    /// The caller verifies the exact currently selected playlist and live
    /// available sound IDs. Missing files are skipped, not substituted.
    public func candidate(_ direction: Direction, membership: [UUID], available: Set<UUID>) -> Int? {
        guard membership == self.membership else { return nil }
        switch direction {
        case .forward: return order.indices.dropFirst(index + 1).first { available.contains(order[$0]) }
        case .backward: return order.indices.prefix(index).reversed().first { available.contains(order[$0]) }
        }
    }

    /// A delayed or duplicate completion cannot advance a newer sound.
    @discardableResult
    public mutating func move(_ direction: Direction, after expected: Ticket,
                              membership: [UUID], available: Set<UUID>) -> Ticket? {
        guard expected == ticket, let target = candidate(direction, membership: membership, available: available) else { return nil }
        index = target
        ticket = Ticket(soundID: order[index], id: UUID())
        return ticket
    }
}
