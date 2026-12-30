import Foundation

@objc(JITHelperHandler)
final class JITHelperHandler: NSObject, NSExtensionRequestHandling {
    private let queue = DispatchQueue(label: "amethyst.jit")

    func beginRequest(with context: NSExtensionContext) {
        queue.async {
            var lines: [String] = []
            let log: (String) -> Void = { line in
                NSLog("[JITHelper] %@", line)
                lines = Array((lines + [line]).suffix(8))
            }
            do {
                try Self.enableJIT(context, log: log)
                let item = NSExtensionItem()
                item.userInfo = ["log": lines]
                context.completeRequest(returningItems: [item], completionHandler: nil)
            } catch {
                let text = ([error.localizedDescription] + lines).joined(separator: "\n")
                context.cancelRequest(withError: NSError(domain: "AmethystJIT", code: 1,
                                                         userInfo: [NSLocalizedDescriptionKey: text]))
            }
        }
    }

    private static func enableJIT(_ context: NSExtensionContext, log: @escaping (String) -> Void) throws {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo
        guard let pid = info?["pid"] as? NSNumber,
              let pairing = info?["pairing"] as? Data,
              var script = info?["script"] as? String else {
            throw NSError(domain: "AmethystJIT", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Incomplete JIT request"])
        }
        if script.isEmpty {
            let attach = "send_command(`vAttach;${get_pid().toString(16)}`);\nsend_command(`D`);"
            script = Data(attach.utf8).base64EncodedString()
        }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try pairing.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }

        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        try StikJIT.enableJIT(targetPID: pid.int32Value,
                              pairingFile: file,
                              ddiPaths: .default(in: library.appendingPathComponent("StikJIT")),
                              script: .customBase64(script),
                              forceScript: true,
                              preparationProgress: { log("\($0)") },
                              progress: log)
    }
}
