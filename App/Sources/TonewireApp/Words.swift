// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation

/// Every text of the app. The sentences are in `App/Resources`, one file for each language, with exactly
/// these keys.
enum Words: String, CaseIterable {
    case greenTitle, greenText, yellowTitle, yellowText, greenListeningTitle, greenListeningText
    case notSetUpTitle, notSetUpText, preparingTitle, preparingText, checkingAddressTitle, checkingAddressText
    case checkingStreamsTitle, checkingStreamsText, recognisingTitle, recognisingText, nothingChosenTitle,
        nothingChosenText, incomingTitle
    case reconnectingTitle, reconnectingText, gaveUpTitle, gaveUpText
    case cardNotInstalledTitle, cardNotInstalledText, cardNotLoadedTitle, cardNotLoadedText
    case cardOutdatedTitle, cardOutdatedText
    case microphoneQuestionTitle, microphoneQuestionText, microphoneDeniedTitle, microphoneDeniedText
    case cardFailsTitle, cardFailsText, audioSystemHangsTitle, audioSystemHangsText
    case adapterMissing, adapterGone, adapterTake
    case noInterfaceTitle, noInterfaceText, noCableTitle, noCableText, noAddressTitle, noAddressText
    case wiFiTitle, wiFiText
    case networkNotPermittedTitle, networkNotPermittedText, portTakenTitle, portTakenText
    case networkFailsTitle, networkFailsText, addressTakenTitle, addressTakenText
    case addressNotAllowedTitle, addressNotAllowedText

    case playsOne, playsSeveral, playsNothing, playsNothingReady, chooseCard, someProgram
    case address, addressIs, copyDescription, copied, changeSettings, openSystemSettings
    case changeTitle, changeMoment, changeSeconds, changeButton, cancel

    case incomingNone, incomingLost, addStream, chooseCardAsInput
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

    case delay, delaySending, delayReceiving, delayHelp, delayIs, delayOf, delayLikeAll
    case reserveIs, stalled, leftOut, tooLate, lost
    case measured, leastReserve, stalledTitle, longestStall, leftOutTitle, refusedPackets
    case tooLateTitle, lostTitle, incomingPlays
    case detailsOf, detailsHint, addStreamShort, sendingIsOff, turnSendingOn, turnSendingOff

    case listenWith, listenWithNothing, listenWithMissing, volume, listenHint, listenChooseFirst
    case channelOne, hearsChannel, chooseOutput, cueMissing, cueTaken, cueFails
    case clock, clockOwn, clockNetwork, clockFrom, clockDeviceMissing, clockDeviceFails
    case clockMeasures, clockListens, clockIsGiven, clockIsNotGiven
    case clockBlocked
    case clockTakenFrom, clockFromNobody, clockGive, clockHere, clockHelp
    case clockNotGivenTitle, clockNotGivenText

    case loginTitle, loginText, loginYes, loginNo, loginApproveTitle, loginApproveText, loginFailedTitle
    case loginFailedText

    case quitTitle, quitText, quitListeningText, quitStay, quitStayListening, quitButton
    case menuShow, menuQuit, menuEdit, menuUndo, menuCut, menuCopy, menuPaste, menuSelectAll, menuWindow
    case menuClose, iconHint, iconMenu
    case menuAskFirst, askFirstTitle, askFirstText, askFirstOff
    case menuRestart, restartTitle, restartText, restartListeningText, restartButton
    case menuAbout, aboutText, aboutVersion, aboutCard, aboutNoCard, aboutSource, aboutLicense, aboutDiary
    case aboutShared, aboutOlderCard, aboutChosen, aboutMicrophone

    case askTitle, askText, askYes, askNo, refusedHere, refusedText, sendHere, networkNoRouter,
        onlyListensHere
    case networksTitle, networksHelp, networkNow, networkUnknown, networkRouter, networkRouterMissing
    case networkSeen, networkUnseen, networkGetsClock, networkUnanswered, networkSends, networkSilent
    case networkForget, endsTitle, endsText

    static func channelCount(_ count: Int) -> String {
        count == 1 ? Words.channelsOne.text : Words.channelsSeveral.with(count)
    }

    /// In the language of the user. If there is none, English.
    var text: String { Bundle.main.localizedString(forKey: rawValue, value: rawValue, table: nil) }

    func with(_ values: any CVarArg...) -> String {
        String(format: text, locale: .current, arguments: values)
    }
}
