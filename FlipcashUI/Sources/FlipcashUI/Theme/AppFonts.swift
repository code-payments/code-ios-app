//
//  AppFonts.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI

extension AppFont {
    public static let appDisplayExtraLarge = AppFont.default(size: 74, weight: .bold)
    public static let appDisplayLarge      = AppFont.default(size: 55, weight: .bold)
    public static let appDisplayMedium     = AppFont.default(size: 40, weight: .bold)
    public static let appDisplayCompact    = AppFont.default(size: 30, weight: .bold)
    public static let appDisplaySmall      = AppFont.default(size: 24, weight: .bold)
    public static let appDisplayXS         = AppFont.default(size: 20, weight: .bold)

    /// Large, flush start-aligned screen title (e.g. the v2 Chats tab). Mirrors
    /// Android's `screenTitleLarge` type token.
    public static let appTitleLarge        = AppFont.default(size: 33.05, weight: .bold)

    public static let appKeyboard          = AppFont.default(size: 30, weight: .regular)

    public static let appTitle             = AppFont.default(size: 20, weight: .bold)
    public static let appBarButton         = AppFont.default(size: 18, weight: .bold)

    public static let appTextXL            = AppFont.default(size: 22, weight: .bold)
    /// A menu row's title, such as the money menu's Request and Send.
    public static let appTextMenu          = AppFont.default(size: 22, weight: .medium)
    public static let appTextLarge         = AppFont.default(size: 20, weight: .bold)
    public static let appTextMedium        = AppFont.default(size: 16, weight: .bold)
    public static let appTextSmall         = AppFont.default(size: 14, weight: .bold)
    public static let appTextMessage       = AppFont.default(size: 16, weight: .medium)
    public static let appTextBody          = AppFont.default(size: 16, weight: .regular)
    public static let appTextHeading       = AppFont.default(size: 12, weight: .bold)
    public static let appTextCaption       = AppFont.default(size: 12, weight: .medium)

    public static let appTextAccessKey     = AppFont.default(size: 9, weight: .bold)
}

#if canImport(UIKit)

import UIKit

// UIKit's scaled fonts land on whole points, so `appTitleLarge` (33.05) has no UIKit spelling.
extension UIFont {
    public static var appDisplayExtraLarge: UIFont { AppFont.appDisplayExtraLarge.uiFont }
    public static var appDisplayLarge:      UIFont { AppFont.appDisplayLarge.uiFont }
    public static var appDisplayMedium:     UIFont { AppFont.appDisplayMedium.uiFont }
    public static var appDisplaySmall:      UIFont { AppFont.appDisplaySmall.uiFont }
    public static var appDisplayXS:         UIFont { AppFont.appDisplayXS.uiFont }

    public static var appKeyboard:          UIFont { AppFont.appKeyboard.uiFont }

    public static var appTitle:             UIFont { AppFont.appTitle.uiFont }
    public static var appBarButton:         UIFont { AppFont.appBarButton.uiFont }

    public static var appTextXL:            UIFont { AppFont.appTextXL.uiFont }
    public static var appTextMenu:          UIFont { AppFont.appTextMenu.uiFont }
    public static var appTextLarge:         UIFont { AppFont.appTextLarge.uiFont }
    public static var appTextMedium:        UIFont { AppFont.appTextMedium.uiFont }
    public static var appTextSmall:         UIFont { AppFont.appTextSmall.uiFont }
    public static var appTextMessage:       UIFont { AppFont.appTextMessage.uiFont }
    public static var appTextBody:          UIFont { AppFont.appTextBody.uiFont }
    public static var appTextHeading:       UIFont { AppFont.appTextHeading.uiFont }
    public static var appTextCaption:       UIFont { AppFont.appTextCaption.uiFont }

    public static var appTextAccessKey:     UIFont { AppFont.appTextAccessKey.uiFont }
}

#endif
