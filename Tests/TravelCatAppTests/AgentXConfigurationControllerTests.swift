import XCTest
@testable import TravelCatApp

@MainActor
final class AgentXConfigurationControllerTests: XCTestCase {
    private func fixture() throws -> (URL, AgentXController, AgentXWriterRootLease, AgentXConfigurationWriter) {
        let root = URL(fileURLWithPath: "/private/tmp/AgentXConfigurationController-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = AgentXRepository(root: root)
        var state = AgentXState()
        state.apps += [.init(id: "chat", name: "Chat", kind: .chat), .init(id: "other", name: "Other", kind: .chat)]
        state.providers = [.init(id: "provider", name: "Provider", baseURL: "https://example.invalid/v1", models: ["model", "second"])]
        state.definitions = [.init(id: "definition", name: "Role", prompt: "Test only")]
        state.instances = [.init(id: "member", name: "Member", appID: "chat", definitionID: "definition", providerID: "provider", model: "model")]
        try repository.save(state)
        let controller = AgentXController(repository: repository, credentials: AgentXTestCredentials(), respond: { _, _, _, _ in "unused" }, autoRefreshCatalogs: false)
        XCTAssertTrue(controller.isLoaded)
        let lease = try AgentXWriterRootLease(root: root)
        let writer = try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat"], isInstanceBusy: { _ in false })
        return (root, controller, lease, writer)
    }

    func testOwnedConfigurationWithoutAttachedHostRejectsInsteadOfReportingSuccess() throws {
        let (_, controller, _, writer) = try fixture()
        let before = try writer.snapshot(appID: "chat")
        XCTAssertThrowsError(try controller.updateInstance(id: "member", name: "Offline edit", appID: "chat", definitionID: "definition", providerID: "provider", model: "model"))
        XCTAssertEqual(try writer.snapshot(appID: "chat"), before)
        XCTAssertEqual(controller.state.instances.first?.name, "Member")
    }

    func testNavigationAfterExternalCommandRefreshesOwnedConfiguration() throws {
        let (_, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        writer.didChange = nil // emulate a delayed client notification, not a second root writer
        _ = try writer.execute(appID: "chat", command: .init(requestID: "external", expectedRevision: 0, operation: .renameApplication, name: "Current"))
        try controller.setFrontSkin(.simple)
        XCTAssertEqual(controller.state.apps.first { $0.id == "chat" }?.name, "Current")
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.name, "Current")
    }

    func testLeaseCannotAuthorizeAnotherOrReplacedPhysicalDirectory() throws {
        let (root, _, lease, _) = try fixture()
        XCTAssertNoThrow(try lease.requireRoot(root))
        XCTAssertThrowsError(try lease.requireRoot(root.deletingLastPathComponent()))
        let moved = root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try lease.requireRoot(root))
    }
}

