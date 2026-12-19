import Foundation

/// The pure ordering of Taildrop file sends. The adapter supplies FileHandle and Libbox
/// closures; this state machine decides which failure is a local file failure versus a local
/// write verdict that must keep the session alive and wait for the receive loop's OnFinish.
enum TaildropSendPumpResult {
    case completed
    case sendFailed
    case localFailure(Error)
}

enum TaildropSendPump {
    static func run(
        fileCount: Int,
        read: (Int) throws -> Data?,
        writeChunk: (Data) throws -> Void,
        finishFile: () throws -> Void
    ) -> TaildropSendPumpResult {
        for fileIndex in 0..<fileCount {
            while true {
                let chunk: Data?
                do {
                    chunk = try read(fileIndex)
                } catch {
                    return .localFailure(error)
                }
                guard let chunk, !chunk.isEmpty else {
                    break
                }
                do {
                    try writeChunk(chunk)
                } catch {
                    return .sendFailed
                }
            }
            do {
                try finishFile()
            } catch {
                return .sendFailed
            }
        }
        return .completed
    }
}
