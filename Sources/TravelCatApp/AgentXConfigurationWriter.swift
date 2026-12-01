import Foundation
import CryptoKit

struct AgentXConfigurationSnapshot: Codable, Equatable {
    let appID: String
    let revision: Int
    let application: AgentXApplication
    let instances: [AgentXInstance]
}
struct AgentXConfigurationCommand: Codable, Equatable {
    static let maximumBytes = 640_000
    enum Operation: String, Codable {
        case renameApplication, addInstance, updateInstance, saveWorkflowDraft, publishWorkflow, saveExperienceDraft, publishExperience
    }
    var requestID: String
    var expectedRevision: Int
    var operation: Operation
    var name: String? = nil
    var instance: AgentXInstance? = nil
    var workflowDraft: AgentXWorkflowDefinition? = nil
    var experienceDraft: AgentXAppExperience? = nil
}
enum AgentXConfigurationError: Error, LocalizedError {
    case conflict(AgentXConfigurationSnapshot), duplicateRequest, unavailable, notFound, invalid(String), busy
    var errorDescription: String? {
        switch self {
        case .conflict: return "配置已更新，请保留草稿并重新加载。"
        case .duplicateRequest: return "请求标识已被不同命令使用。"
        case .unavailable: return "配置写入服务不可用。"
        case .notFound: return "应用未移交配置写入服务。"
        case .invalid(let message): return message
        case .busy: return "实例正在运行，请等待结束后修改。"
        }
    }
}
struct AgentXConfigurationMetadata: Codable {
    struct Receipt: Codable { let digest: String; let snapshot: AgentXConfigurationSnapshot }
    static let maximumBytes = 8 * 1024 * 1024
    var version = 1
    var appID: String
    var revision = 0
    var receipts: [String: Receipt] = [:]
    func validate(appID: String) throws {
        guard version == 1, self.appID == appID, revision == receipts.count, receipts.count <= 1024,
              Set(receipts.values.map { $0.snapshot.revision }).count == receipts.count,
              receipts.allSatisfy({ key, receipt in
                  !key.isEmpty && key.utf8.count <= 128 && receipt.digest.count == 64 && receipt.digest.allSatisfy(\.isHexDigit) &&
                  receipt.snapshot.appID == appID && receipt.snapshot.application.id == appID && receipt.snapshot.application.kind == .chat &&
                  receipt.snapshot.revision > 0 && receipt.snapshot.revision <= revision && receipt.snapshot.instances.allSatisfy({ $0.appID == appID })
              }), try JSONEncoder().encode(self).count <= Self.maximumBytes else { throw AgentXError.corrupt }
    }
}

/// The root lease is retained for the entire lifetime of this command service.
@MainActor
final class AgentXConfigurationWriter {
    typealias Snapshot = AgentXConfigurationSnapshot
    typealias Command = AgentXConfigurationCommand
    typealias Failure = AgentXConfigurationError
    private let repository: AgentXRepository
    private let lease: AgentXWriterRootLease
    var rootLease: AgentXWriterRootLease { lease }
    private let appIDs: Set<String>
    private let isInstanceBusy: (String) -> Bool
    private var closed = false
    var didChange: ((Snapshot) -> Void)?

