import Foundation

package nonisolated enum ActionError: LocalizedError, Equatable {
    case name, extensions, tool, missingTool, permission, changed, shortcut, storage, selection, tooMany, failed, timedOut
    case input(String), exit(Int), signal(Int)

    package var errorDescription: String? {
        switch self {
        case .name: String(localized: "Choose a unique name of up to 64 characters.")
        case .extensions: String(localized: "Enter extensions separated by commas, like jpg, png.")
        case .tool: String(localized: "Choose a local executable. Scripts need an interpreter line and execute permission.")
        case .missingTool: String(localized: "The selected tool is missing. Choose it again in Settings.")
        case .permission: String(localized: "You don’t have permission to run this tool.")
        case .changed: String(localized: "The tool changed. Choose it again in Settings to review it.")
        case .shortcut: String(localized: "Couldn’t load the shortcut. Choose it again in Settings.")
        case .storage: String(localized: "Couldn’t read or save actions. Reload them and try again.")
        case .selection, .input: String(localized: "The selection changed or contains unavailable items.")
        case .tooMany: String(localized: "Select fewer items to run this action.")
        case .exit(let code): String(localized: "The action exited with status \(code).")
        case .signal(let signal): String(localized: "The action stopped on signal \(signal).")
        case .failed: String(localized: "The action failed.")
        case .timedOut: String(localized: "The action timed out.")
        }
    }

    static func toolFailure(_ code: POSIXErrorCode?) -> Self {
        switch code {
        case .EACCES, .EPERM: .permission
        case .ENOENT, .ENOTDIR: .missingTool
        case .ENOEXEC: .tool
        default: .failed
        }
    }
}
