// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation

/// Every text of the app. The sentences are in `App/Resources`, one file for each language, with exactly
/// these keys.
enum Words: String, CaseIterable {
    case greenTitle, greenText, yellowTitle, yellowText, greenListeningTitle, greenListeningText
    case notSetUpTitle, notSetUpText, preparingTitle, preparingText, checkingAddressTitle, checkingAddressText
    case checkingStreamsTitle, checkingStreamsText, nothingChosenTitle, nothingChosenText, incomingTitle
    case cardNotInstalledTitle, cardNotInstalledText, cardNotLoadedTitle, cardNotLoadedText
    case cardOutdatedTitle, cardOutdatedText
    case microphoneQuestionTitle, microphoneQuestionText, microphoneDeniedTitle, microphoneDeniedText
    case cardFailsTitle, cardFailsText, audioSystemHangsTitle, audioSystemHangsText
    case noInterfaceTitle, noInterfaceText, noCableTitle, noCableText, wiFiTitle, wiFiText
    case networkNotPermittedTitle, networkNotPermittedText, portTakenTitle, portTakenText
    case networkFailsTitle, networkFailsText, addressTakenTitle, addressTakenText
    case addressNotAllowedTitle, addressNotAllowedText

    case playsOne, playsSeveral, playsNothing, playsNothingReady, chooseCard, someProgram, level
    case address, addressIs, copyDescription, copied, changeSettings, openSystemSettings
    case changeTitle, changeText, changeButton, cancel

    case incomingHeadline, incomingNone, incomingLost, addStream, chooseCardAsInput
    case inputOne, inputSeveral, removeStream, removeTitle, removeText, removeButton
    case incomingSilent, incomingChecking, incomingMissing, incomingUnreadable, incomingUnannounced
    case incomingOtherChannels, incomingOtherRate, incomingCard, incomingTooFewInputs, incomingRefused,
        incomingOwn
    case choiceTitle, choiceNone, notSeenRecently, byHand, byHandHelp, port, sampleFormat, takeStream
    case refusedAddress, refusedOwn, refusedAlreadyThere, refusedRate, refusedFormat, refusedChannels
    case refusedNoInput, refusedFewInputs, refusedTooMany

    case setupTitle, setupIntro, setupChangeTitle, setupLost, setupCardMissing, setupMicrophone, setupNetwork
    case name, nameHelp, nameChanges, nameInUse, channels, channelsOne, channelsSeveral, channelsTooFew
    case channelsNeedFastNetwork, interface, interfaceChoose, interfaceNone, interfaceConnected
    case interfaceNotConnected, interfaceHelp, onlyListens, onlyListensHelp, more, addressHelp, addressNew
    case addressUnusual, addressWrong, startsAtLogin, done, notSavedTitle, notSavedText, ok

    case delay, delaySending, delayReceiving, delayHelp, delayIs, delayRemark, delayOf, delayChange,
        delayLikeAll
    case numbers, numbersHelp

    case loginTitle, loginText, loginYes, loginNo, loginApproveTitle, loginApproveText, loginFailedTitle
    case loginFailedText

    case quitTitle, quitText, quitListeningText, quitStay, quitStayListening, quitButton
    case menuShow, menuQuit, menuEdit, menuUndo, menuCut, menuCopy, menuPaste, menuSelectAll, menuWindow
    case menuClose

    static func channelCount(_ count: Int) -> String {
        count == 1 ? Words.channelsOne.text : Words.channelsSeveral.with(count)
    }

    /// In the language of the user. If there is none, English.
    var text: String { Bundle.main.localizedString(forKey: rawValue, value: rawValue, table: nil) }

    func with(_ values: any CVarArg...) -> String {
        String(format: text, locale: .current, arguments: values)
    }
}
