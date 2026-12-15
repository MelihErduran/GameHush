import Foundation
import GameHushActions
import GameHushEngine

// The logic is in GameHushActions, where tests can reach it. The session file is read with the
// engine's FileSessionStore, which GameHushActions does not depend on.
exit(await CrashGuardCommand.run(arguments: CommandLine.arguments) { FileSessionStore(fileURL: $0) })