    init(root: URL, lease: AgentXWriterRootLease, appIDs: Set<String>, isInstanceBusy: @escaping (String) -> Bool) throws {
        try lease.requireRoot(root)
        self.repository = AgentXRepository(root: root)
        self.lease = lease
        self.isInstanceBusy = isInstanceBusy
        let state = try repository.load(includePilotRuns: false, configurationLease: lease)
        self.appIDs = Set(state.apps.filter { appIDs.contains($0.id) && $0.kind == .chat }.map(\.id))
        for id in self.appIDs.sorted() {
            if try repository.configurationMetadata(appID: id) == nil {
                try repository.saveConfiguration(state, metadata: .init(appID: id), lease: lease)
            }
        }
    }
    func owns(appID: String) -> Bool { appIDs.contains(appID) }
    func close() { closed = true }
    func snapshot(appID: String) throws -> Snapshot {
        try available(appID)
        let state = try repository.load(includePilotRuns: false, configurationLease: lease)
        guard let metadata = try repository.configurationMetadata(appID: appID) else { throw Failure.unavailable }
        return try snapshot(state, appID: appID, revision: metadata.revision)
    }
    private func available(_ appID: String) throws {
        guard !closed else { throw Failure.unavailable }
        try lease.requireRoot(repository.root)
        guard owns(appID: appID) else { throw Failure.notFound }
    }
    private func snapshot(_ state: AgentXState, appID: String, revision: Int) throws -> Snapshot {
        guard let application = state.apps.first(where: { $0.id == appID && $0.kind == .chat }) else { throw Failure.notFound }
        return .init(appID: appID, revision: revision, application: application, instances: state.instances.filter { $0.appID == appID })
    }
    func execute(appID: String, command: Command) throws -> Snapshot {
        try available(appID)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(command)
        guard data.count <= Command.maximumBytes, !command.requestID.isEmpty, command.requestID.utf8.count <= 128,
              !command.requestID.contains(where: { $0.isNewline || $0 == "\0" }), command.expectedRevision >= 0 else { throw Failure.invalid("请求标识、版本或命令大小无效。") }
        var state = try repository.load(includePilotRuns: false, configurationLease: lease)
        guard var metadata = try repository.configurationMetadata(appID: appID) else { throw Failure.unavailable }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let previous = metadata.receipts[command.requestID] {
            guard previous.digest == digest else { throw Failure.duplicateRequest }
            return previous.snapshot
        }
        let current = try snapshot(state, appID: appID, revision: metadata.revision)
        guard command.expectedRevision == metadata.revision else { throw Failure.conflict(current) }
        guard metadata.receipts.count < 1024, metadata.revision < Int.max else { throw Failure.invalid("配置收据容量已满，写入已停止；请由宿主管理归档。") }
        guard let index = state.apps.firstIndex(where: { $0.id == appID }) else { throw Failure.notFound }
        let supplied = [command.name != nil, command.instance != nil, command.workflowDraft != nil, command.experienceDraft != nil]
        let required: [Bool]
        switch command.operation {
        case .renameApplication: required = [true, false, false, false]
        case .addInstance, .updateInstance: required = [false, true, false, false]
        case .saveWorkflowDraft: required = [false, false, true, false]
        case .saveExperienceDraft: required = [false, false, false, true]
        case .publishWorkflow, .publishExperience: required = [false, false, false, false]
        }
        guard supplied == required else { throw Failure.invalid("命令包含缺失或不适用的参数。") }
        do {
            switch command.operation {
            case .renameApplication:
                let name = command.name!.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.utf8.count <= 256 else { throw Failure.invalid("应用名称为空或过长。") }
                state.apps[index].name = name
            case .addInstance, .updateInstance:
                let instance = command.instance!
                guard instance.appID == appID, !instance.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid("实例必须属于当前应用且名称不能为空。") }
                guard state.providers.contains(where: { $0.id == instance.providerID && $0.enabled && $0.enabledModels.contains(instance.model) }),
                      let definition = state.definitions.first(where: { $0.id == instance.definitionID }) else { throw Failure.invalid("实例必须引用已启用模型和已发布定义。") }
                _ = try definition.publishedDocument(revision: instance.definitionRevision)
                if let choice = instance.conversationModel {
                    guard state.providers.contains(where: { $0.id == choice.providerID && $0.enabled && $0.enabledModels.contains(choice.model) }) else { throw Failure.invalid("会话模型必须启用。") }
                }
                let existing = state.instances.firstIndex(where: { $0.id == instance.id })
                if command.operation == .addInstance {
                    guard existing == nil else { throw Failure.invalid("实例标识已存在。") }
                    state.instances.append(instance)
                } else {
                    guard let existing, state.instances[existing].appID == appID else { throw Failure.invalid("实例不属于当前应用。") }
                    guard !isInstanceBusy(instance.id) else { throw Failure.busy }
                    state.instances[existing] = instance
                }
            case .saveWorkflowDraft:
                try command.workflowDraft!.validate(appID: appID, instances: state.instances, requireRunnable: false)
                var workflow = state.apps[index].workflow ?? .init()
                workflow.draft = command.workflowDraft; state.apps[index].workflow = workflow
            case .publishWorkflow:
                guard var workflow = state.apps[index].workflow, let draft = workflow.draft else { throw Failure.invalid("请先保存工作流草稿。") }
                try draft.validate(appID: appID, instances: state.instances)
                let maximum = workflow.revisions.map(\.number).max() ?? 0
                guard maximum < Int.max else { throw Failure.invalid("发布版本已达上限。") }
                let number = maximum + 1
                workflow.revisions.append(.init(number: number, definition: draft, publishedAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))))
                workflow.publishedRevision = number; state.apps[index].workflow = workflow
            case .saveExperienceDraft:
                try command.experienceDraft!.validate(appID: appID, instances: state.instances, providers: state.providers, requireRunnable: false)
                var experience = state.apps[index].experience ?? .init()
                experience.draft = command.experienceDraft; state.apps[index].experience = experience
            case .publishExperience:
                guard var experience = state.apps[index].experience, let draft = experience.draft else { throw Failure.invalid("请先保存应用草稿。") }
                try draft.validate(appID: appID, instances: state.instances, providers: state.providers, requireRunnable: true)
                let maximum = experience.revisions.map(\.number).max() ?? 0
                guard maximum < Int.max else { throw Failure.invalid("发布版本已达上限。") }
                let number = maximum + 1
                experience.revisions.append(.init(number: number, configuration: draft, publishedAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))))
                experience.publishedRevision = number; state.apps[index].experience = experience
            }
            try repository.validate(state)
            metadata.revision += 1
            let result = try snapshot(state, appID: appID, revision: metadata.revision)
            metadata.receipts[command.requestID] = .init(digest: digest, snapshot: result)
            guard try encoder.encode(metadata).count <= AgentXConfigurationMetadata.maximumBytes else { throw Failure.invalid("配置收据容量已满，写入已停止。") }
            do { try repository.saveConfiguration(state, metadata: metadata, lease: lease) }
            catch AgentXError.invalid(let message) { throw Failure.invalid(message) }
            catch let error as AgentXDefinitionError { throw Failure.invalid(error.localizedDescription) }
            catch { throw Failure.unavailable }
            didChange?(result)
            return result
        } catch let error as Failure { throw error }
        catch { throw Failure.invalid(error.localizedDescription) }
    }
}
