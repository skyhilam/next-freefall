import FreefallClient
import Testing

@Test func failedKeyReplacementKeepsTheDraftForRetry() {
    var draft = KeychainDraft()
    draft.beginReplacement()
    draft.value = " example-value "
    #expect(draft.replacing)
    #expect(!draft.save { _ in false })
    #expect(draft.replacing)
    #expect(draft.saveFailed)
    #expect(draft.value == " example-value ")

    var written = ""
    #expect(draft.save { key in
        written = key
        return true
    })
    #expect(written == "example-value")
    #expect(!draft.replacing)
    #expect(!draft.saveFailed)
    #expect(draft.value.isEmpty)
}

@Test func whitespaceIsNotSentToKeychain() {
    var draft = KeychainDraft()
    draft.value = " \n"
    #expect(!draft.canSave)
    #expect(!draft.save { _ in
        Issue.record("Whitespace-only input reached the save operation")
        return true
    })
}

@Test func nonASCIIOrMaskedKeyIsRefusedBeforeKeychainWrite() {
    let masked = "sk-" + "pro" + String(repeating: "\u{2022}", count: 20) + "tail42"
    var draft = KeychainDraft()
    draft.value = masked
    #expect(draft.invalidReason != nil)
    #expect(!draft.canSave)
    #expect(!draft.save { _ in
        Issue.record("Non-ASCII masked key reached the save operation")
        return true
    })
}

@Test func cancelReplacementResetsDraft() {
    var draft = KeychainDraft()
    draft.beginReplacement()
    draft.value = "sk-" + "draft-123"
    #expect(!draft.save { _ in false })
    #expect(draft.replacing && draft.saveFailed)
    draft.cancelReplacement()
    #expect(!draft.replacing)
    #expect(!draft.saveFailed)
    #expect(draft.value.isEmpty)
}
