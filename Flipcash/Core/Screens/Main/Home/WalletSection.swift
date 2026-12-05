//
//  WalletSection.swift
//  Flipcash
//

import Foundation

/// A block of the wallet tab (the Money screen, node 13729:744), top to bottom.
enum WalletSection: CaseIterable {
    case title
    case balance
    case currencyCount
    case actions
    case recentActivity
}