extension AgentXConfigurationControllerTests {
    func testAttachedControllerUsesCommandsAndRejectsStaleEditorVersion() throws {
        let (_, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        let openedAt = try XCTUnwrap(controller.configurationRevision(for: "chat"))
        _ = try writer.execute(appID: "chat", command: .init(requestID: "outside", expectedRevision: 0, operation: .renameApplication, name: "External"))
        XCTAssertEqual(controller.configurationRevision(for: "chat"), 1)
        XCTAssertThrowsError(try controller.updateInstance(id: "member", name: "Stale", appID: "chat", definitionID: "definition", providerID: "provider", model: "model", expectedConfigurationRevision: openedAt))
        XCTAssertEqual(try writer.snapshot(appID: "chat").instances.first?.name, "Member")
        try controller.updateInstance(id: "member", name: "Saved", appID: "chat", definitionID: "definition", providerID: "provider", model: "model", expectedConfigurationRevision: 1)
        XCTAssertEqual(try writer.snapshot(appID: "chat").instances.first?.name, "Saved")
        XCTAssertEqual(controller.configurationRevision(for: "chat"), 2)
        try controller.selectConversationModel(instanceID: "member", providerID: "provider", model: "second")
        XCTAssertEqual(try writer.snapshot(appID: "chat").instances.first?.conversationModel?.model, "second")
        try controller.clearConversationModel(instanceID: "member")
        XCTAssertNil(try writer.snapshot(appID: "chat").instances.first?.conversationModel)
        writer.close()
        XCTAssertThrowsError(try controller.renameApplication("chat", name: "After close"))
    }

    func testDraftPublicationAndCachedEditorRevisionDoNotRebaseOnExternalChange() throws {
        let (_, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        let draft = AgentXWorkflowDefinition(name: "Flow", steps: [.init(id: "step", name: "Step", instanceID: "member", instruction: "Work")])
        try controller.saveWorkflowDraft(appID: "chat", definition: draft, expectedDraft: nil, expectedConfigurationRevision: 0)
        _ = try writer.execute(appID: "chat", command: .init(requestID: "external", expectedRevision: 1, operation: .renameApplication, name: "Renamed"))
        XCTAssertThrowsError(try controller.publishWorkflow(appID: "chat", expectedConfigurationRevision: 1))
        XCTAssertNil(try writer.snapshot(appID: "chat").application.workflow?.published)
        try controller.publishWorkflow(appID: "chat", expectedConfigurationRevision: 2)
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.workflow?.revisions.count, 1)
        let experience = AgentXAppExperience()
        try controller.saveExperienceDraft(appID: "chat", configuration: experience, expectedDraft: nil, expectedConfigurationRevision: 3)
        try controller.publishExperience(appID: "chat", expectedConfigurationRevision: 4)
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.experience?.revisions.count, 1)
        let cached = AgentXExperienceEditSession(configuration: experience, expected: experience, baseline: experience, configurationRevision: 4)
        let reopened = try JSONDecoder().decode(AgentXExperienceEditSession.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(reopened.configurationRevision, 4)
    }

    func testLegacyLifecycleGateRejectsConfigurationOwnedApplication() throws {
        let (root, _, _, _) = try fixture()
        XCTAssertThrowsError(try AgentXPilot.requireDesktopOwnership("chat", at: root))
    }

    func testConfigurationRoutesRejectMalformedRequestsAndReturnConflictSnapshot() throws {
        let (root, _, lease, writer) = try fixture()
        let routes = AgentXConfigurationRoutes(writer: writer)
        XCTAssertEqual(routes.handle(method: "GET", appID: "chat", body: Data()).0, 200)
        let invalidGet = routes.handle(method: "GET", appID: "chat", body: Data("{}".utf8))
        XCTAssertEqual(invalidGet.0, 400)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: invalidGet.1) as? [String: String])?["error"], "invalid_configuration_request")
        XCTAssertEqual(routes.handle(method: "GET", appID: "other", body: Data()).0, 404)
        for text in [#"{"requestID":"x","operation":"renameApplication","expectedRevision":0.0,"name":"New"}"#,
                     #"{"requestID":"x","operation":"renameApplication","expectedRevision":0e0,"name":"New"}"#,
                     #"{"requestID":"x","operation":"renameApplication","expectedRevision":true,"name":"New"}"#,
                     #"{"requestID":"x","operation":"renameApplication","expectedRevision":0,"name":"New","extra":true}"#,
                     #"{"requestID":"x","operation":"renameApplication","expectedRevision":0,"name":"New","name":"Duplicate"}"#] {
            XCTAssertEqual(routes.handle(method: "POST", appID: "chat", body: Data(text.utf8)).0, 400, text)
        }
        let first = try JSONEncoder().encode(AgentXConfigurationCommand(requestID: "one", expectedRevision: 0, operation: .renameApplication, name: "New"))
        XCTAssertEqual(routes.handle(method: "POST", appID: "chat", body: first).0, 200)
        XCTAssertEqual(routes.handle(method: "POST", appID: "chat", body: first).0, 200)
        let stale = try JSONEncoder().encode(AgentXConfigurationCommand(requestID: "two", expectedRevision: 0, operation: .renameApplication, name: "Old"))
        let conflict = routes.handle(method: "POST", appID: "chat", body: stale)
        XCTAssertEqual(conflict.0, 409)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: conflict.1) as? [String: Any])
        XCTAssertEqual(fields["error"] as? String, "revision_conflict")
        XCTAssertEqual((fields["snapshot"] as? [String: Any])?["revision"] as? Int, 1)
        writer.close()
        XCTAssertEqual(routes.handle(method: "POST", appID: "chat", body: first).0, 503)

        let busyWriter = try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat"], isInstanceBusy: { _ in true })
        defer { busyWriter.close() }
        let snapshot = try busyWriter.snapshot(appID: "chat")
        let member = try XCTUnwrap(snapshot.instances.first)
        let busyCommand = try JSONEncoder().encode(AgentXConfigurationCommand(requestID: "busy", expectedRevision: snapshot.revision,
            operation: .updateInstance, instance: member))
        let busy = AgentXConfigurationRoutes(writer: busyWriter).handle(method: "POST", appID: "chat", body: busyCommand)
        XCTAssertEqual(busy.0, 409)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: busy.1) as? [String: String])?["error"], "instance_busy")
        XCTAssertEqual(try busyWriter.snapshot(appID: "chat"), snapshot)
    }
}

extension AgentXConfigurationControllerTests {
    func testConfigurationOwnershipRequiresExplicitRecognizedMarker() throws {
        let marker: [String: Any] = ["version": 2, "root": "/private/tmp/config-parser-only", "writer": "desktop",
            "apps": [["appID": "chat", "configurationStore": "commands-v1"]]]
        let parsed = try AgentXPilot.Configuration(data: JSONSerialization.data(withJSONObject: marker))
        XCTAssertTrue(parsed.apps[0].usesConfigurationCommands)
        var legacy = marker
        legacy["apps"] = [["appID": "chat"]]
        XCTAssertFalse(try AgentXPilot.Configuration(data: JSONSerialization.data(withJSONObject: legacy)).apps[0].usesConfigurationCommands)
        var invalid = marker
        invalid["apps"] = [["appID": "chat", "configurationStore": "unknown"]]
        XCTAssertThrowsError(try AgentXPilot.Configuration(data: JSONSerialization.data(withJSONObject: invalid)))
    }
}

