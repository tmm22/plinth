import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Library selection & next-step

enum LibrarySelection: Hashable {
    case local(UUID)
    case cloud(String)
}

enum ModelsNextStep: Equatable {
    case needsSetup, needsPlatform, needsModel, uploading, needsUpload, needsEstimate, estimateStale, readyForDraft
}

/// The next-step bar is hidden while nothing is selected and the only step is importing a model or connecting:
/// the empty inspector already says that and offers both buttons.
func showsModelsNextStepBar(hasSelection: Bool, step: ModelsNextStep) -> Bool {
    hasSelection || (step != .needsModel && step != .needsSetup)
}

func librarySelection(selectedLocalID: UUID?, fileID: String) -> LibrarySelection? {
    if let selectedLocalID { return .local(selectedLocalID) }
    if !fileID.isEmpty { return .cloud(fileID) }
    return nil
}

func modelsNextStep(
    hasKey: Bool,
    platformID: String,
    hasSelection: Bool,
    hasLocalNeedingUpload: Bool,
    fileID: String,
    filamentID: String,
    hasEstimate: Bool,
    estimateIsCurrent: Bool,
    isUploading: Bool
) -> ModelsNextStep {
    if isUploading { return .uploading }
    if !hasKey { return .needsSetup }
    if platformID.isEmpty { return .needsPlatform }
    if !hasSelection { return .needsModel }
    if hasLocalNeedingUpload || fileID.isEmpty { return .needsUpload }
    if filamentID.isEmpty || !hasEstimate { return .needsEstimate }
    if !estimateIsCurrent { return .estimateStale }
    return .readyForDraft
}

// MARK: - ModelsView

/// The inspector's content, scrolled back to its top when the selection changes.
private let inspectorTopID = "inspector-top"

struct ModelsView: View {
    @EnvironmentObject var store: StudioStore
    @State private var targeted = false
    @State private var search = ""
    @State private var selection: LibrarySelection?
    @State private var uploadFocusID: UUID?
    @State private var uploadConfirmedIDs: Set<UUID> = []
    @State private var uploadFailedIDs: Set<UUID> = []
    @State private var quantityText = "1"
    @State private var pendingRemoval: LibrarySelection?
    /// Remove Copies of This Model…: the original whose copies wait for the one confirmation (LibraryLineage.swift).
    @State private var pendingCopiesRemoval: UUID?
    /// The library list's filter (session only, so no model is hidden by a filter the seller forgot) and its sort.
    @State private var libraryFilter: LibraryFilter = .all
    @AppStorage("librarySortOrder") private var librarySortRaw = LibrarySort.newest.rawValue
    @State private var showHiddenFiles = false
    @State private var configurationRequest = 0
    /// Upload Again… when the same-name check found no file with the model's name: the one question before uploading.
    @State private var pendingReupload: PendingReupload?
    /// An upload whose name is already in the seller's Slant files, waiting for Upload as… / Replace File / Cancel.
    @State private var pendingNameConflict: UploadNameConflict?
    @State private var previewMesh: LoadedPreviewMesh?
    @State private var oversizedSTLs: Set<URL> = []
    @State private var savingScaledCopy = false
    @State private var savingSTLCopy = false
    @Environment(\.undoManager) private var undoManager
    /// Slant 3D or 3DAPI (PrintService.swift): which next steps the action bar offers.
    @ObservedObject private var printChoice = PrintServiceChoice.shared
    @ObservedObject private var dapi = DapiConnection.shared
    /// The selected library model's file hash, for the 3DAPI bar's ready-quote lookup (memory only).
    @State private var dapiSelectedFileHash: DapiSelectedFileHash?

