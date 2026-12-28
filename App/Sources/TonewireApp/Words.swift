// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation

/// Every text of the app. The sentences are in `App/Resources`, one file for each language, with exactly
/// these keys.
enum Words: String, CaseIterable {
    case greenTitle, greenText, yellowTitle, yellowText
    case notSetUpTitle, notSetUpText, preparingTitle, preparingText, checkingAddressTitle, checkingAddressText
    case cardNotInstalledTitle, cardNotInstalledText, cardNotLoadedTitle, cardNotLoadedText
    case microphoneQuestionTitle, microphoneQuestionText, microphoneDeniedTitle, microphoneDeniedText
    case cardFailsTitle, cardFailsText, audioSystemHangsTitle, audioSystemHangsText
    case noInterfaceTitle, noInterfaceText, noCableTitle, noCableText, wiFiTitle, wiFiText
    case networkNotPermittedTitle, networkNotPermittedText, portTakenTitle, portTakenText
    case networkFailsTitle, networkFailsText, addressTakenTitle, addressTakenText
    case addressNotAllowedTitle, addressNotAllowedText

    case playsOne, playsSeveral, playsNothing, playsNothingReady, chooseCard, someProgram, level
    case address, addressIs, addressesAre, copyDescription, copied, changeSettings, openSystemSettings
    case changeTitle, changeText, changeButton, cancel

    case setupTitle, setupIntro, setupChangeTitle, setupLost, setupCardMissing, setupMicrophone
    case name, nameHelp, nameChanges, nameInUse, channels, channelCount, interface, interfaceChoose,
        interfaceNone
    case interfaceConnected, interfaceNotConnected, interfaceHelp, more, addressHelp, addressNew,
        addressUnusual
    case addressWrong, startsAtLogin, done, notSavedTitle, notSavedText, ok

    case loginTitle, loginText, loginYes, loginNo, loginApproveTitle, loginApproveText, loginFailedTitle
    case loginFailedText

    case quitTitle, quitText, quitStay, quitButton
    case menuShow, menuQuit, menuEdit, menuUndo, menuCut, menuCopy, menuPaste, menuSelectAll, menuWindow,
        menuClose

    /// In the language of the user. If there is none, English.
    var text: String { Bundle.main.localizedString(forKey: rawValue, value: rawValue, table: nil) }

    func with(_ values: any CVarArg...) -> String {
        String(format: text, locale: .current, arguments: values)
    }
}
