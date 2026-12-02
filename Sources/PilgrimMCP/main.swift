import Foundation
import PilgrimMCPCore

private struct CLIOptions {
    var storePath: String?
    var backupPath: String?
    var allowKinds: [String] = []
    var denyKinds: [String] = []
    var allowNotebooks: [String] = []
    var denyNotebooks: [String] = []
    var showHelp = false
}

private func splitCSV(_ raw: String) -> [String] {
    raw.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}

private func parseOptions(
    arguments: [String],
    environment: [String: String]
) throws -> CLIOptions {
    var options = CLIOptions()

    options.storePath = environment["PILGRIM_STORE_PATH"]
    options.backupPath = environment["PILGRIM_BACKUP_PATH"]
    if let raw = environment["PILGRIM_ALLOW_KINDS"] {
        options.allowKinds.append(contentsOf: splitCSV(raw))
    }
    if let raw = environment["PILGRIM_DENY_KINDS"] {
        options.denyKinds.append(contentsOf: splitCSV(raw))
    }
    if let raw = environment["PILGRIM_ALLOW_NOTEBOOKS"] {
        options.allowNotebooks.append(contentsOf: splitCSV(raw))
    }
    if let raw = environment["PILGRIM_DENY_NOTEBOOKS"] {
        options.denyNotebooks.append(contentsOf: splitCSV(raw))
    }

    var index = 1
    while index < arguments.count {
        let arg = arguments[index]

        func nextValue(for flag: String) throws -> String {
            if let eqIndex = arg.firstIndex(of: "=") {
                return String(arg[arg.index(after: eqIndex)...])
            }
            index += 1
            guard index < arguments.count else {
                throw CLIError.missingValue(flag)
            }
            return arguments[index]
        }

        let flag = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
        switch flag {
        case "-h", "--help":
            options.showHelp = true
        case "--store":
            options.storePath = try nextValue(for: flag)
        case "--backup":
            options.backupPath = try nextValue(for: flag)
        case "--allow-kinds":
            options.allowKinds.append(contentsOf: splitCSV(try nextValue(for: flag)))
        case "--deny-kinds":
            options.denyKinds.append(contentsOf: splitCSV(try nextValue(for: flag)))
        case "--allow-notebooks":
            options.allowNotebooks.append(contentsOf: splitCSV(try nextValue(for: flag)))
        case "--deny-notebooks":
            options.denyNotebooks.append(contentsOf: splitCSV(try nextValue(for: flag)))
        default:
            throw CLIError.unknownFlag(arg)
        }
        index += 1
    }

    return options
}

private enum CLIError: LocalizedError {
    case missingValue(String)
    case unknownFlag(String)

    var errorDescription: String? {
        switch self {
        case let .missingValue(flag):
            "옵션 값이 필요합니다: \(flag)"
        case let .unknownFlag(flag):
            "알 수 없는 옵션입니다: \(flag)"
        }
    }
}

private func writeStderr(_ message: String) {
    let data = Data((message + "\n").utf8)
    try? FileHandle.standardError.write(contentsOf: data)
}

private func printUsage() {
    let usage = """
        PilgrimMCP — Pilgrim Journal 읽기 전용 로컬 STDIO MCP 서버

        사용법:
          PilgrimMCP [옵션]

        옵션:
          --store <경로>             Canonical.store 파일 또는 상위 디렉터리 직접 지정
                                     (환경변수: PILGRIM_STORE_PATH)
          --backup <경로>            Pilgrim 백업 .zip 파일에서 읽기
                                     (환경변수: PILGRIM_BACKUP_PATH)
          --allow-kinds <목록>       허용할 유형만 제한 (쉼표 구분, 예: 독서노트,성경공부)
                                     (환경변수: PILGRIM_ALLOW_KINDS)
          --deny-kinds <목록>        제외할 유형 지정 (쉼표 구분, 예: 일기)
                                     (환경변수: PILGRIM_DENY_KINDS)
          --allow-notebooks <목록>   허용할 노트북만 제한 (쉼표 구분, 노트북 없음은 __none__)
                                     (환경변수: PILGRIM_ALLOW_NOTEBOOKS)
          --deny-notebooks <목록>    제외할 노트북 지정 (쉼표 구분)
                                     (환경변수: PILGRIM_DENY_NOTEBOOKS)
          -h, --help                 도움말 출력

        옵션을 생략하면 Mac에 설치된 Pilgrim Journal 앱의 저장소를 자동으로 찾으며 전체 글을 읽기 전용으로 제공합니다.
        """
    writeStderr(usage)
}

do {
    let options = try parseOptions(
        arguments: CommandLine.arguments,
        environment: ProcessInfo.processInfo.environment
    )
    if options.showHelp {
        printUsage()
        exit(0)
    }

    let policy = AccessPolicy(
        allowedKinds: options.allowKinds.isEmpty ? nil : options.allowKinds,
        deniedKinds: options.denyKinds,
        allowedNotebooks: options.allowNotebooks.isEmpty ? nil : options.allowNotebooks,
        deniedNotebooks: options.denyNotebooks
    )

    let locator = PilgrimStoreLocator()
    let reader = ReadOnlyStoreReader()
    let storePath = options.storePath
    let backupPath = options.backupPath

    let server = MCPServer(policy: policy) {
        let source = try locator.resolve(
            explicitStorePath: storePath,
            explicitBackupPath: backupPath
        )
        return try reader.load(from: source)
    }

    while let line = readLine(strippingNewline: true) {
        if let response = server.handleLine(line) {
            if let data = (response + "\n").data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
            fflush(stdout)
        }
    }
} catch {
    writeStderr("PilgrimMCP 오류: \(error.localizedDescription)")
    exit(1)
}