extension AgentXConfigurationControllerTests {
    func testCommittedDraftCanReplayAfterSnapshotReadFailure() throws {
        for workflow in [true, false] {
            let (root, controller, _, writer) = try fixture()
            try controller.attachConfigurationWriter(writer)
            let callback = writer.didChange
            let metadata = root.appendingPathComponent("apps/chat/.agentx-config-state.json")
            var failedOnce = false
            writer.didChange = { snapshot in
                callback?(snapshot)
                if !failedOnce {
                    failedOnce = true
                    try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: metadata.path)
                }
            }
            let draft = AgentXWorkflowDefinition(name: "Pending", steps: [.init(name: "Step", instanceID: "member", instruction: "Work")])
            func save() throws {
                if workflow { try controller.saveWorkflowDraft(appID: "chat", definition: draft, expectedDraft: nil, expectedConfigurationRevision: 0) }
                else { try controller.saveExperienceDraft(appID: "chat", configuration: AgentXAppExperience(), expectedDraft: nil, expectedConfigurationRevision: 0) }
            }
            XCTAssertThrowsError(try save())
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
            XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 1)
            XCTAssertNoThrow(try save(), "The already committed request must replay despite the editor's old expectedDraft")
            XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 1)
            XCTAssertNoThrow(try controller.renameApplication("chat", name: "After retry"))
        }
    }

    func testAdvertisedOwnershipBlocksLegacySaveBeforeFirstActivation() throws {
        let root = URL(fileURLWithPath: "/private/tmp/AgentXConfigurationActivation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = AgentXRepository(root: root)
        var state = AgentXState(); state.apps.append(.init(id: "chat", name: "Chat", kind: .chat))
        try repository.save(state)
        let marker: [String: Any] = ["version": 2, "root": root.path, "writer": "desktop", "apps": [["appID": "chat", "configurationStore": "commands-v1"]]]
        try JSONSerialization.data(withJSONObject: marker).write(to: root.appendingPathComponent(".agentxd-pilot.json"))
        try withExtendedLifetime(AgentXWriterRootLease(root: root)) { _ in
            XCTAssertThrowsError(try repository.save(state), "Opt-in must fence legacy saves even before sidecars are first written")
        }
    }
}

extension AgentXConfigurationControllerTests {
    func testExplicitReloadRefreshesVersionWithoutDiscardingUnsavedEditorCache() throws {
        let (_, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        writer.didChange = nil
        let cached = Data("unsaved-editor-data".utf8)
        controller.experienceEditorDrafts["chat"] = cached
        _ = try writer.execute(appID: "chat", command: .init(requestID: "external-reload", expectedRevision: 0, operation: .renameApplication, name: "Latest"))
        try controller.reloadConfiguration("chat")
        XCTAssertEqual(controller.configurationRevision(for: "chat"), 1)
        XCTAssertEqual(controller.state.apps.first { $0.id == "chat" }?.name, "Latest")
        XCTAssertEqual(controller.experienceEditorDrafts["chat"], cached)
    }
}


extension AgentXConfigurationControllerTests {
    func testApplicationNameEditorRetainsConflictAndReloadsExplicitly() throws {
        let (_, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        let editor = try AgentXApplicationNameEditor(controller: controller, appID: "chat")
        editor.name = "  "
        XCTAssertFalse(editor.canSave)
        editor.name = "My draft"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "rename-outside", expectedRevision: 0, operation: .renameApplication, name: "External"))
        XCTAssertFalse(editor.save())
        XCTAssertEqual(editor.name, "My draft")
        XCTAssertNotNil(editor.notice)
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.name, "External")
        editor.reload()
        XCTAssertEqual(editor.name, "External")
        XCTAssertFalse(editor.canSave)
        editor.name = "  Saved name  "
        XCTAssertTrue(editor.save())
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.name, "Saved name")
        XCTAssertNil(try writer.snapshot(appID: "chat").application.experience)
    }
}


extension AgentXConfigurationControllerTests {
    func testApplicationNameEditorReopensUnconfirmedRequestForExactRetry() throws {
        let (root, controller, _, writer) = try fixture()
        try controller.attachConfigurationWriter(writer)
        let metadata = root.appendingPathComponent("apps/chat/.agentx-config-state.json")
        let callback = writer.didChange
        var failedOnce = false
        writer.didChange = { snapshot in
            callback?(snapshot)
            if !failedOnce {
                failedOnce = true
                try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: metadata.path)
            }
        }
        do {
            let editor = try AgentXApplicationNameEditor(controller: controller, appID: "chat")
            editor.name = "Committed name"
            XCTAssertFalse(editor.save())
        } // closing the sheet discards its view model
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 1)
        let reopened = try AgentXApplicationNameEditor(controller: controller, appID: "chat")
        XCTAssertTrue(reopened.canSave, "An uncertain committed rename must remain retryable after reopening")
        XCTAssertTrue(reopened.save())
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 1, "Retry must reuse the original receipt")
        XCTAssertNoThrow(try controller.renameApplication("chat", name: "Following edit"))
    }
}
