import Foundation
import NexoUI

if CommandLine.arguments.contains("--check-resources") {
    exit(NexoApp.checkResources())
}
NexoApp.run()
