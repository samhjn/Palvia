import Foundation

enum AccessibilityID {
    enum Tabs {
        static let sessions = "tab.sessions"
        static let agents = "tab.agents"
        static let browser = "tab.browser"
        static let skills = "tab.skills"
        static let settings = "tab.settings"
    }

    enum SessionList {
        static let newSessionButton = "sessionList.newSession"
        static let sessionRow = "sessionList.row"
        static let emptyState = "sessionList.empty"
        static let emptyNewSessionButton = "sessionList.emptyNewSession"
    }

    enum NewSessionSheet {
        static let cancelButton = "newSessionSheet.cancel"
        static let agentRow = "newSessionSheet.agentRow"
    }

    enum Chat {
        static let messageList = "chat.messageList"
        static let inputField = "chat.inputField"
        static let sendButton = "chat.send"
        static let stopButton = "chat.stop"
        static let menuButton = "chat.menu"
        static let messageBubblePrefix = "chat.bubble."
        static func messageBubble(_ id: UUID) -> String { messageBubblePrefix + id.uuidString }
        static let scrollToBottom = "chat.scrollToBottom"
        static let streamingBubble = "chat.streamingBubble"
        static let loadingIndicator = "chat.loadingIndicator"
        static let displayModeCapsule = "chat.displayModeCapsule"
        static let verboseOption = "chat.verboseOption"
        static let silentOption = "chat.silentOption"
        static let markdownContent = "chat.markdownContent"
        static let toolCallCard = "chat.toolCallCard"
        static let thinkingBubble = "chat.thinkingBubble"
    }

    enum TextFilePreview {
        static let shareButton = "textFilePreview.share"
        static let closeButton = "textFilePreview.close"
        static let lineCount = "textFilePreview.lineCount"
        static let content = "textFilePreview.content"
    }

    enum AgentList {
        static let inputBudget = "agent.inputBudget"
        static let outputLimit = "agent.outputLimit"
        static let temperature = "agent.temperature"
        static let temperatureSlider = "agent.temperatureSlider"
        static let followTemperature = "agent.followTemperature"
        static let omitTemperature = "agent.omitTemperature"
        static let applyTemperature = "agent.applyTemperature"
        static let thinkingLevel = "agent.thinkingLevel"
        static let createButton = "agentList.create"
        static let agentRow = "agentList.row"
        static let emptyState = "agentList.empty"
        static let emptyCreateButton = "agentList.emptyCreate"
    }

    enum Browser {
        static let addressBar = "browser.addressBar"
        static let backButton = "browser.back"
        static let forwardButton = "browser.forward"
    }

    enum SkillLibrary {
        static let createButton = "skillLibrary.create"
        static let skillRow = "skillLibrary.row"
        static let emptyState = "skillLibrary.empty"
    }

    enum Settings {
        static let addProviderButton = "settings.addProvider"
        static let providerRow = "settings.providerRow"
        static let saveProvider = "settings.saveProvider"
        static let inputTokenBudget = "settings.inputTokenBudget"
        static let outputTokenLimit = "settings.outputTokenLimit"
        static let modelInputTokenBudget = "settings.modelInputTokenBudget"
        static let modelOutputTokenLimit = "settings.modelOutputTokenLimit"
        static let temperatureMode = "settings.temperatureMode"
        static let omitTemperature = "settings.omitTemperature"
        static let resolvedTemperature = "settings.resolvedTemperature"
        static let compressionThreshold = "settings.compressionThreshold"
        static let tokenCountField = "settings.tokenCountField"
        static let resetTokenCount = "settings.resetTokenCount"
        static let applyTokenCount = "settings.applyTokenCount"
        static let aboutRow = "settings.about"
        static let backgroundToggle = "settings.backgroundToggle"
        static let skillDisclosureToggle = "settings.skillDisclosure"
        static let appleHealthRow = "settings.appleHealth"
    }

    enum AppleHealth {
        static let connectButton = "appleHealth.connect"
    }

    enum Onboarding {
        static let configureProviderButton = "onboarding.configureProvider"
        static let connectHealthButton = "onboarding.connectHealth"
        static let createAgentButton = "onboarding.createAgent"
        static let nextButton = "onboarding.next"
        static let skipButton = "onboarding.skip"
        static let getStartedButton = "onboarding.getStarted"
    }
}

#if DEBUG
/// Shared by the streaming fixture and its UI test runner.
enum StreamingUITestCheckpoint {
    static let environmentKey = "PALVIA_UI_STREAM_CHECKPOINT"
    static func resumeNotification(_ id: UUID) -> String { "com.iclaw.uitest.resume." + id.uuidString }
}
#endif
