//
//  Image+Symbols.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

extension Image {
    public static func system(_ systemSymbol: SystemSymbol) -> Image {
        Image(systemName: systemSymbol.rawValue)
    }
    
    public static func asset(_ name: Asset) -> Image  {
        Image(name.rawValue, bundle: Bundle.flipcashUI)
    }
    
    public static func regionFlag(_ region: Region) -> Image  {
        Image(region.rawValue, bundle: Bundle.flipcashUI)
    }
    
    public static func cryptoFlag(_ currency: CurrencyCode) -> Image  {
        Image(currency.rawValue.uppercased(), bundle: Bundle.flipcashUI)
    }
}

extension UIImage {
    public static func asset(_ name: Asset) -> UIImage  {
        UIImage(named: name.rawValue, in: Bundle.flipcashUI, compatibleWith: nil)!
    }
}

// MARK: - System -

public enum SystemSymbol: String {
    case circleDotted = "circle.dotted"
    case circleCheck = "checkmark.circle.fill"
    case circlePerson = "person.circle"
    case personBadgePlus = "person.badge.plus"
    case plus = "plus"
    /// The three-dot glyph, for the custom minimum-balance button beside the presets.
    case ellipsis = "ellipsis"

    case arrowUp = "arrow.up"
    case arrowDown = "arrow.down"
    case arrowRight = "arrow.right"
    case arrowLeft = "arrow.left"
    case replyArrow = "arrowshape.turn.up.left.fill"
    
    case info = "info.circle"
    case doc = "doc.on.doc"
    case docFill = "doc.on.doc.fill"
    case forwardArrow = "arrowshape.turn.up.right.fill"
    /// Save to the photo library, matching the full-screen photo viewer's save button.
    case saveToPhotos = "square.and.arrow.down"
    case saveAllToPhotos = "square.and.arrow.down.on.square"
    case pinFill = "pin.fill"
    case pinSlash = "pin.slash"
    case clipboard = "doc.on.clipboard"
    case paste = "arrow.turn.left.down"
    case touchID = "touchid"
    case faceID = "faceid"
    case trophy = "trophy.fill"

    /// Timed mute, indefinite mute, and the unmute that clears either — on the mute picker.
    case clock = "clock"
    case bellSlash = "bell.slash"
    case bell = "bell"
    
    case chevronDown = "chevron.down"
    case chevronRight = "chevron.right"
    
    case xmark = "xmark.app.fill"
    /// The bare glyph, for dismiss affordances that sit inline with text and
    /// would be overpowered by the filled app-square `xmark`.
    case close = "xmark"
    /// The dismiss disc, for a control on a glass surface: the fill gives the glyph its
    /// own ground rather than leaving it to read against whatever the glass samples.
    case closeCircle = "xmark.circle.fill"

    case pencil = "pencil"
    case trash = "trash.fill"
    case exclamationBubble = "exclamationmark.bubble.fill"
    /// The bare warning mark, for an inline warning that reads as an alert without a frame.
    case exclamationmark = "exclamationmark"

    /// The two rows of the group edit list, matched to the glyphs Android uses for the same rows
    /// (`Icons.Outlined.Image` and `Icons.Outlined.TextFields`) so the screen reads the same on
    /// both platforms.
    case photo = "photo"
    case textformat = "textformat"
    /// The bare glyph, for a confirm affordance that carries its own backing shape.
    case checkmark = "checkmark"
    
    case micSlash = "mic.slash.fill"
    /// A person with a minus, for taking someone out of a group.
    case personBadgeMinus = "person.badge.minus"
    
    case lockDashed = "lock.app.dashed"
}

// MARK: - Asset -

public enum Asset: String, Sendable {
    case history
    case wallet
    case tipcard
    case chat
    case hex
    
    case checkmark
    case checkmarkLarge
    case google = "google.button"
    case codeBrand
    case codeLogo
    case invites
    case invitesNew = "invites.new"
    case inviteLetter
    case telephoneOutline
    case telephoneFilled
    case graphicCameraAccess
    case graphicPushPermission
    case graphicPoolQuestion
    case graphicPoolPlaceholder
    case photo
    case deleteBubble
    case graphicWallet
    case youtube
    case videoBuyKin
    case videoSellKin
    case done
    case bell
    
    // Flipcash
    
    case flipcash
    case flipcashBrand
    case flipcashLogo
    case airplane
    case successCheckmark
    case cash
    case pools
    case info
    case depositCircle
    case debitCard
    case debitWallet
    case emailSent
    case addCircle
    case successCircle
    case phantom
    case solanaUSDC
    case downloadCircle

    // Buy / Withdraw / Deposit hero icons. Namespaced under `buy/` in
    // `UI.xcassets` so SVG variants stay grouped; the raw value carries the
    // path so call sites can use `Image.asset(.buyPhantom)` etc.
    case buyPhantom = "buy/Phantom"
    case buyFlipcash = "buy/Flipcash"
    case buyDollars = "buy/Dollars"
    case buyUSDC = "buy/USDC"
    case buySolana = "buy/Solana"
    case buyCheckmark = "buy/Checkmark"
    
    // Flipchat
    
    case paperplane
    case statusSent
    case statusDelivered
    case statusRead
    case plusCircle
    case pencil
    case bubble
    case kinHex
    case profile
    case more
    case moreEmoji
    /// Central Icons' Flag1, for Report.
    case flag
    case addReaction
    case crown
    case scrollBottom
    
    case kado
    
    // Bill
    
    case globe
    case grid
    case hexagons
    case securityStrip
    case waves
    
    // Icons
    
    case deposit
    case withdraw
    case key
    case phone
    case logout
    case debug
    case switchAccounts
    /// Material Symbols `familiar_face_and_zone`, so the Profile Picture row
    /// carries the same glyph Android draws — SF Symbols has no equivalent.
    case profilePicture
    case faq
    case delete
    /// Android's `ic_people_id_card`, so the You tab's My Account row
    /// carries the glyph Android draws there.
    case myAccount
    /// Android's `ic_maintenance`, the companion to `myAccount` on the You tab.
    case advanced
    case send
    case send2
    case people = "IconPeople"
    /// The pair-of-people glyph the "Create a New Group" row draws (node 12391:77314).
    case group = "IconGroup3"
    /// The community currency coin the "Create a New Community Chat" row draws (node 12394:74).
    case currencyCoin = "IconCurrencyCoin"
    /// The handle glyph the "Find by Username" and "Send Invite Link" rows draw
    /// (nodes 10127:118008 and 10127:118328).
    case at = "IconAt"
    case kikCode = "IconKikCode"
    case chainLink = "IconChainLink"
    case squareBehindSquare = "IconSquareBehindSquare"
    case shareOS = "IconShareOs"
    case fileDownload = "IconFileDownload"
    case fileBend = "IconFileBend"
    case bezierCurve = "IconBezierCurve"
    case checklist = "IconChecklist"
    case listBulletPin = "IconListBulletPin"
    case lock = "IconLock"
    case peopleGear = "IconPeopleGear"
    case peopleCircle = "IconPeopleCircle"
    case coins = "IconCoins"
    case exclamationTriangle = "IconExclamationTriangle"
    case paperPlaneTopRight = "IconPaperPlaneTopRight"
    case cancel
    case dollar
    case gift
    case tip
    case settings
    case camera
    case reload
    case globus
    case coinsAdd
    
    // Third-Party
    
    case telegram
    case discord
    
    case twitter
    case twitterBlue
    case twitterGold
    case twitterGrey
    
    case logoApple
    case logoAndroid
}
