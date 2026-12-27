import Foundation
import NexoUI

if CommandLine.arguments.contains("--check-resources") {
    exit(NexoApp.checkResources())
}
if CommandLine.arguments.contains("--check-service") { NexoApp.checkService() }
NexoApp.run()
