import AwenKit
import SwiftUI

// MARK: - Agent Profile Sheet

struct AgentProfileSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let agent: Actor

    @State private var isLoadingProfile = true
    @State private var loadError: String?
    @State private var isTogglingPause = false
    @State private var showEditSheet = false
    @State private var automationCount: Int?
    @State private var channelOverrideCount: Int?

    private var profile: AgentProfile? {
        store.agentProfilesById[agent.id]
    }

    private var isPaused: Bool {
        store.isAgentPaused(agent.id)
    }

    private var isWorking: Bool {
        store.isAgentWorking(agent.id)
    }

    private var canManage: Bool {
        store.canManageAgent(agent) && !agent.isRevoked
    }

    private var ownerActor: Actor? {
        guard let ownerId = agent.ownerActorId, !ownerId.isEmpty else { return nil }
        return store.actorsById[ownerId]
    }

    private var effectiveTools: [String] {
        profile?.effectiveAllowedTools ?? AgentDefaults.defaultAllowedTools
    }

    private var toolsSummaryLabel: String {
        guard let profile else { return "Safe default set" }
        if profile.isUsingDefaultAllowedTools {
            return "Safe default set"
        }
        let tools = profile.effectiveAllowedTools
        return tools.isEmpty ? "All tools denied" : "Custom (\(tools.count))"
    }

    var body: some View {
        NavigationStack {
            List {
                // Header
                Section {
                    HStack(spacing: 14) {
                        Circle()
                            .fill(Color.cyan.opacity(0.22))
                            .frame(width: 52, height: 52)
                            .overlay(
                                Image(systemName: "cpu")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.cyan)
                            )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(agent.displayName)
                                    .font(.headline)
                                AgentAIBadge()
                                if isPaused {
                                    AgentPausedBadge()
                                }
                            }
                            Text("@\(agent.handle)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if agent.isRevoked {
                        Label("This agent has been revoked and can no longer act.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else if isPaused {
                        Label("Paused — won't reply, set live status, or run automations until resumed.", systemImage: "pause.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    if let loadError {
                        Label(loadError, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    if !agent.isRevoked {
                        Button {
                            dismiss()
                            Task { await store.openDM(with: agent) }
                        } label: {
                            Label("Message \(agent.displayName)", systemImage: "bubble.left")
                        }
                    }
                }

                // Details
                Section("Configuration") {
                    LabeledContent("Owner") {
                        if let owner = ownerActor {
                            Text("\(owner.displayName) (@\(owner.handle))")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(agent.ownerActorId ?? "—")
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("State") {
                        if agent.isRevoked {
                            Text("Revoked")
                                .foregroundStyle(.red)
                        } else if isPaused {
                            Text("Paused")
                                .foregroundStyle(.orange)
                        } else if isWorking {
                            Text("Working")
                                .foregroundStyle(.green)
                        } else {
                            Text("Active")
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Autonomy") {
                        if isLoadingProfile && profile == nil {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(AgentAutonomy.displayName(for: profile?.autonomy))
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Send Mode") {
                        if isLoadingProfile && profile == nil {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(AgentSendMode.displayName(for: profile?.sendMode))
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Runtime") {
                        if isLoadingProfile && profile == nil {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(AgentRuntime.displayName(for: profile?.runtime))
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Model") {
                        if isLoadingProfile && profile == nil {
                            ProgressView().controlSize(.small)
                        } else if let model = profile?.model, !model.isEmpty {
                            Text(model)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Workspace default")
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Daily Turn Budget") {
                        if isLoadingProfile && profile == nil {
                            ProgressView().controlSize(.small)
                        } else if let budget = profile?.dailyTurnBudget {
                            Text("\(budget) turns / day")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Unlimited")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Instructions
                Section("Role & Instructions") {
                    if isLoadingProfile && profile == nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading instructions…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if let instructions = profile?.instructions.trimmingCharacters(in: .whitespacesAndNewlines),
                              !instructions.isEmpty {
                        Text(instructions)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    } else {
                        Text("No instructions configured yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                // Allowed Tools
                Section {
                    if effectiveTools.isEmpty {
                        Text("No tools enabled.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(effectiveTools, id: \.self) { toolId in
                            let option = AgentDefaults.toolOptions.first { $0.id == toolId }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(option?.label ?? toolId)
                                        .font(.subheadline)
                                    Spacer()
                                    Text(toolId)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                if let desc = option?.description {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                } header: {
                    HStack {
                        Text("Allowed Tools")
                        Spacer()
                        Text(toolsSummaryLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textCase(nil)
                    }
                }

                // Owner / Admin Controls
                if canManage {
                    Section("Manage Agent") {
                        Button {
                            showEditSheet = true
                        } label: {
                            Label("Edit Profile & Tools", systemImage: "slider.horizontal.3")
                        }
                        .disabled(isLoadingProfile && profile == nil)

                        Button {
                            Task { await togglePause() }
                        } label: {
                            HStack {
                                Label(
                                    isPaused ? "Resume Agent" : "Pause Agent",
                                    systemImage: isPaused ? "play.circle" : "pause.circle"
                                )
                                .foregroundStyle(isPaused ? .green : .orange)
                                Spacer()
                                if isTogglingPause {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(isTogglingPause)

                        NavigationLink {
                            AgentChannelAutonomyView(agent: agent) { count in
                                channelOverrideCount = count
                            }
                        } label: {
                            HStack {
                                Label("Channel Autonomy", systemImage: "number.circle")
                                Spacer()
                                if let channelOverrideCount, channelOverrideCount > 0 {
                                    Text("\(channelOverrideCount) override\(channelOverrideCount == 1 ? "" : "s")")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        NavigationLink {
                            AgentAutomationsView(agent: agent) { count in
                                automationCount = count
                            }
                        } label: {
                            HStack {
                                Label("Automations", systemImage: "calendar.badge.clock")
                                Spacer()
                                if let automationCount {
                                    Text("\(automationCount)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .tint(.primary)
            .navigationTitle("Agent Profile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if canManage {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Edit") {
                            showEditSheet = true
                        }
                        .disabled(isLoadingProfile && profile == nil)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: agent.id) {
                await refreshProfile()
            }
            .sheet(isPresented: $showEditSheet) {
                AgentEditSheetView(agent: agent, initialProfile: profile)
            }
        }
    }

    private func refreshProfile() async {
        isLoadingProfile = true
        loadError = nil
        defer { isLoadingProfile = false }
        do {
            _ = try await store.loadAgentProfile(actorId: agent.id)
        } catch {
            loadError = error.localizedDescription
        }
        if canManage, let list = try? await store.listAutomations(agentActorId: agent.id) {
            automationCount = list.count
        }
        if canManage, let autonomyList = try? await store.listAgentAutonomy(actorId: agent.id) {
            channelOverrideCount = autonomyList.overrides.count
        }
    }

    private func togglePause() async {
        isTogglingPause = true
        loadError = nil
        defer { isTogglingPause = false }
        let nextEnabled = isPaused
        do {
            _ = try await store.updateAgentProfile(
                actorId: agent.id,
                patch: AgentProfilePatch(enabled: nextEnabled)
            )
            store.showNotice(nextEnabled ? "\(agent.displayName) resumed." : "\(agent.displayName) paused.")
        } catch {
            loadError = error.localizedDescription
        }
    }
}

// MARK: - Edit Agent Profile Sheet

struct AgentEditSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let agent: Actor
    let initialProfile: AgentProfile?

    @State private var instructions: String = ""
    @State private var autonomy: AgentAutonomy = .onRequest
    @State private var sendMode: AgentSendMode = .draft
    @State private var runtime: AgentRuntime = .hosted
    @State private var model: String = ""
    @State private var enabled: Bool = true
    @State private var dailyTurnBudgetText: String = ""
    @State private var useDefaultTools: Bool = true
    @State private var selectedTools: Set<String> = Set(AgentDefaults.defaultAllowedTools)
    @State private var customToolName: String = ""

    @State private var isSaving = false
    @State private var saveError: String?

    private var extraCustomTools: [String] {
        let known = Set(AgentDefaults.toolOptions.map(\.id))
        return selectedTools.filter { !known.contains($0) }.sorted()
    }

    var body: some View {
        NavigationStack {
            Form {
                if let saveError {
                    Section {
                        Label(saveError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Toggle("Agent Enabled", isOn: $enabled)
                        .tint(.green)
                } footer: {
                    Text(
                        enabled
                            ? "Active agents respond to triggers, set live status, and run scheduled automations."
                            : "Paused agents stay in channels but cannot reply, set working status, or run automations."
                    )
                }

                Section("Role & Instructions") {
                    ZStack(alignment: .topLeading) {
                        if instructions.isEmpty {
                            Text("Describe this agent's role, tone, and guidelines…")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $instructions)
                            .frame(minHeight: 110)
                    }
                }

                Section {
                    Picker("Autonomy", selection: $autonomy) {
                        ForEach(AgentAutonomy.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }

                    Picker("Send Mode", selection: $sendMode) {
                        ForEach(AgentSendMode.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }

                    Picker("Runtime", selection: $runtime) {
                        ForEach(AgentRuntime.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                } header: {
                    Text("Behavior")
                } footer: {
                    Text("\(autonomy.summaryDescription) \(sendMode.summaryDescription)")
                }

                Section {
                    TextField("Workspace default", text: $model)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button("Workspace Default") {
                                model = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            ForEach(AgentDefaults.modelSuggestions, id: \.self) { suggestion in
                                Button(suggestion) {
                                    model = suggestion
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    TextField("Daily turn budget (blank = unlimited)", text: $dailyTurnBudgetText)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                } header: {
                    Text("Model & Budget")
                } footer: {
                    Text("Use a provider-prefixed model name such as anthropic/claude-opus-5-5. Leave blank for the workspace default.")
                }

                Section {
                    Toggle("Use safe default tool set", isOn: $useDefaultTools)
                        .tint(.green)
                        .onChange(of: useDefaultTools) { _, isDefault in
                            if isDefault {
                                selectedTools = Set(AgentDefaults.defaultAllowedTools)
                            }
                        }

                    if useDefaultTools {
                        Text(AgentDefaults.defaultAllowedTools.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(AgentDefaults.toolOptions) { option in
                            Toggle(isOn: Binding(
                                get: { selectedTools.contains(option.id) },
                                set: { isOn in
                                    if isOn {
                                        selectedTools.insert(option.id)
                                    } else {
                                        selectedTools.remove(option.id)
                                    }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(option.label)
                                            .font(.subheadline)
                                        if !option.defaultSafe {
                                            Text("Opt-in")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text(option.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .tint(.green)
                        }

                        ForEach(extraCustomTools, id: \.self) { tool in
                            HStack {
                                Text(tool)
                                    .font(.subheadline.monospaced())
                                Spacer()
                                Button(role: .destructive) {
                                    selectedTools.remove(tool)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        HStack {
                            TextField("Add custom tool name…", text: $customToolName)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                            Button("Add") {
                                let clean = customToolName.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !clean.isEmpty else { return }
                                selectedTools.insert(clean)
                                customToolName = ""
                            }
                            .disabled(customToolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        Button("Reset to Safe Defaults") {
                            selectedTools = Set(AgentDefaults.defaultAllowedTools)
                            useDefaultTools = true
                        }
                    }
                } header: {
                    Text("Allowed Tools")
                } footer: {
                    Text("Safe defaults include read, search, reply in thread, react, live status, and drafts. Opt-in tools such as posting directly or starting Syncs must be enabled explicitly.")
                }
            }
            .tint(.primary)
            .navigationTitle("Edit \(agent.displayName)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") {
                            Task { await save() }
                        }
                    }
                }
            }
            .onAppear {
                hydrate()
            }
        }
    }

    private func hydrate() {
        let prof = initialProfile ?? store.agentProfilesById[agent.id]
        instructions = prof?.instructions ?? ""
        autonomy = AgentAutonomy(rawValue: prof?.autonomy ?? "") ?? .onRequest
        sendMode = AgentSendMode(rawValue: prof?.sendMode ?? "") ?? .draft
        runtime = AgentRuntime(rawValue: prof?.runtime ?? "") ?? .hosted
        model = prof?.model ?? ""
        enabled = prof?.enabled ?? !store.isAgentPaused(agent.id)
        if let budget = prof?.dailyTurnBudget {
            dailyTurnBudgetText = String(budget)
        } else {
            dailyTurnBudgetText = ""
        }
        useDefaultTools = (prof?.allowedTools == nil)
        selectedTools = Set(prof?.effectiveAllowedTools ?? AgentDefaults.defaultAllowedTools)
    }

    private func save() async {
        saveError = nil
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelField: PatchField<String> = trimmedModel.isEmpty ? .clear : .set(trimmedModel)

        let trimmedBudget = dailyTurnBudgetText.trimmingCharacters(in: .whitespacesAndNewlines)
        let budgetField: PatchField<Int>
        if trimmedBudget.isEmpty {
            budgetField = .clear
        } else if let parsed = Int(trimmedBudget), parsed >= 0 {
            budgetField = .set(parsed)
        } else {
            saveError = "Daily turn budget must be a non-negative whole number."
            return
        }

        let orderedTools: [String] = {
            let knownOrder = AgentDefaults.toolOptions.map(\.id)
            let knownSelected = knownOrder.filter { selectedTools.contains($0) }
            let extras = selectedTools.filter { !knownOrder.contains($0) }.sorted()
            return knownSelected + extras
        }()

        let toolsField: PatchField<[String]> = useDefaultTools ? .clear : .set(orderedTools)

        let patch = AgentProfilePatch(
            instructions: instructions,
            model: modelField,
            autonomy: autonomy.rawValue,
            sendMode: sendMode.rawValue,
            runtime: runtime.rawValue,
            enabled: enabled,
            dailyTurnBudget: budgetField,
            allowedTools: toolsField
        )

        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await store.updateAgentProfile(actorId: agent.id, patch: patch)
            store.showNotice("Saved \(agent.displayName) settings.")
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Agent Automations List

struct AgentAutomationsView: View {
    @Environment(AppStore.self) private var store
    let agent: Actor
    var onCountChanged: ((Int) -> Void)?

    @State private var automations: [AgentAutomation] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var runningId: String?
    @State private var ranMessage: String?
    @State private var togglingId: String?
    @State private var showCreateSheet = false
    @State private var editingAutomation: AgentAutomation?

    private var isPaused: Bool {
        store.isAgentPaused(agent.id)
    }

    var body: some View {
        Group {
            if isLoading && automations.isEmpty {
                ProgressView("Loading automations…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if automations.isEmpty && errorText == nil {
                ContentUnavailableView {
                    Label("No Automations", systemImage: "calendar.badge.clock")
                } description: {
                    Text("Schedule recurring prompts for \(agent.displayName) to run in channels where it is a member.")
                } actions: {
                    Button {
                        showCreateSheet = true
                    } label: {
                        Label("New Automation", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    if isPaused {
                        Section {
                            Label("This agent is paused. Automations will not run until it is resumed.", systemImage: "pause.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }

                    if let ranMessage {
                        Section {
                            Label(ranMessage, systemImage: "checkmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        }
                    }

                    if let errorText {
                        Section {
                            Label(errorText, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    Section("Scheduled (\(automations.count))") {
                        ForEach(automations) { auto in
                            automationRow(auto)
                        }
                        .onDelete(perform: deleteAtOffsets)
                    }
                }
                .tint(.primary)
            }
        }
        .navigationTitle("Automations")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New Automation")
            }
            #else
            ToolbarItem(placement: .automatic) {
                Button {
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New Automation")
            }
            #endif
        }
        .task {
            await load()
        }
        .refreshable {
            await load()
        }
        .sheet(isPresented: $showCreateSheet) {
            AgentAutomationFormSheet(agent: agent, existing: nil) { saved in
                upsert(saved)
            }
        }
        .sheet(item: $editingAutomation) { auto in
            AgentAutomationFormSheet(agent: agent, existing: auto) { saved in
                upsert(saved)
            }
        }
    }

    @ViewBuilder
    private func automationRow(_ auto: AgentAutomation) -> some View {
        let channelLabel = store.channelsById[auto.channelId].map { $0.isDM ? $0.name : "#\($0.name)" } ?? auto.channelId

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(channelLabel)
                    .font(.subheadline.bold())
                Text(auto.schedule)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                Text(auto.timezone)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if !auto.enabled {
                    Text("Disabled")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.2), in: Capsule())
                        .foregroundStyle(.secondary)
                }
            }

            Text(auto.prompt)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(3)

            HStack(spacing: 12) {
                if auto.nextRunAt > 0 {
                    Label(
                        "Next: \(formatTimestamp(auto.nextRunAt))",
                        systemImage: "clock"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                if let lastRun = auto.lastRunAt, lastRun > 0 {
                    Text("Last: \(formatTimestamp(lastRun))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { await runNow(auto) }
                } label: {
                    if runningId == auto.id {
                        ProgressView().controlSize(.small)
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                            Text("Run Now")
                        }
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color("AccentColor"))
                .controlSize(.small)
                .disabled(runningId != nil || isPaused)

                Button {
                    editingAutomation = auto
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                        Text("Edit")
                    }
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .controlSize(.small)

                Button {
                    Task { await toggleEnabled(auto) }
                } label: {
                    if togglingId == auto.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(auto.enabled ? "Disable" : "Enable")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .controlSize(.small)
                .disabled(togglingId != nil)

                Spacer(minLength: 4)

                Button(role: .destructive) {
                    Task { await deleteAutomation(auto) }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Delete automation")
            }
        }
        .padding(.vertical, 4)
    }

    private func formatTimestamp(_ unix: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(
            date: .abbreviated,
            time: .shortened
        )
    }

    private func load() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            let list = try await store.listAutomations(agentActorId: agent.id)
            automations = list
            onCountChanged?(list.count)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func upsert(_ auto: AgentAutomation) {
        automations.removeAll { $0.id == auto.id }
        automations.append(auto)
        automations.sort { $0.createdAt < $1.createdAt }
        onCountChanged?(automations.count)
    }

    private func runNow(_ auto: AgentAutomation) async {
        runningId = auto.id
        errorText = nil
        ranMessage = nil
        defer { runningId = nil }
        do {
            let res = try await store.runAutomationNow(id: auto.id)
            upsert(res.automation)
            ranMessage = "Dispatched automation to \(agent.displayName)."
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func toggleEnabled(_ auto: AgentAutomation) async {
        togglingId = auto.id
        errorText = nil
        defer { togglingId = nil }
        do {
            let updated = try await store.updateAutomation(
                id: auto.id,
                patch: AgentAutomationPatch(enabled: !auto.enabled)
            )
            upsert(updated)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteAutomation(_ auto: AgentAutomation) async {
        errorText = nil
        do {
            try await store.deleteAutomation(id: auto.id)
            automations.removeAll { $0.id == auto.id }
            onCountChanged?(automations.count)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteAtOffsets(_ offsets: IndexSet) {
        let targets = offsets.map { automations[$0] }
        for target in targets {
            Task { await deleteAutomation(target) }
        }
    }
}

// MARK: - Create / Edit Automation Form Sheet

struct AgentAutomationFormSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let agent: Actor
    let existing: AgentAutomation?
    let onSaved: (AgentAutomation) -> Void

    @State private var channelId: String = ""
    @State private var schedule: String = "0 9 * * 1-5"
    @State private var timezone: String = TimeZone.current.identifier
    @State private var prompt: String = ""
    @State private var enabled: Bool = true
    @State private var isSaving = false
    @State private var isAddingMembership = false
    @State private var errorText: String?

    private var eligibleChannels: [Channel] {
        store.channels.filter { $0.archivedAt == nil && !$0.isDM }
    }

    private var needsChannelMembershipFix: Bool {
        guard let err = errorText?.lowercased() else { return false }
        return err.contains("member") && !channelId.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorText {
                    Section {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                        if needsChannelMembershipFix, let ch = store.channelsById[channelId] {
                            Button {
                                Task { await addAgentToChannel(ch) }
                            } label: {
                                HStack {
                                    Label("Add \(agent.displayName) to #\(ch.name)", systemImage: "person.badge.plus")
                                    Spacer()
                                    if isAddingMembership {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                            }
                            .disabled(isAddingMembership)
                        }
                    }
                }

                Section("Target Channel") {
                    if eligibleChannels.isEmpty {
                        Text("No channels available.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Channel", selection: $channelId) {
                            ForEach(eligibleChannels) { ch in
                                Text("#\(ch.name)").tag(ch.id)
                            }
                        }
                    }
                }

                Section {
                    TextField("Cron expression (e.g. 0 9 * * 1-5)", text: $schedule)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AgentDefaults.cronPresets) { preset in
                                Button(preset.label) {
                                    schedule = preset.schedule
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    TextField("Timezone (e.g. America/Chicago or UTC)", text: $timezone)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } header: {
                    Text("Schedule")
                } footer: {
                    Text("Standard 5-field cron syntax or macros (@hourly, @daily, @weekly).")
                }

                Section("Prompt") {
                    ZStack(alignment: .topLeading) {
                        if prompt.isEmpty {
                            Text("Summarize recent updates and post a digest…")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $prompt)
                            .frame(minHeight: 100)
                    }
                }

                Section {
                    Toggle("Enabled", isOn: $enabled)
                        .tint(.green)
                }
            }
            .tint(.primary)
            .navigationTitle(existing == nil ? "New Automation" : "Edit Automation")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(existing == nil ? "Create" : "Save") {
                            Task { await save() }
                        }
                        .disabled(
                            channelId.isEmpty
                                || schedule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
            }
            .onAppear {
                if let existing {
                    channelId = existing.channelId
                    schedule = existing.schedule
                    timezone = existing.timezone
                    prompt = existing.prompt
                    enabled = existing.enabled
                } else {
                    channelId = eligibleChannels.first(where: { $0.id == store.activeChannelId })?.id
                        ?? eligibleChannels.first?.id
                        ?? ""
                }
            }
        }
    }

    private func addAgentToChannel(_ channel: Channel) async {
        isAddingMembership = true
        defer { isAddingMembership = false }
        let ok = await store.addChannelMember(channelId: channel.id, actorId: agent.id)
        if ok {
            errorText = nil
            store.showNotice("Added \(agent.displayName) to #\(channel.name).")
        } else {
            errorText = store.errorMessage ?? "Couldn't add agent to channel."
        }
    }

    private func save() async {
        errorText = nil
        let cleanSchedule = schedule.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTimezone = timezone.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !channelId.isEmpty, !cleanSchedule.isEmpty, !cleanPrompt.isEmpty else { return }

        isSaving = true
        defer { isSaving = false }
        do {
            let saved: AgentAutomation
            if let existing {
                saved = try await store.updateAutomation(
                    id: existing.id,
                    patch: AgentAutomationPatch(
                        schedule: cleanSchedule,
                        timezone: cleanTimezone.isEmpty ? "UTC" : cleanTimezone,
                        channelId: channelId,
                        prompt: cleanPrompt,
                        enabled: enabled
                    )
                )
            } else {
                saved = try await store.createAutomation(
                    AgentAutomationCreate(
                        agentActorId: agent.id,
                        schedule: cleanSchedule,
                        timezone: cleanTimezone.isEmpty ? "UTC" : cleanTimezone,
                        channelId: channelId,
                        prompt: cleanPrompt,
                        enabled: enabled
                    )
                )
            }
            onSaved(saved)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Per-Channel Autonomy Overrides

struct AgentChannelAutonomyView: View {
    @Environment(AppStore.self) private var store
    let agent: Actor
    var onOverrideCountChanged: ((Int) -> Void)?

    @State private var overridesByChannelId: [String: String] = [:]
    @State private var privateMemberChannelIds: Set<String> = []
    @State private var profileAutonomy: String = AgentAutonomy.onRequest.rawValue
    @State private var isLoading = false
    @State private var savingChannelId: String?
    @State private var errorText: String?

    private var candidateChannels: [Channel] {
        store.channels
            .filter { ch in
                guard (ch.archivedAt ?? 0) == 0 else { return false }
                if ch.kind == "public" { return true }
                if ch.kind == "private" {
                    return privateMemberChannelIds.contains(ch.id) || overridesByChannelId[ch.id] != nil
                }
                return overridesByChannelId[ch.id] != nil
            }
            .sorted { a, b in
                let aHas = overridesByChannelId[a.id] != nil
                let bHas = overridesByChannelId[b.id] != nil
                if aHas != bHas { return aHas }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    var body: some View {
        Group {
            if isLoading && candidateChannels.isEmpty {
                ProgressView("Loading channel autonomy…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if candidateChannels.isEmpty && errorText == nil {
                ContentUnavailableView(
                    "No Channels",
                    systemImage: "number.circle",
                    description: Text("Add \(agent.displayName) to a channel to customize how proactive it is per channel.")
                )
            } else {
                List {
                    if let errorText {
                        Section {
                            Label(errorText, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    Section {
                        ForEach(candidateChannels) { ch in
                            channelRow(ch)
                        }
                    } header: {
                        Text("Channels (\(candidateChannels.count))")
                    } footer: {
                        Text("Profile default is \(AgentAutonomy.displayName(for: profileAutonomy)). Choose an option below to override how proactive \(agent.displayName) is in a specific channel.")
                    }
                }
                .tint(.primary)
            }
        }
        .navigationTitle("Channel Autonomy")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await load()
        }
        .refreshable {
            await load()
        }
    }

    @ViewBuilder
    private func channelRow(_ ch: Channel) -> some View {
        let currentOverride = overridesByChannelId[ch.id] ?? ""
        let effective = currentOverride.isEmpty ? profileAutonomy : currentOverride
        let isSaving = savingChannelId == ch.id

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: ch.isPrivate ? "lock.fill" : "number")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(ch.name)
                    .font(.subheadline.bold())
                if !currentOverride.isEmpty {
                    Text("Override")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.2), in: Capsule())
                        .foregroundStyle(.purple)
                }
                Spacer()
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            HStack {
                Text("Effective: \(AgentAutonomy.displayName(for: effective))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(
                    "Autonomy",
                    selection: Binding(
                        get: { overridesByChannelId[ch.id] ?? "" },
                        set: { newValue in
                            Task { await updateAutonomy(channelId: ch.id, nextValue: newValue) }
                        }
                    )
                ) {
                    Text("Default (\(AgentAutonomy.displayName(for: profileAutonomy)))").tag("")
                    ForEach(AgentAutonomy.allCases) { opt in
                        Text(opt.displayName).tag(opt.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(isSaving || agent.isRevoked)
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        if let prof = store.agentProfilesById[agent.id] {
            profileAutonomy = prof.autonomy
        }
        do {
            let list = try await store.listAgentAutonomy(actorId: agent.id)
            profileAutonomy = list.profileAutonomy
            var map: [String: String] = [:]
            for ov in list.overrides {
                map[ov.channelId] = ov.autonomy
            }
            overridesByChannelId = map
            onOverrideCountChanged?(map.count)
        } catch {
            errorText = error.localizedDescription
        }

        let privateChannels = store.channels.filter { ($0.archivedAt ?? 0) == 0 && $0.kind == "private" }
        var memberIds: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for ch in privateChannels {
                group.addTask {
                    let members = (try? await store.listChannelMembersDirect(channelId: ch.id)) ?? []
                    return (ch.id, members.contains(where: { $0.actor.id == agent.id }))
                }
            }
            for await (cid, isMember) in group {
                if isMember { memberIds.insert(cid) }
            }
        }
        privateMemberChannelIds = memberIds
    }

    private func updateAutonomy(channelId: String, nextValue: String) async {
        savingChannelId = channelId
        errorText = nil
        defer { savingChannelId = nil }
        do {
            let resp = try await store.setAgentChannelAutonomy(
                actorId: agent.id,
                channelId: channelId,
                autonomy: nextValue.isEmpty ? nil : nextValue
            )
            profileAutonomy = resp.profileAutonomy
            if let ov = resp.override, !ov.isEmpty {
                overridesByChannelId[channelId] = ov
            } else {
                overridesByChannelId.removeValue(forKey: channelId)
            }
            onOverrideCountChanged?(overridesByChannelId.count)
        } catch {
            errorText = error.localizedDescription
        }
    }
}