    var body: some View {
        HSplitView {
            librarySidebar
                .frame(minWidth: 220, idealWidth: 250, maxWidth: 320)
            inspector
                .frame(minWidth: 580)
                .modifier(ListingNoticeOverlay())  // "Listing details copied" (ListingAssets.swift)
        }
        .searchable(text: $search, prompt: "Search models")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Import Model…") { store.importModel() }
                    // A Slant upload: like File › Upload from URL…, only while Slant is the print service (3DAPI has
                    // no URL import).
                    Button("Upload from URL…") {
                        guard slantOrderMenuCommandsAvailable(service: PrintServiceChoice.shared.service) else { return }
                        store.showImportFromURL = true
                    }
                    .disabled(!slantOrderMenuCommandsAvailable(service: printChoice.service) || store.importFromURLBlockedReason != nil)
                    // Generates an STL from an OpenSCAD template into the library (Personalisation.swift); never uploads.
                    Button("Personalise from Template…") { store.chooseAndOpenPersonalisationTemplate() }
                    // Opens the sheet only (AccessoryDesignerView.swift); Claude is asked only after Start Design.
                    Button("Design an Accessory from a Photo…") { store.showAccessoryDesigner = true }
                    // Opens the replica sheet (ReplicaGeneratorView.swift); nothing is sent until Generate Replica.
                    Button("Generate a Replica from an Image…") { store.showReplicaGenerator = true }
                } label: {
                    Label("Import Model…", systemImage: "square.and.arrow.down")
                        .labelStyle(.titleAndIcon)
                } primaryAction: {
                    store.importModel()
                }
                .menuStyle(.button)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Import Model…")
            }
        }
        .confirmationDialog(
            pendingRemoval.map { modelRemovalTitle($0) } ?? "",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { target in
            switch target {
            case .local(let id):
                Button("Remove from Library", role: .destructive) { store.removeLocalModel(id: id, undoManager: undoManager) }
                    .disabled(isUploading(id))
            case .cloud(let id):
                Button("Delete from Slant", role: .destructive) {
                    Task { _ = await store.deleteCloudModel(id: id) }
                }
                .disabled(!store.hasKey || store.busy)
            }
            // Return cancels: removing and deleting take a click.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { target in
            Text(modelRemovalMessage(target))
        }
        .alert(
            "Slant didn’t delete this model",
            isPresented: Binding(get: { store.cloudDeleteRefusal != nil }, set: { if !$0 { store.cloudDeleteRefusal = nil } }),
            presenting: store.cloudDeleteRefusal
        ) { refusal in
            Button("Hide from List") { store.hideCloudModel(id: refusal.fileID) }
                .keyboardShortcut(.defaultAction)
            Button("Keep Showing", role: .cancel) {}
        } message: { refusal in
            Text(cloudDeleteRefusalMessage(refusal))
        }
        // After an upload Slant stored in a file other library models were linked to, or a Replace File that went into
        // another file than the one chosen (StudioStore.uploadModel, importModelFromURL).
        .alert(
            store.uploadLinkMovedTitle,
            isPresented: Binding(get: { store.uploadLinkMovedMessage != nil }, set: { if !$0 { store.uploadLinkMovedMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.uploadLinkMovedMessage ?? "")
        }
        .sheet(item: renamingModel) { model in
            RenameModelSheet(model: model).environmentObject(store)
        }
        .modifier(SellerAddressNeededAlert()) // Order a Sample to Me… without a saved address (SellerAddressView.swift)
        .onAppear {
            Task { await store.refreshFilamentsIfStale() }
            syncSelectionFromStore()
            quantityText = "\(store.quantity)"
        }
        // The rename sheet belongs to this screen; never leave a rename pending once it is gone.
        .onDisappear { store.renamingModelID = nil }
        .onChange(of: store.selectedLocalID) { _, _ in syncSelectionFromStore() }
        .onChange(of: store.fileID) { _, _ in syncSelectionFromStore() }
        .onChange(of: selection) { _, new in applySelection(new) }
        .onChange(of: store.quantity) { _, new in quantityText = "\(new)" }
    }

    private var renamingModel: Binding<LocalModel?> {
        Binding(
            get: { store.renamingModelID.flatMap { id in store.localModels.first { $0.id == id } } },
            set: { if $0 == nil { store.renamingModelID = nil } }
        )
    }

    // MARK: Sidebar

    /// The library list with its Show menu in a bar above it: a full-size target outside the collapsible
    /// "On this Mac" heading, so a slightly missed click can't fold the list away.
    private var librarySidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                libraryFilterMenu
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            libraryList
        }
    }

    private var libraryList: some View {
        List(selection: $selection) {
            Section {
                if let note = libraryUnreadableEntriesNote(store.libraryCarriedEntries.count) {
                    // Entries this build couldn't read stay in models.json unchanged (LibraryFile.swift).
                    Label(note, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                let shownModels = filteredLocalModels
                if store.localModels.isEmpty {
                    Text("No models on this Mac yet.").font(.caption).foregroundStyle(.secondary)
                } else if shownModels.isEmpty || libraryFilter != .all {
                    // Says which filter (or search) left the list empty, or that a filter is on (it may hide the
                    // selected model), and offers the way back.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shownModels.isEmpty ? libraryEmptyListText(filter: libraryFilter, search: search)
                                                 : libraryFilter.showingText ?? "")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if libraryFilter != .all {
                            Button("Show All Models") { libraryFilter = .all }
                                .buttonStyle(.bordered)
                                .controlSize(.regular)
                                .padding(.top, 2)
                        }
                    }
                }
                // Same-named models get a format/date line (LibraryNameDetails.swift).
                let nameDetails = localModelDuplicateNameDetails(store.localModels)
                let modelsByID = libraryModelsByID(store.localModels)
                ForEach(shownModels) { model in
                    let copyCaption = libraryCopyCaption(model, modelsByID: modelsByID)
                    let badge = localModelUploadBadge(isLinked: model.remoteID != nil,
                                                      unconfirmed: store.unconfirmedUploadModelIDs.contains(model.id))
                    HStack(spacing: 10) {
                        LocalModelThumbnail(model: model, size: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.name).lineLimit(1)
                            if let detail = nameDetails[model.id] {
                                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            // Which library model this copy came from (LibraryLineage.swift).
                            if let copyCaption {
                                Text(copyCaption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            // "Preparing for printing…" while the automatic print-ready copy is made (PrintPreparation.swift).
                            PrintPreparationRowNote(queue: store.printPreparationQueue, modelID: model.id)
                            StudioBadge(text: badge.text, tone: badge.tone)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(LibrarySelection.local(model.id))
                    // One element, so VoiceOver reads the row once rather than once per text in it.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(nameWithDetail(model.name, nameDetails[model.id]))\(copyCaption.map { ", \($0)" } ?? ""), \(badge.text)")
                    .contextMenu { localModelMenuItems(model) }
                    // Right-clicking a row need not select it or load its 3D preview first.
                    .task(id: model.url) {
                        let url = model.url
                        guard model.supportsPreview, !oversizedSTLs.contains(url) else { return }
                        let overLimit = await Task.detached(priority: .utility) { stlExceedsPrintToolLimit(at: url) }.value
                        if overLimit, !Task.isCancelled { oversizedSTLs.insert(url) }
                    }
                    // Drag out to Finder or another app: a named copy of the file, never the library file (ModelDragExport.swift).
                    .onDrag { ModelDragExport.itemProvider(for: model) }
                }
            } header: {
                Text("On this Mac")
            }
            Section("Uploaded to Slant") {
                if !store.filesLoaded && store.files.isEmpty {
                    Text(store.hasKey ? "Not loaded yet." : "Connect your account to load cloud models.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if store.filesLoaded && store.files.isEmpty {
                    Text("No models uploaded yet.").font(.caption).foregroundStyle(.secondary)
                } else if filteredCloudFiles.isEmpty && !search.isEmpty && !store.files.isEmpty {
                    Text("No cloud models match “\(search)”.").font(.caption).foregroundStyle(.secondary)
                } else if filteredCloudFiles.isEmpty && !store.files.isEmpty {
                    Text("All uploaded models are hidden.").font(.caption).foregroundStyle(.secondary)
                }
                let cloudNameDetails = recordDuplicateNameDetailsByID(store.files, fallback: "Untitled model")
                ForEach(indexedRecords(filteredCloudFiles), id: \.id) { row in
                    let hidden = store.hiddenFileIDs.contains(row.record.id)
                    let linked = localModel(linkedTo: row.record.id, in: store.localModels)
                    HStack(spacing: 10) {
                        StudioTile(symbol: "icloud", imageURL: httpsPreviewImageURL(row.record), size: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(cloudModelDisplayName(row.record)).lineLimit(1)
                            if let detail = cloudNameDetails[row.record.id] {
                                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            // Every row here is in Slant, so only the exceptions are badged.
                            if hidden || linked != nil {
                                HStack(spacing: 4) {
                                    if hidden { StudioBadge(text: "Hidden", tone: .neutral) }
                                    if linked != nil { StudioBadge(text: "On this Mac", tone: .success) }
                                }
                            }
                        }
                    }
                    .opacity(hidden ? 0.6 : 1)
                    .padding(.vertical, 3)
                    .tag(LibrarySelection.cloud(row.record.id))
                    .accessibilityElement(children: .combine)
                    // The name first, then what the badges show (Hidden, On this Mac), which the combined label replaces.
                    .accessibilityLabel(nameWithDetail(cloudModelDisplayName(row.record), cloudNameDetails[row.record.id])
                                        + (hidden ? ", hidden" : "") + (linked == nil ? "" : ", also on this Mac"))
                    .contextMenu { cloudModelMenuItems(row.record.id) }
                }
                if hiddenCloudCount > 0 {
                    Button(showHiddenFiles ? "Stop Showing Hidden Models" : "Show \(hiddenCloudCount) Hidden") {
                        showHiddenFiles.toggle()
                    }
                    .buttonStyle(.bordered)
                }
                if store.hasKey {
                    // After a load that found nothing, "No models uploaded yet." stands alone; Refresh reloads.
                    if !store.filesLoaded {
                        Button("Load Cloud Models") {
                            Task { await store.refresh() }
                        }
                        .disabled(store.busy)
                    } else if store.filesHasMore {
                        Button("Load More") {
                            Task { await store.loadMoreFiles() }
                        }
                        .disabled(store.busy)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            if let selection { pendingRemoval = selection }
        }
        // Remove Copies of This Model…: one confirmation naming the count; one Edit › Undo restores them all.
        .confirmationDialog(
            pendingCopiesRemovalTitle,
            isPresented: Binding(get: { pendingCopiesRemoval != nil }, set: { if !$0 { pendingCopiesRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingCopiesRemoval
        ) { originalID in
            let ids = libraryCopyIDs(of: originalID, in: store.localModels)
            Button(libraryRemoveCopiesButtonTitle(count: ids.count), role: .destructive) {
                // Read again at the press: the library may have changed while the dialog was up.
                let current = libraryCopyIDs(of: originalID, in: store.localModels)
                guard !current.isEmpty, !current.contains(where: isUploading) else { return }
                store.removeLocalModels(ids: current, undoManager: undoManager)
            }
            .disabled(ids.isEmpty || ids.contains(where: isUploading))
            // Return cancels: removing takes a click.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { originalID in
            Text(pendingCopiesRemovalMessage(originalID))
        }
    }

    /// Show (filter) and Sort By, in the bar above the library list. The filter lasts the session; the sort is
    /// remembered.
    private var libraryFilterMenu: some View {
        Menu {
            Picker("Show", selection: $libraryFilter) {
                ForEach(LibraryFilter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Sort By", selection: librarySort) {
                ForEach(LibrarySort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            // A text label as well as the icon: a larger target than the icon alone, and it names the active filter.
            Label(libraryFilterMenuTitle(libraryFilter),
                  systemImage: libraryFilter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .labelStyle(.titleAndIcon)
        }
        .menuStyle(.button)
        .controlSize(.regular)
        .fixedSize()
        .help("Filter and sort the models on this Mac")
        // The accessible name starts with the visible label, so Voice Control's "click Show" finds it.
        .accessibilityLabel(libraryFilterMenuAccessibilityLabel(libraryFilter))
    }

    private var librarySort: Binding<LibrarySort> {
        Binding(get: { LibrarySort(rawValue: librarySortRaw) ?? .newest }, set: { librarySortRaw = $0.rawValue })
    }

    private var pendingCopiesRemovalTitle: String {
        guard let id = pendingCopiesRemoval else { return "" }
        let name = store.localModels.first { $0.id == id }?.name ?? "this model"
        return libraryRemoveCopiesTitle(count: libraryCopyIDs(of: id, in: store.localModels).count, originalName: name)
    }

    private func pendingCopiesRemovalMessage(_ originalID: UUID) -> String {
        let ids = Set(libraryCopyIDs(of: originalID, in: store.localModels))
        let copies = store.localModels.filter { ids.contains($0.id) }
        let name = store.localModels.first { $0.id == originalID }?.name ?? "This model"
        let usedIDs = Set(store.savedProducts.flatMap(\.lines).compactMap(\.localModelID))
        return libraryRemoveCopiesMessage(
            count: copies.count, originalName: name, uploadedCount: copies.filter { $0.remoteID != nil }.count,
            movesToTrash: copies.isEmpty || copies.contains { isManagedModelCopy($0.url, supportDirectory: StudioStore.supportDirectory) },
            includesPrintReady: copies.contains { $0.printPreparation != nil },
            usedBySavedProducts: copies.filter { usedIDs.contains($0.id) }.count)
    }

    /// Show Original: selects the model a copy came from, first turning off a filter or search that hides it.
    private func showOriginal(_ original: LocalModel) {
        if !filteredLocalModels.contains(where: { $0.id == original.id }) {
            libraryFilter = .all
            search = ""
        }
        store.select(original)
    }

    // MARK: Inspector

    private var inspector: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Shown once, after the first automatic print-ready copy (PrintPreparationView.swift).
                    PrintPreparationFirstCopyNotice(queue: store.printPreparationQueue)
                    if let focusID = uploadFocusID, store.busy, store.selectedLocalID != focusID,
                       let uploading = store.localModels.first(where: { $0.id == focusID }) {
                        Label("Uploading \(uploading.name)…", systemImage: "arrow.up.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }

                    if hasSelection {
                        inspectorHeader
                        previewBlock
                        if let local = store.selectedLocal, let loaded = previewMesh, loaded.url == local.url {
                            MeshHealthPanel(model: local, mesh: loaded.mesh, objectCount: loaded.objectCount)
                            if local.supportsPreview {
                                // Hidden pockets Slant bills as extra bodies, with Fill Hidden Pockets (HiddenPocketsView.swift).
                                HiddenPocketsCheck(model: local, mesh: loaded.mesh).id(local.id)
                            }
                            let details = modelSourceDetailsToShow(stored: local.sourceDetails, fromFile: loaded.sourceDetails)
                            if !details.isEmpty {
                                // 3MF designer and licence, or those an STL copy carried over; advisory only (ModelSourceDetails.swift).
                                ModelSourceDetailsPanel(details: details, edited: modelIsEditedCopy(local),
                                                        inherited: loaded.sourceDetails.isEmpty)
                            }
                        }
                        if let local = store.selectedLocal, !oversizedSTLs.contains(local.url) {
                            // The automatic print-ready copy: progress, or what it did (PrintPreparationView.swift).
                            PrintPreparationPanel(queue: store.printPreparationQueue, model: local).id(local.id)
                        }
                        scaleNoticeBlock
                        printConfigurationCard.id("print-configuration")
                        if let local = store.selectedLocal, !oversizedSTLs.contains(local.url) {
                            if local.supportsPreview {
                                ImproveForPrintingSection(model: local, loaded: previewMesh.flatMap { $0.url == local.url ? $0 : nil })
                                    .id(local.id)
                            } else if local.supportsMeshPreview {
                                // OBJ and 3MF: the tools need an STL copy, so only this notice is shown.
                                stlToolsNotice(local)
                            }
                        }
                        if let file = selectedCloud {
                            modelAnalysisCard(file)
                        }
                    } else {
                        emptyInspector
                    }
                }
                .padding(StudioMetrics.pagePadding)
                .id(inspectorTopID)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if printChoice.service == .dapi {
                    // 3DAPI's next steps (PrintService.swift): Get 3DAPI Quote… and Order with 3DAPI….
                    if hasSelection || currentDapiNextStep != .needsModel {
                        dapiNextStepBlock
                            .padding(.horizontal, StudioMetrics.pagePadding)
                            .padding(.vertical, 12)
                            .background(.regularMaterial)
                            .overlay(alignment: .top) { Divider() }
                    }
                } else if showsModelsNextStepBar(hasSelection: hasSelection, step: currentNextStep) {
                    nextStepBlock
                        .padding(.horizontal, StudioMetrics.pagePadding)
                        .padding(.vertical, 12)
                        .background(.regularMaterial)
                        .overlay(alignment: .top) { Divider() }
                }
            }
            .onChange(of: configurationRequest) { _, _ in
                withAnimation { proxy.scrollTo("print-configuration", anchor: .top) }
            }
            // Each model opens at its title, not at the previous model's scroll position.
            .onChange(of: librarySelection(selectedLocalID: store.selectedLocalID, fileID: store.fileID)) { _, _ in
                proxy.scrollTo(inspectorTopID, anchor: .top)
            }
            .onReceive(NotificationCenter.default.publisher(for: .improveForPrintingOpenReinforce)) { note in
                // Review for Printing's "Open Reinforce" link: the card expands itself (ReinforcementView.swift).
                guard let id = note.object as? UUID, id == store.selectedLocalID else { return }
                withAnimation { proxy.scrollTo(improveForPrintingReinforceCardID, anchor: .top) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // A model dragged out of this library is already in it, so it isn't imported again.
            let imports = modelDropURLsToImport(urls, supportDirectory: StudioStore.supportDirectory)
            imports.forEach { store.importModel($0, origin: .imported) }
            return !imports.isEmpty
        } isTargeted: { targeted = $0 }
    }

    private var previewBlock: some View {
        ZStack(alignment: .bottom) {
            Group {
                if let local = store.selectedLocal {
                    ModelPreview(url: local.url, showsPrintBed: local.printRecipe != nil,
                                 overhangsIgnoreNarrowCeilings: local.printPreparation?.internalWalls != nil
                                     || local.fromPrintReadyCopy == true) { url, model, overLimit in
                        if overLimit { oversizedSTLs.insert(url) } else { oversizedSTLs.remove(url) }
                        previewMesh = model.map { LoadedPreviewMesh(url: url, model: $0) }
                    }
                    .frame(minHeight: 260)
                } else {
                    Color(nsColor: .controlBackgroundColor).frame(height: 260)
                }
            }
            if store.selectedLocal == nil {
                VStack(spacing: 12) {
                    if let cloud = selectedCloud, let linked = localModel(linkedTo: cloud.id, in: store.localModels) {
                        Text("Cloud model selected").font(.headline)
                        Text("“\(linked.name)” in your library on this Mac is linked to this file.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Show Local Copy") { store.select(linked) }
                            .buttonStyle(.borderedProminent)
                        Button("Download a Separate Copy") { downloadSelected() }
                            .buttonStyle(.bordered)
                            .disabled(store.busy)
                            .help("Adds another copy of this model to your library")
                    } else {
                        Text("Cloud model selected").font(.headline)
                        Text("Download its model to inspect the shape in 3D.").foregroundStyle(.secondary)
                        Button("Download into Library") { downloadSelected() }
                            .buttonStyle(.bordered)
                            .disabled(store.busy)
                    }
                }
                .padding(22)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: StudioMetrics.cardRadius))
                .padding(20)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: StudioMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: StudioMetrics.cardRadius)
                .stroke(targeted ? Color.studioAccent : Color.studioHairline, lineWidth: targeted ? 3 : 1)
        )
    }

    private var inspectorHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(inspectorTitle).font(.title2.weight(.semibold)).lineLimit(2).textSelection(.enabled)
                Text(inspectorSubtitle).font(.caption2.weight(.semibold)).tracking(1.3).foregroundStyle(.secondary)
            }
            Spacer()
            // One More menu for local and cloud models, with the same items as the library's context menu.
            Menu {
                if let local = store.selectedLocal {
                    localModelMenuItems(local)
                } else if let file = selectedCloud {
                    cloudModelMenuItems(file.id)
                }
            } label: {
                // Visible title and a regular bordered target: the icon alone was 21 × 15 points.
                Label("More", systemImage: "ellipsis.circle")
                    .labelStyle(.titleAndIcon)
            }
            .menuStyle(.button)
            .controlSize(.regular)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
    }

    /// Shown instead of the inspector while no model is selected. The next-action bar below still says what's missing.
    private var emptyInspector: some View {
        let libraryEmpty = store.localModels.isEmpty && store.files.isEmpty
        return VStack(spacing: 14) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color.studioAccent)
                .accessibilityHidden(true)
            Text(libraryEmpty ? "Import your first model" : "Choose a model")
                .font(.title2.weight(.semibold))
            Text(libraryEmpty
                 ? (printChoice.service == .dapi
                    ? "Import an STL, OBJ or 3MF file to preview, quote and order it with 3DAPI. You can also drop a file here."
                    : "Import an STL, OBJ or 3MF file to preview, upload and estimate it. You can also drop a file here.")
                 : "Select a model in the library, or import a new one. You can also drop a file here.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Import Model…") { store.importModel() }
                    .buttonStyle(.borderedProminent)
                if printChoice.service == .dapi {
                    if !dapi.isConfigured {
                        // The 3DAPI key is set up in the Settings window.
                        Button("Add 3DAPI Key…") { store.requestSettings(.account) }
                            .buttonStyle(.bordered)
                    }
                } else if !store.hasKey {
                    // The connection is set up in the Settings window.
                    Button("Connect Slant Account…") { store.requestSettings(.account) }
                        .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: 420)
        .padding(40)
        .frame(maxWidth: .infinity, minHeight: 360)
        // Fill the visible inspector height (less the page padding) so the drop box isn't a band at the top.
        .containerRelativeFrame(.vertical, alignment: .center) { length, _ in
            max(360, length - StudioMetrics.pagePadding * 2)
        }
        .overlay(
            RoundedRectangle(cornerRadius: StudioMetrics.cardRadius)
                .stroke(targeted ? Color.studioAccent : Color.studioHairline,
                        style: StrokeStyle(lineWidth: targeted ? 3 : 1, dash: targeted ? [] : [6, 4]))
        )
    }

    /// The More menu and a library row's context menu for a local model. Destructive items come last.
    @ViewBuilder
    private func localModelMenuItems(_ model: LocalModel) -> some View {
        if let originalID = model.originalModelID, originalID != model.id,
           let original = store.localModels.first(where: { $0.id == originalID }) {
            // Selection only (LibraryLineage.swift).
            Button("Show Original") { showOriginal(original) }
            Divider()
        }
        Button("Rename…") { store.renamingModelID = model.id }
        Button("Export…") { store.exportLocalModel(id: model.id) }
        // Listing assets (ListingAssets.swift): local renders and clipboard text only; nothing is sent to Slant.
        if model.supportsMeshPreview {
            Button("Export Listing Images…") { store.beginExportingListingImages(for: model.id) }
            Button("Copy Listing Details") { store.copyListingDetails(for: model.id) }
        }
        // Opens the product editor only; nothing is uploaded or ordered from here.
        Button("Save as Product…") {
            store.openSavedProducts(prefill: savedProductPrefill(for: model, selectedFilamentID: store.filamentID))
        }
        if !oversizedSTLs.contains(model.url), printPreparationManualBlockedReason(model) == nil {
            // Local only: queues a separate print-ready copy (PrintPreparation.swift). Never uploads; no shortcut.
            Button("Make Print-Ready Copy") { store.makePrintReadyCopy(modelID: model.id) }
                .disabled(store.printPreparationQueue.isPreparing(model.id))
        }
        if hiddenPocketsFillOffered(model) {
            // Local only: saves a separate "(pockets filled)" copy (HiddenPocketsView.swift). Never uploads; no shortcut.
            Button("Fill Hidden Pockets") { store.fillHiddenPockets(modelID: model.id) }
                .disabled(store.busy || store.hiddenPocketsFill.workingModelID != nil)
        }
        if printChoice.service == .dapi {
            // Opens 3DAPI's composer in Orders for review only; nothing is sent from here (SellerAddress.swift).
            Button("Order a Sample to Me…") { store.orderSampleToMe(fileID: nil, localModelID: model.id) }
        } else if model.remoteID != nil {
            // Opens the composer for review only; nothing is created or paid from here (SellerAddress.swift).
            Button("Order a Sample to Me…") { store.orderSampleToMe(fileID: model.remoteID) }
                .disabled(store.busy || store.orderDraftBlockedReason != nil)
        }
        if model.remoteID != nil, printChoice.service == .slant {
            Divider()
            // Only asks: reads the file list (read-only), then one confirmation; the upload starts from that dialog.
            Button("Upload Again…") { startUpload(model.id, reupload: true) }
            .disabled(store.busy || !store.hasKey || store.platformID.isEmpty)
        }
        Divider()
        let copyIDs = libraryCopyIDs(of: model.id, in: store.localModels)
        if !copyIDs.isEmpty {
            // Asks first: one confirmation naming the count; files go to the Trash, and one Edit › Undo restores them.
            Button(libraryRemoveCopiesMenuTitle(count: copyIDs.count), role: .destructive) { pendingCopiesRemoval = model.id }
                .disabled(copyIDs.contains(where: isUploading))
        }
        Button("Remove from Library…", role: .destructive) { pendingRemoval = .local(model.id) }
            .disabled(isUploading(model.id))
    }

    /// The More menu and a library row's context menu for an uploaded model. Destructive items come last.
    @ViewBuilder
    private func cloudModelMenuItems(_ id: String) -> some View {
        if let linked = localModel(linkedTo: id, in: store.localModels) {
            Button("Show Local Copy") { store.select(linked) }
            Divider()
        }
        Button("Copy ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id, forType: .string)
        }
        if printChoice.service == .dapi {
            // 3DAPI prints files from this Mac: only through the linked library model, never Slant's file.
            if let linked = localModel(linkedTo: id, in: store.localModels) {
                Button("Order a Sample to Me…") { store.orderSampleToMe(fileID: nil, localModelID: linked.id) }
            }
        } else {
            // Opens the composer for review only; nothing is created or paid from here (SellerAddress.swift).
            Button("Order a Sample to Me…") { store.orderSampleToMe(fileID: id) }
                .disabled(store.busy || store.orderDraftBlockedReason != nil)
        }
        Divider()
        if store.hiddenFileIDs.contains(id) {
            Button("Show in List") { store.unhideCloudModel(id: id) }
        } else {
            Button("Hide from List") { store.hideCloudModel(id: id) }
        }
        Button("Delete from Slant…", role: .destructive) { pendingRemoval = .cloud(id) }
            .disabled(removalDisabled(.cloud(id)))
    }

    private var nextStepBlock: some View {
        let step = currentNextStep
        let uploadUnconfirmed = step == .needsUpload
            && (store.selectedLocal.map { store.unconfirmedUploadModelIDs.contains($0.id) && $0.remoteID == nil } ?? false)
        let uploadFailed = uploadUnconfirmed
            || (step == .needsUpload && (store.selectedLocal.map { uploadFailedIDs.contains($0.id) && $0.remoteID == nil } ?? false))
        // The file Slant offered the unconfirmed upload (Check Upload), and whether that exact file is already loaded.
        let uploadTarget = uploadUnconfirmed ? store.selectedLocal.flatMap { store.unconfirmedUploadTargets[$0.id] } : nil
        let targetListed = uploadTarget.map { unconfirmedUploadListedRecord(store.files, targetID: $0) != nil } ?? false
        let shownNote = store.selectedLocalID == nil ? unconfirmedUploadShownNote(
            file: selectedCloud, targets: store.unconfirmedUploadTargets, models: store.localModels) : nil
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(selectedModelName).font(.headline).lineLimit(1)
                Text(uploadUnconfirmed && !store.busy
                     ? uploadUnconfirmedStatus(hasTarget: uploadTarget != nil, listed: targetListed)
                     : actionStatus(step, uploadFailed: uploadFailed))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let shownNote {
                    Text(shownNote).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if step == .needsUpload, let local = store.selectedLocal {
                    // "A print-ready copy exists · Show Copy": only selects the copy (PrintPreparationView.swift).
                    PrintReadyCopyHint(model: local)
                }
            }
            Spacer(minLength: 8)
            // While busy, the status line says what is running and the window toolbar shows the only spinner.
            if !store.busy {
                if uploadUnconfirmed, let local = store.selectedLocal {
                    // Slant may already hold the file and a standard key can't delete it: check first, then ask.
                    Button("Upload Again…") { startUpload(local.id, reupload: true) }
                        .disabled(!store.hasKey || store.platformID.isEmpty)
                    if uploadTarget != nil, targetListed {
                        // Selects the loaded file with exactly that ID; no request, nothing linked.
                        Button("Show Upload") { store.showUnconfirmedUpload(modelID: local.id) }
                            .buttonStyle(.borderedProminent)
                    } else if uploadTarget != nil {
                        // One read-only GET of that exact file per press; never polled or retried.
                        Button("Check Upload") { Task { await store.checkUnconfirmedUpload(modelID: local.id) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(!store.hasKey)
                            .help("Looks in your Slant files for the file this upload was sent to. Nothing is uploaded or linked.")
                    } else {
                        Button("Refresh") { Task { await store.refresh() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(!store.hasKey)
                    }
                } else if uploadFailed {
                    Button("Upload Again") { startUpload() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.hasKey || store.platformID.isEmpty)
                } else {
                    nextStepAction(step)
                }
            }
        }
        .confirmationDialog(
            "Upload this model again?",
            isPresented: Binding(get: { pendingReupload != nil }, set: { if !$0 { pendingReupload = nil } }),
            titleVisibility: .visible,
            presenting: pendingReupload
        ) { pending in
            Button("Upload Again") {
                guard store.localModels.contains(where: { $0.id == pending.modelID }) else { return }
                Task { await upload(pending.modelID, as: pending.name, protectedFiles: pending.protectedFiles) }
            }
            .disabled(store.busy || !store.hasKey || store.platformID.isEmpty)
            // Return cancels: no keyboard shortcut may upload (AGENTS.md), so uploading again takes a click.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { pending in
            Text(reuploadNoConflictMessage(name: pending.name, earlierUploadUnconfirmed: pending.earlierUploadUnconfirmed))
        }
        .confirmationDialog(
            "This name is already in your Slant files",
            isPresented: Binding(get: { pendingNameConflict != nil }, set: { if !$0 { pendingNameConflict = nil } }),
            titleVisibility: .visible,
            presenting: pendingNameConflict
        ) { conflict in
            Button("Upload as “\(conflict.suggested)”") { uploadAfterNameChoice(conflict, replacing: false) }
                .disabled(store.busy || !store.hasKey || store.platformID.isEmpty)
            Button("Replace File", role: .destructive) { uploadAfterNameChoice(conflict, replacing: true) }
                .disabled(store.busy || !store.hasKey || store.platformID.isEmpty)
            // Return and Escape cancel: no keyboard shortcut may upload (AGENTS.md), so either upload takes a click.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { conflict in
            Text(slantUploadNameConflictMessage(existing: conflict.existing, ownEarlierUpload: conflict.ownEarlierUpload,
                                                earlierUploadUnconfirmed: conflict.earlierUploadUnconfirmed))
        }
    }

    /// Shown for OBJ and 3MF models in place of the Improve for printing tools, which work on an STL copy.
    private func stlToolsNotice(_ local: LocalModel) -> some View {
        let loaded = previewMesh.flatMap { $0.url == local.url ? $0 : nil }
        let blocked = loaded.flatMap { stlCopyBlockedReason(format: $0.format, inexactFaces: $0.inexactFaces) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label(stlToolsNoticeText, systemImage: "info.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let loaded, blocked == nil {
                    Button(savingSTLCopy ? "Saving…" : "Save STL Copy") {
                        guard !savingSTLCopy else { return }
                        savingSTLCopy = true
                        Task {
                            await store.saveSTLCopy(of: local.id, mesh: loaded.mesh, inexactFaces: loaded.inexactFaces,
                                                    sourceDetails: loaded.sourceDetails)
                            savingSTLCopy = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(savingSTLCopy || store.busy)
                    .help("Adds a separate STL copy to your library. This \(loaded.format.displayName) file is kept as it is and is still what an upload sends.")
                }
            }
            if let blocked {
                Text(blocked).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var scaleNoticeBlock: some View {
        if let local = store.selectedLocal, let loaded = previewMesh, loaded.url == local.url,
           let warning = scaleWarning(extentMM: loaded.mesh.maximum - loaded.mesh.minimum, fileExtension: local.url.pathExtension) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Check this model’s scale", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.studioWarning)
                    Text(warning.message).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !canSaveScaledCopy(local) {
                        Text("Re-export it from your CAD tool in millimetres, or save a scaled copy from the original import.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if let reason = stlCopyBlockedReason(format: loaded.format, inexactFaces: loaded.inexactFaces) {
                        Text("Re-export it from your CAD tool in millimetres. \(reason)")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if warning.suggestions.isEmpty {
                        Text("Re-export it from your CAD tool in millimetres, or scale it in a slicer, then import it again.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(scaledCopyExplanation(format: loaded.format))
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if warning.suggestions.count == 1, let suggestion = warning.suggestions.first {
                            Button(suggestion.title) { saveScaledCopy(local, mesh: loaded.mesh, factor: suggestion.factor, fileDetails: loaded.sourceDetails) }
                                .buttonStyle(.bordered)
                                .disabled(savingScaledCopy || store.busy)
                        } else {
                            Menu("Save Scaled Copy") {
                                ForEach(warning.suggestions) { suggestion in
                                    Button(suggestion.title) { saveScaledCopy(local, mesh: loaded.mesh, factor: suggestion.factor, fileDetails: loaded.sourceDetails) }
                                }
                            }
                            .fixedSize()
                            .disabled(savingScaledCopy || store.busy)
                        }
                    }
                    if let advisory = smallPartAdvisory(extentMM: loaded.mesh.maximum - loaded.mesh.minimum) {
                        Text(advisory).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else if let local = store.selectedLocal, let loaded = previewMesh, loaded.url == local.url,
                  let advisory = smallPartAdvisory(extentMM: loaded.mesh.maximum - loaded.mesh.minimum) {
            // Advice only: upload, estimate and the draft stay available.
            Label(advisory, systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private func actionStatus(_ step: ModelsNextStep, uploadFailed: Bool) -> String {
        if store.busy { return store.progress.isEmpty ? "Working…" : store.progress }
        if uploadFailed { return "Upload didn’t finish. Your local model is still available." }
        if step == .needsPlatform { return platformSetupStatus(currentPlatformSetupAction) }
        if step == .needsEstimate || step == .estimateStale || step == .readyForDraft {
            if printQuantity(quantityText) == nil { return "Enter a whole-number quantity from 1 to 10,000." }
            if chosenMaterialOutOfStock { return "This material is out of stock. Choose another material." }
            if store.filamentID.isEmpty { return "Choose a material to get your print estimate." }
            if step == .readyForDraft, let estimate = store.estimate {
                return "\(money(estimate["total"])) USD. Shipping is calculated in the draft."
            }
            if store.selectedLocal.map({ uploadConfirmedIDs.contains($0.id) }) == true {
                return "Upload complete. Your model is ready to estimate."
            }
        }
        return nextStepStatusText(step)
    }

    @ViewBuilder
    private func nextStepAction(_ step: ModelsNextStep) -> some View {
        switch step {
        case .needsSetup:
            Button("Connect Slant Account…") { store.requestSettings(.account) }
                .buttonStyle(.borderedProminent)
        case .needsPlatform:
            switch currentPlatformSetupAction {
            case .createPlatform:
                // Opens the Create Platform sheet only; nothing is sent until it is submitted.
                Button("Create Platform…") { store.showPlatformComposer = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy)
            case .chooseInSettings:
                Button("Choose Platform…") { store.requestSettings(.account) }
                    .buttonStyle(.borderedProminent)
            }
        case .needsModel:
            Button("Import Model…") { store.importModel() }
                .buttonStyle(.borderedProminent)
        case .uploading:
            EmptyView()
        case .needsUpload:
            Button("Upload Model") { startUpload() }
                .buttonStyle(.borderedProminent)
                .disabled(store.selectedLocal == nil || store.busy || !store.hasKey || store.platformID.isEmpty)
        case .needsEstimate, .estimateStale:
            if store.filamentID.isEmpty || chosenMaterialOutOfStock {
                Button("Choose Material") { configurationRequest += 1 }
                    .buttonStyle(.borderedProminent)
            } else if printQuantity(quantityText) == nil {
                Button("Edit Quantity") { configurationRequest += 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(step == .estimateStale ? "Get New Estimate" : "Get Estimate") { requestEstimate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.fileID.isEmpty || !store.hasKey || store.busy)
            }
        case .readyForDraft:
            if printQuantity(quantityText) == nil {
                Button("Edit Quantity") { configurationRequest += 1 }
                    .buttonStyle(.borderedProminent)
            } else if chosenMaterialOutOfStock {
                Button("Choose Material") { configurationRequest += 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("New Order Draft…") { store.openOrderComposer() }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy || store.filamentID.isEmpty)
                    .help("Add delivery details and review shipping before placing an order")
            }
        }
    }

    private var printConfigurationCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeading(title: "Print configuration")
                if printChoice.service == .dapi {
                    // Slant's materials and estimate belong to Slant; 3DAPI suggests materials with each quote.
                    Text("3DAPI suggests a material with each quote; you can choose another when you order.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    LabeledContent("Material") {
                        // One picker, grouped by type when there is more than one. Changing it marks the estimate stale.
                        Picker("Material", selection: $store.filamentID) {
                            Text("Choose a material").tag("")
                            if materialNeedsPreviousChoiceTag {
                                Text("Previously chosen material").tag(store.filamentID)
                            }
                            let sections = materialPickerSections(store.filaments)
                            if sections.count > 1 {
                                ForEach(sections, id: \.type) { section in
                                    Section(section.type) {
                                        ForEach(indexedRecords(section.materials), id: \.id) { row in
                                            Text(filamentPickerLabel(row.record)).tag(row.record.id)
                                        }
                                    }
                                }
                            } else {
                                ForEach(indexedRecords(store.filaments), id: \.id) { row in
                                    Text(filamentPickerLabel(row.record)).tag(row.record.id)
                                }
                            }
                        }
                        // VoiceOver reads the picker's own (hidden) label; an extra accessibilityLabel was read as well.
                        .labelsHidden()
                        .frame(maxWidth: 280)
                    }
                    if store.filaments.isEmpty {
                        HStack {
                            Text("Load materials to choose a print material.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Load Materials") { Task { await store.loadCatalog(.materials) } }
                                .disabled(!store.hasKey || store.busy)
                        }
                    }
                    if let mismatch = preparedMaterialMismatch(recipeFilamentID: store.selectedLocal?.printRecipe?.materialID,
                                                               selectedFilamentID: store.filamentID, filaments: store.filaments) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(preparedMaterialMismatchMessage(mismatch))
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if mismatch.canApply, let name = mismatch.name {
                                Button("Use Prepared Material (\(name))") { store.filamentID = mismatch.filamentID }
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("Use prepared material, \(name)")
                            }
                        }
                    } else if let hint = materialPurposeHint(intent: store.selectedLocal?.partIntent, isSTL: store.selectedLocal?.supportsPreview == true,
                                                             selectedFilamentID: store.filamentID, filaments: store.filaments,
                                                             preparedCopy: store.selectedLocal?.printRecipe != nil) {
                        // A suggestion from the saved purpose, never over a prepared copy's own material; only its Use
                        // button changes the material.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(hint.message)
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if hint.options.count == 1, let option = hint.options.first {
                                Button("Use \(hint.profile)") { store.filamentID = option.id }
                                    .buttonStyle(.bordered)
                                    .disabled(store.busy)
                                    .help("Sets the material to \(option.name)")
                            } else {
                                Menu("Use \(hint.profile)") {
                                    ForEach(hint.options, id: \.id) { option in
                                        Button(option.name) { store.filamentID = option.id }
                                    }
                                }
                                .fixedSize()
                                .disabled(store.busy)
                            }
                            // The seller's explicit choice, saved for this model; not the default, no shortcut.
                            if let model = store.selectedLocal, let intent = model.partIntent {
                                Button("Keep Current Material") {
                                    store.savePartIntent(materialIntentKeepingCurrent(intent), modelID: model.id)
                                }
                                .disabled(store.busy)
                                .help("Keeps the material as it is and stops this suggestion for this model")
                            }
                        }
                    }
                }
                LabeledContent("Quantity") {
                    HStack(spacing: 10) {
                        TextField("Qty", text: $quantityText)
                            .frame(width: 64)
                            .onSubmit { commitQuantityText() }
                            .onChange(of: quantityText) { _, _ in commitQuantityText() }
                            .accessibilityLabel("Quantity")
                        // The hidden title is the spoken name here; an added label read "Quantity, Quantity".
                        Stepper("Quantity", value: $store.quantity, in: 1...10000)
                            .labelsHidden()
                    }
                }
                if printQuantity(quantityText) == nil {
                    Label("Enter a whole number from 1 to 10,000.", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.studioWarning)
                } else if let notice = printQuantityNotice(quantityText) {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.studioWarning)
                }
                if printChoice.service == .slant {
                    CompareEstimatesButton(modelName: selectedModelName) // EstimateComparison.swift
                    // Price comparison; with 3DAPI as the print service it sits in the next-action bar instead.
                    DapiQuoteButton() // DapiQuoteView.swift
                }
                if printChoice.service == .slant, let estimate = store.estimate {
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(money(estimate["total"])) USD")
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                            if store.estimateIsCurrent && printQuantity(quantityText) != nil {
                                Text("Print estimate. Shipping is calculated in the draft.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("Previous estimate. The configuration has changed, so get a new estimate.", systemImage: "exclamationmark.circle")
                                    .font(.caption).foregroundStyle(.studioWarning)
                            }
                        }
                        Spacer()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(displayedEstimateRows(estimate, bodyCount: estimateBodyCount(estimateContext: store.estimateContext, file: selectedCloud)), id: \.0) { row in
                            HStack {
                                Text(row.0).foregroundStyle(.secondary)
                                Spacer()
                                Text(row.1)
                            }
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    private func modelAnalysisCard(_ file: Record) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeading(title: "Model analysis")
                if let notes = slantProductionNotes(file) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Notes from Slant’s production team", systemImage: "text.bubble")
                            .font(.callout.weight(.semibold))
                        Text(notes).font(.callout).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.studioAccent.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityElement(children: .combine)
                }
                if let imageURL = httpsPreviewImageURL(file) {
                    AsyncImage(url: imageURL) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFit().frame(maxHeight: 180).clipShape(RoundedRectangle(cornerRadius: 10))
                        case .failure:
                            EmptyView()
                        default:
                            ProgressView().frame(height: 80)
                        }
                    }
                }
                let entries = usableMetricEntries(file.metrics, supportRequired: supportRequiredFlag(file))
                if metricsAwaitingAnalysis(file.metrics) {
                    // `supportRequired` can be set at upload, before Slant has measured the part.
                    if let support = supportRequiredCaption(file) {
                        Text(support).font(.callout).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(metricsPendingCaption(createdAt: cloudFileDate(file, "createdAt"), now: Date()))
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        // One read-only GET /files/{id} per press; nothing polls by itself.
                        Button("Check Again") { Task { await store.refreshFile(id: file.id) } }
                            .disabled(store.busy || !store.hasKey)
                            .help("Ask Slant whether this model’s analysis has finished")
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 125))], alignment: .leading, spacing: 16) {
                        ForEach(entries, id: \.0) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.1).font(.caption).foregroundStyle(.secondary)
                                Text(entry.2).font(.headline)
                            }
                        }
                    }
                }
                let dates = cloudFileDateRows(file)
                if !dates.isEmpty {
                    Text(dates.map { "\($0.0) \($0.1)" }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("Technical details") {
                    VStack(alignment: .leading, spacing: 12) {
                        Button("Copy ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(file.id, forType: .string)
                        }
                        .accessibilityLabel("Copy ID")
                        Text(file.id).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }.studioDisclosureStyle()
            }
        }
    }

    // MARK: Derived

    private var filteredLocalModels: [LocalModel] {
        libraryModelsShown(store.localModels, search: search, filter: libraryFilter, sort: librarySort.wrappedValue)
    }

    private var filteredCloudFiles: [Record] {
        cloudFilesMatching(
            visibleCloudFiles(store.files, hidden: store.hiddenFileIDs, showHidden: showHiddenFiles),
            search: search
        )
    }
    private var hiddenCloudCount: Int {
        store.files.filter { store.hiddenFileIDs.contains($0.id) }.count
    }

    private var selectedCloud: Record? { store.files.first { $0.id == store.fileID } }
    private var selectedModelName: String {
        store.selectedLocal?.name ?? selectedCloud.map(cloudModelDisplayName) ?? "Choose a model"
    }
    private var inspectorTitle: String {
        store.selectedLocal?.name ?? selectedCloud.map(cloudModelDisplayName) ?? "Your next creation"
    }
    private var inspectorSubtitle: String {
        if let local = store.selectedLocal {
            return ModelFileFormat(url: local.url).map { "\($0.displayName) MODEL · LOCAL PREVIEW" } ?? "MODEL · LOCAL"
        }
        return "MODEL · UPLOADED TO SLANT"
    }
    private var hasSelection: Bool { store.selectedLocal != nil || selectedCloud != nil }
    private var currentPlatformSetupAction: PlatformSetupAction {
        platformSetupAction(platformsLoaded: store.loadedCatalogs.contains(.platforms), platformCount: store.platforms.count)
    }
    private var materialNeedsPreviousChoiceTag: Bool {
        !store.filamentID.isEmpty && !store.filaments.contains { $0.id == store.filamentID }
    }
    private var chosenMaterialOutOfStock: Bool {
        guard let filament = store.filaments.first(where: { $0.id == store.filamentID }) else { return false }
        return filamentAvailability(filament) == false
    }
    private var currentNextStep: ModelsNextStep {
        let localNeedsUpload = store.selectedLocal.map { $0.remoteID == nil } ?? false
        let uploading = uploadFocusID != nil && store.busy && isUploadStageProgress(store.progress)
        return modelsNextStep(
            hasKey: store.hasKey,
            platformID: store.platformID,
            hasSelection: hasSelection,
            hasLocalNeedingUpload: localNeedsUpload,
            fileID: store.fileID,
            filamentID: store.filamentID,
            hasEstimate: store.estimate != nil,
            estimateIsCurrent: store.estimateIsCurrent,
            isUploading: uploading
        )
    }

    // MARK: 3DAPI next steps

    private var currentDapiNextStep: DapiModelsNextStep {
        dapiModelsNextStep(
            hasSelection: hasSelection,
            selectedIsLocal: store.selectedLocal != nil,
            localFileExists: store.selectedLocal.map { FileManager.default.fileExists(atPath: $0.filePath) } ?? false,
            keySaved: dapi.isConfigured,
            quantityValid: printQuantity(quantityText) != nil
        )
    }

    /// Why the saved key can't order, once this session's account check has said so; nil before any check.
    private var dapiKnownOrderingProblem: String? {
        dapi.account.flatMap { dapiOrderingProblem(account: $0, onboardingOrderBlockers: dapi.onboarding?.orderBlockers ?? []) }
    }

    /// The next-action bar while 3DAPI is the print service. Get 3DAPI Quote… (with its own sheet) stays in the bar for
    /// every step, so a step change can't tear its sheet down; it shows only with a saved key and a local file. Neither
    /// button is a default or has a shortcut, and Order with 3DAPI… only opens the composer in Orders.
    private var dapiNextStepBlock: some View {
        let step = currentDapiNextStep
        let orderingProblem = dapiKnownOrderingProblem
        // Like Slant's estimate-then-order steps: Get 3DAPI Quote… leads until this session knows a ready quote for the
        // selected file (hashed once off the main actor and cached by `DapiConnection.fileHash(at:)`).
        let hasReadyQuote = dapiSelectedFileHash.flatMap { known in
            known.modelID == store.selectedLocal?.id ? dapi.readyQuoteID(forFileHash: known.hash) : nil
        } != nil
        let primary = dapiModelsPrimaryAction(hasReadyQuote: hasReadyQuote, orderingProblem: orderingProblem)
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(selectedModelName).font(.headline).lineLimit(1)
                Text(dapiModelsNextStepStatus(step, hasReadyQuote: hasReadyQuote, orderingProblem: orderingProblem))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            DapiQuoteButton(prominent: step == .ready && primary == .getQuote) // DapiQuoteView.swift
            switch step {
            case .needsModel:
                Button("Import Model…") { store.importModel() }
                    .buttonStyle(.borderedProminent)
            case .needsLocalCopy:
                Button("Download into Library") { downloadSelected() }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy || !store.hasKey)
            case .fileMissing:
                EmptyView()
            case .needsKey:
                Button("Add 3DAPI Key…") { store.requestSettings(.account) }
                    .buttonStyle(.borderedProminent)
            case .invalidQuantity:
                Button("Edit Quantity") { configurationRequest += 1 }
                    .buttonStyle(.borderedProminent)
            case .ready:
                let order = Button("Order with 3DAPI…") { orderWithDapi() }
                    .help(dapiOrderButtonHelp(orderingProblem: orderingProblem))
                if primary == .order {
                    order.buttonStyle(.borderedProminent)
                } else {
                    order.buttonStyle(.bordered)
                }
            }
        }
        .task(id: DapiFileHashRequest(modelID: store.selectedLocal?.id, path: store.selectedLocal?.filePath,
                                      active: dapi.isConfigured && step == .ready)) {
            await loadDapiSelectedFileHash()
        }
    }

    /// Hashes the selected library file for the ready-quote lookup, only while the bar is at its ready step.
    private func loadDapiSelectedFileHash() async {
        guard dapi.isConfigured, currentDapiNextStep == .ready, let local = store.selectedLocal else { return }
        if dapiSelectedFileHash?.modelID != local.id { dapiSelectedFileHash = nil }
        guard let hash = await dapi.fileHash(at: local.url), !Task.isCancelled,
              store.selectedLocal?.id == local.id else { return }
        dapiSelectedFileHash = DapiSelectedFileHash(modelID: local.id, hash: hash)
    }

    private struct DapiSelectedFileHash: Equatable {
        let modelID: UUID
        let hash: String
    }

    private struct DapiFileHashRequest: Equatable {
        let modelID: UUID?
        let path: String?
        let active: Bool
    }

    private func orderWithDapi() {
        guard let local = store.selectedLocal, let quantity = printQuantity(quantityText) else { return }
        store.openDapiComposer(dapiOrderPrefill(modelID: local.id, quantity: quantity))
    }

    private func isUploading(_ id: UUID) -> Bool {
        uploadFocusID == id && store.busy
    }

    private func removalDisabled(_ target: LibrarySelection) -> Bool {
        switch target {
        case .local(let id): return isUploading(id)
        case .cloud: return !store.hasKey || store.busy
        }
    }

    private func modelRemovalTitle(_ target: LibrarySelection) -> String {
        switch target {
        case .local: return "Remove this model from your library?"
        case .cloud: return "Delete this model from Slant?"
        }
    }

    private func modelRemovalMessage(_ target: LibrarySelection) -> String {
        switch target {
        case .local(let id):
            let model = store.localModels.first { $0.id == id }
            return localModelRemovalMessage(name: model?.name ?? "This model", isUploaded: model?.remoteID != nil,
                                            movesToTrash: model.map { isManagedModelCopy($0.url, supportDirectory: StudioStore.supportDirectory) } ?? true)
        case .cloud(let id):
            let name = store.files.first { $0.id == id }.map(cloudModelDisplayName) ?? "This model"
            return cloudModelDeletionMessage(name: name)
        }
    }

    private func commitQuantityText() {
        guard let value = printQuantity(quantityText) else { return }
        store.quantity = value
    }

    // MARK: Actions

    private func syncSelectionFromStore() {
        selection = librarySelection(selectedLocalID: store.selectedLocalID, fileID: store.fileID)
    }

    private func applySelection(_ new: LibrarySelection?) {
        switch new {
        case .local(let id):
            if let model = store.localModels.first(where: { $0.id == id }) {
                store.select(model)
            }
        case .cloud(let id):
            store.selectedLocalID = nil
            store.fileID = id
            store.estimate = nil
        case .none:
            break
        }
    }

    private func requestEstimate() {
        uploadConfirmedIDs.removeAll()
        Task { await store.quote() }
    }

    /// Upload Model, Upload Again and Upload Again…: reads the whole file list first (read-only) and checks the name,
    /// the linked cloud file's name for a linked model. Nothing is uploaded when it can't be read; a listed name asks
    /// (Upload as… / Replace File / Cancel). `reupload` (Upload Again…, also from the context menu) asks once even
    /// when the name is free, so a menu item never uploads by itself.
    private func startUpload(_ requestedID: UUID? = nil, reupload: Bool = false) {
        guard let model = requestedID.flatMap({ id in store.localModels.first { $0.id == id } }) ?? store.selectedLocal else { return }
        // Nothing can be uploaded while library saves are refused: say so before reading the file list or asking.
        if store.librarySaveBlocked {
            store.showError(libraryUploadBlockedMessage)
            return
        }
        if store.selectedLocalID != model.id { store.select(model) }
        let modelID = model.id
        let linkedFileID = model.remoteID
        let unconfirmed = store.unconfirmedUploadModelIDs.contains(modelID)
        uploadFocusID = modelID
        uploadConfirmedIDs.remove(modelID)
        uploadFailedIDs.remove(modelID)
        Task {
            guard let result = await store.checkUploadName(model.name, linkedFileID: linkedFileID) else {
                if uploadFocusID == modelID { uploadFocusID = nil }
                return
            }
            switch result.check {
            case .clear:
                if reupload {
                    if uploadFocusID == modelID { uploadFocusID = nil }
                    pendingReupload = PendingReupload(modelID: modelID, name: result.name, earlierUploadUnconfirmed: unconfirmed,
                                                      protectedFiles: result.protectedFiles())
                } else {
                    await upload(modelID, as: result.name, protectedFiles: result.protectedFiles())
                }
            case .conflict:
                if uploadFocusID == modelID { uploadFocusID = nil }
                pendingNameConflict = UploadNameConflict(result: result, modelID: modelID, earlierUploadUnconfirmed: unconfirmed)
            }
        }
    }

    /// After the same-name choice: uploads under the suggested name or, for Replace File, the listed file's own name
    /// (`uploadReplaceFileName`).
    private func uploadAfterNameChoice(_ conflict: UploadNameConflict, replacing: Bool) {
        guard let modelID = conflict.modelID, store.localModels.contains(where: { $0.id == modelID }) else { return }
        uploadFocusID = modelID
        Task {
            if replacing {
                await upload(modelID, as: uploadReplaceFileName(conflict), replacing: conflict.replacement,
                             protectedFiles: conflict.protectedWhenReplacing)
            } else {
                await upload(modelID, as: conflict.suggested, protectedFiles: conflict.protectedFiles)
            }
        }
    }

    private func upload(_ modelID: UUID, as name: String, replacing: UploadReplacement? = nil,
                        protectedFiles: [String: String]) async {
        uploadFocusID = modelID
        let succeeded = await store.uploadModel(id: modelID, as: name, replacing: replacing, protectedFiles: protectedFiles)
        // Only a confirmed upload linked to the file Slant returned says "Upload complete"; anything else (a refusal,
        // an unknown outcome, a failed Replace File, or a run that didn't start) shows the failed state instead.
        if succeeded, store.localModels.first(where: { $0.id == modelID })?.remoteID != nil {
            uploadConfirmedIDs.insert(modelID)
            uploadFailedIDs.remove(modelID)
        } else {
            uploadFailedIDs.insert(modelID)
            uploadConfirmedIDs.remove(modelID)
        }
        // A model whose link moved to this upload (Slant reused its file) is no longer confirmed as uploaded.
        uploadConfirmedIDs = uploadConfirmedIDs.filter { id in store.localModels.first { $0.id == id }?.remoteID != nil }
        if uploadFocusID == modelID { uploadFocusID = nil }
    }

    private func saveScaledCopy(_ model: LocalModel, mesh: STLMesh, factor: Double, fileDetails: ModelSourceDetails) {
        guard canSaveScaledCopy(model), !savingScaledCopy else { return }
        savingScaledCopy = true
        let name = scaledCopyName(URL(fileURLWithPath: model.name).lastPathComponent, factor: factor)
        let intent = model.partIntent
        let details = sourceDetailsForCopy(of: model, fromFile: fileDetails)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { () -> URL in
                    let data = try mesh.scaledSTLData(by: factor)
                    let folder = studioTempFolderURL(prefix: scaledCopyTempFolderPrefix)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent("\(name).stl")
                    do { try data.write(to: url, options: .atomic) }
                    catch { try? FileManager.default.removeItem(at: folder); throw error }
                    return url
                }
            }.value
            switch result {
            case .success(let url):
                // The copy carries the lock, a replica's way up and the print-ready lineage, as every Studio copy does.
                let lineage = studioCopyLineage(model)
                store.importModel(url, intent: intent, sourceDetails: details, inheritsZUpLock: lineage.inheritsZUpLock,
                                  origin: .studioToolCopy, keepsPlacement: lineage.keepsPlacement,
                                  fromPrintReadyCopy: lineage.fromPrintReadyCopy, copiedFrom: model.id)
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            case .failure(let error):
                store.showError(error.localizedDescription)
            }
            savingScaledCopy = false
        }
    }

    private func downloadSelected() {
        let id = store.fileID
        let typeHint = selectedCloud?.string("type")
        Task {
            _ = await store.run("Download into library") {
                let response = try await store.client.request("GET", path: "/files/\(encodedSegment(id))")
                let file = responseObject(response)
                guard let source = file["fileURL"] as? String, let url = URL(string: source), url.scheme?.lowercased() == "https" else {
                    throw StudioError("No download URL was returned for this model.")
                }
                // Storage's refusal is about the download link, never the API key (`slantDownloadFailureMessage`).
                let temp: URL
                do {
                    temp = try await store.client.downloadModel(from: url)
                } catch APIError.http(let status, _, _, _) {
                    throw StudioError(slantDownloadFailureMessage(status: status))
                }
                let ext = cloudDownloadExtension(recordType: (file["type"] as? String) ?? typeHint, downloadURL: url)
                let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".\(ext)")
                var moved = false
                defer { if !moved { try? FileManager.default.removeItem(at: temp) } }
                try FileManager.default.moveItem(at: temp, to: path)
                moved = true
                defer { try? FileManager.default.removeItem(at: path) }
                // Link only the model this download added, never whatever happens to be selected afterwards.
                guard let importedID = store.importModelReturningID(path, origin: .downloadedFromSlant),
                      let index = store.localModels.firstIndex(where: { $0.id == importedID }) else {
                    throw StudioError(store.error ?? "Plinth couldn’t add the downloaded model to your library.")
                }
                store.localModels[index].remoteID = id
                store.localModels[index].name = (file["name"] as? String).flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                } ?? "Untitled model"
                if store.selectedLocalID == importedID { store.fileID = id }
                store.saveModels()
            }
        }
    }
}

/// An upload held back because its name is already in the seller's Slant files (`SlantUploadNameCheck.conflict`).
struct UploadNameConflict: Equatable {
    /// The library model to upload (Models), or nil for Upload from URL.
    var modelID: UUID?
    /// The checked name; Upload Again's confirmation uses it. Replace File sends `existing` (`uploadReplaceFileName`).
    var name: String
    /// The listed Slant file's name.
    var existing: String
    /// The listed file's own ID, when it has one.
    var existingFileID: String?
    /// The next free "Name N"; Upload as… uses it.
    var suggested: String
    /// The match is this model's linked file (its earlier upload).
    var ownEarlierUpload: Bool
    /// Slant didn't confirm this model's last upload, so the match may be that upload.
    var earlierUploadUnconfirmed: Bool
    /// The pre-PUT guard's lists: every file the check read, and the same less the file being replaced.
    var protectedFiles: [String: String]
    var protectedWhenReplacing: [String: String]

    var replacement: UploadReplacement { UploadReplacement(fileID: existingFileID, fileName: existing) }
}

extension UploadNameConflict {
    /// From a `.conflict` check; nil for `.clear`.
    init?(result: SlantUploadNameCheckResult, modelID: UUID?, earlierUploadUnconfirmed: Bool) {
        guard case .conflict(let existing, let suggested) = result.check else { return nil }
        self.init(modelID: modelID, name: result.name, existing: existing, existingFileID: result.conflictFileID,
                  suggested: suggested, ownEarlierUpload: result.conflictIsLinkedFile,
                  earlierUploadUnconfirmed: earlierUploadUnconfirmed && !result.conflictIsLinkedFile,
                  protectedFiles: result.protectedFiles(), protectedWhenReplacing: result.protectedFiles(replacing: result.conflictFileID))
    }
}

/// The name a Replace File sends: the listed file's own name, the one form Slant is known to match (an upload under
/// an identical name reused that file, 30 Oct 2026), since the check matches more loosely (any case, spacing, model
/// endings). The checked name only when the listed name is blank. The pre-PUT guard still stops an upload Slant
/// would put in another file (`uploadReplacePlaceholderMismatch`).
func uploadReplaceFileName(_ conflict: UploadNameConflict) -> String {
    let listed = conflict.existing.trimmingCharacters(in: .whitespacesAndNewlines)
    return listed.isEmpty ? conflict.name : listed
}

/// Upload Again… with no file of that name listed: waiting for its one confirmation.
struct PendingReupload: Equatable {
    var modelID: UUID
    var name: String
    var earlierUploadUnconfirmed: Bool
    var protectedFiles: [String: String]
}

/// The next-action bar after an upload whose confirm wasn't answered clearly.
let uploadUnconfirmedStatusText = uploadUnconfirmedMessage

/// The Catalogue's material type chip, read by VoiceOver: "PLA, 1 material", "PETG, 12 materials".
func materialTypeChipAccessibilityLabel(_ title: String, count: Int) -> String {
    "\(title), \(count) \(count == 1 ? "material" : "materials")"
}

/// The English words macOS Dictation often writes for small numbers, which `printQuantity` reads ("five", "Twelve").
let printQuantityWords: [String: Int] = [
    "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
    "eighteen": 18, "nineteen": 19, "twenty": 20,
]

/// A print quantity as typed or dictated: a whole number from 1 to 10,000, otherwise nil. Shared by every quantity
/// field: Models, the Get 3DAPI quote sheet, the 3DAPI composer, the Slant composer (`orderQuantityFromText`), Compare
/// estimates and the Saved Products editor. Surrounding spaces are ignored, as are grouping separators in groups of
/// three ("1,000", "10 000"), a trailing "unit", "units", "x" or "×" ("12 units", "12x"), and leading zeros ("012" is
/// 12, as it always was: a zero in front can't change the number). The words one to twenty, in any case, are read as
/// their numbers ("five", "Twelve units", "twenty x"; the suffix needs a space after a word). Anything else (zero,
/// signs, decimals, other words, a bad grouping such as "1,00", "0,500" or "1,0000") is nil, never a guess.
func printQuantity(_ text: String) -> Int? {
    var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let word = printQuantityWords[body.lowercased()] { return word }
    let lower = body.lowercased()
    for suffix in ["units", "unit", "x", "×"] where lower.hasSuffix(suffix) {
        let rest = String(body.dropLast(suffix.count))
        body = rest.trimmingCharacters(in: .whitespaces)
        if let word = printQuantityWords[body.lowercased()] {
            // "five units", "six x"; never "fivex" or "sixunits".
            return rest.last?.isWhitespace == true ? word : nil
        }
        break
    }
    guard !body.isEmpty else { return nil }
    let isDigit: (Character) -> Bool = { $0.isASCII && $0.isNumber }
    var digits = body
    if !body.allSatisfy(isDigit) {
        // One kind of grouping separator, between groups of exactly three digits after a first group of one to three.
        let separators: [Character] = [",", " ", "\u{00A0}", "\u{202F}"]
        guard let separator = body.first(where: { !isDigit($0) }), separators.contains(separator) else { return nil }
        let groups = body.split(separator: separator, omittingEmptySubsequences: false)
        guard groups.count >= 2, groups.allSatisfy({ $0.allSatisfy(isDigit) }),
              (1...3).contains(groups[0].count), groups[0].first != "0",
              groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        digits = groups.joined()
    }
    guard let value = Int(digits), (1...10000).contains(value) else { return nil }
    return value
}

/// The large-quantity notice for the Models quantity field, where an extra zero is easy to type.
func printQuantityNotice(_ text: String) -> String? {
    printQuantity(text).flatMap { largeQuantityNotice($0) }
}

struct LoadedPreviewMesh {
    let url: URL
    let mesh: STLMesh
    var format: ModelFileFormat = .stl
    var objectCount = 1
    var inexactFaces = 0
    var sourceDetails = ModelSourceDetails()

    init(url: URL, mesh: STLMesh) { self.url = url; self.mesh = mesh }
    init(url: URL, model: PreviewModel) {
        self.url = url
        mesh = model.mesh
        format = model.format
        objectCount = model.objectCount
        inexactFaces = model.inexactFaces
        sourceDetails = model.sourceDetails
    }
}

/// The Reinforce card's scroll position in the inspector, for Review for Printing's "Open Reinforce" link.
let improveForPrintingReinforceCardID = "improve-for-printing-reinforce"

/// Shown for OBJ and 3MF models in place of the Improve for printing tools.
let stlToolsNoticeText = "The Improve for printing tools work on STL files, so they use a separate STL copy of this model."

/// The optional geometry tools for an STL model, collapsed and in the order they're usually used: Review for Printing
/// first, then Repair and simplify, Size and base (once the preview's mesh is loaded), Optimise for purpose,
/// Auto-improve, Reinforce and Design improvements. Each saves a separate copy; this view only arranges them. Design
/// improvements appears only when it can edit this model (a plain rectangular box) or when the model is a copy with an
/// edge edit, whose summary it shows.
struct ImproveForPrintingSection: View {
    let model: LocalModel
    /// The inspector's preview of this model, which Size and base works from.
    let loaded: LoadedPreviewMesh?
    /// The model's mesh, loaded only when its edges can be edited automatically.
    @State private var edgeEditableMesh: STLMesh?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "Improve for printing", caption: "Optional · Each tool saves a separate copy and keeps your original.")
                .padding(.top, 4)
            PrintReviewCard(model: model)
            MeshToolsCard(model: model)
            if let loaded {
                MeshFitCard(model: model, loaded: loaded)
            }
            PrintOrientationCard(model: model)
            AutoImproveCard(model: model, triangles: loaded?.mesh.triangleCount)
            ReinforcementCard(model: model).id(improveForPrintingReinforceCardID)
            if model.designImprovement != nil || edgeEditableMesh != nil {
                DesignImprovementsCard(model: model, mesh: edgeEditableMesh)
            }
        }
        .task(id: model.id) {
            edgeEditableMesh = nil
            guard model.supportsPreview, model.designImprovement == nil else { return }
            let url = model.url
            let mesh = await Task.detached(priority: .userInitiated) { () -> STLMesh? in
                guard let mesh = try? STLMesh.read(from: url),
                      edgeImprovementAvailable(mesh.edgeDesignCheck(), extent: mesh.maximum - mesh.minimum) else { return nil }
                return mesh
            }.value
            guard !Task.isCancelled else { return }
            edgeEditableMesh = mesh
        }
    }
}

/// The next-action bar's status line. `actionStatus` covers a missing material, quantity or stock before this.
func nextStepStatusText(_ step: ModelsNextStep) -> String {
    switch step {
    case .needsSetup: return "Connect your account to upload and estimate."
    case .needsPlatform: return "Choose or create a platform to upload and order."
    case .needsModel: return "Import a model to get started."
    case .uploading: return "Uploading your model…"
    case .needsUpload: return "Upload this model to request an estimate."
    case .needsEstimate: return "Get an estimate for this material and quantity."
    case .estimateStale: return "The configuration has changed. Get a new estimate."
    case .readyForDraft: return "Your estimate is ready. Create an order draft when you’re set."
    }
}

/// What the next-action bar offers while no platform is chosen: create the first one directly when the account has
/// none, otherwise choose one in Settings (also where platforms load if they haven't yet).
enum PlatformSetupAction: Equatable {
    case createPlatform, chooseInSettings
}

func platformSetupAction(platformsLoaded: Bool, platformCount: Int) -> PlatformSetupAction {
    platformsLoaded && platformCount == 0 ? .createPlatform : .chooseInSettings
}

func platformSetupStatus(_ action: PlatformSetupAction) -> String {
    switch action {
    case .createPlatform: return "Create a platform to upload models and place orders."
    case .chooseInSettings: return "Choose a default platform in Settings to upload models and place orders."
    }
}

/// The Material picker's sections: one per type, in `filamentTypes` order, keeping the catalog order within each.
struct MaterialPickerSection {
    let type: String
    let materials: [Record]
}

func materialPickerSections(_ filaments: [Record]) -> [MaterialPickerSection] {
    filamentTypes(in: filaments).map { MaterialPickerSection(type: $0, materials: filamentsMatching(filaments, type: $0)) }
}

func localModelRemovalMessage(name: String, isUploaded: Bool, movesToTrash: Bool = true) -> String {
    var message = movesToTrash
        ? "“\(name)” will be removed from Plinth and its library copy moved to the Trash. To restore it, choose Edit › Undo. The original file on your Mac isn’t touched."
        : "“\(name)” will be removed from Plinth. The original file on your Mac isn’t touched."
    if isUploaded { message += " The uploaded copy stays in your Slant account." }
    return message
}

func cloudModelDeletionMessage(name: String) -> String {
    "“\(name)” will be permanently deleted from your Slant 3D account. This can’t be undone. Copies in your library on this Mac are kept."
}

func cloudDownloadExtension(recordType: String?, downloadURL: URL) -> String {
    let fromType = (recordType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["stl", "obj", "3mf"].contains(fromType) { return fromType }
    let ext = downloadURL.pathExtension.lowercased()
    if ["stl", "obj", "3mf"].contains(ext) { return ext }
    return "stl"
}

// MARK: - Upload from URL

struct ImportFromURLSheet: View {
    @EnvironmentObject var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var name = ""
    @State private var validation: String?
    @State private var pendingNameConflict: UploadNameConflict?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Upload from URL").font(.title2.weight(.bold))
                Text("Slant fetches the model from this link straight into your Slant account. It isn’t added to your library on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
            Divider()
            Form {
                TextField("Link", text: $url, prompt: Text("https://…"))
                TextField("Name", text: $name, prompt: Text("Model name in Slant"))
                if let validation {
                    Label(validation, systemImage: "exclamationmark.triangle").foregroundStyle(.studioWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .disabled(store.busy)
            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(store.busy)
                Spacer()
                // No Return shortcut: no keyboard shortcut may upload (AGENTS.md); uploading takes a click.
                Button("Upload") { importModel() }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy || !store.hasKey)
            }
            .padding(20)
        }
        .frame(width: 480, height: validation == nil ? 350 : 420)
        .confirmationDialog(
            "This name is already in your Slant files",
            isPresented: Binding(get: { pendingNameConflict != nil }, set: { if !$0 { pendingNameConflict = nil } }),
            titleVisibility: .visible,
            presenting: pendingNameConflict
        ) { conflict in
            Button("Upload as “\(conflict.suggested)”") {
                name = conflict.suggested
                Task { await send(url, name: conflict.suggested) }
            }
            .disabled(store.busy || !store.hasKey)
            // `POST /files` is one step, so the pre-PUT guard can't run here; an unclear outcome unlinks the file's models.
            // Sent under the listed file's own name, with the `type` still read from the name the seller typed.
            Button("Replace File", role: .destructive) {
                Task { await send(url, name: uploadReplaceFileName(conflict), typeHint: conflict.name, replacing: conflict.replacement) }
            }
            .disabled(store.busy || !store.hasKey)
            // Return and Escape cancel: no keyboard shortcut may upload (AGENTS.md), so either upload takes a click.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { conflict in
            Text(slantUploadNameConflictMessage(existing: conflict.existing))
        }
    }

    private func importModel() {
        // Nothing can be uploaded while library saves are refused: say so before reading the file list or asking.
        if store.librarySaveBlocked {
            validation = libraryUploadBlockedMessage
            return
        }
        if let problem = importFromURLValidation(url: url, name: name) {
            validation = problem
            return
        }
        guard !store.platformID.isEmpty else {
            validation = "Choose a default platform in Settings › Account."
            return
        }
        validation = nil
        let link = url
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            // Slant keeps one file per owner and name: read the whole file list first (read-only). Nothing is sent when
            // it can't be read, and a listed name asks before anything is sent.
            guard let result = await store.checkUploadName(trimmedName, retryHint: slantUploadNameCheckRetryInURLSheet) else {
                if let message = takeStoreErrorForSettings(store) { validation = message }
                return
            }
            switch result.check {
            case .clear:
                await send(link, name: trimmedName)
            case .conflict:
                pendingNameConflict = UploadNameConflict(result: result, modelID: nil, earlierUploadUnconfirmed: false)
            }
        }
    }

    private func send(_ link: String, name: String, typeHint: String? = nil, replacing: UploadReplacement? = nil) async {
        if await store.importModelFromURL(link, name: name, typeHintName: typeHint, replacingFileID: replacing.map { $0.fileID ?? "" },
                                          replacingFileName: replacing?.fileName ?? "") {
            dismiss()
        } else if let message = takeStoreErrorForSettings(store) {
            // Never retried. The window's alert would wait behind this sheet, so the reason is shown here instead.
            validation = message
        }
    }
}

// MARK: - Estimate / status helpers

/// The estimate's breakdown under the headline total. Left out on purpose:
/// - `estimatedPrintTime` and `totalMaterial`: the OpenAPI gives no unit, and live values don't match Model analysis
///   (6.66 against 402 minutes for the same 3MF), so any unit would be a guess. Model analysis on the same screen shows
///   the documented print time (minutes) and weight (grams).
/// - `subtotal` ("before surcharges"): live replies differ from the price per unit even with no surcharges (7.64
///   against 9.93), so listing it beside the total reads as a contradiction.
/// Surcharges, which `total` includes, are listed only when one is charged.
/// `bodyCount` is Slant's `metrics.bodyCount` for the estimated file, when known; it names the body charge.
func estimateRows(_ estimate: [String: Any], bodyCount: Int? = nil) -> [(String, String)] {
    var rows: [(String, String)] = []
    if estimate["pricePerUnit"] != nil { rows.append(("Price per unit", money(estimate["pricePerUnit"]))) }
    if let quantity = estimate["quantity"] { rows.append(("Quantity", String(describing: quantity))) }
    if estimateAmountIsCharged(estimate["bodyChargeCost"]) { rows.append((estimateBodyChargeLabel(bodyCount: bodyCount), money(estimate["bodyChargeCost"]))) }
    if estimateAmountIsCharged(estimate["oversizeSurcharge"]) { rows.append(("Oversize fee", money(estimate["oversizeSurcharge"]))) }
    if estimate["total"] != nil { rows.append(("Total", money(estimate["total"]))) }
    return rows
}

/// True for an amount above zero, and for a present value that can't be read (shown as "—" rather than hidden).
func estimateAmountIsCharged(_ value: Any?) -> Bool {
    guard let value, !(value is NSNull) else { return false }
    let decimal: Decimal?
    if let number = value as? NSNumber { decimal = number.decimalValue }
    else if let string = value as? String {
        decimal = Decimal(string: string.trimmingCharacters(in: .whitespaces), locale: Locale(identifier: "en_US_POSIX"))
    } else { decimal = nil }
    guard let decimal else { return true }
    return decimal > 0
}

func displayedEstimateRows(_ estimate: [String: Any], bodyCount: Int? = nil) -> [(String, String)] {
    estimateRows(estimate, bodyCount: bodyCount).filter { $0.0 != "Total" && $0.0 != "Quantity" }
}

/// "Charge for 9 extra bodies" when Slant's body count for the file is known and above one, else a plain name.
func estimateBodyChargeLabel(bodyCount: Int?) -> String {
    guard let bodyCount, bodyCount > 1 else { return "Charge for extra bodies" }
    let extra = bodyCount - 1
    return "Charge for \(extra.formatted()) extra \(extra == 1 ? "body" : "bodies")"
}

/// The body count to name the estimate's body charge with: only from the file the estimate was made for
/// (`estimateContext` starts with its file ID), so a previous file's estimate never borrows another file's count.
func estimateBodyCount(estimateContext: String, file: Record?) -> Int? {
    guard let file, let estimated = estimateContext.split(separator: "|", omittingEmptySubsequences: false).first,
          !estimated.isEmpty, String(estimated) == file.id else { return nil }
    return slantBodyCount(file.metrics)
}

/// Slant's `metrics.bodyCount` as a whole number of at least 1; nil when absent, null, fractional or unreadable.
func slantBodyCount(_ metrics: [String: Any]) -> Int? {
    let value: Double
    if let number = metrics["bodyCount"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { value = number.doubleValue }
    else if let text = metrics["bodyCount"] as? String, let parsed = Double(text.trimmingCharacters(in: .whitespaces)) { value = parsed }
    else { return nil }
    guard value.isFinite, value >= 1, value <= 1_000_000, value == value.rounded() else { return nil }
    return Int(value)
}

func estimateDisabledReason(hasKey: Bool, fileID: String, filamentID: String, busy: Bool, materialAvailable: Bool? = nil) -> String? {
    if busy { return nil }
    if !hasKey { return "Connect your account first" }
    if fileID.isEmpty { return "Upload this model first" }
    if filamentID.isEmpty { return "Choose a material" }
    if materialAvailable == false { return "This material is out of stock" }
    return nil
}

func orderDraftDisabledReason(estimateIsCurrent: Bool, filamentID: String, busy: Bool, materialAvailable: Bool? = nil) -> String? {
    if busy { return nil }
    if filamentID.isEmpty { return "Choose a material" }
    if materialAvailable == false { return "This material is out of stock" }
    if !estimateIsCurrent { return "Configuration changed · request a new estimate" }
    return nil
}

func uploadDisabledReason(hasKey: Bool, platformID: String) -> String? {
    if !hasKey || platformID.isEmpty { return "Connect your Slant account and choose a platform to upload." }
    return nil
}

func isUploadStageProgress(_ progress: String) -> Bool {
    if progress.hasPrefix("Upload") { return true }
    switch progress {
    case "Preparing upload…", "Requesting upload URL…", "Uploading model…", "Confirming upload and processing model…":
        return true
    default:
        return false
    }
}

func displayName(for record: Record, fallback: String) -> String {
    let named = record.string("name").trimmingCharacters(in: .whitespacesAndNewlines)
    return named.isEmpty ? fallback : named
}

func cloudModelDisplayName(_ record: Record) -> String {
    displayName(for: record, fallback: "Untitled model")
}

func catalogDisplayFallback(_ kind: Destination) -> String {
    switch kind {
    case .materials: return "Untitled material"
    case .components: return "Untitled component"
    case .stationery: return "Untitled stationery"
    case .platforms: return "Untitled platform"
    default: return "Untitled"
    }
}

func cloudFilesMatching(_ files: [Record], search: String) -> [Record] {
    let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return files }
    return files.filter { cloudModelDisplayName($0).localizedCaseInsensitiveContains(trimmed) }
}

func cloudLibraryLoadsFirstPage(filesEmpty: Bool) -> Bool { filesEmpty }

func indexedRecords(_ records: [Record]) -> [(id: String, record: Record)] {
    records.enumerated().map { (id: "\($0.offset)-\($0.element.id)", record: $0.element) }
}

func money(_ value: Any?) -> String {
    let decimal: Decimal
    if let number = value as? NSDecimalNumber { decimal = number.decimalValue }
    else if let number = value as? NSNumber { decimal = number.decimalValue }
    else if let string = value as? String, let parsed = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")) { decimal = parsed }
    else { return "—" }
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = true
    formatter.minimumFractionDigits = 2
    formatter.maximumFractionDigits = 2
    return formatter.string(from: NSDecimalNumber(decimal: decimal)).map { "$\($0)" } ?? "—"
}

func metricName(_ key: String) -> String {
    ["x": "Width", "y": "Depth", "z": "Height", "weight": "Weight", "volume": "Volume", "bodyCount": "Bodies", "printTimeEstimate": "Print time",
     "supportRequired": "Needs supports", "supportVolumeEstimate": "Support volume (est.)"][key] ?? key
}

func metricUnit(_ key: String, _ metrics: [String: Any]) -> String {
    if key == "weight" {
        if let unit = metrics["weightUnit"] as? String, !unit.isEmpty { return displayUnit(unit) }
    }
    // Live `metrics.units` names one `dimensions` unit for x, y and z (30 Oct 2026); a null unit is skipped.
    let units = metrics["units"] as? [String: Any]
    let named = (units?[key] as? String) ?? (["x", "y", "z"].contains(key) ? units?["dimensions"] as? String : nil)
    if let unit = named, !unit.trimmingCharacters(in: .whitespaces).isEmpty {
        return displayUnit(unit)
    }
    return ["x": "mm", "y": "mm", "z": "mm", "weight": "g", "volume": "cm³", "printTimeEstimate": "min",
            "surfaceArea": "mm²", "supportVolumeEstimate": "cm³"][key]
        ?? ""
}

/// Slant's `units` write powers as plain digits ("cm3", "mm2"); shows them with superscripts. Others pass through.
func displayUnit(_ unit: String) -> String {
    let trimmed = unit.trimmingCharacters(in: .whitespaces)
    let superscripts: [String: String] = [
        "mm2": "mm²", "cm2": "cm²", "m2": "m²", "in2": "in²", "mm^2": "mm²", "cm^2": "cm²",
        "mm3": "mm³", "cm3": "cm³", "m3": "m³", "in3": "in³", "mm^3": "mm³", "cm^3": "cm³",
    ]
    return superscripts[trimmed.lowercased()] ?? trimmed
}

/// True when a `printTimeEstimate` unit means minutes (the OpenAPI's documented unit, used when none is given).
func isMinutesUnit(_ unit: String) -> Bool {
    ["min", "mins", "minute", "minutes"].contains(unit.trimmingCharacters(in: .whitespaces).lowercased())
}

/// Minutes as "45 min" under an hour and "6 h 42 min" (or "2 h") from an hour, rounded to the nearest minute.
/// Nil for values that aren't a finite, non-negative number.
func formattedPrintMinutes(_ value: Any?) -> String? {
    let minutes: Double
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { minutes = number.doubleValue }
    else if let text = value as? String, let parsed = Double(text.trimmingCharacters(in: .whitespaces)) { minutes = parsed }
    else { return nil }
    guard minutes.isFinite, minutes >= 0, minutes < 100_000_000 else { return nil }
    let total = Int(minutes.rounded())
    if total == 0 && minutes > 0 { return "Under 1 min" }
    if total < 60 { return "\(total) min" }
    let hours = total / 60, rest = total % 60
    return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
}

func metricDisplayValue(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    let text = String(describing: value)
    if text.isEmpty || text == "<null>" || text.lowercased() == "null" { return nil }
    return text
}

/// Metric tiles for Model analysis. `supportRequired` (from `metrics` or the file record) shows as Yes/No in place of
/// surface area, which isn't useful for ordering.
func usableMetricEntries(_ metrics: [String: Any], supportRequired: Bool? = nil) -> [(String, String, String)] {
    ["x", "y", "z", "weight", "volume", "supportRequired", "supportVolumeEstimate", "bodyCount", "printTimeEstimate"].compactMap { key in
        if key == "supportRequired" {
            guard let supportRequired = supportRequired ?? supportRequiredFlag(metrics["supportRequired"]) else { return nil }
            return (key, metricName(key), supportRequired ? "Yes" : "No")
        }
        guard let display = metricDisplayValue(metrics[key]) else { return nil }
        let unit = metricUnit(key, metrics)
        if key == "printTimeEstimate", isMinutesUnit(unit), let formatted = formattedPrintMinutes(metrics[key]) {
            return (key, metricName(key), formatted)
        }
        let value = unit.isEmpty ? display : "\(display) \(unit)"
        return (key, metricName(key), value)
    }
}

/// The File schema's `notes`: "Production notes from Slant3D team". Nil when absent, null or blank.
func slantProductionNotes(_ record: Record) -> String? {
    guard let raw = record.values["notes"] as? String else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// Upload and last-update dates from the File schema's `createdAt` / `updatedAt`, when they parse.
/// The update is listed only when it differs from the upload.
func cloudFileDateRows(_ record: Record, formatter: (Date) -> String = { $0.formatted(date: .abbreviated, time: .shortened) }) -> [(String, String)] {
    func parse(_ key: String) -> Date? { cloudFileDate(record, key) }
    var rows: [(String, String)] = []
    let created = parse("createdAt")
    if let created { rows.append(("Uploaded", formatter(created))) }
    if let updated = parse("updatedAt"), created.map({ abs(updated.timeIntervalSince($0)) >= 1 }) ?? true {
        rows.append(("Updated", formatter(updated)))
    }
    return rows
}

/// A File record's ISO 8601 date (`createdAt`, `updatedAt`), with or without fractional seconds; nil otherwise.
func cloudFileDate(_ record: Record, _ key: String) -> Date? {
    guard let text = record.values[key] as? String else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
}

/// How long after upload a file with no metrics stops reading as "still analysing" (a judgement: fresh uploads are
/// measured within minutes).
let metricsPendingStaleAfter: TimeInterval = 3600

/// Model analysis's line while Slant reports no metrics. Slant's docs say every value reads null until the file has been
/// analysed, so a fresh upload (or one with no readable upload date) is "Analysing…"; after an hour it says plainly that
/// Slant hasn't measured it and what the seller can do. Copy only: Check Again stays one read per press, nothing polls,
/// and nothing is claimed about why or about estimates.
func metricsPendingCaption(createdAt: Date?, now: Date,
                           formatter: (Date) -> String = { $0.formatted(date: .abbreviated, time: .omitted) }) -> String {
    guard let createdAt, now.timeIntervalSince(createdAt) > metricsPendingStaleAfter else {
        return "Analysing… Metrics appear once Slant finishes processing."
    }
    return "Slant hasn’t measured this model since it was uploaded on \(formatter(createdAt)). Check Again asks once more; if it stays unmeasured, try uploading the model again."
}

/// True until Slant reports a measured metric; `supportRequired` alone can be decided at upload.
func metricsAwaitingAnalysis(_ metrics: [String: Any]) -> Bool {
    usableMetricEntries(metrics).allSatisfy { $0.0 == "supportRequired" }
}

func supportRequiredFlag(_ value: Any?) -> Bool? {
    guard let value, !(value is NSNull) else { return nil }
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

/// `supportRequired` from the file's `metrics`, or the record itself.
func supportRequiredFlag(_ record: Record) -> Bool? {
    supportRequiredFlag(record.metrics["supportRequired"]) ?? supportRequiredFlag(record.values["supportRequired"])
}

func supportRequiredCaption(_ record: Record) -> String? {
    supportRequiredFlag(record).map { $0 ? "Needs supports · Yes" : "Needs supports · No" }
}

/// A file's preview picture from Slant's reply, loaded automatically by `AsyncImage`: only a link that passes
/// `storageLinkProblem` (https to a named, non-local host on the default port, no sign-in details or fragment). Only
/// this link is checked: `AsyncImage` follows any redirect without the check.
func httpsPreviewImageURL(_ record: Record) -> URL? {
    let nested = (record.metrics["imageURL"] as? String) ?? (record.metrics["imageUrl"] as? String) ?? ""
    let raw = nested.isEmpty ? record.string("imageURL", "imageUrl") : nested
    guard let url = URL(string: raw), url.scheme?.lowercased() == "https", storageLinkProblem(url) == nil else { return nil }
    return url
}

func webhookResendResultMessage(_ result: WebhookResendResult) -> String {
    "Attempted \(result.attempted) · delivered \(result.delivered) · failed \(result.failed) · expired \(result.expired) · remaining \(result.remaining)"
}

func filamentPickerLabel(_ record: Record) -> String {
    let name = materialDisplayName(displayName(for: record, fallback: "Untitled material"))
    if let stock = filamentAvailabilityLabel(record) { return "\(name) · \(stock)" }
    return name
}

func componentFactRows(_ record: Record) -> [(String, String)] {
    var rows: [(String, String)] = []
    if metricDisplayValue(record.values["price"]) != nil {
        rows.append(("Price", catalogPriceText(record.values["price"], priceUnit: record.string("priceUnit"))))
    }
    // Slant's free text as written: it carries its own units, and `dimensionUnit` ("mm" on every live row) doesn't.
    if let dimensions = catalogDimensionsText(record.string("dimensions")) {
        rows.append(("Dimensions", dimensions))
    }
    let weight = record.string("weight")
    // The Component schema sends `weight` as a number with a separate `weightUnit` ("g").
    if let number = catalogNumberText(record.values["weight"]), let unit = record.string("weightUnit").nilIfEmpty {
        rows.append(("Weight", "\(number) \(unit)"))
    } else if !weight.isEmpty { rows.append(("Weight", weight)) }
    if let tags = record.values["tags"] as? [Any] {
        let labels = tags.compactMap { metricDisplayValue($0) }
        if !labels.isEmpty { rows.append(("Tags", labels.joined(separator: ", "))) }
    } else if let tags = record.string("tags").nilIfEmpty {
        rows.append(("Tags", tags))
    }
    return rows
}

func componentCategoryLabel(_ record: Record, categories: [Record] = []) -> String? {
    let named = record.string("category", "categoryName").trimmingCharacters(in: .whitespacesAndNewlines)
    if !named.isEmpty { return named }
    let categoryID = record.string("categoryId", "categoryID")
    return componentCategoryName(id: categoryID, in: categories)
}

/// Ordered keyword → SF Symbol table; the first keyword found in a record's name, category, or tags wins.
private let catalogSymbolKeywords: [(keywords: [String], symbol: String)] = [
    (["magnet"], "circle.circle"),
    (["battery", "batteries", "cell"], "battery.100"),
    (["charger", "usb", "cable", "wire", "connector"], "cable.connector"),
    (["plug", "power supply", "adapter"], "powerplug"),
    (["led", "light", "bulb", "lamp"], "lightbulb"),
    (["screw", "bolt", "fastener", "threaded", "heat set", "standoff", "m2", "m3", "m4", "m5"], "wrench.and.screwdriver"),
    (["nut", "washer"], "hexagon"),
    (["feet", "foot", "bumper", "pad"], "circle.bottomhalf.filled"),
    (["key", "keyring", "keychain"], "key"),
    (["bearing", "wheel", "ring"], "circle.dotted"),
    (["motor", "fan"], "fan"),
    (["switch", "button"], "switch.2"),
    (["sensor", "pcb", "board", "chip"], "cpu"),
    (["speaker", "buzzer", "audio"], "speaker.wave.2"),
    (["spring", "gear", "hinge"], "gearshape"),
    (["clip", "clamp"], "paperclip"),
    (["chain", "lanyard", "strap", "cord"], "link"),
    (["glue", "adhesive", "tape"], "drop"),
    (["sticker", "label", "tag"], "tag"),
    (["card", "insert", "note", "flyer", "thank"], "text.rectangle"),
    (["box", "mailer", "carton"], "shippingbox"),
    (["bag", "pouch", "sleeve"], "bag"),
    (["envelope"], "envelope")
]

func catalogItemSymbol(_ record: Record, kind: Destination, categoryName: String? = nil) -> String {
    var haystack = [record.string("name"), categoryName ?? "", record.string("category", "categoryName")]
    if let tags = record.values["tags"] as? [Any] {
        haystack.append(contentsOf: tags.compactMap { metricDisplayValue($0) })
    }
    let words = Set(haystack.joined(separator: " ").lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty })
    let text = haystack.joined(separator: " ").lowercased()
    for entry in catalogSymbolKeywords {
        let hit = entry.keywords.contains { keyword in
            keyword.contains(" ") ? text.contains(keyword) : words.contains(keyword) || words.contains(keyword + "s") || words.contains(keyword + "es")
        }
        if hit { return entry.symbol }
    }
    return kind.icon
}

/// A component or stationery picture from Slant's catalogue, loaded automatically: only a link that passes
/// `storageLinkProblem`, as for file previews.
func catalogItemImageURL(_ record: Record) -> URL? {
    let raw = record.string("imageUrl", "imageURL", "image_url")
    guard let url = URL(string: raw), url.scheme?.lowercased() == "https", storageLinkProblem(url) == nil else { return nil }
    return url
}

func importFromURLValidation(url: String, name: String) -> String? {
    let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedURL.lowercased().hasPrefix("https://") { return "Use an https:// link to upload a model." }
    if trimmedName.isEmpty { return "Enter a name for the uploaded model." }
    return nil
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - CatalogView

/// The catalog kinds Catalog has already tried to load by itself this session. Memory only.
@MainActor enum CatalogLoadOnShow {
    static var tried: Set<Destination> = []
}

/// Materials, components and stationery. Platforms are managed in Settings › Account (PlatformsSettingsView.swift).
struct CatalogView: View {
    @EnvironmentObject var store: StudioStore
    let kind: Destination
    @State private var search = ""
    @State private var selected: Record?
    @State private var pendingOrderLine: OrderLine?
    @State private var materialType: String?

    private var records: [Record] {
        switch kind {
        case .materials: store.filaments
        case .components: store.components
        case .stationery: store.stationery
        default: []
        }
    }
    private var filtered: [Record] {
        let typed = kind == .materials ? filamentsMatching(records, type: materialType) : records
        let categories = kind == .components ? store.componentCategories : []
        return catalogRecordsSortedByTitle(typed.filter { catalogRecordMatches($0, search: search, categories: categories) },
                                           kind: kind)
    }
    private var untitledFallback: String { catalogDisplayFallback(kind) }
    private var catalogLoaded: Bool { store.loadedCatalogs.contains(kind) }

    var body: some View {
        Group {
            if records.isEmpty {
                emptyCatalog
            } else {
                catalogContent
            }
        }
        .searchable(text: $search, prompt: "Search \(kind.rawValue.lowercased())")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Catalogue", selection: $store.catalogKind) {
                    ForEach(Destination.catalogKinds) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
            }
        }
        .sheet(item: $selected, onDismiss: presentPendingOrderDraft) { record in
            CatalogDetailSheet(record: record, kind: kind) { line in
                pendingOrderLine = line
            }
            .environmentObject(store)
        }
        .onAppear { loadOnShow(kind) }
        .onChange(of: store.filaments.count) { _, _ in
            if let materialType, !filamentTypes(in: store.filaments).contains(materialType) {
                self.materialType = nil
            }
        }
        .onChange(of: kind) { _, new in
            selected = nil
            search = ""
            loadOnShow(new)
        }
    }

    /// What each kind loads when shown: component categories each time, materials when stale, and Components or
    /// Stationery once a session if they haven't loaded (`catalogShouldLoadOnShow`). All are read-only GETs, one at a
    /// time; a failure shows the usual alert, and the Load button stays for a later try.
    private func loadOnShow(_ kind: Destination) {
        Task {
            if kind == .components { await store.loadComponentCategories() }
            if kind == .materials { await store.refreshFilamentsIfStale() }
            guard catalogShouldLoadOnShow(kind, loaded: store.loadedCatalogs.contains(kind), hasKey: store.hasKey,
                                          busy: store.busy || store.error != nil,
                                          alreadyTried: CatalogLoadOnShow.tried.contains(kind),
                                          rateLimitRemaining: store.rateLimit?.remaining) else { return }
            CatalogLoadOnShow.tried.insert(kind)
            await store.loadCatalog(kind)
        }
    }

    @ViewBuilder
    private var emptyCatalog: some View {
        let loaded = catalogLoaded
        EmptyState(
            icon: kind.icon,
            title: loaded ? "Nothing on this account" : "Not loaded yet",
            detail: emptyCatalogDetail(loaded: loaded)
        ) {
            if !loaded {
                Button(store.hasKey ? "Load" : "Connect Slant Account…") {
                    if store.hasKey {
                        Task { await store.loadCatalog(kind) }
                    } else {
                        store.requestSettings(.account)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.hasKey && store.busy)
            }
        }
    }

    private func emptyCatalogDetail(loaded: Bool) -> String {
        if loaded {
            return "No \(kind.rawValue.lowercased()) on this account yet."
        }
        if store.hasKey {
            return "Load live \(kind.rawValue.lowercased()) from Slant 3D."
        }
        return "Connect your account, then load live \(kind.rawValue.lowercased()) from Slant 3D."
    }

    private var catalogContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if kind == .materials, filamentTypes(in: records).count > 1 {
                    materialTypeChips
                        .padding(.horizontal, StudioMetrics.pagePadding)
                        .padding(.top, StudioMetrics.pagePadding)
                        .padding(.bottom, -8)
                }
                if filtered.isEmpty && !records.isEmpty {
                    Text("No \(kind.rawValue.lowercased()) match “\(search)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 24)
                        .padding(.top, 24)
                } else if !filtered.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
                        ForEach(indexedRecords(filtered), id: \.id) { row in
                            Button { selected = row.record } label: {
                                catalogCard(row.record)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(catalogRecordTitle(row.record, kind: kind))
                        }
                    }
                    .padding(StudioMetrics.pagePadding)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var materialTypeChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                typeChip("All", count: records.count, selected: materialType == nil) { materialType = nil }
                ForEach(filamentTypes(in: records), id: \.self) { type in
                    typeChip(type, count: filamentsMatching(records, type: type).count, selected: materialType == type) {
                        materialType = materialType == type ? nil : type
                    }
                }
            }
        }
    }

    private func typeChip(_ title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? Color.white : .primary)
            .background(selected ? Color.studioAccent : Color.studioCard, in: Capsule())
            .overlay(Capsule().stroke(selected ? Color.clear : Color.studioHairline))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(materialTypeChipAccessibilityLabel(title, count: count))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func presentPendingOrderDraft() {
        guard let line = pendingOrderLine else { return }
        pendingOrderLine = nil
        store.openOrderComposer(line: line)
    }

    private func catalogCard(_ record: Record) -> some View {
        let category = kind == .components ? componentCategoryLabel(record, categories: store.componentCategories) : nil
        return VStack(alignment: .leading, spacing: 0) {
            catalogArtwork(record, category: category)
                .frame(height: 128)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.03))
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(catalogRecordTitle(record, kind: kind))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2)
                    .frame(height: 34, alignment: .topLeading)
                Text(catalogCardSubtitle(record, category: category))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    catalogCardBadge(record)
                    Spacer()
                }
            }
            .padding(14)
        }
        .background(Color.studioCard)
        .clipShape(RoundedRectangle(cornerRadius: StudioMetrics.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: StudioMetrics.cardRadius).stroke(Color.studioHairline))
        .contentShape(RoundedRectangle(cornerRadius: StudioMetrics.cardRadius))
    }

    @ViewBuilder
    private func catalogArtwork(_ record: Record, category: String?) -> some View {
        if kind == .materials {
            Circle()
                .fill(Color(hex: record.string("hexValue")))
                .frame(width: 64, height: 64)
                .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                .overlay(Circle().stroke(Color.studioHairline))
        } else {
            StudioTile(
                symbol: catalogItemSymbol(record, kind: kind, categoryName: category),
                imageURL: catalogItemImageURL(record),
                size: 84
            )
        }
    }

    private func catalogCardSubtitle(_ record: Record, category: String?) -> String {
        switch kind {
        case .materials:
            return [record.string("profile"), catalogColourDisplay(record.string("color"))]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .components:
            return category ?? catalogDimensionsText(record.string("dimensions")) ?? "Component"
        case .stationery:
            return stationeryCardSubtitle(record)
        default:
            return record.string("description", "dimensions").nilIfEmpty ?? kind.rawValue
        }
    }

    @ViewBuilder
    private func catalogCardBadge(_ record: Record) -> some View {
        if kind == .materials {
            if let stock = filamentAvailabilityLabel(record) {
                StudioBadge(text: stock, tone: .warning)
            } else {
                StudioBadge(text: record.string("provider").nilIfEmpty ?? "Filament")
            }
        } else if metricDisplayValue(record.values["price"]) != nil {
            StudioBadge(text: money(record.values["price"]), tone: .accent)
        }
    }
}

