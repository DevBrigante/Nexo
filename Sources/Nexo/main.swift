import Foundation
import NexoUI

// Before anything else, whatever was asked for.
guard NexoApp.dropInheritedSockets() else { exit(EX_OSERR) }
if CommandLine.arguments.contains("--check-resources") {
    exit(NexoApp.checkResources())
}
if let option = CommandLine.arguments.firstIndex(of: "--check-channel") {
    exit(NexoApp.checkChannel(CommandLine.arguments.dropFirst(option + 1).first))
}
if CommandLine.arguments.contains("--check-service") { NexoApp.checkService() }
NexoApp.run()
