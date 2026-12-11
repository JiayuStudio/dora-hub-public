import Foundation
import LocalAuthentication

@main struct TeamConsent {
    static func main() {
        do { try PublicEdition.prepare() } catch { fputs((error.localizedDescription + "\n"), stderr); exit(78) }
        let args=Array(CommandLine.arguments.dropFirst())
        guard args.count==4 else {exit(2)}
        let context=LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication,error:nil) else {exit(3)}
        let scope: String
        if args[3] == "metered" { scope = "允许该任务使用按量渠道" }
        else { scope = "批准该高风险任务的当前阶段" }
        context.evaluatePolicy(.deviceOwnerAuthentication,localizedReason:"Dora Hub Public · \(scope) · \(args[0]) / \(args[1]) / \(args[2])") { ok,_ in exit(ok ? 0 : 1) }
        RunLoop.main.run()
    }
}