struct CatalogDetailSheet: View {
    @EnvironmentObject var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    let record: Record
    let kind: Destination
    /// Called before dismissing for New Order Draft with This Item; the composer opens once this sheet has closed.
    var onOrderDraft: (OrderLine) -> Void

    private var untitledFallback: String { catalogDisplayFallback(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(catalogRecordTitle(record, kind: kind)).font(.title2.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    catalogReadableFields(record, kind: kind, categories: store.componentCategories)
                    DisclosureGroup("Technical details") {
                        VStack(alignment: .leading, spacing: 12) {
                            Button("Copy ID") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(record.id, forType: .string)
                            }
                            .accessibilityLabel("Copy ID")
                            JSONView(text: prettyJSON(hidingSecrets(record.values))).frame(height: 220)
                        }
                    }.studioDisclosureStyle()
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack(spacing: 12) {
                if kind == .materials {
                    Text(catalogMaterialUseCaption)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                // Information only, so Close; Escape closes too.
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if kind == .materials {
                    // Local only: sets the print configuration's material.
                    Button("Use This Material") {
                        store.filamentID = record.id
                        dismiss()
                        store.destination = .models
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(filamentAvailability(record) == false || store.busy)
                }
                if kind == .components || kind == .stationery {
                    // Opens the composer for review only; nothing is created from here.
                    Button("New Order Draft with This Item…") {
                        onOrderDraft(OrderLine(
                            type: kind == .components ? "COMPONENT" : "STATIONERY",
                            reference: record.id
                        ))
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy)
                }
            }
            .padding(20)
        }
        .frame(minWidth: 520, idealWidth: 600, maxWidth: 760, minHeight: 320, idealHeight: 440, maxHeight: 640)
    }
}

@ViewBuilder
func catalogReadableFields(_ record: Record, kind: Destination, categories: [Record] = []) -> some View {
    if kind == .materials {
        HStack {
            Circle().fill(Color(hex: record.string("hexValue"))).frame(width: 28, height: 28)
            Text(catalogColourDisplay(record.string("color", "profile"))).foregroundStyle(.secondary)
        }
        if let stock = filamentAvailabilityLabel(record) {
            Text(stock).foregroundStyle(.studioWarning)
        }
    }
    if kind == .stationery {
        ForEach(stationeryFactRows(record), id: \.0) { row in
            LabeledContent(row.0, value: row.1)
        }
    }
    if kind == .components {
        ForEach(componentFactRows(record), id: \.0) { row in
            LabeledContent(row.0, value: row.1)
        }
        if let category = componentCategoryLabel(record, categories: categories) {
            LabeledContent("Category", value: category)
        }
    }
    let description = record.string("description", "profile")
    if !description.isEmpty { Text(description).foregroundStyle(.secondary) }
    let provider = record.string("provider")
    if !provider.isEmpty { LabeledContent("Provider", value: provider) }
    let color = record.string("color")
    if kind != .materials, !color.isEmpty { LabeledContent("Colour", value: color) }
}

/// `categories` lets a component match its category's name (see `catalogSearchFields`, CatalogDisplay.swift).
func catalogRecordMatches(_ record: Record, search: String, categories: [Record] = []) -> Bool {
    let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    return catalogSearchFields(record, categories: categories).contains { $0.localizedCaseInsensitiveContains(trimmed) }
}

func hidingSecrets(_ value: Any) -> Any {
    if var object = value as? [String: Any] {
        for key in Array(object.keys) where key.lowercased().contains("secret") { object[key] = "Hidden" }
        for (key, child) in object { object[key] = hidingSecrets(child) }
        return object
    }
    if let array = value as? [Any] { return array.map(hidingSecrets) }
    return value
}

extension Color {
    init(hex: String) {
        let number = UInt64(hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted), radix: 16) ?? 0x8D96A6
        self.init(
            red: Double((number >> 16) & 255) / 255,
            green: Double((number >> 8) & 255) / 255,
            blue: Double(number & 255) / 255
        )
    }
}
