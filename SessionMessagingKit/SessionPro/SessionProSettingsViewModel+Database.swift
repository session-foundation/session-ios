// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import DifferenceKit
import SessionUtilitiesKit

// stringlint:ignore_contents
public extension KeyValueStore.IntKey {
    static let proBadgesSentCounter: KeyValueStore.IntKey = "proBadgesSentCounter"
    static let longerMessagesSentCounter: KeyValueStore.IntKey = "longerMessagesSentCounter"
}
