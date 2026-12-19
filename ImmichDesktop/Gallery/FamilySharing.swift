import SwiftUI

/// Partner libraries: whose photos you see, and who sees yours.
struct FamilyView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    @State private var sharedWithMe: [ImmichPartner]?
    @State private var sharedByMe: [ImmichPartner] = []
    @State private var people: [ImmichUser] = []
    @State private var failure: String?
    @State private var opening: String?
    @State private var actionError: String?
    @State private var adding: ImmichUser?
    @State private var removing: ImmichPartner?

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load Family", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let sharedWithMe {
                List {
                    Section("Sharing with you") {
                        if sharedWithMe.isEmpty { Text("Nobody shares their library with you yet.").foregroundStyle(.secondary) }
                        ForEach(sharedWithMe) { partner in
                            HStack {
                                Label(partner.name, systemImage: "person.crop.circle")
                                Text(partner.email).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if opening == partner.id { ProgressView().controlSize(.small) }
                                Toggle("In my timeline", isOn: Binding(
                                    get: { partner.inTimeline ?? false },
                                    set: { setInTimeline(partner, $0) }))
                                    .toggleStyle(.checkbox)
                                Button("Open Photos") { open(partner) }
                                    .disabled(opening != nil)
                            }
                        }
                    }
                    Section("You share your library with") {
                        if sharedByMe.isEmpty { Text("You share your library with nobody.").foregroundStyle(.secondary) }
                        ForEach(sharedByMe) { partner in
                            HStack {
                                Label(partner.name, systemImage: "person.crop.circle.badge.checkmark")
                                Text(partner.email).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Stop Sharing…", role: .destructive) { removing = partner }
                            }
                        }
                        Menu("Share My Library With…", systemImage: "plus") {
                            ForEach(candidates) { user in
                                Button(user.name) { adding = user }
                            }
                        }
                        .disabled(candidates.isEmpty)
                    }
                }
            } else {
                ProgressView("Loading Family…")
            }
        }
        .task { await load() }
        .confirmationDialog("Share your whole library with \(adding?.name ?? "")?",
                            isPresented: Binding(get: { adding != nil }, set: { if !$0 { adding = nil } })) {
            Button("Share Library") { if let user = adding { change { try await $0.addPartner(userID: user.id) } } }
        } message: {
            Text("They will be able to see every photo and video in your timeline.")
        }
        .confirmationDialog("Stop sharing with \(removing?.name ?? "")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Stop Sharing", role: .destructive) {
                if let partner = removing { change { try await $0.removePartner(userID: partner.id) } }
            }
        } message: {
            Text("They will no longer see your library. Their own copies of shared albums are not affected.")
        }
        .alert("Couldn't Change Sharing", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var candidates: [ImmichUser] {
        let taken = Set(sharedByMe.map(\.id))
        return people.filter { !taken.contains($0.id) }
    }

    private func open(_ partner: ImmichPartner) {
        guard let client = loader.client else { return }
        opening = partner.id
        Task {
            defer { opening = nil }
            do {
                let ids = try await client.partnerAssetIDs(userID: partner.id)
                onOpen(GalleryCollection(source: .assets(ids: ids), title: "\(partner.name)’s Library"))
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func setInTimeline(_ partner: ImmichPartner, _ value: Bool) {
        change { try await $0.setPartnerInTimeline(userID: partner.id, value) }
    }

    private func change(_ action: @escaping (ImmichClient) async throws -> Void) {
        guard let client = loader.client else { return }
        Task {
            do { try await action(client) } catch { actionError = error.localizedDescription }
            await load()
        }
    }

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            sharedWithMe = try await client.partners(.sharedWith)
            sharedByMe = try await client.partners(.sharedBy)
            people = (try? await client.users()) ?? []
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// Who an album is shared with, and what they said about it.
struct AlbumSharingSheet: View {
    let album: ImmichAlbum
    let client: ImmichClient
    let onDone: () -> Void

    @State private var members: [ImmichAlbumMember] = []
    @State private var people: [ImmichUser] = []
    @State private var activities: [ImmichActivity] = []
    @State private var newRole: AlbumRole = .viewer
    @State private var draft = ""
    @State private var removing: ImmichAlbumMember?
    @State private var pendingAdd: ImmichUser?
    @State private var pendingComment: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(album.albumName).font(.headline)
                Spacer()
                Button("Done") { onDone() }.keyboardShortcut(.defaultAction)
            }
            GroupBox("Members") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(members) { member in
                        HStack {
                            Label(member.user.name, systemImage: member.role == .owner ? "crown" : "person")
                            Spacer()
                            if member.role == .owner {
                                Text(member.role.label).foregroundStyle(.secondary)
                            } else {
                                Picker("", selection: Binding(
                                    get: { member.role },
                                    set: { role in change { try await $0.setAlbumMemberRole(albumID: album.id, userID: member.user.id, role: role) } })) {
                                    Text(AlbumRole.editor.label).tag(AlbumRole.editor)
                                    Text(AlbumRole.viewer.label).tag(AlbumRole.viewer)
                                }
                                .labelsHidden().frame(width: 150)
                                Button("Remove…", role: .destructive) { removing = member }
                            }
                        }
                    }
                    HStack {
                        Menu("Add Person…", systemImage: "plus") {
                            ForEach(candidates) { user in Button(user.name) { pendingAdd = user } }
                        }
                        .disabled(candidates.isEmpty)
                        Picker("As", selection: $newRole) {
                            Text(AlbumRole.viewer.label).tag(AlbumRole.viewer)
                            Text(AlbumRole.editor.label).tag(AlbumRole.editor)
                        }
                        .frame(width: 210)
                    }
                }
                .padding(6)
            }
            GroupBox("Comments") {
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            let comments = activities.filter(\.isComment)
                            if comments.isEmpty { Text("No comments yet.").foregroundStyle(.secondary) }
                            ForEach(comments) { item in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(item.user.name).bold()
                                        if let date = item.date {
                                            Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(item.comment ?? "")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 140)
                    HStack {
                        TextField("Write a comment", text: $draft)
                            .onSubmit { askToPost() }
                        Button("Post…") { askToPost() }
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(6)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(20)
        .frame(width: 520)
        .task { await load() }
        .confirmationDialog("Add \(pendingAdd?.name ?? "") to “\(album.albumName)”?",
                            isPresented: Binding(get: { pendingAdd != nil }, set: { if !$0 { pendingAdd = nil } })) {
            Button("Add") {
                if let user = pendingAdd { change { try await $0.addAlbumMembers(albumID: album.id, userIDs: [user.id], role: newRole) } }
            }
        } message: {
            Text("They will be told and can open the album.")
        }
        .confirmationDialog("Remove \(removing?.user.name ?? "") from the album?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let member = removing { change { try await $0.removeAlbumMember(albumID: album.id, userID: member.user.id) } }
            }
        }
        .confirmationDialog("Post this comment?", isPresented: Binding(
            get: { pendingComment != nil }, set: { if !$0 { pendingComment = nil } })) {
            Button("Post") {
                if let text = pendingComment {
                    draft = ""
                    change { _ = try await $0.postComment(albumID: album.id, text: text) }
                }
            }
        } message: {
            Text("Everyone in the album can read it.")
        }
    }

    private var candidates: [ImmichUser] {
        let taken = Set(members.map(\.user.id))
        return people.filter { !taken.contains($0.id) }
    }

    private func askToPost() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { pendingComment = text }
    }

    private func change(_ action: @escaping (ImmichClient) async throws -> Void) {
        Task {
            do { try await action(client); error = nil } catch { self.error = error.localizedDescription }
            await load()
        }
    }

    private func load() async {
        do {
            members = try await client.albumMembers(albumID: album.id)
            activities = try await client.activities(albumID: album.id)
            people = (try? await client.users()) ?? []
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Comments and likes on one photo, in the shared albums that hold it.
/// Shows nothing when the photo is in no such album.
struct PhotoDiscussionView: View {
    let assetID: String
    let client: ImmichClient?

    @State private var albums: [ImmichAlbum] = []
    @State private var albumID: String?
    @State private var activities: [ImmichActivity] = []
    @State private var myID: String?
    @State private var draft = ""
    @State private var pendingComment: String?
    @State private var error: String?

    private var comments: [ImmichActivity] { activities.filter(\.isComment) }
    private var likes: [ImmichActivity] { activities.filter { !$0.isComment } }
    private var myLike: ImmichActivity? { likes.first { $0.user.id == myID } }

    var body: some View {
        Group {
            if let albumID, let client {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Comments").font(.headline)
                        Spacer()
                        Button(myLike == nil ? "Like" : "Unlike",
                               systemImage: myLike == nil ? "heart" : "heart.fill") { toggleLike(client, albumID) }
                            .buttonStyle(.borderless)
                        if !likes.isEmpty { Text("\(likes.count)").foregroundStyle(.secondary) }
                    }
                    if albums.count > 1 {
                        Picker("Album", selection: Binding(get: { albumID }, set: { self.albumID = $0; Task { await loadActivities(client) } })) {
                            ForEach(albums) { Text($0.albumName).tag($0.id as String?) }
                        }
                        .labelsHidden()
                    } else if let only = albums.first {
                        Text("In “\(only.albumName)”").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(comments) { item in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.user.name).font(.callout.bold())
                            Text(item.comment ?? "").textSelection(.enabled)
                        }
                    }
                    HStack {
                        TextField("Write a comment", text: $draft).onSubmit { ask() }
                        Button("Post…") { ask() }
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }
                .confirmationDialog("Post this comment?", isPresented: Binding(
                    get: { pendingComment != nil }, set: { if !$0 { pendingComment = nil } })) {
                    Button("Post") {
                        if let text = pendingComment {
                            draft = ""
                            run(client) { _ = try await $0.postComment(albumID: albumID, assetID: assetID, text: text) }
                        }
                    }
                } message: {
                    Text("Everyone in the album can read it.")
                }
            }
        }
        .task { await start() }
    }

    private func ask() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { pendingComment = text }
    }

    private func toggleLike(_ client: ImmichClient, _ albumID: String) {
        if let myLike {
            run(client) { try await $0.deleteActivity(id: myLike.id) }
        } else {
            run(client) { _ = try await $0.likePhoto(albumID: albumID, assetID: assetID) }
        }
    }

    private func run(_ client: ImmichClient, _ action: @escaping (ImmichClient) async throws -> Void) {
        Task {
            do { try await action(client); error = nil } catch { self.error = error.localizedDescription }
            await loadActivities(client)
        }
    }

    private func start() async {
        guard let client else { return }
        albums = (try? await client.discussionAlbums(containing: assetID)) ?? []
        albumID = albums.first?.id
        myID = await client.currentUserID()
        await loadActivities(client)
    }

    private func loadActivities(_ client: ImmichClient) async {
        guard let albumID else { return }
        activities = (try? await client.activities(albumID: albumID, assetID: assetID)) ?? []
    }
}

/// Description, sort order and whether members can comment.
struct AlbumOptionsSheet: View {
    let album: ImmichAlbum
    let client: ImmichClient
    let onDone: () -> Void

    @State private var options: AlbumOptions?
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("“\(album.albumName)” Options").font(.headline)
            if let binding = Binding($options) {
                Form {
                    TextField("Description", text: binding.description, axis: .vertical)
                        .lineLimit(2...4)
                    Picker("Order", selection: binding.newestFirst) {
                        Text("Newest first").tag(true)
                        Text("Oldest first").tag(false)
                    }
                    Toggle("Members can comment and like", isOn: binding.activityEnabled)
                }
            } else {
                ProgressView()
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onDone() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(options == nil || saving)
            }
        }
        .padding(20)
        .frame(width: 420)
        .task {
            do { options = AlbumOptions(try await client.album(id: album.id)) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func save() {
        guard let options else { return }
        saving = true
        Task {
            do { try await client.updateAlbum(id: album.id, options: options); onDone() }
            catch { self.error = error.localizedDescription; saving = false }
        }
    }
}
